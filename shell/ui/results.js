// What a search result says, for the panel and the window of DigUp's Windows and Linux shell: its place ("p. 3",
// "0:06"), why it matched, its details line, where it is, and the pictures the helper renders for it. The Mac app's
// Results.swift and Previews.swift are the reference for the words.
"use strict";

const tauri = window.__TAURI__;
const invoke = (command, args) => tauri.core.invoke(command, args);
const ask = (request) => invoke("ask", { request });
const fileURL = (path) => tauri.core.convertFileSrc(path);

const isMac = /Mac/.test(navigator.platform || "");
const isWindows = /Win/.test(navigator.platform || "");
const isLinux = /Linux/.test(navigator.platform || "");
const MOD = isMac ? "⌘" : "Ctrl+";
const FILE_MANAGER = isMac ? "Finder" : isWindows ? "Explorer" : "Files";
// Pictures every web view shows as they are; anything else (HEIC, TIFF, RAW…) comes as JPEG from the helper.
const SHOWN_AS_IS = new Set(["jpg", "jpeg", "png", "gif", "webp", "bmp"]);
const GROUP_OF = { app: "Apps", setting: "Windows Settings", screenshot: "Screenshots", image: "Images",
                   pdf: "Documents", doc: "Documents", video: "Video", audio: "Audio", code: "Code" };
const KIND_TITLE = { app: "App", setting: "Windows Setting", screenshot: "Screenshot", image: "Image", pdf: "PDF",
                     doc: "Document", audio: "Audio", video: "Video", code: "Code" };

/// The home folder, for "~/Pictures" (filled in as the page starts).
let homeFolder = "";
function setHomeFolder(home) {
  homeFolder = String(home || "").replace(/[\\/]+$/, "");
}
if (tauri?.path?.homeDir) {
  tauri.path.homeDir().then((home) => {
    setHomeFolder(home);
    if (homeFolder && typeof window !== "undefined" && typeof CustomEvent === "function") {
      window.dispatchEvent(new CustomEvent("digup-home-ready"));
    }
  }).catch(() => {});
}

/// The page or moment that matched, as a badge: "p. 3", "0:06", "♪ 0:25" (a video's sound), "L12–40" (code).
function placeOf(hit) {
  if (hit.loc == null) return null;
  switch (hit.segment) {
    case "page":
    case "page_image": return `p. ${Math.trunc(hit.loc)}`;
    case "frame": return clock(hit.loc);
    case "audio": return hit.kind === "video" ? `♪ ${clock(hit.loc)}` : clock(hit.loc);
    case "lines": {
      const first = Math.trunc(hit.loc), last = Math.trunc(hit.loc_end ?? hit.loc);
      return first === last ? `L${first}` : `L${first}–${last}`;
    }
    case "cells": return span(hit);
    default: return null;
  }
}

/// Opens a result: code in the editor at its line, a PDF at its page and a recording or video at its moment in their
/// default apps (where those apps can be told), an app via its `.lnk`/`.exe`, or a Windows Settings URI.
function openResult(hit) {
  if (hit.kind === "code") return invoke("open_code", { path: hit.path, line: codeLine(hit) });
  if (hit.kind === "app") return invoke("open_path", { path: hit.info?.launch || hit.path });
  return invoke("open_path", { path: hit.path, ...placeToOpen(hit) });
}

/// Ctrl+C on a result: the file (or URI for a Windows Setting), to paste elsewhere; but text selected in the page, or
/// in the field before the arrows or a click chose a result (`navigated`), is copied as text. True when it took the keys.
function copyResult(event, hit, navigated, onFeedback) {
  const field = document.activeElement;
  const fieldText = field?.selectionStart != null && field.selectionStart !== field.selectionEnd;
  // (WebKit may count the field's selected text in the page's.)
  const textSelected = fieldText ? !navigated : Boolean(window.getSelection()?.toString());
  if (!hit || textSelected) return false;
  event.preventDefault();
  const isSetting = hit.kind === "setting";
  const op = isSetting
    ? navigator.clipboard.writeText(hit.path)
    : invoke("copy_file", { path: hit.path });
  Promise.resolve(op).then(
    () => onFeedback?.(true, isSetting ? "Copied URI" : "Copied file"),
    (error) => onFeedback?.(false, String(error)),
  );
  return true;
}

/// True when focus is inside a native media player whose Space/Arrow/Enter controls should not be hijacked.
function isMediaTarget(target) {
  return Boolean(target?.closest?.("video, audio"));
}

