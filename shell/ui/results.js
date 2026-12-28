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
const MOD_SHIFT = isMac ? "⇧⌘" : "Ctrl+Shift+";
const ENTER_KEY = isMac ? "↩" : "Enter";
const FILE_MANAGER = isMac ? "Finder" : isWindows ? "Explorer" : "Files";
// Pictures every web view shows as they are; anything else (HEIC, TIFF, RAW…) comes as JPEG from the helper.
const SHOWN_AS_IS = new Set(["jpg", "jpeg", "png", "gif", "webp", "bmp"]);
const GROUP_OF = { app: "Apps", setting: "Windows Settings", screenshot: "Screenshots", image: "Images",
                   pdf: "Documents", doc: "Documents", video: "Video", audio: "Audio", code: "Code" };
const KIND_TITLE = { app: "App", setting: "Windows Setting", screenshot: "Screenshot", image: "Image", pdf: "PDF",
                     doc: "Document", audio: "Audio", video: "Video", code: "Code" };

/// Action-naming label for opening a search result (keeps "Open p. N" for scrubbed/matched PDF pages > 1).
function openLabelOf(hit, pdfPage = 1) {
  if (!hit) return "Open file";
  if (hit.kind === "pdf" && pdfPage > 1) return `Open p. ${pdfPage}`;
  if (hit.kind === "app") return "Open app";
  if (hit.kind === "setting") return "Open setting";
  return "Open file";
}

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

/// The page or moment that matched, as a badge: "p. 3", "0:06", "Audio 0:25" (a video's sound), "L12-40" (code).
function placeOf(hit) {
  if (hit.loc == null) return null;
  switch (hit.segment) {
    case "page":
    case "page_image": return `p. ${Math.trunc(hit.loc)}`;
    case "frame": return clock(hit.loc);
    case "audio": return hit.kind === "video" ? `Audio ${clock(hit.loc)}` : clock(hit.loc);
    case "lines": {
      const first = Math.trunc(hit.loc), last = Math.trunc(hit.loc_end ?? hit.loc);
      return first === last ? `L${first}` : `L${first}-${last}`;
    }
    case "cells": return span(hit);
    default: return null;
  }
}

/// Opens a result: code in the editor at its line, a PDF at its page (or scrubbed override page) and a recording or
/// video at its moment in their default apps (where those apps can be told), an app via its `.lnk`/`.exe`, or a
/// Windows Settings URI.
function openResult(hit, overrides = null) {
  if (hit.kind === "code") return invoke("open_code", { path: hit.path, line: codeLine(hit) });
  if (hit.kind === "app") return invoke("open_path", { path: hit.info?.launch || hit.path });
  const place = placeToOpen(hit);
  if (hit.kind === "pdf" && overrides?.page != null) {
    const page = Math.max(1, Math.trunc(overrides.page));
    if (page > 1) place.page = page;
    else delete place.page;
  }
  return invoke("open_path", { path: hit.path, ...place });
}

/// Copies plain text via the native shell clipboard command (`copy_text`, reliable on Wayland/X11/Windows),
/// falling back to `navigator.clipboard.writeText` when unavailable.
function copyText(text) {
  const value = String(text ?? "");
  return Promise.resolve()
    .then(() => invoke("copy_text", { text: value }))
    .catch((err) => {
      if (navigator?.clipboard?.writeText) return navigator.clipboard.writeText(value);
      throw err;
    });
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
    ? copyText(hit.path)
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

/// The lines (or a notebook's cells) of code that matched: "lines 12-40", "cell 3".
function span(hit) {
  if (hit.loc == null) return null;
  const first = Math.trunc(hit.loc), last = Math.trunc(hit.loc_end ?? hit.loc);
  const what = hit.segment === "cells" ? ["cell", "cells"] : ["line", "lines"];
  return first === last ? `${what[0]} ${first}` : `${what[1]} ${first}-${last}`;
}

/// It matched by meaning (not only its words or name), matching macOS `Results.swift:46`.
function matchedMeaning(hit) {
  return (hit.z ?? 0) >= 2 || (hit.keyword_rank == null && hit.z != null);
}

/// Number of folded near-duplicate / burst siblings on a hit (`0` when omitted or invalid).
function duplicateCountOf(hit) {
  const n = Math.trunc(Number(hit?.duplicate_count || 0));
  return Number.isFinite(n) && n > 0 ? n : 0;
}

/// Compact pill text (`"+N similar"`) for folded duplicates, or `null` when none.
function duplicateBadgeText(hit) {
  const n = duplicateCountOf(hit);
  return n > 0 ? `+${n} similar` : null;
}

/// Validated non-empty sibling paths folded under a hit.
function duplicatePathsOf(hit) {
  return Array.isArray(hit?.duplicate_paths)
    ? hit.duplicate_paths.filter((p) => typeof p === "string" && p.length > 0)
    : [];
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

/// Shared grammar stopwords for main and code search (matching Searcher.baseStopwords).
const BASE_STOPWORDS = new Set([
  "a", "an", "the", "of", "in", "on", "at", "to", "for", "with", "and", "or", "my", "me",
  "that", "this", "these", "those", "from", "about", "where", "what", "which", "who", "when",
  "is", "was", "are", "were", "be", "it", "its", "some", "any",
  "এবং", "ও", "এই", "সেই", "একটি", "আমার", "থেকে", "জন্য", "সাথে", "মধ্যে", "কোথায়", "কোন", "কী", "কি", "যে",
  "في", "من", "على", "الى", "عن", "مع", "هذا", "هذه", "ذلك", "التي", "الذي", "اين", "ما",
]);
/// Media/kind words dropped in main search only (matching Searcher.mediaStopwords); kept in code search.
const MEDIA_STOPWORDS = new Set([
  "find", "show", "file", "files", "photo", "photos", "picture", "image", "images",
  "screenshot", "screenshots", "video", "videos", "pdf", "pdfs", "audio", "document", "documents", "recording",
  "ছবি", "স্ক্রিনশট", "ভিডিও", "ফাইল", "পিডিএফ",
  "صورة", "صور", "لقطة", "شاشة", "فيديو", "ملف", "مستند",
]);
/// Words search doesn't look for (the engine's Searcher.stopwords / Searcher.codeStopwords).
const STOPWORDS = new Set([...BASE_STOPWORDS, ...MEDIA_STOPWORDS]);
const CODE_STOPWORDS = BASE_STOPWORDS;

const CJK_UNSPACED_RE = /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}]/u;
const SINGLE_CHAR_SCRIPT_RE = /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}]/u;

