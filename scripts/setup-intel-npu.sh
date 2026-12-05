#!/bin/bash
# Sets up DigUp's Intel NPU embedding worker (EmbeddingGemma 2 via LiteRT-LM + OpenVINO) on Linux or Windows
# (Git Bash). Installs dependencies into worker/intel-npu/.venv using `uv` (or `python3 -m venv` + pip) and
# optionally stages a self-contained `npu-worker/` directory for packaging.
#
# Usage:
#   scripts/setup-intel-npu.sh [--linux-sdk] [--stage DIR] [--no-probe]
set -euo pipefail
cd "$(dirname "$0")/.."

LINUX_SDK=0
STAGE=""
PROBE=1
while [[ $# -gt 0 ]]; do
  case "$1" in
    --linux-sdk) LINUX_SDK=1; shift ;;
    --stage) STAGE="${2:?--stage needs a directory}"; shift 2 ;;
    --no-probe) PROBE=0; shift ;;
    -h|--help)
      sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

WORKER_DIR="$PWD/worker/intel-npu"
VENV="$WORKER_DIR/.venv"
OS=$(uname -s)

if [[ $OS == MINGW* || $OS == MSYS* ]]; then
  PYTHON="$VENV/Scripts/python.exe"
else
  PYTHON="$VENV/bin/python"
fi

echo "Setting up Intel NPU worker in $VENV..."
if command -v uv > /dev/null 2>&1; then
  if [[ -n $STAGE ]]; then
    export UV_PYTHON_INSTALL_DIR="$WORKER_DIR/python"
    export UV_PYTHON_DOWNLOADS=automatic
  fi
  uv venv --python 3.12 ${STAGE:+--relocatable} "$VENV"
  PKGS=(
    "litert-lm-api>=0.20.1"
    "openvino>=2026.5.0"
    "numpy>=2.0"
    "pillow>=10.0"
    "huggingface-hub>=0.25"
  )
  if [[ $OS == Linux ]]; then
    if [[ $LINUX_SDK -eq 1 ]]; then
      PKGS+=("ai-edge-litert[npu-intel]>=2.4.1")
    else
      PKGS+=("ai-edge-litert>=2.4.1")
    fi
  fi
  uv pip install --python "$PYTHON" "${PKGS[@]}"
else
  PY_SYS=$(command -v python3 || command -v python || true)
  if [[ -z $PY_SYS ]]; then
    echo "error: install uv (https://docs.astral.sh/uv/) or Python 3.11+ first" >&2
    exit 1
  fi
  "$PY_SYS" -m venv "$VENV"
  "$PYTHON" -m pip install --upgrade pip
  if [[ $OS == Linux ]]; then
    if [[ $LINUX_SDK -eq 1 ]]; then
      "$PYTHON" -m pip install "litert-lm-api>=0.20.1" "openvino>=2026.5.0" "numpy>=2.0" "pillow>=10.0" \
        "huggingface-hub>=0.25" "ai-edge-litert[npu-intel]>=2.4.1"
    else
      "$PYTHON" -m pip install "litert-lm-api>=0.20.1" "openvino>=2026.5.0" "numpy>=2.0" "pillow>=10.0" \
        "huggingface-hub>=0.25" "ai-edge-litert>=2.4.1"
    fi
  else
    "$PYTHON" -m pip install "litert-lm-api>=0.20.1" "openvino>=2026.5.0" "numpy>=2.0" "pillow>=10.0" \
      "huggingface-hub>=0.25"
  fi
fi

if [[ -n $STAGE ]]; then
  echo "Staging Intel NPU worker into $STAGE..."
  rm -rf "$STAGE"
  mkdir -p "$STAGE"
  cp "$WORKER_DIR/digup_npu_worker.py" "$WORKER_DIR/pyproject.toml" "$STAGE/"
  cp -a "$VENV" "$STAGE/.venv"
  if [[ -d "$WORKER_DIR/python" ]]; then
    cp -a "$WORKER_DIR/python" "$STAGE/python"
  fi
fi

if [[ $PROBE -eq 1 ]]; then
  echo "Probing Intel NPU availability:"
  "$PYTHON" -I "$WORKER_DIR/digup_npu_worker.py" --probe || true
fi
echo "Done. Run 'digup download-model --npu' and 'digup speed --model' to enable Intel NPU."