/// True when focus is on a button, link, or other control whose Enter/Space activation should not be hijacked.
function isControlTarget(target) {
  return Boolean(target?.closest?.("button, a[href], select, textarea, summary, [role='button'], [role='menuitem']"));
}

/// Where a result opens: a PDF's page past the first, a recording's or video's moment past its first second (the Mac
/// app's Moments).
function placeToOpen(hit) {
  if (hit.kind === "pdf" && (hit.segment === "page" || hit.segment === "page_image") && hit.loc > 1) {
    return { page: Math.trunc(hit.loc) };
  }
  if ((hit.kind === "video" || hit.kind === "audio") && (hit.segment === "frame" || hit.segment === "audio")
      && hit.loc >= 1) {
    return { seconds: hit.loc };
  }
  return {};
}

/// The line a code result opens at in an editor: where its stretch of lines is about (the definition a name points
/// to), else its first line; a notebook at its top (the Mac app's Moments).
function codeLine(hit) {
  return hit.segment === "lines" ? Math.max(1, Math.trunc(hit.focus ?? hit.loc ?? 1)) : 1;
}

/// The lines (or a notebook's cells) of code that matched: "lines 12–40", "cell 3".
function span(hit) {
  if (hit.loc == null) return null;
  const first = Math.trunc(hit.loc), last = Math.trunc(hit.loc_end ?? hit.loc);
  const what = hit.segment === "cells" ? ["cell", "cells"] : ["line", "lines"];
  return first === last ? `${what[0]} ${first}` : `${what[1]} ${first}–${last}`;
}

/// It matched by meaning (not only its words or name).
function matchedMeaning(hit) {
  return (hit.z ?? 0) >= 2;
}

/// Why it's here, in a few words: "Matches the picture", "Matches the frame at 0:06".
function reasonOf(hit) {
  if (hit.kind === "app") return hit.info?.source ? `App · ${hit.info.source}` : "Application";
  if (hit.kind === "setting") return hit.subtitle ? `Windows Settings · ${hit.subtitle}` : "Windows Settings";
  const words = hit.keyword_rank != null;
  if (!matchedMeaning(hit)) return words ? "Has your words" : "Matches its name";
  const at = hit.loc != null ? clock(hit.loc) : "";
  const page = hit.loc != null ? `page ${Math.trunc(hit.loc)}` : "a page";
  switch (hit.segment) {
    case "image": return hit.kind === "screenshot" ? "Matches what's on screen" : "Matches the picture";
    case "ocr": return "Matches the text in it";
    case "frame": return `Matches the frame at ${at}`;
    case "audio": return hit.kind === "video" ? `Matches the sound at ${at}` : `Matches what's heard at ${at}`;
    case "page": return `Matches the text on ${page}`;
    case "page_image": return `Matches ${page}`;
    case "chunk": return "Matches its text";
    case "lines":
    case "cells": return `Matches ${span(hit) ?? "the code"}`;
    default: return "Matches its name";
  }
}

/// "Screenshot · Oct 7, 2026 · 1440 × 900 · 62 KB", "PDF · … · 463 pages, 120 read so far · 23 MB"
function details(hit) {
  if (hit.kind === "setting") return [KIND_TITLE.setting, hit.path].filter(Boolean).join(" · ");
  if (hit.kind === "app") {
    const parts = [KIND_TITLE.app];
    if (hit.info?.source) parts.push(hit.info.source);
    if (hit.size > 0) parts.push(bytes(hit.size));
    return parts.join(" · ");
  }
  const info = hit.info || {};
  const parts = [KIND_TITLE[hit.kind] || "File"];
  const modified = dateOf(hit.modified);
  if (modified) parts.push(modified);
  if (info.width && info.height) parts.push(`${info.width} × ${info.height}`);
  const readTo = info.read_to != null ? Number(info.read_to) : null;
  if (info.pages) {
    const pages = Number(info.pages);
    parts.push((pages === 1 ? "1 page" : `${pages.toLocaleString()} pages`) + (readTo != null ? `, ${readTo} read so far` : ""));
  } else if (readTo != null) parts.push("partly read so far");
  if (info.lines) parts.push(Number(info.lines) === 1 ? "1 line" : `${Number(info.lines).toLocaleString()} lines`);
  if (info.duration) parts.push(clock(Number(info.duration)));
  if (hit.size > 0) parts.push(bytes(hit.size));
  return parts.join(" · ");
}

