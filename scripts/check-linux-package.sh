#!/bin/bash
# Checks an installed DigUp for Linux the way someone first meets it, without a desktop: the shell and its helper find
# every library they need, and a hidden first launch under a virtual screen (Xvfb) with a session bus goes through setup
# by itself (the model from MODELS, downloaded there when it isn't), indexes a picture, a screenshot, a recording and a
# note with the model, and finds the note from the search panel; launched again, the panel shows the recording, whose
# preview starts WebKit's media player. The packages workflow runs it on each distribution on the AppImage, then on the
# .deb once installed.
#   MODELS=<folder> scripts/check-linux-package.sh [/usr/bin/digup-shell | <DigUp.AppImage>]
# Needs xvfb-run (xvfb, xauth), dbus-run-session (dbus), and jq (or python3).
set -euo pipefail
app=$(realpath "${1:-/usr/bin/digup-shell}")
models_arg=${MODELS:?set MODELS to a folder for the model files (they are downloaded there when missing)}
mkdir -p "$models_arg"
models=$(realpath "$models_arg")
cd "$(dirname "$0")/.."

child_pid=
kill_child() {
  [[ -n "${child_pid:-}" ]] || return 0
  if kill -0 "$child_pid" 2> /dev/null; then
    kill "$child_pid" 2> /dev/null || true
    sleep 1
    kill -9 "$child_pid" 2> /dev/null || true
    wait "$child_pid" 2> /dev/null || true
  fi
  child_pid=
}
work=$(mktemp -d)
trap 'kill_child; rm -rf "$work"' EXIT

helper_ld_path=
notices_file=
if [[ $app == *.AppImage ]]; then
  mkdir -p "$work/appimage"
  (cd "$work/appimage" && env -u APPIMAGE_EXTRACT_AND_RUN "$app" --appimage-extract > /dev/null)
  appdir=$work/appimage/squashfs-root
  shell_bin=$appdir/usr/bin/digup-shell
  [[ -x $shell_bin ]] || { echo "missing shell in AppImage: $shell_bin"; exit 1; }
  helper=$appdir/usr/lib/DigUp/helper/digup
  [[ -x $helper ]] || { echo "missing helper in AppImage: $helper"; exit 1; }
  notices_file=$appdir/usr/lib/DigUp/THIRD-PARTY-NOTICES.txt
  grep -q "GNU LESSER GENERAL PUBLIC LICENSE" "$notices_file" || {
    echo "no license notices in $notices_file"; exit 1;
  }
  # The AppImage carries its bundled libraries under usr/lib; check the shell and helper libraries against it.
  helper_ld_path="$appdir/usr/lib:$appdir/usr/lib/$(uname -m)-linux-gnu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  missing=$(for file in "$shell_bin" "$(dirname "$helper")"/*; do
    [[ -f $file && ! -L $file ]] && LD_LIBRARY_PATH="$helper_ld_path" ldd "$file" 2>&1 \
      | grep "not found" | grep -v "libvulkan.so.1" | sed "s|^|$file: |"
  done || true)
  if [[ -n $missing ]]; then
    echo "missing libraries in AppImage:"
    echo "$missing"
    exit 1
  fi
  # A container has no FUSE to mount it: the AppImage unpacks itself instead.
  export APPIMAGE_EXTRACT_AND_RUN=1
