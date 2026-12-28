// Shared formatting, hotkey splitting, and plain-language error helpers across DigUp's shell windows
// (Panel, Search Window, Settings, and Setup). Load before shortcut.js / results.js / page scripts.
"use strict";

/// Formats a byte count using decimal units (1 KB = 1,000 bytes) with singular "1 byte".
function bytes(count) {
  const numeric = Number(count);
  const n = Number.isFinite(numeric) ? Math.max(0, numeric) : 0;
  if (n < 1000) {
    const rounded = Math.round(n);
    return rounded === 1 ? "1 byte" : `${rounded} bytes`;
  }
  const units = ["KB", "MB", "GB", "TB"];
  let value = n / 1000;
  let unit = 0;
  while (value >= 1000 && unit < units.length - 1) {
    value /= 1000;
    unit += 1;
  }
  return `${value >= 10 || unit === 0 ? Math.round(value) : value.toFixed(1)} ${units[unit]}`;
}

/// Formats a rough estimate duration with consistent spaced units ("45 s", "4 min", "1.5 h").
function roughDuration(seconds) {
  const numeric = Number(seconds);
  const s = Number.isFinite(numeric) ? Math.max(0, numeric) : 0;
  if (s < 90) return `${Math.round(s)} s`;
  if (s < 5400) return `${Math.round(s / 60)} min`;
  return `${(s / 3600).toFixed(1)} h`;
}

/// Formats an elapsed duration with consistent spaced units ("45 s", "4 min 10 s", "1 h 30 min").
function fmtDuration(seconds) {
  const numeric = Number(seconds);
  const s = Number.isFinite(numeric) ? Math.max(0, Math.round(numeric)) : 0;
  if (s < 60) return `${s} s`;
  const m = Math.floor(s / 60);
  const rem = s % 60;
  if (m < 60) return rem ? `${m} min ${rem} s` : `${m} min`;
  const h = Math.floor(m / 60);
  const remM = m % 60;
  return remM ? `${h} h ${remM} min` : `${h} h`;
}

/// Formats a latency in milliseconds ("< 1 ms", "42 ms", "1.25 s") with consistent unit spacing.
function fmtLatency(ms) {
  if (ms == null || ms === "") return "-";
  const numeric = Number(ms);
  if (!Number.isFinite(numeric)) return "-";
  const value = Math.max(0, numeric);
  if (value < 1) return "< 1 ms";
  if (value >= 1000) return `${(value / 1000).toFixed(2)} s`;
  return `${Math.round(value)} ms`;
}

/// Formats a paused-until Unix timestamp (seconds) using consistent wording and the user's locale clock.
function fmtPauseClock(untilEpochSec, nowMs = Date.now(), { prefix = true } = {}) {
  const target = Number(untilEpochSec);
  if (!Number.isFinite(target) || target <= 0) return null;
  const remainingSecs = Math.max(0, Math.round(target - nowMs / 1000));
  if (remainingSecs <= 0) return prefix ? "Resuming soon" : "resuming soon";
  const mins = Math.max(1, Math.ceil(remainingSecs / 60));
  if (mins < 60) {
    return prefix ? `Paused · resumes in ${mins} min` : `resumes in ${mins} min`;
  }
  const clockText = new Date(target * 1000).toLocaleTimeString(undefined, {
    hour: "2-digit",
    minute: "2-digit",
  });
  return prefix ? `Paused · resumes at ${clockText}` : `resumes at ${clockText}`;
}

/// Formats a date (Unix seconds, Unix ms, ISO string, or YYYY-MM-DD) safely in the user's local timezone.
/// Date-only "YYYY-MM-DD" strings are parsed at local midnight to prevent UTC off-by-one shifts.
function fmtShortDate(raw) {
  if (raw == null || raw === "") return "";
  let d;
  if (typeof raw === "number" || (typeof raw === "string" && /^\s*-?\d+(\.\d+)?\s*$/.test(raw))) {
    const num = Number(raw);
    if (!Number.isFinite(num) || num <= 0) return "";
    d = new Date(num < 1e12 ? num * 1000 : num);
  } else if (typeof raw === "string") {
    const trimmed = raw.trim();
    const ymd = /^(\d{4})-(\d{2})-(\d{2})$/.exec(trimmed);
    if (ymd) {
      d = new Date(Number(ymd[1]), Number(ymd[2]) - 1, Number(ymd[3]));
    } else {
      d = new Date(trimmed);
    }
  } else if (raw instanceof Date) {
    d = raw;
  } else {
    return "";
  }
  if (Number.isNaN(d.getTime())) return String(raw);
  return d.toLocaleDateString(undefined, { month: "short", day: "numeric", year: "numeric" });
}