function nameOf(path) {
  return String(path || "").split(/[\\/]/).pop();
}

function titleOf(hit) {
  return hit.title || nameOf(hit.path);
}

function extensionOf(path) {
  const name = nameOf(path);
  const dot = name.lastIndexOf(".");
  return dot > 0 ? name.slice(dot + 1).toLowerCase() : "";
}

function normalizePath(path) {
  return String(path || "").replaceAll("\\", "/").replace(/\/+$/, "");
}

function pathMatchesPrefix(normPath, normPrefix, caseInsensitive = isWindows) {
  if (!normPrefix) return false;
  const p = caseInsensitive ? normPath.toLowerCase() : normPath;
  const pre = caseInsensitive ? normPrefix.toLowerCase() : normPrefix;
  return p === pre || p.startsWith(pre + "/");
}

/// Where the file is: "~/Downloads/Screenshots"; code says where it is in its repo: "billing/payments".
function folderOf(hit) {
  if (hit.kind === "setting") return hit.subtitle || hit.path;
  const rawPath = String(hit.path || "");
  const slash = Math.max(rawPath.lastIndexOf("/"), rawPath.lastIndexOf("\\"));
  let folder = slash > 0 ? rawPath.slice(0, slash) : slash === 0 ? rawPath[0] : "";
  if (/^[A-Za-z]:$/.test(folder)) folder += isWindows ? "\\" : "/";
  const normPath = normalizePath(rawPath);
  const normFolder = normalizePath(folder);
  const repo = hit.info?.repo;
  const normRepo = repo ? normalizePath(repo) : "";
  if (hit.kind === "code" && normRepo && pathMatchesPrefix(normPath, normRepo)) {
    const repoName = normRepo.slice(normRepo.lastIndexOf("/") + 1);
    const rel = normFolder.length > normRepo.length ? normFolder.slice(normRepo.length + 1) : "";
    return rel ? `${repoName}/${rel}` : repoName;
  }
  const normHome = normalizePath(homeFolder);
  const shown = normHome && pathMatchesPrefix(normFolder, normHome)
    ? "~" + normFolder.slice(normHome.length)
    : folder;
  return isWindows ? shown.replaceAll("/", "\\") : shown;
}

function clock(seconds) {
  const numeric = Number(seconds);
  const total = Number.isFinite(numeric) ? Math.max(0, Math.trunc(numeric)) : 0;
  const two = (n) => String(n).padStart(2, "0");
  return total >= 3600 ? `${Math.trunc(total / 3600)}:${two(Math.trunc(total / 60) % 60)}:${two(total % 60)}`
                       : `${Math.trunc(total / 60)}:${two(total % 60)}`;
}

function dateOf(seconds) {
  if (seconds == null) return "";
  const value = Number(seconds);
  if (!Number.isFinite(value) || value <= 0) return "";
  const date = new Date(value * 1000);
  if (Number.isNaN(date.getTime())) return "";
  return date.toLocaleDateString(undefined, { year: "numeric", month: "short", day: "numeric" });
}

/// Sizes the way file managers count them (1 KB = 1,000 bytes): "62 KB", "2.1 MB".
function bytes(count) {
  if (count < 1000) return `${count} bytes`;
  const units = ["KB", "MB", "GB", "TB"];
  let value = count / 1000, unit = 0;
  while (value >= 1000 && unit < units.length - 1) { value /= 1000; unit += 1; }
  return `${value >= 10 || unit === 0 ? Math.round(value) : value.toFixed(1)} ${units[unit]}`;
}

/// Truncates an excerpt safely without splitting inside a «…» keyword highlight pair.
function sliceExcerpt(excerpt, limit = 600) {
  const text = String(excerpt || "");
  if (text.length <= limit) return text;
  let cut = text.slice(0, limit);
  const open = cut.lastIndexOf("«"), close = cut.lastIndexOf("»");
  if (open > close) {
    const end = text.indexOf("»", open);
    if (end !== -1 && end - limit <= 32) cut = text.slice(0, end + 1);
    else cut = cut.slice(0, open) + cut.slice(open + 1);
  }
  return cut + "…";
}

/// An excerpt with the words keyword search found (marked « ») in bold.
function marked(excerpt) {
  return escaped(String(excerpt ?? "")).replace(/«([^»]*)»/g, "<b>$1</b>");
}

