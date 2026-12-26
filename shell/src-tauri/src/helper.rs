//! DigUp's helper processes, which do all the work: `digup search-service` answers the panel (a JSON request per line
//! in, the reply on a line out with the request's id; lines without an id are events), and `digup index-service` keeps
//! the index current (commands in, events out) and exits when it's done. Sources/digup has both protocols. Each one's
//! output is read on a thread of its own, which waits for the process when its output ends, so none is left a zombie.

use serde_json::{json, Value};
use std::collections::HashMap;
use std::fs::{File, OpenOptions};
use std::io::{BufRead, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, ChildStdout, Command, ExitStatus, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::sync::oneshot;

type EventSink = Arc<dyn Fn(Value) + Send + Sync>;

/// Rotate a log file (`foo.log` -> `foo.log.1`) before appending once it reaches 5 MB.
pub const MAX_LOG_BYTES: u64 = 5 * 1024 * 1024;

/// Opens a log file for appending, rotating `path` -> `<path>.1` when its size reaches `MAX_LOG_BYTES`.
pub fn open_log(path: &Path) -> std::io::Result<File> {
    if let Some(parent) = path.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    if let Ok(meta) = std::fs::metadata(path) {
        if meta.len() >= MAX_LOG_BYTES {
            let mut backup = path.as_os_str().to_os_string();
            backup.push(".1");
            let backup = PathBuf::from(backup);
            let _ = std::fs::remove_file(&backup);
            if std::fs::rename(path, &backup).is_err() {
                // On Windows another process may still hold the file open; fall back to best-effort truncation.
                let _ = OpenOptions::new().write(true).truncate(true).open(path);
            }
        }
    }
    OpenOptions::new().create(true).append(true).open(path)
}

/// Per-helper process-tree cleanup guard (per-process Job Object on Windows; tracked process group on Unix).
pub struct ProcessGuard {
    #[cfg(windows)]
    job: Option<Arc<job::ProcessJob>>,
    #[cfg(unix)]
    pgid: libc::pid_t,
}

#[cfg(unix)]
mod unix_pgids {
    use std::collections::HashSet;
    use std::sync::{Mutex, OnceLock};
    use std::time::Duration;

    fn set() -> &'static Mutex<HashSet<libc::pid_t>> {
        static PGIDS: OnceLock<Mutex<HashSet<libc::pid_t>>> = OnceLock::new();
        PGIDS.get_or_init(|| Mutex::new(HashSet::new()))
    }

    pub fn register(pgid: libc::pid_t) {
        if pgid > 1 {
            set().lock().unwrap_or_else(|e| e.into_inner()).insert(pgid);
        }
    }

    pub fn unregister(pgid: libc::pid_t) {
        if pgid > 1 {
            set().lock().unwrap_or_else(|e| e.into_inner()).remove(&pgid);
        }
    }

    pub fn end_all() {
        let pgids: Vec<libc::pid_t> = set().lock().unwrap_or_else(|e| e.into_inner()).iter().copied().collect();
        if pgids.is_empty() {
            return;
        }
        for &pgid in &pgids {
            // SAFETY: `pgid` was created with `setpgid(0, 0)` and has not been reaped yet.
            unsafe {
                libc::kill(-pgid, libc::SIGTERM);
            }
        }
        for _ in 0..10 {
            let alive = pgids.iter().any(|&pgid| unsafe { libc::kill(-pgid, 0) == 0 });
            if !alive {
                return;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        for &pgid in &pgids {
            unsafe {
                libc::kill(-pgid, libc::SIGKILL);
            }
        }
    }
}

impl Drop for ProcessGuard {
    fn drop(&mut self) {
        #[cfg(unix)]
        unix_pgids::unregister(self.pgid);
    }
}

impl ProcessGuard {
    pub fn for_child(child: &Child) -> ProcessGuard {
        #[cfg(windows)]
        {
            let job = job::ProcessJob::for_child(child);
            if job.is_none() {
                // Fallback to the shared shell job if a per-helper job couldn't be assigned.
                job::add(child);
            }
            ProcessGuard { job }
        }
        #[cfg(unix)]
        {
            let pgid = child.id() as libc::pid_t;
            unix_pgids::register(pgid);
            ProcessGuard { pgid }
        }
        #[cfg(not(any(windows, unix)))]
        {
            let _ = child;
            ProcessGuard {}
        }
    }
}

/// Terminates `child` and its descendants (e.g. `digup_npu_worker.py` / `ffmpeg`). Must only be called before `child`
/// is reaped so its PID/PGID cannot be recycled.
fn kill_tree(child: &mut Child, guard: &ProcessGuard) {
    #[cfg(windows)]
    if let Some(job) = &guard.job {
        job.terminate();
    }
    #[cfg(unix)]
    {
        let pid = if guard.pgid > 1 { guard.pgid } else { child.id() as libc::pid_t };
        if pid > 1 {
            // SAFETY: pid is the process group leader of our un-reaped child (`setpgid(0, 0)` on spawn).
            unsafe {
                libc::kill(-pid, libc::SIGKILL);
            }
        }
    }
    #[cfg(not(any(windows, unix)))]
    let _ = guard;
    let _ = child.kill();
}

/// Builds a `Command` for DigUp's own `digup` helper binary.
/// On Linux AppImage, `digup` still relies on `$APPDIR/usr/lib` in `LD_LIBRARY_PATH` (for bundled `libcurl.so.4`
/// and `libgomp.so.1`), so `LD_LIBRARY_PATH` is preserved for `digup` itself while AppImage `PYTHONPATH` and
/// GTK/GStreamer hooks are stripped (`digup` strips `$APPDIR` from `LD_LIBRARY_PATH` when spawning external children).
pub fn command(program: &Path) -> Command {
    #[cfg_attr(not(target_os = "linux"), allow(unused_mut))]
    let mut cmd = Command::new(program);
    #[cfg(target_os = "linux")]
    if let Ok(appdir) = std::env::var("APPDIR") {
        if !appdir.trim_end_matches('/').is_empty() {
            if let Ok(pypath) = std::env::var("PYTHONPATH") {
                let cleaned = crate::launch::without(&pypath, &appdir);
                if cleaned.is_empty() {
                    cmd.env_remove("PYTHONPATH");
                } else {
                    cmd.env("PYTHONPATH", cleaned);
                }
            }
            for var in [
                "GTK_THEME",
                "GST_REGISTRY_REUSE_PLUGIN_SCANNER",
                "GST_PLUGIN_SCANNER_1_0",
                "GST_PTP_HELPER_1_0",
            ] {
                cmd.env_remove(var);
            }
        }
    }
    cmd
}

/// How a helper is started.
#[derive(Clone)]
pub struct Launch {
    pub program: PathBuf,
    pub args: Vec<String>,
    pub env: Vec<(String, String)>,
    /// Where its standard error goes (llama.cpp and the helper write their warnings there).
    pub log: Option<PathBuf>,
    /// Work in the background (indexing, the download): below the person's own programs for the processor.
    pub background: bool,
}

impl Launch {
    fn spawn(&self) -> Result<(Child, ChildStdin, ChildStdout, ProcessGuard), String> {
        let mut command = command(&self.program);
        command
            .args(&self.args)
            .envs(self.env.iter().map(|(key, value)| (key, value)))
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(match self.log.as_deref().and_then(|path| open_log(path).ok()) {
                Some(file) => Stdio::from(file),
                None => Stdio::null(),
            });
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            // CREATE_NO_WINDOW (no console flashes up), and BELOW_NORMAL_PRIORITY_CLASS for background work.
            command.creation_flags(0x0800_0000 | if self.background { 0x0000_4000 } else { 0 });
        }
        #[cfg(unix)]
        {
            use std::os::unix::process::CommandExt;
            let background = self.background;
            // SAFETY: setpgid() and nice() are async-signal-safe and only affect the new process between fork and exec.
            unsafe {
                command.pre_exec(move || {
                    let _ = libc::setpgid(0, 0);
                    if background {
                        libc::nice(10);
                    }
                    Ok(())
                });
            }
        }
        let mut child = command.spawn().map_err(|error| format!("can't start {}: {error}", self.program.display()))?;
        let guard = ProcessGuard::for_child(&child);
        let stdin = child.stdin.take().ok_or("no stdin")?;
        let stdout = child.stdout.take().ok_or("no stdout")?;
        Ok((child, stdin, stdout, guard))
    }
}

/// Runs a one-shot helper command (e.g. `digup doctor --json` or `digup estimate`) with a hard wall-clock timeout,
/// draining stdout on a background thread to avoid pipe deadlocks and terminating the entire process tree if it exceeds
/// `timeout`.
pub fn run_with_timeout(command: Command, timeout: Duration) -> Result<(ExitStatus, Vec<u8>), String> {
    run_cancellable_with_timeout(command, timeout, || false, None)
}

/// Runs a one-shot helper command with a hard wall-clock timeout, optional stderr log file, and periodic cancellation
/// polling (terminating the full process group / Job Object on timeout or cancel).
pub fn run_cancellable_with_timeout(
    mut command: Command,
    timeout: Duration,
    is_cancelled: impl Fn() -> bool,
    stderr_log: Option<File>,
) -> Result<(ExitStatus, Vec<u8>), String> {
    command.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(match stderr_log {
        Some(file) => Stdio::from(file),
        None => Stdio::null(),
    });
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        command.creation_flags(0x0800_0000); // CREATE_NO_WINDOW
    }
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        // SAFETY: setpgid() is async-signal-safe and isolates the child's process group so cleanup kills grandchildren.
        unsafe {
            command.pre_exec(|| {
                let _ = libc::setpgid(0, 0);
                Ok(())
            });
        }
    }
    let mut child = command.spawn().map_err(|error| error.to_string())?;
    let guard = ProcessGuard::for_child(&child);
    let mut stdout = child.stdout.take().ok_or_else(|| "no stdout".to_string())?;
    let reader = std::thread::spawn(move || {
        let mut buf = Vec::new();
        let _ = stdout.read_to_end(&mut buf);
        buf
    });
    let deadline = Instant::now() + timeout;
    loop {
        match child.try_wait() {
            Ok(Some(status)) => {
                let bytes = reader.join().unwrap_or_default();
                drop(guard);
                return Ok((status, bytes));
            }
            Ok(None) => {
                if is_cancelled() {
                    kill_tree(&mut child, &guard);
                    let _ = child.wait();
                    let _ = reader.join();
                    drop(guard);
                    return Err("cancelled".to_string());
                }
                if Instant::now() >= deadline {
                    kill_tree(&mut child, &guard);
                    let _ = child.wait();
                    let _ = reader.join();
                    drop(guard);
                    return Err(format!("timed out after {} s", timeout.as_secs()));
                }
                std::thread::sleep(Duration::from_millis(50));
            }
            Err(error) => {
                kill_tree(&mut child, &guard);
                let _ = child.wait();
                let _ = reader.join();
                drop(guard);
                return Err(error.to_string());
            }
        }
    }
}

