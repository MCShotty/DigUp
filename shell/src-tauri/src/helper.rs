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
use std::sync::{mpsc, Arc, Mutex};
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

/// Terminates any surviving descendants in `guard`'s process group / Job Object (safe even after direct `child` exit).
fn kill_process_group(guard: &ProcessGuard) {
    #[cfg(windows)]
    if let Some(job) = &guard.job {
        job.terminate();
    }
    #[cfg(unix)]
    if guard.pgid > 1 {
        // SAFETY: `guard.pgid` was created with `setpgid(0, 0)` and remains allocated while any descendant lives.
        unsafe {
            libc::kill(-guard.pgid, libc::SIGKILL);
        }
    }
    #[cfg(not(any(windows, unix)))]
    let _ = guard;
}

/// Terminates `child` and its descendants (e.g. `digup_npu_worker.py` / `ffmpeg`). Must only be called before `child`
/// is reaped so its PID/PGID cannot be recycled.
fn kill_tree(child: &mut Child, guard: &ProcessGuard) {
    kill_process_group(guard);
    #[cfg(unix)]
    if guard.pgid <= 1 {
        let pid = child.id() as libc::pid_t;
        if pid > 1 {
            unsafe {
                libc::kill(-pid, libc::SIGKILL);
            }
        }
    }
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
/// polling (terminating the full process group / Job Object on timeout, cancel, or lingering grandchild stdout).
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
    let (out_tx, out_rx) = mpsc::sync_channel::<Vec<u8>>(1);
    std::thread::spawn(move || {
        let mut buf = Vec::new();
        let _ = stdout.read_to_end(&mut buf);
        let _ = out_tx.send(buf);
    });
    let deadline = Instant::now() + timeout;
    loop {
        match child.try_wait() {
            Ok(Some(status)) => {
                // Direct child exited; bound stdout EOF wait so a lingering grandchild inheriting stdout can never
                // wedge this call past cancel/timeout.
                let drain_deadline = (Instant::now() + Duration::from_secs(2)).min(deadline);
                loop {
                    let remaining = drain_deadline.saturating_duration_since(Instant::now());
                    match out_rx.recv_timeout(remaining.min(Duration::from_millis(50))) {
                        Ok(bytes) => {
                            drop(guard);
                            return Ok((status, bytes));
                        }
                        Err(mpsc::RecvTimeoutError::Disconnected) => {
                            drop(guard);
                            return Ok((status, Vec::new()));
                        }
                        Err(mpsc::RecvTimeoutError::Timeout) => {
                            if is_cancelled() {
                                kill_process_group(&guard);
                                drop(guard);
                                return Err("cancelled".to_string());
                            }
                            if Instant::now() >= drain_deadline {
                                kill_process_group(&guard);
                                let bytes = out_rx.recv_timeout(Duration::from_millis(300)).unwrap_or_default();
                                drop(guard);
                                if bytes.is_empty() && Instant::now() >= deadline {
                                    return Err(format!("timed out after {} s", timeout.as_secs()));
                                }
                                return Ok((status, bytes));
                            }
                        }
                    }
                }
            }
            Ok(None) => {
                if is_cancelled() {
                    kill_tree(&mut child, &guard);
                    let _ = child.wait();
                    drop(guard);
                    let _ = out_rx.recv_timeout(Duration::from_millis(200));
                    return Err("cancelled".to_string());
                }
                if Instant::now() >= deadline {
                    kill_tree(&mut child, &guard);
                    let _ = child.wait();
                    drop(guard);
                    let _ = out_rx.recv_timeout(Duration::from_millis(200));
                    return Err(format!("timed out after {} s", timeout.as_secs()));
                }
                std::thread::sleep(Duration::from_millis(50));
            }
            Err(error) => {
                kill_tree(&mut child, &guard);
                let _ = child.wait();
                drop(guard);
                let _ = out_rx.recv_timeout(Duration::from_millis(200));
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
    /// `(helper_number, consecutive_timeout_count)` so stale timeouts from helper #1 never kill helper #2.
    timeout_strikes: Mutex<(u64, u64)>,
    on_event: EventSink,
}

struct Searching {
    child_and_guard: Arc<Mutex<Option<(Child, ProcessGuard)>>>,
    /// Separate lock from `running` & `child_and_guard` so `stop_sync` can terminate a wedged helper without blocking
    /// on a full stdin pipe write.
    stdin: Arc<Mutex<Option<ChildStdin>>>,
    pid: u32,
    number: u64,
    superseded: Arc<AtomicBool>,
    /// Replies still to come, by request id. Each process has its own, so one that dies fails only its own requests.
    pending: Arc<Mutex<HashMap<u64, oneshot::Sender<Value>>>>,
}

struct WriteHandle {
    stdin: Arc<Mutex<Option<ChildStdin>>>,
    pending: Arc<Mutex<HashMap<u64, oneshot::Sender<Value>>>>,
    number: u64,
}

impl SearchInner {
    fn kill_searching(searching: Searching, already_exited: bool) {
        searching.superseded.store(true, Ordering::SeqCst);
        searching.pending.lock().unwrap_or_else(|e| e.into_inner()).clear();
        if let Ok(mut stdin_guard) = searching.stdin.try_lock() {
            stdin_guard.take();
        }
        if let Some((mut child, guard)) = searching
            .child_and_guard
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take()
        {
            if already_exited {
                kill_process_group(&guard);
            } else {
                kill_tree(&mut child, &guard);
                let _ = child.wait();
            }
            drop(guard);
        }
    }

    fn evict_number(&self, number: u64) {
        let taken = {
            let mut running = self.running.lock().unwrap();
            if running.as_ref().is_some_and(|s| s.number == number) {
                if let Some(s) = running.as_ref() {
                    s.superseded.store(true, Ordering::SeqCst);
                }
                running.take()
            } else {
                None
            }
        };
        if let Some(broken) = taken {
            Self::kill_searching(broken, false);
            (self.on_event)(json!({"event": "exit"}));
        }
    }

    fn write_to_handle(
        &self,
        handle: WriteHandle,
        id: u64,
        request: &Value,
    ) -> Result<(oneshot::Receiver<Value>, PendingGuard, u64), String> {
        let (sender, receiver) = oneshot::channel();
        handle.pending.lock().unwrap().insert(id, sender);
        let write_result = {
            let mut stdin_guard = handle.stdin.lock().unwrap();
            match stdin_guard.as_mut() {
                Some(stdin) => writeln!(stdin, "{request}").and_then(|_| stdin.flush()),
                None => Err(std::io::Error::new(std::io::ErrorKind::BrokenPipe, "helper stopped")),
            }
        };
        if let Err(error) = write_result {
            handle.pending.lock().unwrap().remove(&id);
            self.evict_number(handle.number);
            return Err(format!("DigUp's helper isn't answering: {error}"));
        }
        Ok((
            receiver,
            PendingGuard { pending: handle.pending, id, active: true },
            handle.number,
        ))
    }

    /// Checks whether a live helper is in `self.running`; if dead, evicts it (killing descendants and emitting `"exit"`).
    /// Returns a cloned `WriteHandle` with `self.running` unlocked so blocking stdin writes never block `stop_sync()`.
    fn acquire_existing_handle(&self) -> Option<WriteHandle> {
        let mut dead_eviction: Option<(Searching, bool)> = None;
        let handle = {
            let mut running = self.running.lock().unwrap();
            if let Some(searching) = running.as_ref() {
                let wait_state = searching
                    .child_and_guard
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .as_mut()
                    .map(|(child, _)| child.try_wait());
                match wait_state {
                    Some(Ok(None)) => Some(WriteHandle {
                        stdin: searching.stdin.clone(),
                        pending: searching.pending.clone(),
                        number: searching.number,
                    }),
                    Some(Ok(Some(_))) => {
                        searching.superseded.store(true, Ordering::SeqCst);
                        dead_eviction = running.take().map(|s| (s, true));
                        None
                    }
                    _ => {
                        searching.superseded.store(true, Ordering::SeqCst);
                        dead_eviction = running.take().map(|s| (s, false));
                        None
                    }
                }
            } else {
                None
            }
        };
        if let Some((dead, already_exited)) = dead_eviction {
            Self::kill_searching(dead, already_exited);
            (self.on_event)(json!({"event": "exit"}));
        }
        handle
    }

    fn try_send_existing(
        &self,
        id: u64,
        request: &Value,
    ) -> Result<Option<(oneshot::Receiver<Value>, PendingGuard, u64)>, String> {
        let Some(handle) = self.acquire_existing_handle() else {
            return Ok(None);
        };
        self.write_to_handle(handle, id, request).map(Some)
    }

    fn start_and_send(
        &self,
        id: u64,
        request: &Value,
    ) -> Result<(oneshot::Receiver<Value>, PendingGuard, u64), String> {
        let handle = {
            // Serialize process spawns against `stop()` so an exiting helper's preview-dir cleanup / VRAM teardown
            // never collides with a freshly spawned helper.
            let _lifecycle = self.lifecycle.lock().unwrap();
            if self.quitting.load(Ordering::SeqCst) {
                return Err("DigUp is closing".to_string());
            }
            if let Some(existing) = self.acquire_existing_handle() {
                existing
            } else {
                if self.quitting.load(Ordering::SeqCst) {
                    return Err("DigUp is closing".to_string());
                }
                // Spawn OUTSIDE `self.running.lock()` so log rotation and fork/exec never block `pid()` or `stop`.
                let launch = self.launch.lock().unwrap().clone();
                let (mut child, stdin, stdout, guard) = launch.spawn()?;
                if self.quitting.load(Ordering::SeqCst) {
                    drop(stdin);
                    drop(stdout);
                    kill_tree(&mut child, &guard);
                    let _ = child.wait();
                    drop(guard);
                    return Err("DigUp is closing".to_string());
                }
                let pid = child.id();
                let number = STARTED.fetch_add(1, Ordering::Relaxed);
                let superseded = Arc::new(AtomicBool::new(false));
                let pending: Arc<Mutex<HashMap<u64, oneshot::Sender<Value>>>> = Arc::default();
                let stdin_arc = Arc::new(Mutex::new(Some(stdin)));
                let child_and_guard = Arc::new(Mutex::new(Some((child, guard))));
                let searching = Searching {
                    child_and_guard,
                    stdin: stdin_arc.clone(),
                    pid,
                    number,
                    superseded: superseded.clone(),
                    pending: pending.clone(),
                };
                *self.running.lock().unwrap() = Some(searching);
                let (replies, on_event, slot) = (pending.clone(), self.on_event.clone(), self.running.clone());
                std::thread::spawn(move || {
                    let mut saw_exit = false;
                    for line in BufReader::new(stdout).lines() {
                        let Ok(line) = line else { break };
                        let Ok(message) = serde_json::from_str::<Value>(&line) else { continue };
                        match message.get("id").and_then(Value::as_u64) {
                            Some(reply_id) => {
                                if let Some(sender) = replies.lock().unwrap().remove(&reply_id) {
                                    let _ = sender.send(message);
                                }
                            }
                            None => {
                                let is_current = !superseded.load(Ordering::SeqCst)
                                    && slot.lock().unwrap().as_ref().is_some_and(|s| s.number == number);
                                if !is_current {
                                    continue;
                                }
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
                        if !superseded.load(Ordering::SeqCst)
                            && slot.as_ref().is_some_and(|searching| searching.number == number)
                        {
                            superseded.store(true, Ordering::SeqCst);
                            slot.take()
                        } else {
                            None
                        }
                    };
                    let was_current = taken.is_some();
                    if let Some(searching) = taken {
                        if let Some((mut child, guard)) = searching
                            .child_and_guard
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .take()
                        {
                            reap(&mut child, &guard);
                            drop(guard);
                        }
                    }
                    // Only emit a synthetic exit if this process was still the active helper and didn't already report
                    // exit, so a replaced helper can never wipe a newer helper's encoder telemetry.
                    if was_current && !saw_exit {
                        on_event(json!({"event": "exit"}));
                    }
                });
                WriteHandle { stdin: stdin_arc, pending, number }
            }
        };
        self.write_to_handle(handle, id, request)
    }

    fn stop_if_number(&self, target: Option<u64>) {
        let _lifecycle = self.lifecycle.lock().unwrap();
        let taken = {
            let mut running = self.running.lock().unwrap();
            if running
                .as_ref()
                .is_some_and(|searching| target.map_or(true, |num| searching.number == num))
            {
                if let Some(searching) = running.as_ref() {
                    searching.superseded.store(true, Ordering::SeqCst);
                }
                running.take()
            } else {
                None
            }
        };
        if let Some(searching) = taken {
            searching.pending.lock().unwrap_or_else(|e| e.into_inner()).clear();
            let maybe_stdin = searching.stdin.try_lock().ok().and_then(|mut g| g.take());
            if let Some((mut child, guard)) = searching
                .child_and_guard
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .take()
            {
                if let Some(stdin) = maybe_stdin {
                    stop(child, stdin, &json!({"op": "quit"}).to_string(), guard);
                } else {
                    // A pipe writer is currently blocked on `stdin`: kill the child immediately so the broken pipe
                    // unblocks the writer instead of deadlocking.
                    kill_tree(&mut child, &guard);
                    let _ = child.wait();
                    drop(guard);
                }
            }
            // Emit synthetic exit inside `lifecycle` BEFORE any replacement helper can start, resetting encoder state
            // atomically without racing with a freshly respawned helper.
            (self.on_event)(json!({"event": "exit"}));
        }
    }

    fn stop_sync(&self) {
        self.stop_if_number(None);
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
                timeout_strikes: Mutex::new((0, 0)),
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
        self.inner.running.lock().unwrap().as_ref().map(|searching| searching.pid)
    }

    /// Sends a request and waits for its reply, starting `search-service` if it isn't running.
    pub async fn ask(&self, mut request: Value) -> Result<Value, String> {
        if self.inner.quitting.load(Ordering::SeqCst) {
            return Err("DigUp is closing".to_string());
        }
        let timeout_dur = ask_timeout_for(&request);
        let id = self.inner.next_id.fetch_add(1, Ordering::Relaxed);
        request["id"] = json!(id);
        let inner = self.inner.clone();
        let req = request.clone();
        let (reply, guard, number) = tokio::task::spawn_blocking(move || match inner.try_send_existing(id, &req)? {
            Some(triple) => Ok(triple),
            None => inner.start_and_send(id, &req),
        })
        .await
        .map_err(|error| error.to_string())??;
        self.await_reply(reply, guard, number, timeout_dur).await
    }

    /// Sends a request ONLY if `search-service` is already running; returns `Ok(None)` without spawning if stopped.
    pub async fn ask_if_running(&self, mut request: Value) -> Result<Option<Value>, String> {
        if self.inner.quitting.load(Ordering::SeqCst) {
            return Ok(None);
        }
        let timeout_dur = ask_timeout_for(&request);
        let id = self.inner.next_id.fetch_add(1, Ordering::Relaxed);
        request["id"] = json!(id);
        let inner = self.inner.clone();
        let req = request.clone();
        let Some((reply, guard, number)) =
            tokio::task::spawn_blocking(move || inner.try_send_existing(id, &req))
                .await
                .map_err(|error| error.to_string())??
        else {
            return Ok(None);
        };
        self.await_reply(reply, guard, number, timeout_dur).await.map(Some)
    }

    async fn await_reply(
        &self,
        reply: oneshot::Receiver<Value>,
        mut guard: PendingGuard,
        number: u64,
        timeout_dur: Duration,
    ) -> Result<Value, String> {
        match tokio::time::timeout(timeout_dur, reply).await {
            Ok(Ok(value)) => {
                guard.disarm();
                let mut strikes = self.inner.timeout_strikes.lock().unwrap();
                if strikes.0 == number {
                    strikes.1 = 0;
                }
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
                let should_stop = {
                    let mut strikes = self.inner.timeout_strikes.lock().unwrap();
                    if strikes.0 != number {
                        *strikes = (number, 1);
                        false
                    } else {
                        strikes.1 += 1;
                        if strikes.1 >= 2 {
                            strikes.1 = 0;
                            true
                        } else {
                            false
                        }
                    }
                };
                if should_stop {
                    let inner = self.inner.clone();
                    tokio::task::spawn_blocking(move || inner.stop_if_number(Some(number)));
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
    /// Separate lock from `running` and `lifecycle` so `stop_if` can kill a wedged indexer without blocking on a full
    /// stdin pipe write.
    stdin: Arc<Mutex<Option<ChildStdin>>>,
    guard: ProcessGuard,
    canonical_args: Vec<String>,
    env: Vec<(String, String)>,
    number: u64,
    superseded: Arc<AtomicBool>,
    /// Epoch seconds when a sync was last requested; cleared only when a sync with `started >= since` finishes.
    owed_since: Arc<Mutex<Option<f64>>>,
    owed_code_since: Arc<Mutex<Option<f64>>>,
}

fn stop_indexing(mut indexing: Indexing) {
    let maybe_stdin = indexing.stdin.try_lock().ok().and_then(|mut g| g.take());
    if let Some(stdin) = maybe_stdin {
        stop(indexing.child, stdin, "stop", indexing.guard);
    } else {
        // A pipe writer is currently blocked on `stdin`: kill the child immediately so the broken pipe unblocks the
        // writer instead of deadlocking `stop()` / `stop_if()`.
        kill_tree(&mut indexing.child, &indexing.guard);
        let _ = indexing.child.wait();
        drop(indexing.guard);
    }
}

impl IndexService {
    pub fn new(on_event: impl Fn(Value) + Send + Sync + 'static) -> IndexService {
        IndexService { lifecycle: Mutex::new(()), running: Arc::default(), on_event: Arc::new(on_event) }
    }

    /// Current running `index-service` PID, if any. Never blocks on `stop()` or a wedged stdin write.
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
        let (sync_target, old) = {
            let mut running = self.running.lock().unwrap();
            let mut sync_target = None;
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
                    sync_target = Some((cmd, indexing.stdin.clone(), indexing.number));
                }
            }
            if sync_target.is_some() {
                (sync_target, None)
            } else {
                if let Some(old_ref) = running.as_ref() {
                    old_ref.superseded.store(true, Ordering::SeqCst);
                }
                (None, running.take())
            }
        };

        if let Some((cmd, stdin_arc, target_number)) = sync_target {
            // Release `self.lifecycle` (and `self.running`, already dropped above) before writing to stdin so a
            // wedged helper whose pipe buffer filled never blocks `pid()` or `stop()`.
            drop(_lifecycle);
            let write_res = {
                let mut stdin_guard = stdin_arc.lock().unwrap();
                match stdin_guard.as_mut() {
                    Some(stdin) => writeln!(stdin, "{cmd}").and_then(|_| stdin.flush()),
                    None => Err(std::io::Error::new(std::io::ErrorKind::BrokenPipe, "helper stopped")),
                }
            };
            if write_res.is_ok() {
                return Ok(());
            }
            // Write failed (BrokenPipe as the helper exited or was stopped). Re-check under `lifecycle` and only
            // respawn if `target_number` is still the active entry — if `stop_if` or a newer launch already replaced
            // it, do not override that decision.
            let _lifecycle = self.lifecycle.lock().unwrap();
            let old = {
                let mut running = self.running.lock().unwrap();
                if running.as_ref().is_some_and(|idx| idx.number == target_number) {
                    if let Some(old_ref) = running.as_ref() {
                        old_ref.superseded.store(true, Ordering::SeqCst);
                    }
                    running.take()
                } else {
                    return Ok(());
                }
            };
            if let Some(old) = old {
                stop_indexing(old);
            }
            return self.spawn_locked(&launch, prune_gen, canonical);
        }

        // Stop any previous helper outside `self.running` (while keeping `lifecycle` held so `prune_gen` is never
        // dropped by a racing caller).
        if let Some(old) = old {
            stop_indexing(old);
        }
        self.spawn_locked(&launch, prune_gen, canonical)
    }

    fn spawn_locked(
        &self,
        launch: &Launch,
        prune_gen: Option<u64>,
        canonical: Vec<String>,
    ) -> Result<(), String> {
        let (child, stdin, stdout, guard) = launch.spawn()?;
        let number = STARTED.fetch_add(1, Ordering::Relaxed);
        let superseded = Arc::new(AtomicBool::new(false));
        let owed_since: Arc<Mutex<Option<f64>>> = Arc::default();
        let owed_code_since: Arc<Mutex<Option<f64>>> = Arc::default();
        *self.running.lock().unwrap() = Some(Indexing {
            child,
            stdin: Arc::new(Mutex::new(Some(stdin))),
            guard,
            canonical_args: canonical,
            env: launch.env.clone(),
            number,
            superseded: superseded.clone(),
            owed_since: owed_since.clone(),
            owed_code_since: owed_code_since.clone(),
        });
        let (on_event, slot) = (self.on_event.clone(), self.running.clone());
        std::thread::spawn(move || {
            let mut pending_prune = prune_gen;
            for line in BufReader::new(stdout).lines() {
                let Ok(line) = line else { break };
                let Ok(mut event) = serde_json::from_str::<Value>(&line) else { continue };
                let is_current = !superseded.load(Ordering::SeqCst)
                    && slot.lock().unwrap().as_ref().is_some_and(|indexing| indexing.number == number);
                if !is_current {
                    continue;
                }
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
                if !superseded.load(Ordering::SeqCst)
                    && slot.as_ref().is_some_and(|indexing| indexing.number == number)
                {
                    superseded.store(true, Ordering::SeqCst);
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
        let taken = {
            let mut running = self.running.lock().unwrap();
            if let Some(old_ref) = running.as_ref() {
                old_ref.superseded.store(true, Ordering::SeqCst);
            }
            running.take()
        };
        if let Some(indexing) = taken {
            stop_indexing(indexing);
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
    superseded: Arc<AtomicBool>,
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
            if let Some(old_ref) = running.as_ref() {
                old_ref.superseded.store(true, Ordering::SeqCst);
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
        let superseded = Arc::new(AtomicBool::new(false));
        *self.running.lock().unwrap() = Some(Downloading {
            child,
            guard,
            env: launch.env.clone(),
            number,
            superseded: superseded.clone(),
        });
        let (on_event, slot) = (self.on_event.clone(), self.running.clone());
        std::thread::spawn(move || {
            let mut ended = false;
            for line in BufReader::new(stdout).lines() {
                let Ok(line) = line else { break };
                let is_current = !superseded.load(Ordering::SeqCst)
                    && slot.lock().unwrap().as_ref().is_some_and(|dl| dl.number == number);
                if !is_current {
                    continue;
                }
                if let Ok(event) = serde_json::from_str::<Value>(&line) {
                    ended |= event["event"] == "done" || event["event"] == "error";
                    on_event(event);
                }
            }
            let taken = {
                let mut slot = slot.lock().unwrap();
                if !superseded.load(Ordering::SeqCst)
                    && slot.as_ref().is_some_and(|dl| dl.number == number)
                {
                    superseded.store(true, Ordering::SeqCst);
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
        let taken = {
            let mut running = self.running.lock().unwrap();
            if let Some(old_ref) = running.as_ref() {
                old_ref.superseded.store(true, Ordering::SeqCst);
            }
            running.take()
        };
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

    #[cfg(unix)]
    #[test]
    fn run_cancellable_with_timeout_kills_lingering_grandchild_holding_stdout() {
        let mut cmd = Command::new("/bin/sh");
        cmd.args(["-c", "sleep 30 & printf 'hello\\n'"]);
        let started = Instant::now();
        let (status, out) = run_cancellable_with_timeout(cmd, Duration::from_secs(10), || false, None).unwrap();
        assert!(status.success());
        assert_eq!(String::from_utf8_lossy(&out).trim(), "hello");
        // Must NOT hang for the grandchild's 30 s sleep.
        assert!(started.elapsed() < Duration::from_secs(5), "took {:?}", started.elapsed());
    }

    #[cfg(unix)]
    #[test]
    fn search_service_stop_if_number_ignores_newer_helper() {
        let events: Arc<Mutex<Vec<Value>>> = Arc::default();
        let events_cb = events.clone();
        let launch = Launch {
            program: PathBuf::from("/bin/sh"),
            args: vec![
                "-c".into(),
                "while IFS= read -r line; do id=$(printf '%s' \"$line\" | sed -n 's/.*\"id\":\\([0-9]*\\).*/\\1/p'); if [ -n \"$id\" ]; then printf '{\"id\":%s,\"ok\":true}\\n' \"$id\"; fi; done".into(),
            ],
            env: Vec::new(),
            log: None,
            background: false,
        };
        let service = SearchService::new(launch, move |ev| events_cb.lock().unwrap().push(ev));
        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        rt.block_on(async {
            let reply = service.ask(json!({"op": "status"})).await.unwrap();
            assert_eq!(reply["ok"], true);
            let pid1 = service.pid().unwrap();
            let num1 = service.inner.running.lock().unwrap().as_ref().unwrap().number;

            // Calling stop_if_number with a stale generation number must NOT stop the live helper.
            service.inner.stop_if_number(Some(num1.saturating_sub(1)));
            assert_eq!(service.pid(), Some(pid1));

            // Stopping the matching generation terminates it and emits `"exit"`.
            service.inner.stop_if_number(Some(num1));
            assert_eq!(service.pid(), None);
        });
        assert!(events.lock().unwrap().iter().any(|e| e["event"] == "exit"));
    }

    #[cfg(unix)]
    #[test]
    fn index_service_stop_does_not_block_on_wedged_stdin_writer() {
        let launch = Launch {
            program: PathBuf::from("/bin/sh"),
            args: vec!["-c".into(), "sleep 30".into()],
            env: Vec::new(),
            log: None,
            background: false,
        };
        let service = IndexService::new(|_| {});
        service.run(&launch).unwrap();
        let pid = service.pid().expect("index-service running");
        let stdin_arc = service.running.lock().unwrap().as_ref().unwrap().stdin.clone();

        let (locked_tx, locked_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel();
        let writer = std::thread::spawn(move || {
            let _guard = stdin_arc.lock().unwrap();
            let _ = locked_tx.send(());
            let _ = release_rx.recv();
        });
        locked_rx.recv().unwrap();

        assert_eq!(service.pid(), Some(pid));
        let started = Instant::now();
        service.stop();
        assert!(started.elapsed() < Duration::from_secs(5), "stop() blocked for {:?}", started.elapsed());
        assert_eq!(service.pid(), None);

        let _ = release_tx.send(());
        writer.join().unwrap();
    }
}
