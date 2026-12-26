#!/bin/bash
# Sets up DigUp's Intel NPU embedding worker (EmbeddingGemma 2 via OpenVINO) on Linux or Windows (Git Bash).
# Without --stage, installs dependencies into worker/intel-npu/.venv using `uv` (or `python3 -m venv` + pip).
# With --stage DIR, stages a self-contained, relocatable `npu-worker/` directory (flattened standalone CPython 3.12 in
# DIR/python with packages installed directly into its site-packages — no .venv or pyvenv.cfg) for packaging.
#
# Usage:
#   scripts/setup-intel-npu.sh [--stage DIR] [--no-probe]
set -euo pipefail
CALLER_PWD="$PWD"
SCRIPT_PATH="$0"
STAGE=""
PROBE=1
while [[ $# -gt 0 ]]; do
  case "$1" in
    --stage) STAGE="${2:?--stage needs a directory}"; shift 2 ;;
    --no-probe) PROBE=0; shift ;;
    -h|--help)
      sed -n '2,8p' "$SCRIPT_PATH" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

OS=$(uname -s)
IS_WINDOWS=0
if [[ $OS == MINGW* || $OS == MSYS* ]]; then
  IS_WINDOWS=1
fi

if [[ -n $STAGE ]]; then
  if [[ $IS_WINDOWS -eq 1 ]]; then
    STAGE=$(cygpath -u "$STAGE")
  fi
  if [[ "$STAGE" != /* ]]; then
    STAGE="${CALLER_PWD%/}/$STAGE"
  fi
fi

cd "$(dirname "$SCRIPT_PATH")/.."

WORKER_DIR="$PWD/worker/intel-npu"
VENV="$WORKER_DIR/.venv"

native_path() {
  if [[ $IS_WINDOWS -eq 1 ]]; then
    cygpath -m "$1"
  else
    printf '%s\n' "$1"
  fi
}

PYPROJECT="$WORKER_DIR/pyproject.toml"
PYPROJECT_NATIVE=$(native_path "$PYPROJECT")

# Avoid interference from any active virtual environment or conflicting uv preference vars.
unset VIRTUAL_ENV CONDA_PREFIX UV_PYTHON_PREFERENCE UV_NO_MANAGED_PYTHON

if [[ -n $STAGE ]]; then
  if ! command -v uv > /dev/null 2>&1; then
    echo "error: --stage requires uv (https://docs.astral.sh/uv/) to bundle a standalone, relocatable Python 3.12 runtime" >&2
    exit 1
  fi
  export UV_SYSTEM_CERTS=true
  export UV_NATIVE_TLS=true
  export UV_LINK_MODE=copy
  export UV_PYTHON_DOWNLOADS=automatic
  # Enforce uv-managed standalone CPython (equivalent to --python-preference only-managed in uv 0.13+).
  export UV_MANAGED_PYTHON=1

  TMP_PY=$(mktemp -d)
  trap 'rm -rf "$TMP_PY"' EXIT
  TMP_PY_NATIVE=$(native_path "$TMP_PY")

  echo "Staging self-contained Intel NPU worker into $STAGE..."
  UV_PYTHON_INSTALL_DIR="$TMP_PY_NATIVE" uv python install --no-bin --no-registry --managed-python 3.12
  MANAGED_PY=$(UV_PYTHON_INSTALL_DIR="$TMP_PY_NATIVE" uv python find --no-project --managed-python --no-python-downloads 3.12 | tr -d '\r')
  if [[ $IS_WINDOWS -eq 1 ]]; then
    MANAGED_PY=$(cygpath -u "$MANAGED_PY")
  fi
  PY_HOME=$("$MANAGED_PY" -c 'import os, sys; print(os.path.realpath(sys.base_prefix))' | tr -d '\r')
  if [[ $IS_WINDOWS -eq 1 ]]; then
    PY_HOME=$(cygpath -u "$PY_HOME")
  fi

  rm -rf "$STAGE"
  mkdir -p "$STAGE"
  cp "$WORKER_DIR/digup_npu_worker.py" "$PYPROJECT" "$STAGE/"
  # Flatten standalone CPython directly into $STAGE/python (matches IntelNPU.pythonExecutable: python/python.exe or python/bin/python3).
  cp -a "$PY_HOME" "$STAGE/python"

  if [[ $IS_WINDOWS -eq 1 ]]; then
    STAGE_PYTHON="$STAGE/python/python.exe"
  else
    STAGE_PYTHON="$STAGE/python/bin/python3"
  fi
  if [[ ! -x "$STAGE_PYTHON" ]]; then
    echo "error: staged standalone Python executable not found at $STAGE_PYTHON" >&2
    exit 1
  fi

  uv pip install --python "$(native_path "$STAGE_PYTHON")" --break-system-packages --link-mode copy --only-binary :all: -r "$PYPROJECT_NATIVE"

  # Prune build headers, static archives, stdlib test/GUI modules, and bytecode caches to shrink the bundled runtime.
  rm -rf "$STAGE/python/include"
  if [[ $IS_WINDOWS -eq 1 ]]; then
    for sub in test idlelib tkinter ensurepip; do
      rm -rf "$STAGE/python/Lib/$sub"
    done
  else
    for py_lib in "$STAGE/python"/lib/python3.*; do
      [[ -d "$py_lib" ]] || continue
      for sub in test idlelib tkinter ensurepip; do
        rm -rf "$py_lib/$sub"
      done
    done
  fi
  find "$STAGE/python" -type d -name '__pycache__' -prune -exec rm -rf {} +
  find "$STAGE/python" -type f \( -name '*.pyc' -o -name '*.a' \) -delete
  if [[ $IS_WINDOWS -eq 0 && -d "$STAGE/python/bin" ]]; then
    "$STAGE_PYTHON" -I -B - "$STAGE/python/bin" <<'PY'
import os, sys
bin_dir = sys.argv[1]
for name in os.listdir(bin_dir):
    path = os.path.join(bin_dir, name)
    if os.path.islink(path) or not os.path.isfile(path):
        continue
    with open(path, "rb") as f:
        head = f.read(512)
    if not head.startswith(b"#!"):
        continue
    nl = head.find(b"\n")
    if nl < 0:
        continue
    shebang = head[:nl]
    if b"python" in shebang.lower() and shebang != b"#!/usr/bin/env python3":
        with open(path, "rb") as f:
            data = f.read()
        with open(path, "wb") as f:
            f.write(b"#!/usr/bin/env python3" + data[nl:])
PY
  fi

  # Verify the staged bundle is genuinely relocatable (no pyvenv.cfg, no absolute symlinks, isolated -I imports work).
  if find "$STAGE" -name 'pyvenv.cfg' | grep -q .; then
    echo "error: staged NPU worker unexpectedly contains pyvenv.cfg" >&2
    exit 1
  fi
  if [[ $IS_WINDOWS -eq 0 ]]; then
    ABS_LINKS=$(find "$STAGE/python" -type l -lname '/*' || true)
    if [[ -n $ABS_LINKS ]]; then
      echo "error: staged NPU worker contains non-relocatable absolute symlinks:" >&2
      echo "$ABS_LINKS" >&2
      exit 1
    fi
  fi
  "$STAGE_PYTHON" -I -B -c "import openvino, tokenizers, numpy, PIL.Image; openvino.Core()"

  if [[ $PROBE -eq 1 ]]; then
    echo "Probing Intel NPU availability:"
    "$STAGE_PYTHON" -I -B "$(native_path "$STAGE/digup_npu_worker.py")" --probe || true
  fi
  echo "Done staging Intel NPU worker in $STAGE."
  exit 0
fi

if [[ $IS_WINDOWS -eq 1 ]]; then
  PYTHON="$VENV/Scripts/python.exe"
else
  PYTHON="$VENV/bin/python"
fi

echo "Setting up Intel NPU worker in $VENV..."
if command -v uv > /dev/null 2>&1; then
  export UV_SYSTEM_CERTS=true
  export UV_NATIVE_TLS=true
  export UV_LINK_MODE=copy
  export UV_PYTHON_DOWNLOADS=automatic
  export UV_MANAGED_PYTHON=1
  uv venv --no-project --python 3.12 --managed-python --clear "$(native_path "$VENV")"
  uv pip install --python "$(native_path "$PYTHON")" --only-binary :all: -r "$PYPROJECT_NATIVE"
else
  PY_SYS=""
  for candidate in python3 python; do
    if command -v "$candidate" > /dev/null 2>&1 \
      && "$candidate" -c 'import sys; sys.exit(0 if (3,11) <= sys.version_info < (3,14) else 1)' > /dev/null 2>&1; then
      PY_SYS=$(command -v "$candidate")
      break
    fi
  done
  if [[ -z $PY_SYS ]]; then
    echo "error: install uv (https://docs.astral.sh/uv/) or Python 3.11-3.13 first" >&2
    exit 1
  fi
  "$PY_SYS" -m venv --clear "$(native_path "$VENV")"
  "$PYTHON" -m pip install --only-binary :all: --upgrade pip
  DEPS_RAW=$("$PYTHON" -c 'import sys, tomllib
with open(sys.argv[1], "rb") as f:
    for dep in tomllib.load(f)["project"]["dependencies"]:
        print(dep)' "$PYPROJECT_NATIVE" | tr -d '\r')
  PKGS=()
  while IFS= read -r dep; do
    [[ -n $dep ]] && PKGS+=("$dep")
  done <<< "$DEPS_RAW"
  if [[ ${#PKGS[@]} -eq 0 ]]; then
    echo "error: no [project].dependencies found in $PYPROJECT" >&2
    exit 1
  fi
  "$PYTHON" -m pip install --only-binary :all: "${PKGS[@]}"
fi

"$PYTHON" -I -B -c "import openvino, tokenizers, numpy, PIL.Image; openvino.Core()"

if [[ $PROBE -eq 1 ]]; then
  echo "Probing Intel NPU availability:"
  "$PYTHON" -I -B "$(native_path "$WORKER_DIR/digup_npu_worker.py")" --probe || true
fi
echo "Done. Run 'digup download-model --npu' and 'digup speed --model' to enable Intel NPU."