/// A process started apart from the helpers here: on Windows it joins the shell job so it ends with DigUp.
#[allow(dead_code)]
pub fn adopt(child: &Child) {
    #[cfg(windows)]
    job::add(child);
    #[cfg(not(windows))]
    let _ = child;
}

/// Before an update's installer replaces the helper's files: every tracked helper process tree ends cleanly.
pub fn end_all() {
    #[cfg(windows)]
    job::end_all();
    #[cfg(unix)]
    unix_pgids::end_all();
}

/// Asks the process to stop (`farewell` on stdin, then stdin closed), and ends its process tree if it hasn't within two
/// seconds.
fn stop(mut child: Child, mut stdin: ChildStdin, farewell: &str, guard: ProcessGuard) {
    let _ = writeln!(stdin, "{farewell}").and_then(|_| stdin.flush());
    drop(stdin);
    for _ in 0..40 {
        if matches!(child.try_wait(), Ok(Some(_))) {
            drop(guard);
            return;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    kill_tree(&mut child, &guard);
    let _ = child.wait();
    drop(guard);
}

/// Each helper started gets a number, so the thread reading it knows whether its slot still holds it or a newer one.
static STARTED: AtomicU64 = AtomicU64::new(1);

/// A helper whose output ended is on its way out: waits for it (up to five seconds), forcefully killing and reaping it
/// if it refuses to exit so no zombie or orphaned process is ever left behind.
fn reap(child: &mut Child, guard: &ProcessGuard) -> Option<i32> {
    for _ in 0..100 {
        match child.try_wait() {
            Ok(Some(status)) => return status.code(),
            Ok(None) => std::thread::sleep(Duration::from_millis(50)),
            Err(_) => break,
        }
    }
    kill_tree(child, guard);
    child.wait().ok().and_then(|status| status.code())
}

fn epoch_secs_f64() -> f64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

/// Removes an in-flight request id from `pending` if the awaiting future is dropped or times out.
struct PendingGuard {
    pending: Arc<Mutex<HashMap<u64, oneshot::Sender<Value>>>>,
    id: u64,
    active: bool,
}

impl PendingGuard {
    fn disarm(&mut self) {
        self.active = false;
    }
}

impl Drop for PendingGuard {
    fn drop(&mut self) {
        if self.active {
            self.pending.lock().unwrap_or_else(|e| e.into_inner()).remove(&self.id);
        }
    }
}

fn ask_timeout_for(request: &Value) -> Duration {
    match request.get("op").and_then(Value::as_str) {
        Some("render" | "prewarm") => Duration::from_secs(60),
        _ => Duration::from_secs(30),
    }
}

/// `digup search-service`: started on the first request, and again after it died.
pub struct SearchService {
    inner: Arc<SearchInner>,
}

struct SearchInner {
    launch: Mutex<Launch>,
    lifecycle: Mutex<()>,
    running: Arc<Mutex<Option<Searching>>>,
    next_id: AtomicU64,
    quitting: AtomicBool,
    consecutive_timeouts: AtomicU64,
    on_event: EventSink,
}

struct Searching {
    child: Child,
    stdin: ChildStdin,
    guard: ProcessGuard,
    number: u64,
    /// Replies still to come, by request id. Each process has its own, so one that dies fails only its own requests.
    pending: Arc<Mutex<HashMap<u64, oneshot::Sender<Value>>>>,
}

impl SearchInner {
    fn try_send_existing(
        &self,
        id: u64,
        request: &Value,
    ) -> Result<Option<(oneshot::Receiver<Value>, PendingGuard)>, String> {
        let mut running = self.running.lock().unwrap();
        if let Some(searching) = running.as_mut() {
            match searching.child.try_wait() {
                Ok(None) => {
                    return Self::write_request(&mut running, id, request).map(Some);
                }
                Ok(Some(_)) => {
                    *running = None;
                }
                Err(_) => {
                    if let Some(mut dead) = running.take() {
                        std::thread::spawn(move || {
                            kill_tree(&mut dead.child, &dead.guard);
                            let _ = dead.child.wait();
                            drop(dead.guard);
                        });
                    }
                }
            }
        }
        Ok(None)
    }

    fn write_request(
        running: &mut Option<Searching>,
        id: u64,
        request: &Value,
    ) -> Result<(oneshot::Receiver<Value>, PendingGuard), String> {
        let searching = running.as_mut().ok_or_else(|| "DigUp's helper stopped".to_string())?;
        let (sender, receiver) = oneshot::channel();
        let pending = searching.pending.clone();
        pending.lock().unwrap().insert(id, sender);
        if let Err(error) = writeln!(searching.stdin, "{request}").and_then(|_| searching.stdin.flush()) {
            pending.lock().unwrap().remove(&id);
            if let Some(mut broken) = running.take() {
                std::thread::spawn(move || {
                    kill_tree(&mut broken.child, &broken.guard);
                    let _ = broken.child.wait();
                    drop(broken.guard);
                });
            }
            return Err(format!("DigUp's helper isn't answering: {error}"));
        }
        Ok((receiver, PendingGuard { pending, id, active: true }))
    }

    fn start_and_send(
        &self,
        id: u64,
        request: &Value,
    ) -> Result<(oneshot::Receiver<Value>, PendingGuard), String> {
        // Serialize process spawns against `stop()` so an exiting helper's preview-dir cleanup / VRAM teardown
        // never collides with a freshly spawned helper.
        let _lifecycle = self.lifecycle.lock().unwrap();
        if self.quitting.load(Ordering::SeqCst) {
            return Err("DigUp is closing".to_string());
        }
        let mut running = self.running.lock().unwrap();
        if let Some(searching) = running.as_mut() {
            if matches!(searching.child.try_wait(), Ok(None)) {
                return Self::write_request(&mut running, id, request);
            }
            if let Some(mut dead) = running.take() {
                drop(running);
                kill_tree(&mut dead.child, &dead.guard);
                let _ = dead.child.wait();
                drop(dead.guard);
                running = self.running.lock().unwrap();
            }
        }
        if self.quitting.load(Ordering::SeqCst) {
            return Err("DigUp is closing".to_string());
        }
        *running = Some(self.start_locked()?);
        Self::write_request(&mut running, id, request)
    }

    fn start_locked(&self) -> Result<Searching, String> {
        let launch = self.launch.lock().unwrap().clone();
        let (child, stdin, stdout, guard) = launch.spawn()?;
        let number = STARTED.fetch_add(1, Ordering::Relaxed);
        let pending: Arc<Mutex<HashMap<u64, oneshot::Sender<Value>>>> = Arc::default();
        let (replies, on_event, slot) = (pending.clone(), self.on_event.clone(), self.running.clone());
        std::thread::spawn(move || {
            let mut saw_exit = false;
            for line in BufReader::new(stdout).lines() {
                let Ok(line) = line else { break };
                let Ok(message) = serde_json::from_str::<Value>(&line) else { continue };
                match message.get("id").and_then(Value::as_u64) {
                    Some(id) => {
                        if let Some(sender) = replies.lock().unwrap().remove(&id) {
                            let _ = sender.send(message);
                        }
                    }
                    None => {
                        if message.get("event").and_then(Value::as_str) == Some("exit") {
                            saw_exit = true;
                        }
                        on_event(message);
                    }
                }
            }
            // Gone: its waiting requests fail (their senders drop here), and the next request starts another.
            replies.lock().unwrap().clear();
            let taken = {
                let mut slot = slot.lock().unwrap();
                if slot.as_ref().is_some_and(|searching| searching.number == number) {
                    slot.take()
                } else {
                    None
                }
            };
            let was_current = taken.is_some();
            if let Some(mut searching) = taken {
                reap(&mut searching.child, &searching.guard);
                drop(searching.guard);
            }
            // Only emit a synthetic exit if this process was still the active helper and didn't already report exit,
            // so a replaced helper can never wipe a newer helper's encoder telemetry.
            if was_current && !saw_exit {
                on_event(json!({"event": "exit"}));
            }
        });
        Ok(Searching { child, stdin, guard, number, pending })
    }

    fn stop_sync(&self) {
        let _lifecycle = self.lifecycle.lock().unwrap();
        let taken = self.running.lock().unwrap().take();
        if let Some(searching) = taken {
            stop(searching.child, searching.stdin, &json!({"op": "quit"}).to_string(), searching.guard);
        }
    }
}

impl SearchService {
    pub fn new(launch: Launch, on_event: impl Fn(Value) + Send + Sync + 'static) -> SearchService {
        SearchService {
            inner: Arc::new(SearchInner {
                launch: Mutex::new(launch),
                lifecycle: Mutex::new(()),
                running: Arc::default(),
                next_id: AtomicU64::new(1),
                quitting: AtomicBool::new(false),
                consecutive_timeouts: AtomicU64::new(0),
                on_event: Arc::new(on_event),
            }),
        }
    }

    /// Marks the shell as quitting (or recovers if an update install failed) to block respawns during shutdown.
    pub fn set_quitting(&self, quitting: bool) {
        self.inner.quitting.store(quitting, Ordering::SeqCst);
    }

    /// Updates the environment passed to future `search-service` launches (e.g. after `DIGUP_DEVICE` changes).
    pub fn set_env(&self, env: Vec<(String, String)>) {
        self.inner.launch.lock().unwrap().env = env;
    }

    /// Updates the launch arguments passed to future `search-service` launches (e.g. after folders/skips change).
    pub fn set_args(&self, args: Vec<String>) {
        self.inner.launch.lock().unwrap().args = args;
    }

    /// Current running `search-service` PID, if any.
    pub fn pid(&self) -> Option<u32> {
        self.inner.running.lock().unwrap().as_ref().map(|searching| searching.child.id())
    }

    /// Sends a request and waits for its reply, starting `search-service` if it isn't running.
    pub async fn ask(&self, mut request: Value) -> Result<Value, String> {
        if self.inner.quitting.load(Ordering::SeqCst) {
            return Err("DigUp is closing".to_string());
        }
        let timeout_dur = ask_timeout_for(&request);
        let id = self.inner.next_id.fetch_add(1, Ordering::Relaxed);
        request["id"] = json!(id);
        let (reply, guard) = match self.inner.try_send_existing(id, &request)? {
            Some(pair) => pair,
            None => {
                let inner = self.inner.clone();
                let req = request.clone();
                tokio::task::spawn_blocking(move || inner.start_and_send(id, &req))
                    .await
                    .map_err(|error| error.to_string())??
            }
        };
        self.await_reply(reply, guard, timeout_dur).await
    }

    /// Sends a request ONLY if `search-service` is already running; returns `Ok(None)` without spawning if stopped.
    pub async fn ask_if_running(&self, mut request: Value) -> Result<Option<Value>, String> {
        if self.inner.quitting.load(Ordering::SeqCst) {
            return Ok(None);
        }
        let timeout_dur = ask_timeout_for(&request);
        let id = self.inner.next_id.fetch_add(1, Ordering::Relaxed);
        request["id"] = json!(id);
        let Some((reply, guard)) = self.inner.try_send_existing(id, &request)? else {
            return Ok(None);
        };
        self.await_reply(reply, guard, timeout_dur).await.map(Some)
    }

    async fn await_reply(
        &self,
        reply: oneshot::Receiver<Value>,
        mut guard: PendingGuard,
        timeout_dur: Duration,
    ) -> Result<Value, String> {
        match tokio::time::timeout(timeout_dur, reply).await {
            Ok(Ok(value)) => {
                guard.disarm();
                self.inner.consecutive_timeouts.store(0, Ordering::Relaxed);
                match value.get("ok") {
                    Some(Value::Bool(false)) => Err(value["error"].as_str().unwrap_or("the helper failed").to_string()),
                    _ => Ok(value),
                }
            }
            Ok(Err(_)) => {
                guard.disarm();
                Err("DigUp's helper stopped".to_string())
            }
            Err(_) => {
                // `guard` drops here and removes `id` from `pending`.
                let strikes = self.inner.consecutive_timeouts.fetch_add(1, Ordering::Relaxed) + 1;
                if strikes >= 2 {
                    self.inner.consecutive_timeouts.store(0, Ordering::Relaxed);
                    let inner = self.inner.clone();
                    tokio::task::spawn_blocking(move || inner.stop_sync());
                }
                Err(format!("DigUp's helper timed out after {} s", timeout_dur.as_secs()))
            }
        }
    }

    pub fn stop(&self) {
        self.inner.stop_sync();
    }
}

/// Strips one-shot `--prune` from `args` so steady-state sync requests reuse a running `index-service` launched with
/// `--prune`, while a new `--prune` request still triggers a fresh launch.
fn canonical_index_args(args: &[String]) -> (Vec<String>, bool) {
    let mut needs_prune = false;
    let mut canonical = Vec::with_capacity(args.len());
    for arg in args {
        if arg == "--prune" {
            needs_prune = true;
        } else {
            canonical.push(arg.clone());
        }
    }
    (canonical, needs_prune)
}

/// Clears `owed_since` only if the completed sync's `started` timestamp is at or after the sync request time.
fn sync_clears_owed(owed_since: &mut Option<f64>, started: Option<f64>) -> bool {
    let Some(since) = *owed_since else {
        return false;
    };
    if started.map_or(true, |s| s >= since) {
        *owed_since = None;
        true
    } else {
        false
    }
}

/// `digup index-service`: syncs the index with the folders, indexes what's new, and exits once it's done (after a
/// minute with nothing to do). `run` starts it, asks the running one to sync again, or, when the folders or environment
/// changed (another launch), starts it over with them. When it ends by itself, `on_event` gets {"event": "ended",
/// "status": its exit code, "owed": whether a sync asked of it never started, "owed_code": whether a code sync never
/// started}; one stopped here doesn't report.
pub struct IndexService {
    lifecycle: Mutex<()>,
    running: Arc<Mutex<Option<Indexing>>>,
    on_event: EventSink,
}

struct Indexing {
    child: Child,
    stdin: ChildStdin,
    guard: ProcessGuard,
    canonical_args: Vec<String>,
    env: Vec<(String, String)>,
    number: u64,
    /// Epoch seconds when a sync was last requested; cleared only when a sync with `started >= since` finishes.
    owed_since: Arc<Mutex<Option<f64>>>,
    owed_code_since: Arc<Mutex<Option<f64>>>,
}

impl IndexService {
    pub fn new(on_event: impl Fn(Value) + Send + Sync + 'static) -> IndexService {
        IndexService { lifecycle: Mutex::new(()), running: Arc::default(), on_event: Arc::new(on_event) }
    }

    /// Current running `index-service` PID, if any. Never blocks on `stop()`.
    pub fn pid(&self) -> Option<u32> {
        self.running.lock().unwrap().as_ref().map(|indexing| indexing.child.id())
    }

    #[allow(dead_code)]
    pub fn run(&self, launch: &Launch) -> Result<(), String> {
        self.run_or_sync_with(|| Some((launch.clone(), None)), false)
    }

    /// Runs or syncs `index-service`, building launch arguments and checking preconditions *inside* `self.lifecycle`
    /// so concurrent callers never double-spawn or prematurely mark `--prune` complete.
    pub fn run_with(&self, build: impl FnOnce() -> Option<(Launch, Option<u64>)>) -> Result<(), String> {
        self.run_or_sync_with(build, false)
    }

    /// Code search's folders changed: the running helper syncs the code index (`run` would sync the main one), or one
    /// starts (it syncs both).
    #[allow(dead_code)]
    pub fn sync_code(&self, launch: &Launch) -> Result<(), String> {
        self.run_or_sync_with(|| Some((launch.clone(), None)), true)
    }

    pub fn sync_code_with(&self, build: impl FnOnce() -> Option<(Launch, Option<u64>)>) -> Result<(), String> {
        self.run_or_sync_with(build, true)
    }

    fn run_or_sync_with(
        &self,
        build: impl FnOnce() -> Option<(Launch, Option<u64>)>,
        code_only: bool,
    ) -> Result<(), String> {
        let _lifecycle = self.lifecycle.lock().unwrap();
        let Some((launch, prune_gen)) = build() else {
            return Ok(());
        };
        let (canonical, needs_prune) = canonical_index_args(&launch.args);
        let old = {
            let mut running = self.running.lock().unwrap();
            if let Some(indexing) = running.as_mut() {
                if matches!(indexing.child.try_wait(), Ok(None))
                    && !needs_prune
                    && indexing.canonical_args == canonical
                    && indexing.env == launch.env
                {
                    let (cmd, slot) = if code_only {
                        ("sync code", &indexing.owed_code_since)
                    } else {
                        ("sync", &indexing.owed_since)
                    };
                    *slot.lock().unwrap() = Some(epoch_secs_f64());
                    if writeln!(indexing.stdin, "{cmd}").and_then(|_| indexing.stdin.flush()).is_ok() {
                        return Ok(());
                    }
                    // BrokenPipe / write failure as the helper exited: fall through to stop & spawn anew.
                }
            }
            running.take()
        };
        // Stop any previous helper outside `self.running` so reader EOF and `pid()` never stall.
        if let Some(Indexing { child, stdin, guard, .. }) = old {
            stop(child, stdin, "stop", guard);
        }
        let (child, stdin, stdout, guard) = launch.spawn()?;
        let number = STARTED.fetch_add(1, Ordering::Relaxed);
        let owed_since: Arc<Mutex<Option<f64>>> = Arc::default();
        let owed_code_since: Arc<Mutex<Option<f64>>> = Arc::default();
        *self.running.lock().unwrap() = Some(Indexing {
            child,
            stdin,
            guard,
            canonical_args: canonical,
            env: launch.env.clone(),
            number,
            owed_since: owed_since.clone(),
            owed_code_since: owed_code_since.clone(),
        });
        let (on_event, slot) = (self.on_event.clone(), self.running.clone());
        std::thread::spawn(move || {
            let mut pending_prune = prune_gen;
            for line in BufReader::new(stdout).lines() {
                let Ok(line) = line else { break };
                let Ok(mut event) = serde_json::from_str::<Value>(&line) else { continue };
                let kind = event["event"].as_str().unwrap_or_default();
                if kind == "sync" {
                    let started = event["started"].as_f64();
                    if event["code"] == true {
                        sync_clears_owed(&mut owed_code_since.lock().unwrap(), started);
                    } else {
                        sync_clears_owed(&mut owed_since.lock().unwrap(), started);
                    }
                }
                if pending_prune.is_some()
                    && (kind == "pruned" || (kind == "sync" && event["code"] != true))
                {
                    if let Some(generation) = pending_prune.take() {
                        if let Some(obj) = event.as_object_mut() {
                            obj.insert("prune_gen".to_string(), json!(generation));
                        }
                    }
                }
                on_event(event);
            }
            let taken = {
                let mut slot = slot.lock().unwrap();
                if slot.as_ref().is_some_and(|indexing| indexing.number == number) {
                    slot.take()
                } else {
                    None
                }
            };
            if let Some(mut indexing) = taken {
                let status = reap(&mut indexing.child, &indexing.guard);
                drop(indexing.guard);
                let owed = indexing.owed_since.lock().unwrap().is_some();
                let owed_code = indexing.owed_code_since.lock().unwrap().is_some();
                on_event(json!({
                    "event": "ended",
                    "status": status,
                    "owed": owed,
                    "owed_code": owed_code,
                }));
            }
        });
        Ok(())
    }

    pub fn stop(&self) {
        let _ = self.stop_if(|| true);
    }

    /// Evaluates `pred` inside `self.lifecycle` and stops `index-service` only if `pred()` still holds, preventing
    /// stale pause/hold/code-off threads from killing a freshly resumed indexer.
    pub fn stop_if(&self, pred: impl FnOnce() -> bool) -> bool {
        let _lifecycle = self.lifecycle.lock().unwrap();
        if !pred() {
            return false;
        }
        let taken = self.running.lock().unwrap().take();
        if let Some(indexing) = taken {
            stop(indexing.child, indexing.stdin, "stop", indexing.guard);
        }
        true
    }
}

/// `digup download-model`: the model files, from the Hugging Face cache or downloaded with resume, each checked. One at
/// a time; `run` again while it runs with the same environment does nothing, and restarts it if the environment changed.
/// Its events ("progress", "done", "error"…) go to `on_event`.
pub struct ModelDownload {
    lifecycle: Mutex<()>,
    running: Arc<Mutex<Option<Downloading>>>,
    on_event: EventSink,
}

struct Downloading {
    child: Child,
    guard: ProcessGuard,
    env: Vec<(String, String)>,
    number: u64,
}

impl ModelDownload {
    pub fn new(on_event: impl Fn(Value) + Send + Sync + 'static) -> ModelDownload {
        ModelDownload { lifecycle: Mutex::new(()), running: Arc::default(), on_event: Arc::new(on_event) }
    }

    /// Current running `download-model` PID, if any.
    pub fn pid(&self) -> Option<u32> {
        self.running.lock().unwrap().as_ref().map(|dl| dl.child.id())
    }

    pub fn run(&self, launch: &Launch) -> Result<(), String> {
        let _lifecycle = self.lifecycle.lock().unwrap();
        let old = {
            let mut running = self.running.lock().unwrap();
            if let Some(dl) = running.as_mut() {
                if matches!(dl.child.try_wait(), Ok(None)) && dl.env == launch.env {
                    return Ok(());
                }
            }
            running.take()
        };
        if let Some(mut old) = old {
            kill_tree(&mut old.child, &old.guard);
            let _ = old.child.wait();
            drop(old.guard);
        }
        let (child, stdin, stdout, guard) = launch.spawn()?;
        drop(stdin);
        let number = STARTED.fetch_add(1, Ordering::Relaxed);
        *self.running.lock().unwrap() = Some(Downloading { child, guard, env: launch.env.clone(), number });
        let (on_event, slot) = (self.on_event.clone(), self.running.clone());
        std::thread::spawn(move || {
            let mut ended = false;
            for line in BufReader::new(stdout).lines() {
                let Ok(line) = line else { break };
                if let Ok(event) = serde_json::from_str::<Value>(&line) {
                    ended |= event["event"] == "done" || event["event"] == "error";
                    on_event(event);
                }
            }
            let taken = {
                let mut slot = slot.lock().unwrap();
                if slot.as_ref().is_some_and(|dl| dl.number == number) {
                    slot.take()
                } else {
                    None
                }
            };
            let intentional_stop = taken.is_none();
            if let Some(mut dl) = taken {
                reap(&mut dl.child, &dl.guard);
                drop(dl.guard);
            }
            if !ended && !intentional_stop {
                // No final word: the helper died unexpectedly (not stopped by `ModelDownload::stop()`).
                on_event(json!({"event": "stopped"}));
            }
        });
        Ok(())
    }

    pub fn stop(&self) {
        let _lifecycle = self.lifecycle.lock().unwrap();
        let taken = self.running.lock().unwrap().take();
        if let Some(mut dl) = taken {
            kill_tree(&mut dl.child, &dl.guard);
            let _ = dl.child.wait();
            drop(dl.guard);
        }
    }
}

/// On Windows the helpers go into Job Objects that close with this process, so they and their children (such as the
/// OpenVINO Python worker or ffmpeg) end even if the shell crashes or a single helper is stopped (on Linux and macOS
/// each helper has its own process group and watches its parent via `ParentWatch`).
#[cfg(windows)]
mod job {
    use std::os::windows::io::AsRawHandle;
    use std::sync::{Arc, Mutex, OnceLock, Weak};
    use windows_sys::Win32::Foundation::{CloseHandle, HANDLE};
    use windows_sys::Win32::System::JobObjects::{
        AssignProcessToJobObject, CreateJobObjectW, JobObjectBasicAccountingInformation, JobObjectExtendedLimitInformation,
        QueryInformationJobObject, SetInformationJobObject, TerminateJobObject, JOBOBJECT_BASIC_ACCOUNTING_INFORMATION,
        JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
    };

    fn create_kill_on_close_handle() -> Option<HANDLE> {
        unsafe {
            let handle = CreateJobObjectW(std::ptr::null(), std::ptr::null());
            if handle.is_null() {
                return None;
            }
            let mut limits: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = std::mem::zeroed();
            limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            let set = SetInformationJobObject(
                handle,
                JobObjectExtendedLimitInformation,
                &limits as *const _ as *const _,
                std::mem::size_of_val(&limits) as u32,
            );
            if set == 0 {
                CloseHandle(handle);
                return None;
            }
            Some(handle)
        }
    }

    fn active_processes(handle: HANDLE) -> u32 {
        unsafe {
            let mut info: JOBOBJECT_BASIC_ACCOUNTING_INFORMATION = std::mem::zeroed();
            let asked = QueryInformationJobObject(
                handle,
                JobObjectBasicAccountingInformation,
                &mut info as *mut _ as *mut _,
                std::mem::size_of_val(&info) as u32,
                std::ptr::null_mut(),
            );
            if asked == 0 { 0 } else { info.ActiveProcesses }
        }
    }

    struct GlobalJob(HANDLE);
    // SAFETY: a job's handle may be used from any thread; it's never closed (the system closes it with this process).
    unsafe impl Send for GlobalJob {}
    unsafe impl Sync for GlobalJob {}

    fn global_job() -> Option<&'static GlobalJob> {
        static JOB: OnceLock<Option<GlobalJob>> = OnceLock::new();
        JOB.get_or_init(|| create_kill_on_close_handle().map(GlobalJob)).as_ref()
    }

    pub struct ProcessJob(HANDLE);
    // SAFETY: a job's handle may be used from any thread and is closed once in Drop.
    unsafe impl Send for ProcessJob {}
    unsafe impl Sync for ProcessJob {}

    impl Drop for ProcessJob {
        fn drop(&mut self) {
            // SAFETY: owned valid job handle created by create_kill_on_close_handle.
            unsafe {
                CloseHandle(self.0);
            }
        }
    }

    fn active_jobs() -> &'static Mutex<Vec<Weak<ProcessJob>>> {
        static JOBS: OnceLock<Mutex<Vec<Weak<ProcessJob>>>> = OnceLock::new();
        JOBS.get_or_init(|| Mutex::new(Vec::new()))
    }

    impl ProcessJob {
        pub fn for_child(child: &std::process::Child) -> Option<Arc<ProcessJob>> {
            let handle = create_kill_on_close_handle()?;
            let job = ProcessJob(handle);
            // SAFETY: both handles are valid; `job` closes `handle` automatically if assignment fails.
            let assigned = unsafe { AssignProcessToJobObject(job.0, child.as_raw_handle() as HANDLE) };
            if assigned == 0 {
                return None;
            }
            let arc = Arc::new(job);
            let mut list = active_jobs().lock().unwrap();
            list.retain(|weak| weak.strong_count() > 0);
            list.push(Arc::downgrade(&arc));
            Some(arc)
        }

        pub fn terminate(&self) {
            // SAFETY: `self.0` is valid for the lifetime of `self`.
            unsafe {
                TerminateJobObject(self.0, 1);
            }
        }
    }

    pub fn add(child: &std::process::Child) {
        if let Some(job) = global_job() {
            // SAFETY: both handles are valid: the job's for this process's life, the child's while `child` lives.
            unsafe {
                AssignProcessToJobObject(job.0, child.as_raw_handle() as HANDLE);
            }
        }
    }

    pub fn end_all() {
        let handles: Vec<Arc<ProcessJob>> = {
            let mut list = active_jobs().lock().unwrap();
            list.retain(|weak| weak.strong_count() > 0);
            list.iter().filter_map(Weak::upgrade).collect()
        };
        if let Some(job) = global_job() {
            unsafe {
                TerminateJobObject(job.0, 1);
            }
        }
        for job in &handles {
            job.terminate();
        }
        for _ in 0..100 {
            let global_active = global_job().map_or(0, |job| active_processes(job.0));
            let per_helper_active: u32 = handles.iter().map(|job| active_processes(job.0)).sum();
            if global_active == 0 && per_helper_active == 0 {
                return;
            }
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn canonical_index_args_strips_prune_and_reports_flag() {
        let args = vec!["index-service".into(), "--backfill".into(), "--prune".into(), "/docs".into()];
        let (canonical, needs_prune) = canonical_index_args(&args);
        assert!(needs_prune);
        assert_eq!(canonical, vec!["index-service", "--backfill", "/docs"]);

        let plain = vec!["index-service".into(), "--backfill".into(), "/docs".into()];
        let (canonical2, needs_prune2) = canonical_index_args(&plain);
        assert!(!needs_prune2);
        assert_eq!(canonical2, canonical);
    }

    #[test]
    fn open_log_rotates_files_over_max_size() {
        let dir = std::env::temp_dir().join(format!("digup-log-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let path = dir.join("test.log");
        let backup = dir.join("test.log.1");
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(&path, vec![b'a'; (MAX_LOG_BYTES as usize) + 16]).unwrap();

        let mut file = open_log(&path).unwrap();
        writeln!(file, "fresh line").unwrap();
        drop(file);

        assert!(backup.is_file());
        assert!(std::fs::metadata(&backup).unwrap().len() > MAX_LOG_BYTES);
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "fresh line\n");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn sync_clears_owed_only_when_started_at_or_after_request() {
        let mut owed = Some(1000.5);
        // Earlier in-flight crawl finishing must NOT clear owed.
        assert!(!sync_clears_owed(&mut owed, Some(999.0)));
        assert_eq!(owed, Some(1000.5));
        // Crawl started at or after request time clears owed.
        assert!(sync_clears_owed(&mut owed, Some(1000.5)));
        assert_eq!(owed, None);
        // Legacy helpers omitting `started` still clear owed.
        let mut legacy = Some(1000.5);
        assert!(sync_clears_owed(&mut legacy, None));
        assert_eq!(legacy, None);
    }

    #[test]
    fn pending_guard_cleans_up_on_drop_and_respects_disarm() {
        let map: Arc<Mutex<HashMap<u64, oneshot::Sender<Value>>>> = Arc::default();
        let (tx1, _rx1) = oneshot::channel();
        let (tx2, _rx2) = oneshot::channel();
        map.lock().unwrap().insert(1, tx1);
        map.lock().unwrap().insert(2, tx2);

        {
            let _g1 = PendingGuard { pending: map.clone(), id: 1, active: true };
            let mut g2 = PendingGuard { pending: map.clone(), id: 2, active: true };
            g2.disarm();
        }
        assert!(!map.lock().unwrap().contains_key(&1));
        assert!(map.lock().unwrap().contains_key(&2));
    }

    #[test]
    fn ask_timeout_gives_longer_budget_to_render_and_prewarm() {
        assert_eq!(ask_timeout_for(&json!({"op": "search"})), Duration::from_secs(30));
        assert_eq!(ask_timeout_for(&json!({"op": "similar"})), Duration::from_secs(30));
        assert_eq!(ask_timeout_for(&json!({"op": "render"})), Duration::from_secs(60));
        assert_eq!(ask_timeout_for(&json!({"op": "prewarm"})), Duration::from_secs(60));
    }

    #[cfg(unix)]
    #[test]
    fn run_cancellable_with_timeout_aborts_on_cancel_and_timeout() {
        let cancelled = AtomicBool::new(true);
        let mut cmd = Command::new("/bin/sleep");
        cmd.arg("10");
        let err = run_cancellable_with_timeout(cmd, Duration::from_secs(5), || cancelled.load(Ordering::Relaxed), None)
            .unwrap_err();
        assert_eq!(err, "cancelled");

        let mut cmd2 = Command::new("/bin/sleep");
        cmd2.arg("10");
        let err2 = run_cancellable_with_timeout(cmd2, Duration::from_millis(120), || false, None).unwrap_err();
        assert!(err2.contains("timed out"), "{err2}");
    }
}
