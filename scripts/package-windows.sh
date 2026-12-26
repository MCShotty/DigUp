#!/bin/bash
# Builds DigUp's Windows installer: the Tauri shell (shell/) with DigUp's helper, llama.cpp, PDFium, the Swift and C++
# runtimes and ffmpeg in its helper folder, as an NSIS installer that installs for the current user (no admin prompt).
# Run it in Git for Windows' bash inside a Visual Studio developer environment, after scripts/fetch-vendor.sh,
# scripts/build-llama.sh and scripts/build-ffmpeg.sh (that one in MSYS2's MINGW64 shell). Needs Swift, Rust, Python and
# Node (for Tauri's CLI):
#   scripts/package-windows.sh      → shell/src-tauri/target/release/bundle/nsis/
set -euo pipefail
cd "$(dirname "$0")/.."
[[ -x Vendor/ffmpeg/bin/ffmpeg.exe ]] || { echo "no Vendor/ffmpeg/bin/ffmpeg.exe: run scripts/build-ffmpeg.sh in MSYS2" >&2; exit 1; }
[[ -x Vendor/ffmpeg/bin/ffprobe.exe ]] || { echo "no Vendor/ffmpeg/bin/ffprobe.exe: run scripts/build-ffmpeg.sh in MSYS2" >&2; exit 1; }
[[ -f Vendor/llama/lib/llama.dll ]] || { echo "no Vendor/llama/lib/llama.dll: run scripts/build-llama.sh first" >&2; exit 1; }
[[ -f Vendor/pdfium/bin/pdfium.dll ]] || { echo "no Vendor/pdfium/bin/pdfium.dll: run scripts/fetch-vendor.sh first" >&2; exit 1; }
TAURI_CLI=2.12.2

swift build -c release --product digup
bin_dir=$(swift build -c release --show-bin-path | tr -d '\r')
bin_dir=$(cygpath -u "$bin_dir")
[[ -f "$bin_dir/digup.exe" ]] || { echo "no $bin_dir/digup.exe after swift build" >&2; exit 1; }

# What the installer puts beside DigUp.exe, in helper\ ("DigUp.exe" and "digup.exe" can't share a folder): the helper
# finds the DLLs, llama.cpp's backends and ffmpeg in its own folder. The C++ runtime goes with them, so nothing needs
# installing first; the shell itself links its C runtime statically (.cargo/config.toml).
swift_bin=$(dirname "$(command -v swift)")
swift_tc_dir=$(basename "$(cd "$swift_bin/../.." && pwd)")
swift_tc_ver=${swift_tc_dir%%+*}
swift_root=$(cd "$swift_bin/../../../.." && pwd)   # …/Swift from …/Swift/Toolchains/*/usr/bin
swift_cli_ver=$(swift --version 2>/dev/null | sed -nE 's/.*Swift version ([0-9]+(\.[0-9]+)+).*/\1/p' | head -1 || true)
swift_runtime=
for candidate in "$swift_tc_dir" "$swift_tc_ver" "$swift_cli_ver"; do
  if [[ -n "$candidate" && -d "$swift_root/Runtimes/$candidate/usr/bin" ]]; then
    swift_runtime="$swift_root/Runtimes/$candidate/usr/bin"
    break
  fi