/// The words keyword search found in an excerpt (marked « »).
function foundWords(excerpt) {
  return [...new Set([...(excerpt || "").matchAll(/«([^»]*)»/g)].map((found) => found[1]).filter(Boolean))];
}

/// Words search doesn't look for (the engine's Searcher.stopwords, the same list): without this, "in" or "at" got marked
/// everywhere and the passage opened at the first "in" instead of the words that matched.
const STOPWORDS = new Set(["a", "an", "the", "of", "in", "on", "at", "to", "for", "with", "and", "or", "my", "me", "that", "this", "these", "those", "from", "about", "where", "what", "which", "who", "when", "is", "was", "are", "were", "be", "it", "its", "some", "any", "find", "show", "file", "files", "photo", "photos", "picture", "image", "images", "screenshot", "screenshots", "video", "videos", "pdf", "document", "documents", "recording", "এবং", "ও", "এই", "সেই", "একটি", "আমার", "থেকে", "জন্য", "সাথে", "মধ্যে", "কোথায়", "কোন", "কী", "কি", "যে", "ছবি", "স্ক্রিনশট", "ভিডিও", "ফাইল", "পিডিএফ", "في", "من", "على", "الى", "عن", "مع", "هذا", "هذه", "ذلك", "التي", "الذي", "اين", "ما", "صورة", "صور", "لقطة", "شاشة", "فيديو", "ملف", "مستند"]);

/// The query's words, as the preview marks them.
function queryWords(query) {
  return [...new Set(String(query || "").toLowerCase().split(/[^\p{L}\p{N}_]+/u).filter((word) => word.length > 1 && !STOPWORDS.has(word)))];
}

function escapeRegex(word) {
  return word.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

/// A passage with these words marked where they start a word. Matches against raw text first (longest words first) and
/// escapes HTML per segment so query terms like "39" or "amp" never corrupt HTML entities.
function highlighted(text, query, more = []) {
  const raw = String(text ?? "");
  const words = [...new Set([...queryWords(query), ...more.map((word) => String(word || "").toLowerCase())])]
    .filter((word) => word.length > 1)
    .sort((a, b) => b.length - a.length);
  if (!words.length) return escaped(raw);
  const pattern = new RegExp(`(?<![\\p{L}\\p{N}])(${words.map(escapeRegex).join("|")})`, "giu");
  let out = "", last = 0;
  for (const match of raw.matchAll(pattern)) {
    const at = match.index;
    if (at > last) out += escaped(raw.slice(last, at));
    out += `<mark>${escaped(match[0])}</mark>`;
    last = at + match[0].length;
  }
  if (last < raw.length) out += escaped(raw.slice(last));
  return out;
}

/// Up to ~900 characters of a document's passage, from just before the first of the words (the Mac app's Passage).
function passageAround(text, words) {
  const raw = String(text ?? "");
  const lower = raw.toLowerCase();
  const first = words.length ? Math.min(...words.map((word) => {
    const at = lower.indexOf(String(word).toLowerCase());
    return at < 0 ? Infinity : at;
  })) : Infinity;
  let start = 0;
  if (Number.isFinite(first) && first > 200) {
    start = first - 160;
    while (start < first && !/\s/.test(raw[start])) start += 1;
  }
  const shown = raw.slice(start, start + 900);
  return (start > 0 ? "…" : "") + shown + (raw.length - start > 900 ? "…" : "");
}

/// Arabic or Hebrew text reads from the right.
function isRightToLeft(text) {
  const letter = String(text ?? "").match(/\p{L}/u)?.[0];
  return letter != null && /[֐-ࣿיִ-ﻼ]/.test(letter);
}

function escaped(text) {
  return String(text ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]);
}

function element(tag, className, text) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text != null) node.textContent = text;
  return node;
}

function kindIcon(kind) {
  const icon = element("div", "thumb icon");
  icon.innerHTML = ICONS[kind] || ICONS.doc;
  return icon;
}

/// The helper's JPEG of a page, a frame or a picture, asked for once per file, place, and mtime (bounded LRU; failures
/// are evicted so transient helper errors never stick).
const MAX_RENDERS = 300;
const renders = new Map();

function renderKey(path, kind, loc, pixels, modified = "") {
  return `${path}|${kind}|${loc}|${pixels}|${modified ?? ""}`;
}

function peekRender(path, kind, loc, pixels, modified = "") {
  return renders.get(renderKey(path, kind, loc, pixels, modified));
}

