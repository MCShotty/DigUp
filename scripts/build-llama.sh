#!/bin/bash
# Builds llama.cpp (MIT), the embedding runtime: the pinned build tag plus scripts/llama.cpp-no-logits.patch, as static
# libraries combined into Vendor/llama/lib/libllamacpp.a, with the headers in Vendor/llama/include (all out of git).
# Metal shaders are embedded and compiled on first use, so no Metal toolchain is needed. CMake comes from PATH, or from
# a venv in Vendor/ (needs uv). Does nothing when that build is already there; build.sh runs it every time.
# On Linux and Windows it builds shared libraries instead, with ggml's backends as modules loaded at run
# time (GGML_BACKEND_DL): the CPU variants always, Vulkan when its SDK (glslc) is found, else CUDA when nvcc is
# (CUDACXX, or on PATH; CUDA_ARCHS picks the GPU architectures, default native; set LLAMA_FLAVOR=cuda|vulkan|cpu to
# override). LLAMA_SOURCE / LLAMA_BUILD point at an existing clone and build folder. On Windows it runs in Git for
# Windows' bash inside the MSVC environment (vcvars64) and leaves DLLs with their import libraries.
set -euo pipefail
SCRIPT=$(realpath "$0" 2>/dev/null || (cd "$(dirname "$0")" && printf '%s/%s' "$PWD" "$(basename "$0")"))
cd "$(dirname "$0")/.."
TAG=b11461   # the first tags with EmbeddingGemma 2 (text + vision + audio) are b11452+
COMMIT=4d756bc72bf00a4aacf410ae15a2d315f3db400d   # TAG's commit: a tag can be moved, a commit can't
# A new TAG ships only if `swift test` passes: ReferenceVectorTests checks it makes the same vectors, so every index is
# kept. If it fails, keep this TAG, or bump LlamaEmbedder.vectorVersion and write the reference vectors again
# (DIGUP_WRITE_REFERENCE=1 swift test --filter ReferenceVectorTests): every index then embeds again.
PATCH=scripts/llama.cpp-no-logits.patch
SOURCE="${LLAMA_SOURCE:-Vendor/llama.cpp}"
BUILD="${LLAMA_BUILD:-Vendor/llama-build}"
OUT=Vendor/llama
OS=$(uname -s)
IS_WINDOWS=0
if [[ $OS == MINGW* || $OS == MSYS* ]]; then
  IS_WINDOWS=1
fi
if [[ $OS == Darwin ]]; then
  FLAVOR=metal
elif [[ -n "${LLAMA_FLAVOR:-}" ]]; then
  case "$LLAMA_FLAVOR" in
    vulkan|cuda|cpu) FLAVOR="$LLAMA_FLAVOR" ;;
    *) echo "unknown LLAMA_FLAVOR: $LLAMA_FLAVOR (expected vulkan, cuda, or cpu)" >&2; exit 2 ;;
  esac
elif command -v glslc > /dev/null; then
  FLAVOR=vulkan
elif command -v "${CUDACXX:-nvcc}" > /dev/null; then
  FLAVOR=cuda
else
  FLAVOR=cpu
fi
hash12() {
  if command -v shasum > /dev/null 2>&1; then
    shasum -a 256 "$1" | cut -c1-12
  else
    sha256sum "$1" | cut -c1-12
  fi
}
CUDA_STAMP=
if [[ $FLAVOR == cuda ]]; then
  CUDA_STAMP=" cuda-archs=${CUDA_ARCHS:-native}"
fi
STAMP="$TAG $(hash12 "$PATCH") $(hash12 "$SCRIPT") $(uname -s)-$(uname -m) $FLAVOR$CUDA_STAMP"
if [[ ( -f "$OUT/lib/libllamacpp.a" || -f "$OUT/lib/libllama.so" || -f "$OUT/lib/llama.dll" ) \
      && -f "$OUT/licenses/LICENSE" \
      && "$(cat "$OUT/BUILD" 2>/dev/null)" == "$STAMP" ]]; then
  exit 0
fi
if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app ]]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

if [[ ! -d "$SOURCE" ]]; then
  # Line endings as they are (Git for Windows would turn them into CRLF, and the patch wouldn't apply).
  git -c advice.detachedHead=false -c core.autocrlf=false clone --quiet --depth 1 --branch "$TAG" \
    https://github.com/ggml-org/llama.cpp "$SOURCE"
