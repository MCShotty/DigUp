#!/bin/bash
# Checks DigUp's Windows installer the way someone first meets it: installed silently for the current user, a hidden
# first launch goes through setup by itself (the model from MODELS, downloaded there when it isn't), indexes a picture,
# a screenshot, a recording and a note with the model and finds the note from the search panel; then its helper runs
# with only Windows on PATH (everything else it needs is beside it). In Git for Windows' bash; the packages workflow
# runs it after building the installer.
#   MODELS=<folder> scripts/check-windows-package.sh <DigUp_x.y.z_x64-setup.exe>
set -euo pipefail
setup_arg=${1:?the installer}
models_arg=${MODELS:?set MODELS to a folder for the model files (they are downloaded there when missing)}
setup=$(cygpath -au "$setup_arg")
mkdir -p "$models_arg"
models=$(cygpath -am "$models_arg")
cd "$(dirname "$0")/.."

app=
kill_app() {
  [[ -n "${app:-}" ]] || return 0
  if kill -0 "$app" 2> /dev/null; then
    local winpid=
    if [[ -r "/proc/$app/winpid" ]]; then
      winpid=$(tr -d '\r\n' < "/proc/$app/winpid" 2> /dev/null || true)
    fi
    if [[ -n "$winpid" ]]; then
      taskkill //F //T //PID "$winpid" > /dev/null 2>&1 || true
    fi
    kill -9 "$app" 2> /dev/null || true
    wait "$app" 2> /dev/null || true
  fi
  app=
}
work=$(mktemp -d)
trap 'kill_app; rm -rf "$work"' EXIT
win() { cygpath -m "$1"; }

echo "installing $setup"
MSYS_NO_PATHCONV=1 "$setup" /S
installed=$(cygpath -u "$LOCALAPPDATA")/DigUp
ls "$installed/DigUp.exe" "$installed/helper/digup.exe" "$installed/helper/npu-worker/digup_npu_worker.py" > /dev/null
# The licenses of what the installer carries, beside the app.
grep -q "GNU LESSER GENERAL PUBLIC LICENSE" "$installed/THIRD-PARTY-NOTICES.txt" || { echo "no license notices"; exit 1; }
if [[ "${DIGUP_EXPECT_BUNDLE_NPU:-0}" == "1" && ! -d "$installed/helper/npu-worker/python" ]]; then
  echo "DIGUP_EXPECT_BUNDLE_NPU=1, but bundled NPU Python runtime is missing at $installed/helper/npu-worker/python" >&2
  exit 1
fi
if [[ -d "$installed/helper/npu-worker/python" ]]; then
  if find "$installed/helper/npu-worker" -name 'pyvenv.cfg' | grep -q .; then
    echo "bundled NPU worker contains non-relocatable pyvenv.cfg"
    exit 1
  fi
  "$installed/helper/npu-worker/python/python.exe" -I -c \
    "import importlib.metadata as m; [m.version(p) for p in ('openvino', 'tokenizers', 'numpy', 'pillow')]"
  grep -q "OpenVINO" "$installed/THIRD-PARTY-NOTICES.txt" || { echo "missing OpenVINO notice"; exit 1; }
  grep -q "CPython" "$installed/THIRD-PARTY-NOTICES.txt" || { echo "missing CPython notice"; exit 1; }
fi

mkdir -p "$work/files"
cp Tests/LlamaRuntimeTests/Reference/photo.jpg Tests/LlamaRuntimeTests/Reference/screen.png \
  Tests/LlamaRuntimeTests/Reference/speech.wav docs/logo.png "$work/files/"
cat > "$work/files/recipe.txt" <<'TEXT'
Lemon cake

Cream the butter and sugar, beat in three eggs, then fold in the flour, the zest of two lemons and a splash of milk.
Bake for forty minutes at 180 degrees and pour the lemon syrup over it while it is still warm.
TEXT

echo "first launch"
started=$(date +%s)
"$installed/DigUp.exe" --index "$(win "$work/index")" --models "$models" --settings "$(win "$work/settings.json")" \
  --offer "$(win "$work/files")" --hotkey "Ctrl+Alt+Shift+D" --debug-setup --debug-query "how long to bake the cake" \
  --debug-quit > "$work/out.txt" 2> "$work/err.txt" &
app=$!
report=
timed_out=0
while kill -0 "$app" 2> /dev/null; do
  report=$(grep '^{' "$work/out.txt" 2> /dev/null | tail -1 || true)
  [[ -n $report ]] && break
  if (( $(date +%s) - started >= 1800 )); then
    timed_out=1
    break
  fi
  sleep 2
done
# The report comes just before DigUp quits; give it up to a minute to exit cleanly once a report arrived (skip on timeout).
if [[ $timed_out -eq 0 && -n $report ]]; then
  for _ in $(seq 30); do kill -0 "$app" 2> /dev/null || break; sleep 2; done
fi
if kill -0 "$app" 2> /dev/null; then
  if [[ $timed_out -eq 1 ]]; then
    echo "DigUp timed out after 1800 s: ending it"
  else
    echo "DigUp didn't quit after its report: ending it"
  fi
  kill_app
else
  wait "$app" 2> /dev/null || true
  app=
fi
report=$(grep '^{' "$work/out.txt" | tail -1 || true)
echo "after $(( $(date +%s) - started )) s"
if [[ -z $report ]]; then
  echo "--- stdout"; tail -20 "$work/out.txt"
  echo "--- stderr"; tail -40 "$work/err.txt"
  echo "no report from the panel"
  exit 1
fi
echo "panel: $report"
if [[ $report != *'"recipe.txt"'* ]]; then
  echo "the panel didn't find recipe.txt"
  exit 1
fi

echo "the helper with only Windows on PATH"
helper=$installed/helper/digup.exe
sysroot=$(cygpath -u "${SYSTEMROOT:-C:\\Windows}")
win_path="$sysroot/System32:$sysroot:$sysroot/System32/Wbem"
PATH="$win_path" "$helper" status --index "$(win "$work/index")" \
  | tee "$work/status.txt"
grep -Eq '^vectors: 5 in 5 segments' "$work/status.txt" || { echo "not every file has a vector"; exit 1; }
PATH="$win_path" DIGUP_MODELS="$models" \
  "$helper" search "how long to bake the cake" --index "$(win "$work/index")" -n 3
PATH="$win_path" \
  "$helper" doctor --json --index "$(win "$work/index")" --models "$models" > "$work/doctor.json"
python=python3
python3 -c '' 2> /dev/null || python=python
"$python" - "$(win "$work/doctor.json")" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    data = json.load(f)
assert data.get("event") == "doctor", f"unexpected doctor event: {data.get('event')!r}"
tools = data.get("tools") or {}
for name in ("ffmpeg", "ffprobe"):
    assert isinstance(tools.get(name), str) and tools[name], f"doctor report missing tools.{name}"
npu = data.get("npu") or {}
assert isinstance(npu.get("worker_dir"), str) and npu["worker_dir"], "doctor report missing npu.worker_dir"
print(f"doctor ok: ffmpeg={tools['ffmpeg']} ffprobe={tools['ffprobe']} npu_worker={npu['worker_dir']}")
PY
echo "ok"