done
if [[ -z "$swift_runtime" ]]; then
  shopt -s nullglob
  runtimes=("$swift_root"/Runtimes/*/usr/bin)
  shopt -u nullglob
  if (( ${#runtimes[@]} > 0 )); then
    swift_runtime=$(printf '%s\n' "${runtimes[@]}" | sort -V | tail -1)
  fi
fi
if [[ -z "$swift_runtime" || ! -d "$swift_runtime" ]]; then
  echo "no Swift runtime found under $swift_root/Runtimes" >&2
  exit 1
fi

: "${VCToolsRedistDir:?run inside a Visual Studio x64 developer environment (VCToolsRedistDir is unset)}"
vc_redist_dir=$(cygpath -u "$VCToolsRedistDir")
vc_redist_dir=${vc_redist_dir%/}
shopt -s nullglob
crts=("$vc_redist_dir"/x64/Microsoft.VC*.CRT)
shopt -u nullglob
crt=
if (( ${#crts[@]} > 0 )); then
  crt=$(printf '%s\n' "${crts[@]}" | sort -V | tail -1)
fi
if [[ -z "$crt" || ! -d "$crt" ]]; then
  echo "no Microsoft.VC*.CRT folder found under $vc_redist_dir/x64" >&2
  exit 1
fi

helper=shell/src-tauri/helper
rm -rf "$helper"
mkdir -p "$helper"
cp "$bin_dir/digup.exe" Vendor/llama/lib/*.dll Vendor/pdfium/bin/pdfium.dll "$helper/"
cp "$swift_runtime"/*.dll "$helper/"
cp "$crt"/*.dll "$helper/"   # over the Swift runtime's copies of the same: the newer C++ runtime
cp Vendor/ffmpeg/bin/ffmpeg.exe Vendor/ffmpeg/bin/ffprobe.exe "$helper/"   # the small static build, no DLLs
# Intel NPU worker (OpenVINO): always ship the worker script; bundle a standalone Python runtime when DIGUP_BUNDLE_NPU=1.
mkdir -p "$helper/npu-worker"
cp worker/intel-npu/digup_npu_worker.py worker/intel-npu/pyproject.toml "$helper/npu-worker/"
if [[ "${DIGUP_BUNDLE_NPU:-0}" == "1" ]]; then
  scripts/setup-intel-npu.sh --no-probe --stage "$helper/npu-worker"
fi

# Prefer a preinstalled Tauri v2 CLI; otherwise invoke the pinned npm package.
tauri=(npx --yes "@tauri-apps/cli@$TAURI_CLI")
if tauri_ver=$(cargo tauri --version 2>/dev/null) && [[ $tauri_ver =~ (^|[[:space:]])2\. ]]; then
  tauri=(cargo tauri)
fi
# Python for JSON checks and license notices (python3 can be the Microsoft Store's stub).
python=python3
python3 -c '' 2> /dev/null || python=python
# With the release's signing key (TAURI_SIGNING_PRIVATE_KEY, and its password) the packages that update themselves are
# signed for in-app updates (a .sig beside each). Installed copies check those signatures with the public key in
# tauri.conf.json (plugins.updater.pubkey): a release built without it could never update.
signing=
if [[ -n "${TAURI_SIGNING_PRIVATE_KEY:-}" ]]; then
  if ! "$python" -c 'import json, sys; c = json.load(open(sys.argv[1], encoding="utf-8")); sys.exit(0 if str(c.get("plugins", {}).get("updater", {}).get("pubkey") or "").strip() else 1)' shell/src-tauri/tauri.conf.json; then
    echo "the signing key is set, but plugins.updater.pubkey in shell/src-tauri/tauri.conf.json is empty" >&2
    exit 1
  fi
  signing=',"createUpdaterArtifacts":true'
fi
# The license of everything the installer carries, installed beside the app.
"$python" scripts/notices.py windows shell/src-tauri/THIRD-PARTY-NOTICES.txt
# Installers of an earlier build (another version) would be taken for this one's.
rm -rf shell/src-tauri/target/release/bundle/nsis
# The helper folder goes in as the installer's resources here only: Tauri checks resources on every build.
resources='{"helper/":"helper/","THIRD-PARTY-NOTICES.txt":"THIRD-PARTY-NOTICES.txt"}'
(cd shell/src-tauri && "${tauri[@]}" build --bundles nsis \
  --config "{\"bundle\":{\"resources\":$resources$signing}}")
ls -la shell/src-tauri/target/release/bundle/nsis/