elif [[ "$(git -C "$SOURCE" describe --tags --exact-match 2>/dev/null)" != "$TAG" ]]; then
  git -C "$SOURCE" fetch --quiet --depth 1 origin tag "$TAG"
  git -C "$SOURCE" checkout --quiet --force "$TAG"   # --force also drops the old patch
fi
if [[ "$(git -C "$SOURCE" rev-parse HEAD)" != "$COMMIT" ]]; then
  echo "llama.cpp's $TAG isn't commit $COMMIT here: not building it" >&2
  exit 1
fi
# Without the patch, every input token costs 1 MiB of logits that an embedding model never produces (262k vocabulary).
# Its path is absolute: git -C reads a relative one from the source folder, which LLAMA_SOURCE can put anywhere.
if [[ -z "${LLAMA_SOURCE:-}" ]]; then
  # Reset our managed clone so editing the patch without bumping TAG never fails or leaves stale hunks behind.
  git -C "$SOURCE" checkout --quiet --force "$TAG"
fi
if git -C "$SOURCE" apply --check "$PWD/$PATCH" 2>/dev/null; then
  git -C "$SOURCE" apply "$PWD/$PATCH"
elif ! git -C "$SOURCE" apply --reverse --check "$PWD/$PATCH" 2>/dev/null; then
  echo "$PATCH doesn't apply to $SOURCE, and isn't applied already: not building it" >&2
  exit 1
fi

if ! command -v cmake > /dev/null; then
  if [[ $IS_WINDOWS -eq 1 ]]; then
    CMAKE_VENV_BIN="Vendor/cmake-venv/Scripts"
    CMAKE_BIN="$CMAKE_VENV_BIN/cmake.exe"
    VENV_PY="$CMAKE_VENV_BIN/python.exe"
  else
    CMAKE_VENV_BIN="Vendor/cmake-venv/bin"
    CMAKE_BIN="$CMAKE_VENV_BIN/cmake"
    VENV_PY="$CMAKE_VENV_BIN/python"
  fi
  if [[ ! -x "$CMAKE_BIN" ]]; then
    uv venv --quiet Vendor/cmake-venv --python 3.12
    uv pip install --quiet --python "$VENV_PY" cmake==4.4.4 ninja==1.13.2
  fi
  export PATH="$PWD/$CMAKE_VENV_BIN:$PATH"
fi

# Wipe build directory and staged outputs on stamp mismatch so stale CMakeCache.txt / libs / headers never leak across flavors.
rm -rf "$BUILD" "$OUT/lib" "$OUT/include" "$OUT/licenses"

if [[ $OS == Darwin ]]; then
  GENERATOR=$(command -v ninja > /dev/null && echo Ninja || echo "Unix Makefiles")
  # Only the libraries: no tools, no server, nothing downloaded at build time.
  cmake -S "$SOURCE" -B "$BUILD" -G "$GENERATOR" -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
    -DBUILD_SHARED_LIBS=OFF -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON -DGGML_NATIVE=OFF -DLLAMA_BUILD_MTMD=ON \
    -DLLAMA_BUILD_COMMON=OFF -DLLAMA_BUILD_TOOLS=OFF -DLLAMA_BUILD_SERVER=OFF -DLLAMA_BUILD_EXAMPLES=OFF \
    -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_APP=OFF -DLLAMA_BUILD_UI=OFF -DLLAMA_OPENSSL=OFF > /dev/null
  cmake --build "$BUILD" --config Release -j "$(sysctl -n hw.ncpu)" --target llama mtmd > /dev/null

  B="$BUILD"
  mkdir -p "$OUT/lib" "$OUT/include"
  xcrun libtool -static -no_warning_for_no_symbols -o "$OUT/lib/libllamacpp.a" \
    "$B/src/libllama.a" "$B/tools/mtmd/libmtmd.a" "$B/ggml/src/libggml.a" "$B/ggml/src/libggml-base.a" \
    "$B/ggml/src/libggml-cpu.a" "$B/ggml/src/ggml-metal/libggml-metal.a" "$B/ggml/src/ggml-blas/libggml-blas.a" \
    "$B/vendor/hash/libvendor-hash.a"