function clearRenders() {
  renders.clear();
}

function rendered(path, kind, loc, pixels, modified = "") {
  const key = renderKey(path, kind, loc, pixels, modified);
  if (renders.has(key)) {
    const existing = renders.get(key);
    renders.delete(key);
    renders.set(key, existing);
    return existing;
  }
  const promise = ask({ op: "render", path, kind, loc, pixels }).then((reply) => {
    if (!reply?.image) throw new Error("Preview unavailable");
    return reply.image;
  });
  renders.set(key, promise);
  while (renders.size > MAX_RENDERS) {
    const oldest = renders.keys().next().value;
    renders.delete(oldest);
  }
  promise.catch(() => {
    if (renders.get(key) === promise) renders.delete(key);
  });
  return promise;
}

/// What the helper renders for a result's picture: [kind, place], or null when it has none (documents, audio, code).
function renderOf(hit) {
  if (hit.kind === "image" || hit.kind === "screenshot") return ["image", null];
  if (hit.kind === "video") return ["video", hit.loc ?? 0.5];
  if (hit.kind === "pdf") return ["pdf", hit.segment === "page" || hit.segment === "page_image" ? hit.loc : 1];
  return null;
}

const ICONS = {
  chevron: '<svg class="chevron" viewBox="0 0 16 16" width="12" height="12"><path d="M6 3.5 L10.5 8 L6 12.5" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/></svg>',
  play: '<svg viewBox="0 0 20 20"><path d="M5 3 L17 10 L5 17 Z"/></svg>',
  pause: '<svg viewBox="0 0 20 20"><path d="M5 3 H8.5 V17 H5 Z M11.5 3 H15 V17 H11.5 Z"/></svg>',
  found: '<svg viewBox="0 0 24 24"><circle cx="10" cy="10" r="6.5"/><path d="M15 15 L20.5 20.5 M10 7 V13 M7 10 H13"/></svg>',
  words: '<svg viewBox="0 0 24 24"><path d="M4 18 L9 5 L14 18 M5.8 13.5 H12.2 M15.5 11.5 C16.4 10.3 19.8 10 20 12.5 V18 M20 14.5 C17 14 15 15 15.4 16.8 C15.9 18.6 19.2 18.2 20 16"/></svg>',
  doc: '<svg viewBox="0 0 24 24"><path d="M6 3 H14 L19 8 V21 H6 Z M14 3 V8 H19 M9 12 H16 M9 15 H16 M9 18 H13"/></svg>',
  pdf: '<svg viewBox="0 0 24 24"><path d="M6 3 H14 L19 8 V21 H6 Z M14 3 V8 H19 M9 13 H16 M9 16 H14"/></svg>',
  code: '<svg viewBox="0 0 24 24"><path d="M9 7 L4 12 L9 17 M15 7 L20 12 L15 17"/></svg>',
  audio: '<svg viewBox="0 0 24 24"><path d="M3 12 H5 M7 8 V16 M10 5 V19 M13 9 V15 M16 6 V18 M19 10 V14 M21 12 H22"/></svg>',
  video: '<svg viewBox="0 0 24 24"><path d="M4 6 H15 V18 H4 Z M15 10 L20 7 V17 L15 14"/></svg>',
  image: '<svg viewBox="0 0 24 24"><path d="M4 5 H20 V19 H4 Z M4 16 L9 11 L13 15 L16 12 L20 16"/></svg>',
  screenshot: '<svg viewBox="0 0 24 24"><path d="M4 8 V4 H8 M16 4 H20 V8 M20 16 V20 H16 M8 20 H4 V16 M9 12 A3 3 0 1 0 15 12 A3 3 0 1 0 9 12"/></svg>',
  app: '<svg viewBox="0 0 24 24"><rect x="4" y="4" width="6.5" height="6.5" rx="1.5"/><rect x="13.5" y="4" width="6.5" height="6.5" rx="1.5"/><rect x="4" y="13.5" width="6.5" height="6.5" rx="1.5"/><rect x="13.5" y="13.5" width="6.5" height="6.5" rx="1.5"/></svg>',
  setting: '<svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="3.2"/><path d="M12 3 V5.5 M12 18.5 V21 M3 12 H5.5 M18.5 12 H21 M5.6 5.6 L7.4 7.4 M16.6 16.6 L18.4 18.4 M18.4 5.6 L16.6 7.4 M7.4 16.6 L5.6 18.4"/></svg>',
};
