//! "Index only at set hours" (Settings → Folders), as the Mac app's (DigUpKit's `IndexHours`, the app's
//! `IndexSchedule`): files are read only between two times of day, and what changed meanwhile is picked up when they
//! begin. Search works at any hour. The shell looks at the clock every half minute, so sleep and clock changes need
//! nothing of their own.

use serde::{Deserialize, Serialize};

/// From `start` to `end`, minutes since midnight, across midnight when `end` comes first. The same two: any hour.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct Hours {
    pub start: u32,
    pub end: u32,
}

impl Default for Hours {
    /// 01:00–07:00: the night, when a computer that's left on has nothing else to do.
    fn default() -> Hours {
        Hours { start: 60, end: 420 }
    }
}

impl Hours {
    pub fn contains(self, minute: u32) -> bool {
        let (start, end, minute) = (self.start % 1440, self.end % 1440, minute % 1440);
        if start == end {
            true
        } else if start < end {
            (start..end).contains(&minute)
        } else {
            minute >= start || minute < end
        }
    }
}

/// Minutes since midnight now, on this computer's clock.
pub fn now() -> u32 {
    #[cfg(unix)]
    {
        unix_local_minutes(None)
    }
    #[cfg(windows)]
    {
        use windows_sys::Win32::System::SystemInformation::GetLocalTime;
        // SAFETY: GetLocalTime fills the SYSTEMTIME it's given.
        unsafe {
            let mut time = std::mem::zeroed();
            GetLocalTime(&mut time);
            time.wHour as u32 * 60 + time.wMinute as u32
        }
    }
}

/// Current Unix epoch time in whole seconds.
pub fn now_epoch_secs() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// Local "HH:MM" clock time corresponding to `epoch_secs`.
pub fn local_clock_for_epoch(epoch_secs: u64) -> String {
    #[cfg(unix)]
    {
        clock(unix_local_minutes(Some(epoch_secs)))
    }
    #[cfg(windows)]
    {
        let current_epoch = now_epoch_secs();
        let current_min = now();
        let minutes = if epoch_secs >= current_epoch {
            let delta_mins = (epoch_secs - current_epoch).saturating_add(30) / 60;
            (current_min + (delta_mins % 1440) as u32) % 1440
        } else {
            let delta_mins = (current_epoch - epoch_secs).saturating_add(30) / 60;
            (current_min + 1440 - (delta_mins % 1440) as u32) % 1440
        };
        clock(minutes)
    }
}

#[cfg(unix)]
fn unix_local_minutes(epoch_secs: Option<u64>) -> u32 {
    use std::sync::{Mutex, OnceLock};
    use std::time::{Duration, Instant};

    extern "C" {
        fn tzset();
    }

    static TZ_LOCK: OnceLock<Mutex<Option<Instant>>> = OnceLock::new();
    let mut last_tz = TZ_LOCK
        .get_or_init(|| Mutex::new(None))
        .lock()
        .unwrap_or_else(|e| e.into_inner());

    // SAFETY: `TZ_LOCK` serializes `tzset()` and `localtime_r()` across threads; `tzset()` runs at most once every 30 s
    // so timezone/DST changes are noticed without stat()ing `/etc/localtime` on every call.
    unsafe {
        if last_tz.map_or(true, |at| at.elapsed() >= Duration::from_secs(30)) {
            tzset();
            *last_tz = Some(Instant::now());
        }
        let time = match epoch_secs {
            Some(secs) => secs.min(libc::time_t::MAX as u64) as libc::time_t,
            None => libc::time(std::ptr::null_mut()),
        };
        let mut parts: libc::tm = std::mem::zeroed();
        if libc::localtime_r(&time, &mut parts).is_null() {
            return 0;
        }
        (parts.tm_hour.clamp(0, 23) * 60 + parts.tm_min.clamp(0, 59)) as u32
    }
}

/// "01:00"
pub fn clock(minute: u32) -> String {
    format!("{:02}:{:02}", minute % 1440 / 60, minute % 60)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hours() {
        let night = Hours::default();
        assert!(night.contains(60) && night.contains(419) && !night.contains(420) && !night.contains(59));
        let across = Hours { start: 22 * 60, end: 6 * 60 };
        assert!(across.contains(23 * 60) && across.contains(0) && across.contains(5 * 60 + 59) && !across.contains(12 * 60));
        assert!(Hours { start: 300, end: 300 }.contains(0));
        assert_eq!(clock(60), "01:00");
        assert_eq!(clock(22 * 60 + 5), "22:05");
        assert!(now() < 1440);
    }

    #[test]
    fn now_is_thread_safe_and_formats_future_epoch() {
        let handles: Vec<_> = (0..4)
            .map(|_| {
                std::thread::spawn(|| {
                    for _ in 0..50 {
                        assert!(now() < 1440);
                    }
                })
            })
            .collect();
        for handle in handles {
            handle.join().unwrap();
        }
        let formatted = local_clock_for_epoch(now_epoch_secs() + 3600);
        assert_eq!(formatted.len(), 5);
        assert_eq!(formatted.as_bytes()[2], b':');
    }
}