else
  COMPILERS=()
  if [[ $IS_WINDOWS -eq 1 ]]; then
    GENERATOR=$(command -v ninja > /dev/null && echo Ninja || echo "NMake Makefiles")
    export CC=cl CXX=cl   # MSVC, not whatever else bash finds first
  else
    GENERATOR=$(command -v ninja > /dev/null && echo Ninja || echo "Unix Makefiles")
    if [[ $(uname -m) == aarch64 && -z "${CC:-}" ]]; then
      # The arm64 CPU variants go up to armv9.2 with SME (-march=...+sme), which GCC before 14 doesn't know (Ubuntu
      # 24.04's is 13): the first C compiler here that takes it, with its C++ one. Named to CMake, so a build folder
      # set up with another compiler is set up again.
      for pair in cc:c++ gcc-14:g++-14 gcc-15:g++-15 clang:clang++; do
        if command -v "${pair%%:*}" > /dev/null && command -v "${pair##*:}" > /dev/null \
          && echo 'int main(void) { return 0; }' | "${pair%%:*}" -x c -march=armv9.2-a+sme -c -o /dev/null - 2>/dev/null; then
          export CC=${pair%%:*} CXX=${pair##*:}
          COMPILERS=("-DCMAKE_C_COMPILER=$CC" "-DCMAKE_CXX_COMPILER=$CXX")
          break
        fi
      done
      if [[ -z "${CC:-}" ]]; then
        echo "llama.cpp's arm64 CPU variants need GCC 14 or Clang (armv9.2's SME): install gcc-14 or clang, or set CC and CXX" >&2
        exit 1
      fi
    fi
  fi
  GPU=(-DGGML_CUDA=OFF -DGGML_VULKAN=OFF)
  case $FLAVOR in
    cuda) GPU=(-DGGML_CUDA=ON -DGGML_VULKAN=OFF "-DCMAKE_CUDA_ARCHITECTURES=${CUDA_ARCHS:-native}") ;;
    vulkan) GPU=(-DGGML_CUDA=OFF -DGGML_VULKAN=ON) ;;
  esac
  # Shared libraries, the backends as modules (every CPU variant, so one build fits any x86-64 or arm64 machine).
  cmake -S "$SOURCE" -B "$BUILD" -G "$GENERATOR" -DCMAKE_BUILD_TYPE=Release "${COMPILERS[@]}" \
    -DBUILD_SHARED_LIBS=ON -DGGML_BACKEND_DL=ON -DGGML_CPU_ALL_VARIANTS=ON -DGGML_NATIVE=OFF "${GPU[@]}" \
    -DLLAMA_BUILD_MTMD=ON -DLLAMA_BUILD_COMMON=OFF -DLLAMA_BUILD_TOOLS=OFF -DLLAMA_BUILD_SERVER=OFF \
    -DLLAMA_BUILD_EXAMPLES=OFF -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_APP=OFF -DLLAMA_BUILD_UI=OFF -DLLAMA_OPENSSL=OFF \
    -DLLAMA_CURL=OFF > /dev/null
  cmake --build "$BUILD" --config Release -j "$(nproc)" > /dev/null
  mkdir -p "$OUT/lib" "$OUT/include"
  if [[ $IS_WINDOWS -eq 1 ]]; then
    # The DLLs (the backends among them), and the import libraries the helper links against.
    cp "$BUILD"/bin/*.dll "$OUT/lib/"
    find "$BUILD" \( -name llama.lib -o -name mtmd.lib -o -name ggml.lib -o -name ggml-base.lib \) \
      -exec cp {} "$OUT/lib/" \;
  else
    # The libraries with their versioned names (the SONAMEs the helper links against) and the symlinks to them.
    cp -a "$BUILD"/bin/*.so* "$OUT/lib/"
  fi
fi
cp "$SOURCE/include/llama.h" "$SOURCE"/ggml/include/*.h "$SOURCE/tools/mtmd/mtmd.h" "$SOURCE/tools/mtmd/mtmd-helper.h" \
  "$OUT/include/"
mkdir -p "$OUT/licenses"
cp "$SOURCE/LICENSE" "$OUT/licenses/LICENSE"
if [[ -d "$SOURCE/licenses" ]]; then
  for lic in "$SOURCE/licenses/"*; do
    [[ -f "$lic" ]] && cp "$lic" "$OUT/licenses/"
  done
fi
# The build, for logs and `digup status` (indexes record LlamaEmbedder.vectorVersion, not this). SwiftPM doesn't see a
# changed header, so the Swift file that reads it is touched.
printf '// Written by scripts/build-llama.sh.\n#define LLAMA_BUILD_TAG "%s"\n' "$TAG" > "$OUT/include/llama-build.h"
touch Sources/LlamaRuntime/LlamaEmbedder.swift
echo "$STAMP" > "$OUT/BUILD"
echo "Built llama.cpp $TAG (patched, $FLAVOR${CC:+, $CC}) into $OUT"