/// Formats compact counts with consistent uppercase K/M suffixes ("12.3K", "1.2M").
function fmtCompactCount(n) {
  const v = Number(n);
  if (!Number.isFinite(v)) return "0";
  const abs = Math.abs(v);
  if (abs >= 1_000_000) return `${(v / 1_000_000).toFixed(1)}M`;
  if (abs >= 10_000) return `${(v / 1_000).toFixed(1)}K`;
  return Math.round(v).toLocaleString();
}

/// Formats minutes since midnight into the 24-hour "HH:MM" string required by `<input type="time">`.
function clock24(minute) {
  const safe = Number.isFinite(Number(minute)) ? Math.max(0, Math.trunc(Number(minute))) : 0;
  return `${String(Math.trunc(safe / 60) % 24).padStart(2, "0")}:${String(safe % 60).padStart(2, "0")}`;
}

/// Formats minutes since midnight using the user's locale 12h/24h clock preference.
function fmtScheduleClock(minute) {
  const safe = Number.isFinite(Number(minute)) ? Math.max(0, Math.trunc(Number(minute))) : 0;
  const d = new Date(2026, 0, 1, Math.trunc(safe / 60) % 24, safe % 60, 0);
  return d.toLocaleTimeString(undefined, { hour: "numeric", minute: "2-digit" });
}

/// Formats a schedule window ("1:00 AM–7:00 AM" or "01:00–07:00") using the user's locale clock.
function fmtScheduleHours(startMin, endMin) {
  return `${fmtScheduleClock(startMin)}–${fmtScheduleClock(endMin)}`;
}

/// Splits a hotkey label ("Ctrl+Shift+Space", "Ctrl++", "⇧⌘Space", "⇧⌘+") into keycap parts
/// without dropping a literal "+" key.
function splitHotkey(hotkey) {
  const raw = String(hotkey || "").trim();
  if (!raw) return [];
  if (/^[⌃⌥⇧⌘]/.test(raw)) {
    const signs = [...raw.replace(/[^⌃⌥⇧⌘]/g, "")];
    const key = raw.replace(/[⌃⌥⇧⌘]/g, "");
    return [...signs, ...(key ? [key] : [])];
  }
  if (!raw.includes("+")) return [raw];
  if (raw === "+") return ["+"];
  const trailingPlus = /\+\s*\+$/.test(raw);
  const body = trailingPlus ? raw.replace(/\+\s*\+$/, "") : raw;
  const parts = body.split("+").map((part) => part.trim()).filter(Boolean);
  if (trailingPlus) parts.push("+");
  return parts;
}

/// Translates raw helper, OS, or network errors into plain-language causes with actionable next steps.
function humanizeError(error, fallback = "Something interrupted this action. Try again or check Diagnostics.") {
  const raw = String(error ?? "").replace(/^Error:\s*/i, "").trim();
  if (!raw) return fallback;
  const lower = raw.toLowerCase();
  if (/did not respond|timed? out|timeout/.test(lower)) {
    return "DigUp took too long to respond. Try again in a moment.";
  }
  if (/search-service.*(crash|exit|stop)|helper.*(crash|exit|stop)|broken pipe|closed/.test(lower)) {
    return "Search stopped unexpectedly. Click Retry to restart it.";
  }
  if (/permission denied|access is denied|eacces|eperm/.test(lower)) {
    return "Access was denied. Check folder or file permissions and try again.";
  }
  if (/no such file|not found|enoent|does not exist/.test(lower)) {
    return "The file or folder could not be found. It may have been moved or deleted.";
  }
  if (/no space left|enospc|disk full/.test(lower)) {
    return "Your disk is full. Free up space and try again.";
  }
  if (/network|offline|dns|failed to fetch|connection (refused|reset)|unreachable/.test(lower)) {
    return "Could not reach the network. Check your internet connection and try again.";
  }
  if (/checksum|sha-?256|corrupt|integrity|mismatch/.test(lower)) {
    return "A downloaded file did not pass verification. Retry to download a clean copy.";
  }
  return raw;
}

if (typeof module === "object" && module.exports) {
  module.exports = {
    bytes,
    roughDuration,
    fmtDuration,
    fmtLatency,
    fmtPauseClock,
    fmtShortDate,
    fmtCompactCount,
    clock24,
    fmtScheduleClock,
    fmtScheduleHours,
    splitHotkey,
    humanizeError,
  };
}