function isWordAllowed(word) {
  return word.length > 1 || SINGLE_CHAR_SCRIPT_RE.test(word);
}

/// Tokenizes a query respecting double quotes and `key:'...'` values (mirrors Swift `ParsedQuery.splitTokens`).
function splitQueryTokens(raw) {
  const tokens = [];
  const text = String(raw ?? "");
  let current = "";
  let quoteChar = null;
  let start = 0;
  for (let i = 0; i < text.length; i += 1) {
    const ch = text[i];
    if (quoteChar) {
      current += ch;
      if (ch === quoteChar) quoteChar = null;
    } else if (ch === '"' || (ch === "'" && current.includes(":"))) {
      if (!current) start = i;
      quoteChar = ch;
      current += ch;
    } else if (/\s/.test(ch)) {
      if (current) {
        tokens.push({ text: current, start, end: i });
        current = "";
      }
    } else {
      if (!current) start = i;
      current += ch;
    }
  }
  if (current) tokens.push({ text: current, start, end: text.length });
  return tokens;
}

/// Strips `-word`, `-"excluded phrase"`, and negated filter operators so previews never highlight excluded terms.
function positiveQueryText(query) {
  const kept = [];
  for (const tok of splitQueryTokens(query)) {
    const t = tok.text;
    if (t.startsWith('-"')) continue;
    if (t.startsWith("-") && !t.startsWith("--") && t.length > 1) {
      const body = t.slice(1);
      const colon = body.indexOf(":");
      if (colon < 0 && /\p{L}/u.test(body)) continue;
      if (colon > 0) {
        const key = body.slice(0, colon).toLowerCase();
        if (key === "ext" || key === "in" || key === "folder" || key === "kind" || key === "type") continue;
      }
    }
    kept.push(t);
  }
  return kept.join(" ");
}

/// The query's positive words, as the preview marks them. Single-ideograph CJK/Hangul words are kept.
/// Pass `isCode = true` for code previews so `CODE_STOPWORDS` preserves `file`, `image`, `video`, `pdf`, `find`, `show`.
function queryWords(query, isCode = false) {
  const stops = isCode ? CODE_STOPWORDS : STOPWORDS;
  return [...new Set(
    positiveQueryText(query).toLowerCase().split(/[^\p{L}\p{N}_]+/u)
      .filter((word) => isWordAllowed(word) && !stops.has(word)),
  )];
}