else
  helper=$(dirname "$app")/../lib/DigUp/helper/digup
  [[ -x $helper ]] || { echo "missing helper: $helper"; exit 1; }
  missing=$(for file in "$app" "$(dirname "$helper")"/*; do
    # ffmpeg and ffprobe link only baseline system libs on Linux. The Vulkan backend is loaded only where
    # Vulkan is (the package recommends it).
    [[ -f $file && ! -L $file ]] && ldd "$file" 2>&1 | grep "not found" | grep -v "libvulkan.so.1" | sed "s|^|$file: |"
  done || true)
  if [[ -n $missing ]]; then
    echo "missing libraries:"
    echo "$missing"
    exit 1
  fi
  # The licenses of what the package carries: beside the app, and where Debian keeps a package's.
  notices_file="$(dirname "$app")/../lib/DigUp/THIRD-PARTY-NOTICES.txt"
  for notices in "$notices_file" "$(dirname "$app")/../share/doc/dig-up/copyright"; do
    grep -q "GNU LESSER GENERAL PUBLIC LICENSE" "$notices" || { echo "no license notices in $notices"; exit 1; }
  done
fi

npu_worker_dir="$(dirname "$helper")/npu-worker"
[[ -f "$npu_worker_dir/digup_npu_worker.py" ]] || {
  echo "missing Intel NPU worker script: $npu_worker_dir/digup_npu_worker.py"; exit 1;
}
if [[ "${DIGUP_EXPECT_BUNDLE_NPU:-0}" == "1" && ! -d "$npu_worker_dir/python" ]]; then
  echo "DIGUP_EXPECT_BUNDLE_NPU=1, but bundled NPU Python runtime is missing at $npu_worker_dir/python" >&2
  exit 1
fi
if [[ -d "$npu_worker_dir/python" ]]; then
  if find "$npu_worker_dir" -name 'pyvenv.cfg' | grep -q .; then
    echo "bundled NPU worker contains non-relocatable pyvenv.cfg"
    exit 1
  fi
  abs_links=$(find "$npu_worker_dir/python" -type l -lname '/*' || true)
  if [[ -n $abs_links ]]; then
    echo "bundled NPU worker contains non-relocatable absolute symlinks:"
    echo "$abs_links"
    exit 1
  fi
  "$npu_worker_dir/python/bin/python3" -I -B -c \
    "import openvino, tokenizers, numpy, PIL.Image; openvino.Core()"
  grep -q "OpenVINO" "$notices_file" || { echo "missing OpenVINO notice in $notices_file"; exit 1; }
  grep -q "CPython" "$notices_file" || { echo "missing CPython notice in $notices_file"; exit 1; }
fi

run_helper() {
  if [[ -n $helper_ld_path ]]; then
    LD_LIBRARY_PATH="$helper_ld_path" "$helper" "$@"
  else
    "$helper" "$@"
  fi
}

check_doctor_json() {
  local json_file=$1
  if command -v jq > /dev/null 2>&1; then
    jq -e '
      .event == "doctor"
      and (.tools.ffmpeg | type == "string" and length > 0)
      and (.tools.ffprobe | type == "string" and length > 0)
      and (.npu.worker_dir | type == "string" and length > 0)
    ' "$json_file" > /dev/null || { echo "invalid doctor JSON:"; cat "$json_file"; exit 1; }
    echo "doctor ok: $(jq -r '"ffmpeg=\(.tools.ffmpeg) ffprobe=\(.tools.ffprobe) npu_worker=\(.npu.worker_dir)"' "$json_file")"
  elif command -v python3 > /dev/null 2>&1; then
    python3 - "$json_file" <<'PY'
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
  else
    echo "error: install jq or python3 to validate digup doctor --json" >&2
    exit 1
  fi
}

mkdir -p "$work/files"
cp Tests/LlamaRuntimeTests/Reference/photo.jpg Tests/LlamaRuntimeTests/Reference/screen.png \
  Tests/LlamaRuntimeTests/Reference/speech.wav docs/logo.png "$work/files/"
cat > "$work/files/recipe.txt" <<'TEXT'
Lemon cake

Cream the butter and sugar, beat in three eggs, then fold in the flour, the zest of two lemons and a splash of milk.
Bake for forty minutes at 180 degrees and pour the lemon syrup over it while it is still warm.
TEXT

# Launches the app hidden with these arguments until the panel reports what it showed ($report), for at most $2 s.
launch() {
  local name=$1 seconds=$2 started status=0
  shift 2
  started=$(date +%s)
  timeout --kill-after=15 "$seconds" xvfb-run -a -s "-screen 0 1280x800x24" dbus-run-session -- "$app" --index "$work/index" \
    --models "$models" --settings "$work/settings.json" "$@" --debug-quit > "$work/$name.out" 2> "$work/$name.err" &
  child_pid=$!
  wait "$child_pid" || status=$?
  child_pid=
  echo "exit $status after $(( $(date +%s) - started )) s"
  report=$(grep '^{' "$work/$name.out" | tail -1 || true)
  if [[ $status != 0 || -z $report ]]; then
    echo "--- stdout"; tail -20 "$work/$name.out"
    echo "--- stderr"; tail -40 "$work/$name.err"
    echo "no report from the panel"
    exit 1
  fi
  echo "panel: $report"
}

echo "first launch: $app"
launch first 1800 --offer "$work/files" --hotkey "Ctrl+Alt+Shift+D" --debug-setup \
  --debug-query "how long to bake the cake"
if [[ $report != *'"recipe.txt"'* ]]; then
  echo "the panel didn't find recipe.txt"
  exit 1
fi
run_helper status --index "$work/index" | tee "$work/status.txt"
# Every file has its vector: the pictures (with the logo), the recording and the note.
grep -Eq '^vectors: 5 in 5 segments' "$work/status.txt" || { echo "not every file has a vector"; exit 1; }
run_helper doctor --json --index "$work/index" --models "$models" > "$work/doctor.json"
check_doctor_json "$work/doctor.json"

# The recording's preview starts WebKit's media player, on GStreamer (the AppImage's own, the system's for the .deb):
# without the plugins it asks for, WebKit's page dies and the panel stops answering. (The preview itself doesn't load:
# WebKit's player turns down the files' asset:// addresses.)
echo "second launch: the recording's preview"
launch second 300 --debug-query "speech"
if [[ $report != *'"selected":"speech.wav"'* || $report != *'"tag":"audio"'* ]]; then
  echo "the panel didn't show the recording"
  exit 1
fi
if grep -h "GStreamer element .* not found\|Failed to load plugin" "$work/second.out" "$work/second.err"; then
  echo "GStreamer is missing a plugin or a library"
  exit 1
fi
echo "ok"
