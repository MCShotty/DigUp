// Recording a new shortcut for the panel where DigUp grabs it itself (Windows, X11): Change Shortcut… in Settings and
// in setup. The current one is let go meanwhile, so that pressing it reaches the page instead of opening the panel.
"use strict";

/// Records the next key pressed with Ctrl, Alt or Super/the Windows key. `say` shows what to do; `done` gets the
/// shortcut as it's shown (null when it was kept: Esc, cancel(), the window left, or the new one refused, with
/// `problem` saying why). Returns an idempotent `cancel()` function that detaches listeners and restores the hotkey.
function recordShortcut(say, done, onCancel) {
  const call = (command, args) => window.__TAURI__.core.invoke(command, args);
  const superKey = /Win/i.test(navigator.platform || "") ? "the Windows key"
    : /Mac/i.test(navigator.platform || "") ? "Command" : "Super";
  let finished = false;
  let holdSettled = false;
  say("Press the new shortcut. Esc keeps the one you have.");
  const holdPromise = (async () => {
    try { await call("hold_hotkey", { held: true }); } catch {}
    holdSettled = true;
  })();

  const releaseHold = (immediate = false) => {
    if (holdSettled || immediate) {
      call("hold_hotkey", { held: false }).catch(() => {});
      return;
    }
    holdPromise.then(() => call("hold_hotkey", { held: false }).catch(() => {}));
  };

  const detach = () => {
    document.removeEventListener("keydown", pressed, true);
    window.removeEventListener("blur", left);
    window.removeEventListener("pagehide", unloaded);
    window.removeEventListener("beforeunload", unloaded);
  };

  const finish = (accelerator, { immediateRelease = false } = {}) => {
    if (finished) return;
    finished = true;
    detach();
    if (!accelerator) {
      releaseHold(immediateRelease);   // the one there was, if it's still the one
      done?.(null, null);
      onCancel?.();
      return;
    }
    (async () => {
      if (!holdSettled) await holdPromise;
      let shown = null, problem = null;
      try {
        shown = await call("set_hotkey", { hotkey: accelerator });
      } catch (error) {
        problem = String(error);
      }
      call("hold_hotkey", { held: false }).catch(() => {});
      done?.(shown, problem);
    })();
  };

  const pressed = (event) => {
    if (event.isComposing || event.key === "Process" || event.keyCode === 229) return;
    event.preventDefault();
    event.stopPropagation();   // the page's own keys (setup's Enter) wait
    if (event.repeat) return;
    // AltGr on European keyboards synthesizes Ctrl+Alt on Windows; never capture it as a shortcut modifier.
    if (event.key === "AltGraph") return;
    if (event.getModifierState?.("AltGraph")) {
      say(`AltGr can't be used in a shortcut. Use Ctrl, Alt or ${superKey}.`);
      return;
    }
    if (event.key === "Escape") {
      if (!event.ctrlKey && !event.altKey && !event.shiftKey && !event.metaKey) return finish(null);
      say("Escape can't be used with modifiers. Press Esc alone to keep the current shortcut.");
      return;
    }
    if (isModifierCode(event.code)) return;   // a modifier alone, so far
    const key = shortcutKeyName(event.code);
    if (!key) {
      say(`That key can't be used in a shortcut. Try a letter, number, or Space with Ctrl, Alt or ${superKey}.`);
      return;
    }
    if (!event.ctrlKey && !event.altKey && !event.metaKey) {
      say(`Add Ctrl, Alt or ${superKey}, so that typing doesn't open the panel.`);
      return;
    }
    finish([event.ctrlKey && "Ctrl", event.altKey && "Alt", event.shiftKey && "Shift", event.metaKey && "Super", key]
      .filter(Boolean).join("+"));
  };

  const left = () => finish(null);
  const unloaded = () => finish(null, { immediateRelease: true });
  document.addEventListener("keydown", pressed, true);
  window.addEventListener("blur", left);
  window.addEventListener("pagehide", unloaded);
  window.addEventListener("beforeunload", unloaded);
  return left;
}

const MODIFIER_CODES = new Set([
  "ControlLeft", "ControlRight", "AltLeft", "AltRight", "ShiftLeft", "ShiftRight",
  "MetaLeft", "MetaRight", "OSLeft", "OSRight", "AltGraph", "CapsLock", "NumLock", "ScrollLock",
]);

function isModifierCode(code) {
  return !code || MODIFIER_CODES.has(code);
}

/// A key's name as shortcuts spell it ("D", "5", "Space", "F5", "Up", "Numpad1"), from where it is on the keyboard;
/// none for an unsupported or modifier key.
function shortcutKeyName(code) {
  if (/^Key[A-Z]$/.test(code)) return code.slice(3);
  if (/^Digit\d$/.test(code)) return code.slice(5);
  if (/^Numpad\d$/.test(code)) return code;
  if (/^F\d{1,2}$/.test(code)) return code;
  const names = { Space: "Space", ArrowUp: "Up", ArrowDown: "Down", ArrowLeft: "Left", ArrowRight: "Right",
                  Enter: "Enter", Tab: "Tab", Backspace: "Backspace", Delete: "Delete", Home: "Home", End: "End",
                  PageUp: "PageUp", PageDown: "PageDown", Insert: "Insert", Backquote: "Backquote", Minus: "Minus",
                  Equal: "Equal", Comma: "Comma", Period: "Period", Slash: "Slash", Semicolon: "Semicolon",
                  Quote: "Quote", BracketLeft: "BracketLeft", BracketRight: "BracketRight", Backslash: "Backslash" };
  return names[code] || null;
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