function escapeRegex(word) {
  return word.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

function buildHighlightRegex(words, flags = "giu") {
  const unique = [...new Set(words.map((word) => String(word || "").toLowerCase()))]
    .filter((word) => isWordAllowed(word))
    .sort((a, b) => b.length - a.length);
  if (!unique.length) return null;
  const branches = unique.map((word) => (
    CJK_UNSPACED_RE.test(word) ? escapeRegex(word) : `(?<![\\p{L}\\p{N}])${escapeRegex(word)}`
  ));
  return new RegExp(branches.join("|"), flags);
}

/// A passage with these words marked where they start a word (or anywhere for unspaced CJK scripts). Matches against
/// raw text first (longest words first) and escapes HTML per segment so query terms like "39" or "amp" never corrupt
/// HTML entities.
function highlighted(text, query, more = [], isCode = false) {
  const raw = String(text ?? "");
  const pattern = buildHighlightRegex([...queryWords(query, isCode), ...more], "giu");
  if (!pattern) return escaped(raw);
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

/// Up to ~900 characters of a document's passage, from just before the first matched word (the Mac app's Passage).
/// Uses the same word-boundary/CJK match rules as `highlighted()`, preserves surrogate pairs, and trims leading spaces.
function passageAround(text, words) {
  const raw = String(text ?? "");
  const pattern = buildHighlightRegex(words || [], "iu");
  const first = pattern ? raw.search(pattern) : -1;
  let start = 0;
  if (first > 200) {
    start = first - 160;
    while (start < first && !/\s/.test(raw[start])) start += 1;
    // Avoid landing on a low UTF-16 surrogate.
    if (start > 0 && start < raw.length) {
      const code = raw.charCodeAt(start);
      if (code >= 0xDC00 && code <= 0xDFFF) start += 1;
    }
  }
  let end = Math.min(raw.length, start + 900);
  if (end < raw.length && end > start) {
    const lastCode = raw.charCodeAt(end - 1);
    if (lastCode >= 0xD800 && lastCode <= 0xDBFF) end -= 1;
  }
  let shown = raw.slice(start, end);
  if (start > 0) shown = shown.replace(/^\s+/, "");
  return (start > 0 ? "…" : "") + shown + (end < raw.length ? "…" : "");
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

function iconSvg(kind, fallback = "doc") {
  return Object.hasOwn(ICONS, kind) ? ICONS[kind] : ICONS[fallback];
}

function kindIcon(kind) {
  const icon = element("div", "thumb icon");
  icon.innerHTML = iconSvg(kind);
  return icon;
}

function sameFilePath(a, b) {
  if (!a || !b) return false;
  const na = normalizePath(a), nb = normalizePath(b);
  return isWindows ? na.toLowerCase() === nb.toLowerCase() : na === nb;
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
  if (hit.kind === "pdf") return ["pdf", hit.segment === "page" || hit.segment === "page_image" ? (hit.loc ?? 1) : 1];
  return null;
}

// MARK: Query Operators (F1) & Shared Formatters

const KIND_ALIASES = {
  screenshot: ["screenshot"], screenshots: ["screenshot"], shot: ["screenshot"], shots: ["screenshot"],
  image: ["image"], images: ["image"], photo: ["image"], photos: ["image"], pic: ["image"],
  picture: ["image"], pictures: ["image"],
  pdf: ["pdf"], pdfs: ["pdf"],
  doc: ["doc"], docs: ["doc"], document: ["doc"], documents: ["doc"], note: ["doc"], notes: ["doc"], text: ["doc"],
  video: ["video"], videos: ["video"], movie: ["video"], clip: ["video"],
  audio: ["audio"], sound: ["audio"], recording: ["audio"], recordings: ["audio"],
  music: ["audio"], voice: ["audio"], podcast: ["audio"],
  app: ["app"], apps: ["app"],
  setting: ["setting"], settings: ["setting"],
  code: ["code"], source: ["code"], src: ["code"],
};

const SORT_ALIASES = {
  relevance: "relevance", best: "relevance", match: "relevance",
  newest: "newest", recent: "newest", latest: "newest", date: "newest",
  oldest: "oldest",
  largest: "largest", biggest: "largest", size: "largest",
  smallest: "smallest",
  name: "name", az: "name", alpha: "name",
};

function unquoteOperatorValue(value) {
  let s = String(value ?? "");
  if (s.startsWith('"')) {
    s = s.slice(1);
    if (s.endsWith('"')) s = s.slice(0, -1);
  } else if (s.startsWith("'")) {
    s = s.slice(1);
    if (s.endsWith("'")) s = s.slice(0, -1);
  }
  return s.trim();
}

/// Parses a human file size (`10mb`, `500kb`, `1.5gb`, `1024`) to bytes, matching `ParsedQuery.parseSize`.
function parseSizeValue(value) {
  const low = String(value ?? "").trim().toLowerCase();
  if (!low) return null;
  const m = low.match(/^(\d+(?:\.\d*)?|\.\d+)([a-z]*)$/);
  if (!m) return null;
  const num = Number(m[1]);
  if (!Number.isFinite(num) || num < 0) return null;
  const unit = m[2];
  const mult = (unit === "" || unit === "b") ? 1
    : (unit === "k" || unit === "kb" || unit === "kib") ? 1024
    : (unit === "m" || unit === "mb" || unit === "mib") ? 1024 * 1024
    : (unit === "g" || unit === "gb" || unit === "gib") ? 1024 * 1024 * 1024
    : (unit === "t" || unit === "tb" || unit === "tib") ? 1024 * 1024 * 1024 * 1024
    : null;
  if (mult == null) return null;
  const bytes = num * mult;
  if (!Number.isFinite(bytes) || bytes > Number.MAX_SAFE_INTEGER / 2) return null;
  return Math.round(bytes);
}

/// Applies `size:<spec>` (`>10mb`, `>=10mb`, `<1mb`, `<=1mb`, `1mb..10mb`, `10mb`) to `{ minSize, maxSize }`.
function applySizeOperator(value, stateObj) {
  const v = String(value ?? "").trim();
  if (!v) return false;
  const dots = v.indexOf("..");
  if (dots >= 0) {
    const loStr = v.slice(0, dots);
    const hiStr = v.slice(dots + 2);
    const lo = loStr ? parseSizeValue(loStr) : null;
    const hi = hiStr ? parseSizeValue(hiStr) : null;
    if (lo == null && hi == null) return false;
    if (loStr && lo == null) return false;
    if (hiStr && hi == null) return false;
    if (lo != null) stateObj.minSize = stateObj.minSize != null ? Math.max(stateObj.minSize, lo) : lo;
    if (hi != null) stateObj.maxSize = stateObj.maxSize != null ? Math.min(stateObj.maxSize, hi) : hi;
    return true;
  }
  if (v.startsWith(">=")) {
    const bytes = parseSizeValue(v.slice(2));
    if (bytes == null) return false;
    stateObj.minSize = stateObj.minSize != null ? Math.max(stateObj.minSize, bytes) : bytes;
    return true;
  }
  if (v.startsWith(">")) {
    const bytes = parseSizeValue(v.slice(1));
    if (bytes == null) return false;
    const bound = bytes < Number.MAX_SAFE_INTEGER ? bytes + 1 : bytes;
    stateObj.minSize = stateObj.minSize != null ? Math.max(stateObj.minSize, bound) : bound;
    return true;
  }
  if (v.startsWith("<=")) {
    const bytes = parseSizeValue(v.slice(2));
    if (bytes == null) return false;
    stateObj.maxSize = stateObj.maxSize != null ? Math.min(stateObj.maxSize, bytes) : bytes;
    return true;
  }
  if (v.startsWith("<")) {
    const bytes = parseSizeValue(v.slice(1));
    if (bytes == null) return false;
    const bound = Math.max(0, bytes - 1);
    stateObj.maxSize = stateObj.maxSize != null ? Math.min(stateObj.maxSize, bound) : bound;
    return true;
  }
  const bytes = parseSizeValue(v);
  if (bytes == null) return false;
  stateObj.minSize = stateObj.minSize != null ? Math.max(stateObj.minSize, bytes) : bytes;
  return true;
}

function parseDateOperatorValue(value, now = new Date(), endOfDay = false) {
  const raw = String(value || "").trim().toLowerCase();
  if (!raw) return null;
  const nowMs = now.getTime();
  if (raw === "today") {
    const d = new Date(now.getFullYear(), now.getMonth(), now.getDate(), endOfDay ? 23 : 0, endOfDay ? 59 : 0, endOfDay ? 59 : 0);
    return Math.floor(d.getTime() / 1000);
  }
  if (raw === "yesterday") {
    const d = new Date(now.getFullYear(), now.getMonth(), now.getDate() - 1, endOfDay ? 23 : 0, endOfDay ? 59 : 0, endOfDay ? 59 : 0);
    return Math.floor(d.getTime() / 1000);
  }
  const rel = raw.match(/^(\d+)(h|d|w|m|y)$/);
  if (rel) {
    const n = Number(rel[1]);
    const unit = rel[2];
    const mult = unit === "h" ? 3600 : unit === "d" ? 86400 : unit === "w" ? 604800 : unit === "m" ? 2592000 : 31536000;
    return Math.max(0, Math.floor(nowMs / 1000) - n * mult);
  }
  const ymd = raw.match(/^(\d{4})(?:-(\d{1,2})(?:-(\d{1,2}))?)?$/);
  if (ymd) {
    const year = Number(ymd[1]);
    const month = ymd[2] != null ? Number(ymd[2]) : (endOfDay ? 12 : 1);
    const day = ymd[3] != null ? Number(ymd[3]) : (endOfDay ? new Date(year, month, 0).getDate() : 1);
    if (month < 1 || month > 12 || day < 1 || day > 31) return null;
    const d = new Date(year, month - 1, day, endOfDay ? 23 : 0, endOfDay ? 59 : 0, endOfDay ? 59 : 0);
    if (Number.isNaN(d.getTime()) || d.getFullYear() !== year || d.getMonth() !== month - 1) return null;
    return Math.floor(d.getTime() / 1000);
  }
  return null;
}

function resolveFolderOperator(rawValue, roots = []) {
  const cleaned = String(rawValue || "").trim();
  if (!cleaned) return null;
  const lower = cleaned.toLowerCase();
  const rootList = Array.isArray(roots) ? roots : [];
  for (const root of rootList) {
    const norm = normalizePath(root);
    const base = norm.split("/").filter(Boolean).pop() || norm;
    if (base.toLowerCase() === lower || norm.toLowerCase() === lower) return root;
  }
  for (const root of rootList) {
    const norm = normalizePath(root);
    if (norm.toLowerCase().endsWith("/" + lower)) return root;
  }
  if ((cleaned === "~" || cleaned.startsWith("~/") || cleaned.startsWith("~\\")) && homeFolder) {
    return homeFolder + cleaned.slice(1);
  }
  return cleaned;
}

function inferFilterKeyFromKinds(kinds) {
  if (!kinds || !kinds.length) return null;
  const set = new Set(kinds);
  if (set.size === 1) {
    const [k] = set;
    if (k === "screenshot") return "screenshots";
    if (k === "image") return "images";
    if (k === "video") return "video";
    if (k === "audio") return "audio";
    if (k === "app") return "apps";
    if (k === "setting") return "settings";
    return null;
  }
  if (set.size === 2 && set.has("pdf") && set.has("doc")) return "documents";
  return null;
}

/// Parses inline search operators (`ext:`, `-ext:`, `in:`, `-in:`, `folder:`, `-folder:`, `kind:`, `-kind:`, `type:`,
/// `-type:`, `after:`, `before:`, `larger:`, `smaller:`, `size:`, `sort:`, `code:`) plus `"exact phrase"`, `-word`, and
/// `-"excluded phrase"`. Quoted phrases & word exclusions remain in `cleanQuery` for `search-service`, while structured
/// filter operators are extracted into `filter`. Unknown `foo:bar` tokens, URLs, and drive paths remain untouched.
function parseQueryOperators(raw, roots = [], now = new Date()) {
  const input = String(raw ?? "");
  const queue = splitQueryTokens(input);
  let isCode = false;
  const exts = new Set();
  const excludedExts = new Set();
  const kinds = new Set();
  const excludedKinds = new Set();
  let folder = null;
  const excludedFolders = [];
  let modifiedAfter = null;
  let modifiedBefore = null;
  const sizeState = { minSize: null, maxSize: null };
  let sort = null;
  let hasOperators = false;
  const phrases = [];
  const excludedTerms = [];
  const excludedPhrases = [];
  const tokens = [];
  const kept = [];

  for (let i = 0; i < queue.length; i += 1) {
    const { text: full, start, end } = queue[i];

    // Bare "code:" toggles code search mode.
    if (full.toLowerCase() === "code:") {
      isCode = true;
      tokens.push({ key: "code", value: "", start, end });
      continue;
    }

    // Positive quoted phrase: `"exact phrase"` (keep in `cleanQuery` for server-side FTS5 matching).
    if (full.startsWith('"')) {
      const inner = unquoteOperatorValue(full);
      if (inner) phrases.push(inner);
      kept.push(full);
      continue;
    }

    // Negated quoted phrase: `-"excluded phrase"` (keep in `cleanQuery` for server-side exclusion).
    if (full.startsWith('-"')) {
      const inner = unquoteOperatorValue(full.slice(1));
      if (inner) excludedPhrases.push(inner);
      kept.push(full);
      continue;
    }

    const colon = full.indexOf(":");
    if (colon < 0) {
      // Bare `-word` exclusion (single `-`, not `--`, must contain a letter so `-5` / `->` stay untouched).
      if (full.startsWith("-") && !full.startsWith("--") && full.length > 1) {
        const body = full.slice(1);
        if (/\p{L}/u.test(body)) excludedTerms.push(body);
      }
      kept.push(full);
      continue;
    }

    const rawKey = full.slice(0, colon);
    const negated = rawKey.startsWith("-");
    const key = (negated ? rawKey.slice(1) : rawKey).toLowerCase();
    const rawVal = full.slice(colon + 1);
    const val = unquoteOperatorValue(rawVal);

    if (!negated && key === "code") {
      const lowVal = val.toLowerCase();
      if (!val || lowVal === "true" || lowVal === "1" || lowVal === "yes") {
        isCode = true;
        tokens.push({ key: "code", value: val, start, end });
        continue;
      }
      if (lowVal === "false" || lowVal === "0" || lowVal === "no") {
        isCode = false;
        tokens.push({ key: "code", value: val, start, end });
        continue;
      }
      isCode = true;
      tokens.push({ key: "code", value: val, start, end });
      queue.splice(i + 1, 0, { text: rawVal, start: start + colon + 1, end });
      continue;
    }

    if (!val) {
      kept.push(full);
      continue;
    }

    if (key === "ext") {
      const parts = val.split(",").map((s) => s.trim().replace(/^\.+/, "").toLowerCase());
      if (parts.length && parts.every((s) => /^[a-z0-9_+#-]+$/.test(s))) {
        const target = negated ? excludedExts : exts;
        parts.forEach((p) => target.add(p));
        hasOperators = true;
        tokens.push({ key: negated ? "-ext" : "ext", value: val, start, end });
        continue;
      }
    }
    if (key === "kind" || key === "type") {
      const parts = val.split(",").map((s) => s.trim().toLowerCase()).filter(Boolean);
      if (parts.length && parts.every((p) => Object.hasOwn(KIND_ALIASES, p))) {
        for (const p of parts) {
          for (const k of KIND_ALIASES[p]) {
            if (negated) {
              if (k !== "code") excludedKinds.add(k);
            } else if (k === "code") {
              isCode = true;
            } else {
              kinds.add(k);
            }
          }
        }
        hasOperators = true;
        tokens.push({ key: negated ? "-kind" : "kind", value: val, start, end });
        continue;
      }
    }
    if (key === "in" || key === "folder") {
      const resolved = resolveFolderOperator(val, roots);
      if (resolved) {
        if (negated) {
          if (!excludedFolders.includes(resolved)) excludedFolders.push(resolved);
        } else {
          folder = resolved;
        }
        hasOperators = true;
        tokens.push({ key: negated ? "-in" : "in", value: val, start, end });
        continue;
      }
    }
    if (!negated && (key === "after" || key === "since")) {
      const ts = parseDateOperatorValue(val, now, false);
      if (ts != null) {
        modifiedAfter = modifiedAfter != null ? Math.max(modifiedAfter, ts) : ts;
        hasOperators = true;
        tokens.push({ key: "after", value: val, start, end });
        continue;
      }
    }
    if (!negated && (key === "before" || key === "until")) {
      const ts = parseDateOperatorValue(val, now, true);
      if (ts != null) {
        modifiedBefore = modifiedBefore != null ? Math.min(modifiedBefore, ts) : ts;
        hasOperators = true;
        tokens.push({ key: "before", value: val, start, end });
        continue;
      }
    }
    if (!negated && key === "larger") {
      const bytes = parseSizeValue(val);
      if (bytes != null) {
        sizeState.minSize = sizeState.minSize != null ? Math.max(sizeState.minSize, bytes) : bytes;
        hasOperators = true;
        tokens.push({ key: "larger", value: val, start, end });
        continue;
      }
    }
    if (!negated && key === "smaller") {
      const bytes = parseSizeValue(val);
      if (bytes != null) {
        sizeState.maxSize = sizeState.maxSize != null ? Math.min(sizeState.maxSize, bytes) : bytes;
        hasOperators = true;
        tokens.push({ key: "smaller", value: val, start, end });
        continue;
      }
    }
    if (!negated && key === "size") {
      if (applySizeOperator(val, sizeState)) {
        hasOperators = true;
        tokens.push({ key: "size", value: val, start, end });
        continue;
      }
    }
    if (!negated && key === "sort" && Object.hasOwn(SORT_ALIASES, val.toLowerCase())) {
      sort = SORT_ALIASES[val.toLowerCase()];
      hasOperators = true;
      tokens.push({ key, value: val, start, end });
      continue;
    }
    kept.push(full);
  }

  const kindsArr = kinds.size ? [...kinds] : null;
  const excludedKindsArr = excludedKinds.size ? [...excludedKinds] : null;
  const extArr = exts.size ? [...exts] : null;
  const excludedExtArr = excludedExts.size ? [...excludedExts] : null;
  const excludedFoldersArr = excludedFolders.length ? excludedFolders : null;
  const filter = {
    kinds: kindsArr,
    excluded_kinds: excludedKindsArr,
    ext: extArr,
    excluded_ext: excludedExtArr,
    folder,
    excluded_folders: excludedFoldersArr,
    modified_after: modifiedAfter,
    modified_before: modifiedBefore,
    min_size: sizeState.minSize,
    max_size: sizeState.maxSize,
  };
  return {
    raw: input,
    cleanQuery: kept.join(" ").trim(),
    isCode,
    filter,
    filterKey: isCode ? "code" : inferFilterKeyFromKinds(kindsArr),
    sort,
    phrases,
    excluded_terms: excludedTerms,
    excluded_phrases: excludedPhrases,
    hasOperators,
    hasNonKindFilter: Boolean(
      extArr || excludedExtArr || excludedKindsArr || folder || excludedFoldersArr
      || modifiedAfter != null || modifiedBefore != null
      || sizeState.minSize != null || sizeState.maxSize != null,
    ),
    tokens,
  };
}

/// Returns lightweight operator autocomplete suggestions for the token currently at `cursorPos`.
function operatorSuggestions(value, cursorPos, roots = [], hasCode = false) {
  const text = String(value ?? "");
  const pos = cursorPos == null ? text.length : Math.max(0, Math.min(text.length, cursorPos));
  const before = text.slice(0, pos);
  const start = before.search(/(?:^|\s)([^\s]*)$/);
  const tokenStart = start < 0 ? 0 : (/\s/.test(before[start]) ? start + 1 : start);
  const token = before.slice(tokenStart);
  if (token.startsWith('"') || token.startsWith('-"')) return null;
  const colon = token.indexOf(":");
  if (colon <= 0) return null;
  const rawKey = token.slice(0, colon);
  const isNegated = rawKey.startsWith("-");
  const key = (isNegated ? rawKey.slice(1) : rawKey).toLowerCase();
  const prefix = isNegated ? `-${key}` : key;
  const partial = token.slice(colon + 1).replace(/^["']/, "").toLowerCase();
  const end = pos;

  let candidates = [];
  if (key === "kind" || key === "type") {
    candidates = [
      { value: "screenshot", detail: "Screenshots" },
      { value: "image", detail: "Images & photos" },
      { value: "pdf", detail: "PDF files" },
      { value: "doc", detail: "Text & office documents" },
      { value: "documents", detail: "Text & office documents" },
      { value: "video", detail: "Videos" },
      { value: "audio", detail: "Audio & recordings" },
      ...(hasCode ? [{ value: "code", detail: "Code repositories" }] : []),
      ...(isWindows ? [{ value: "app", detail: "Apps" }, { value: "setting", detail: "Windows Settings" }] : []),
    ];
  } else if (key === "ext") {
    candidates = [
      { value: "pdf", detail: "PDF document" },
      { value: "png", detail: "PNG image" },
      { value: "jpg", detail: "JPEG photo" },
      { value: "docx", detail: "Word document" },
      { value: "xlsx", detail: "Spreadsheet" },
      { value: "pptx", detail: "Presentation" },
      { value: "md", detail: "Markdown" },
      { value: "txt", detail: "Plain text" },
      { value: "mp4", detail: "MP4 video" },
      { value: "mp3", detail: "MP3 audio" },
      { value: "py", detail: "Python source" },
      { value: "ts", detail: "TypeScript source" },
      { value: "rs", detail: "Rust source" },
      { value: "swift", detail: "Swift source" },
    ];
  } else if (key === "in" || key === "folder") {
    candidates = (Array.isArray(roots) ? roots : []).map((root) => {
      const norm = normalizePath(root);
      const name = norm.split("/").filter(Boolean).pop() || root;
      const quoted = /\s/.test(name) ? `"${name}"` : name;
      return { value: quoted, matchText: name.toLowerCase(), detail: folderOf({ path: root + "/x", kind: "doc" }) || root };
    });
  } else if (!isNegated && (key === "after" || key === "since" || key === "before" || key === "until")) {
    candidates = [
      { value: "today", detail: "Today" },
      { value: "yesterday", detail: "Since yesterday" },
      { value: "7d", detail: "Past 7 days" },
      { value: "30d", detail: "Past 30 days" },
      { value: "1y", detail: "Past year" },
    ];
  } else if (!isNegated && (key === "larger" || key === "smaller")) {
    candidates = [
      { value: "100kb", detail: "100 KB" },
      { value: "1mb", detail: "1 MB" },
      { value: "10mb", detail: "10 MB" },
      { value: "50mb", detail: "50 MB" },
      { value: "100mb", detail: "100 MB" },
      { value: "1gb", detail: "1 GB" },
    ];
  } else if (!isNegated && key === "size") {
    candidates = [
      { value: ">10mb", detail: "Larger than 10 MB" },
      { value: ">100mb", detail: "Larger than 100 MB" },
      { value: "<1mb", detail: "Smaller than 1 MB" },
      { value: "<100kb", detail: "Smaller than 100 KB" },
      { value: "1mb..10mb", detail: "Between 1 MB and 10 MB" },
    ];
  } else if (!isNegated && key === "sort") {
    candidates = [
      { value: "relevance", detail: "Best match" },
      { value: "newest", detail: "Most recently modified" },
      { value: "oldest", detail: "Oldest modified" },
      { value: "largest", detail: "Largest file size" },
      { value: "name", detail: "Alphabetical (A-Z)" },
    ];
  } else {
    return null;
  }

  const items = candidates
    .filter((c) => !partial || (c.matchText || c.value.toLowerCase()).includes(partial))
    .slice(0, 7)
    .map((c) => ({
      insert: `${prefix}:${c.value} `,
      label: `${prefix}:${c.value}`,
      detail: c.detail,
    }));
  if (!items.length) return null;
  return { start: tokenStart, end, key: prefix, items };
}

/// Extracts total & breakdown timing from a search-service reply (`ms: { embed, search }`).
function formatSearchTiming(reply) {
  const ms = reply?.ms;
  if (!ms || typeof ms !== "object") return null;
  const embed = Number.isFinite(Number(ms.embed)) ? Math.max(0, Math.round(Number(ms.embed))) : 0;
  const search = Number.isFinite(Number(ms.search)) ? Math.max(0, Math.round(Number(ms.search))) : 0;
  const total = embed + search;
  return {
    total,
    embed,
    search,
    label: fmtLatency(total),
    tooltip: `${fmtLatency(embed)} embed · ${fmtLatency(search)} search`,
  };
}

/// Formats timed pause countdown ("Paused · resumes in 24 min" or locale clock).
function formatPausedCountdown(pausedUntilSecs, nowMs = Date.now()) {
  return fmtPauseClock(pausedUntilSecs, nowMs, { prefix: true });
}

const SVG_STROKE = 'viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"';

const ICONS = {
  chevron: `<svg class="chevron" ${SVG_STROKE}><path d="M9 6 L15 12 L9 18"/></svg>`,
  chevronLeft: `<svg ${SVG_STROKE}><path d="M15 6 L9 12 L15 18"/></svg>`,
  chevronRight: `<svg ${SVG_STROKE}><path d="M9 6 L15 12 L9 18"/></svg>`,
  chevronDown: `<svg ${SVG_STROKE}><path d="M6 9 L12 15 L18 9"/></svg>`,
  play: '<svg viewBox="0 0 24 24" aria-hidden="true"><path fill="currentColor" stroke="none" d="M7 5 L19 12 L7 19 Z"/></svg>',
  pause: '<svg viewBox="0 0 24 24" aria-hidden="true"><path fill="currentColor" stroke="none" d="M6.5 5 H10 V19 H6.5 Z M14 5 H17.5 V19 H14 Z"/></svg>',
  search: `<svg ${SVG_STROKE}><circle cx="10.5" cy="10.5" r="6.5"/><path d="M15.5 15.5 L20.5 20.5"/></svg>`,
  found: `<svg ${SVG_STROKE}><circle cx="10.5" cy="10.5" r="6.5"/><path d="M15.5 15.5 L20.5 20.5 M10.5 7.5 V13.5 M7.5 10.5 H13.5"/></svg>`,
  words: `<svg ${SVG_STROKE}><path d="M4 18 L9 5 L14 18 M5.8 13.5 H12.2 M15.5 11.5 C16.4 10.3 19.8 10 20 12.5 V18 M20 14.5 C17 14 15 15 15.4 16.8 C15.9 18.6 19.2 18.2 20 16"/></svg>`,
  doc: `<svg ${SVG_STROKE}><path d="M6 3 H14 L19 8 V21 H6 Z M14 3 V8 H19 M9 12 H16 M9 15 H16 M9 18 H13"/></svg>`,
  pdf: `<svg ${SVG_STROKE}><path d="M6 3 H14 L19 8 V21 H6 Z M14 3 V8 H19 M9 13 H16 M9 16 H14"/></svg>`,
  code: `<svg ${SVG_STROKE}><path d="M9 7 L4 12 L9 17 M15 7 L20 12 L15 17"/></svg>`,
  audio: `<svg ${SVG_STROKE}><path d="M3 12 H5 M7 8 V16 M10 5 V19 M13 9 V15 M16 6 V18 M19 10 V14 M21 12 H22"/></svg>`,
  video: `<svg ${SVG_STROKE}><path d="M4 6 H15 V18 H4 Z M15 10 L20 7 V17 L15 14"/></svg>`,
  image: `<svg ${SVG_STROKE}><path d="M4 5 H20 V19 H4 Z M4 16 L9 11 L13 15 L16 12 L20 16"/></svg>`,
  screenshot: `<svg ${SVG_STROKE}><path d="M4 8 V4 H8 M16 4 H20 V8 M20 16 V20 H16 M8 20 H4 V16 M9 12 A3 3 0 1 0 15 12 A3 3 0 1 0 9 12"/></svg>`,
  app: `<svg ${SVG_STROKE}><rect x="4" y="4" width="6.5" height="6.5" rx="1.5"/><rect x="13.5" y="4" width="6.5" height="6.5" rx="1.5"/><rect x="4" y="13.5" width="6.5" height="6.5" rx="1.5"/><rect x="13.5" y="13.5" width="6.5" height="6.5" rx="1.5"/></svg>`,
  setting: `<svg ${SVG_STROKE}><circle cx="12" cy="12" r="3.2"/><path d="M12 3 V5.5 M12 18.5 V21 M3 12 H5.5 M18.5 12 H21 M5.6 5.6 L7.4 7.4 M16.6 16.6 L18.4 18.4 M18.4 5.6 L16.6 7.4 M7.4 16.6 L5.6 18.4"/></svg>`,
  star: `<svg ${SVG_STROKE}><path d="M12 3.5 L14.7 8.9 L20.6 9.8 L16.3 14 L17.3 19.9 L12 17.1 L6.7 19.9 L7.7 14 L3.4 9.8 L9.3 8.9 Z"/></svg>`,
  starFilled: '<svg viewBox="0 0 24 24" fill="currentColor" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 3.5 L14.7 8.9 L20.6 9.8 L16.3 14 L17.3 19.9 L12 17.1 L6.7 19.9 L7.7 14 L3.4 9.8 L9.3 8.9 Z"/></svg>',
  similar: `<svg ${SVG_STROKE}><circle cx="9.5" cy="9.5" r="5"/><circle cx="15.5" cy="15.5" r="5"/></svg>`,
  copy: `<svg ${SVG_STROKE}><rect x="9" y="9" width="11" height="11" rx="2"/><path d="M5 15 H4 A2 2 0 0 1 2 13 V4 A2 2 0 0 1 4 2 H13 A2 2 0 0 1 15 4 V5"/></svg>`,
  clock: `<svg ${SVG_STROKE}><circle cx="12" cy="12" r="8.5"/><path d="M12 7.5 V12 L15 14"/></svg>`,
  close: `<svg ${SVG_STROKE}><path d="M6 6 L18 18 M18 6 L6 18"/></svg>`,
  help: `<svg ${SVG_STROKE}><circle cx="12" cy="12" r="9"/><path d="M9.5 9.5 A2.5 2.5 0 0 1 14.5 9.5 C14.5 11.2 12 11.5 12 13.5"/><circle cx="12" cy="16.8" r="0.6" fill="currentColor" stroke="none"/></svg>`,
  minus: `<svg ${SVG_STROKE}><path d="M6 12 H18"/></svg>`,
  warning: `<svg ${SVG_STROKE}><circle cx="12" cy="12" r="9"/><path d="M12 8 V12.5"/><circle cx="12" cy="16" r="0.6" fill="currentColor" stroke="none"/></svg>`,
  download: `<svg ${SVG_STROKE}><path d="M12 4 V15 M7.5 11 L12 15.5 L16.5 11 M5 19 H19"/></svg>`,
};
