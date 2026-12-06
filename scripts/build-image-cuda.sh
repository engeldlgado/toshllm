#!/bin/sh
# Build the image engine (sd-cli) for CUDA devices on Intel Mac.
#
# The Metal engine is built by build-engines.sh (build_image_engine). This script adds
# the CUDA variant for Intel Macs running the TinyGPUCompat driver. It reuses the
# intel-mac-cuda-driver kit that sits next to this repo:
#
#   - fetch-cuda-headers.sh   the CUDA Toolkit headers the host compile needs
#   - cuda-shim/Makefile      libtinynv.a + libtinycudart.a + libtinycublas.a
#   - build-ggml-cuda.sh      ggml's CUDA backend: device code through nvcc in a Linux
#                             container (tinycc), host code through clang --cuda-host-only
#   - build-backend-reg.sh    the registry object compiled with GGML_USE_CUDA
#   - link-null.sh            replays CMake's sd-cli link line with the archive, the
#                             shim libraries and LLVM's demangler inserted
#
# The result is a CPU+CUDA sd-cli (the kit's "null" configuration plus the shim):
# no nvcc and no CUDA install on the Mac itself.
#
# Usage:
#   CUDA_ARCH=sm_86 sh scripts/build-image-cuda.sh
#
# Environment:
#   MACUDA_DIR     kit's macuda/ directory
#                 (default: ../intel-mac-cuda-driver/macuda next to this repo)
#   TOOLCHAIN      the pinned toolchain directory
#                 (default: toolchain/ next to this repo)
#   LLVM_PREFIX    LLVM 20.1.7 root (default: $TOOLCHAIN/llvm)
#   CUDA_ARCH      sm_86 | sm_89 | sm_120a (default: sm_86, the validated RTX 3090 target)
#   SKIP_HEADERS=1 SKIP_SD=1 SKIP_SHIM=1 SKIP_CUDA=1 SKIP_LINK=1   skip a step
#
# A container runtime must be running for the header fetch and the device compile:
# Apple's `container` (brew install container) or Docker (docker context desktop-linux).
# Set CUDA_INCLUDE_SRC=<.../include> or TINYCC_HOST=user@linuxbox to source the
# headers/device compile elsewhere; see the kit's fetch-cuda-headers.sh and tinycc.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)

TOOLCHAIN=${TOOLCHAIN:-"$ROOT/../toolchain"}
LLVM_PREFIX=${LLVM_PREFIX:-$TOOLCHAIN/llvm}
MACUDA=${MACUDA_DIR:-$ROOT/../intel-mac-cuda-driver/macuda}
SHIM_SRC=$MACUDA/cuda-shim
SD=$ROOT/vendor/stable-diffusion.cpp
BUILD=$SD/build-cuda
CUDA_ARCH=${CUDA_ARCH:-sm_86}

# One archive, one shim directory, and one cubin set per card family — mirroring the
# kit's setup.sh so a second card's build never clobbers the first's.
case "$CUDA_ARCH" in
  sm_120a) SUF="" ; CUBIN_ARCH="" ;;                 # the tree's own default: Blackwell
  sm_86|sm_89) SUF="-$CUDA_ARCH"; CUBIN_ARCH=sm_86 ;; # Ampere/Ada run the sm_86 kernels
  sm_12[0-9]*) SUF="-$CUDA_ARCH"; CUBIN_ARCH=sm_120 ;;
  *) echo "build-image-cuda: CUDA_ARCH=$CUDA_ARCH: have sm_86, sm_89 and sm_120(a)" >&2; exit 2 ;;
esac

if [ ! -x "$LLVM_PREFIX/bin/clang" ] || [ ! -r "$LLVM_PREFIX/lib/libLLVMDemangle.a" ]; then
  echo "build-image-cuda: set LLVM_PREFIX to the Intel LLVM 20 toolchain (including libLLVMDemangle.a)" >&2
  exit 1
fi
if [ ! -f "$SHIM_SRC/Makefile" ]; then
  echo "build-image-cuda: no cuda-shim at $SHIM_SRC; set MACUDA_DIR to the driver kit's macuda/ directory" >&2
  exit 1
fi
# For Docker bind mounts, stage a space-free mirror of the kit's cuda-shim (plus the pinned
# cmake) and the LLVM toolchain, and rebuild the kit's native-demangle archive once
# (its ThinLTO bitcode breaks Apple's ld otherwise).
MIRROR=${BUILD_STAGE:-$HOME/Library/Developer/toshllm-image-cuda}
case "$MIRROR" in *" "*) echo "BUILD_STAGE must not contain spaces: $MIRROR" >&2; exit 1;; esac
CMAKE="$TOOLCHAIN/cmake/CMake.app/Contents/bin/cmake"
[ -x "$CMAKE" ] || { echo "build-image-cuda: no cmake at $CMAKE" >&2; exit 1; }
if [ "${SKIP_MIRROR:-}" != 1 ]; then
  rm -rf "$MIRROR" && mkdir -p "$MIRROR"
  rsync -a --exclude 'third_party' --exclude '.git' "$SHIM_SRC/" "$MIRROR/"
  # libtinynv/src/rm_proto.h includes "fw_proto.h" when it sits beside it (the standalone
  # staging layout the kit's tools/ use); without the copy it falls back to a repo path
  # that does not exist here and the shim step fails.
  cp "$MACUDA/fw_proto.h" "$MIRROR/libtinynv/src/fw_proto.h"
  # Trailing slash: copy the toolchain's CONTENTS into $MIRROR/llvm, not the directory itself,
  # otherwise LLVM_PREFIX/bin/clang resolves to $MIRROR/llvm/llvm/bin/clang and the build fails.
  rsync -a --exclude '.git' "$LLVM_PREFIX/" "$MIRROR/llvm/"
fi
# The sd tree's ggml also has to live at a space-free path for the device compile.
GGML_MIRROR=$MIRROR/ggml
if [ "${SKIP_MIRROR:-}" != 1 ]; then
  rm -rf "$GGML_MIRROR" && mkdir -p "$GGML_MIRROR"
  rsync -a "$SD/ggml/" "$GGML_MIRROR/"
fi
SHIM_SRC=$MIRROR
LLVM_PREFIX=$MIRROR/llvm
D=$MIRROR/native-demangle
if [ ! -f "$D/libLLVMDemangle.a" ]; then
  rm -rf "$D" && mkdir -p "$D/o"
  ( cd "$D/o" && ar x "$LLVM_PREFIX/lib/libLLVMDemangle.a" &&
    for f in *.o; do "$LLVM_PREFIX/bin/clang" -c -O2 -x ir "$f" -o "n_$f" 2>/dev/null; done &&
    ar rcs ../libLLVMDemangle.a n_*.o )
fi

if [ -z "${SKIP_HEADERS:-}" ]; then
  echo "=== headers"
  # Name the runtime explicitly: container-runtime.sh falls back to `docker`, and this
  # machine's docker context is desktop-linux with a daemon that must be running.
  if command -v container >/dev/null 2>&1; then
    CONTAINER_RUNTIME=container sh "$SHIM_SRC/build/fetch-cuda-headers.sh"
  else
    CONTAINER_RUNTIME=docker sh "$SHIM_SRC/build/fetch-cuda-headers.sh"
  fi
fi

if [ -z "${SKIP_SD:-}" ]; then
  echo "=== sd (CPU-null configuration of the patched tree)"
  # The same flags the kit's setup.sh `sd` step uses, with the pinned toolchain's clang
  # and GGML_NATIVE=OFF so the objects do not bake in this machine's ISA.
  "$CMAKE" -S "$SD" -B "$BUILD" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_COMPILER="$LLVM_PREFIX/bin/clang" \
    -DCMAKE_CXX_COMPILER="$LLVM_PREFIX/bin/clang++" \
    -DSD_BUILD_SHARED_LIBS=OFF \
    -DGGML_METAL=ON \
    -DGGML_NATIVE=OFF \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0
  "$CMAKE" --build "$BUILD" --target sd-cli -- -j"$(sysctl -n hw.ncpu)"
fi

if [ -z "${SKIP_SHIM:-}" ]; then
  echo "=== shim"
  ( cd "$SHIM_SRC" && LLVM_PREFIX="$LLVM_PREFIX" make -s -j"$(sysctl -n hw.ncpu)" "BUILD=build/shim$SUF" \
      ${CUBIN_ARCH:+CUBIN_ARCH=$CUBIN_ARCH} )
fi

if [ -z "${SKIP_CUDA:-}" ]; then
  echo "=== cuda (device code through nvcc in a container; needs the runtime running)"
  # The archive is built from THIS tree's ggml, so it links consistently with the
  # libggml.a sd-cli was built against.
  # The kit's scripts default to $R/cuda-shim/build/... for tinycc, cc-one.sh and the obj/log
  # dirs. R = EGPU_ROOT is therefore the MIRROR's parent (one level up), not the shim tree
  # itself, so those paths resolve to $MIRROR/cuda-shim/build/... while the staged sources
  # (cuda-13 headers, ggml) stay at the mirror root where tinycc reads them from.
  # The kit's scripts want $R/cuda-shim/build/{tinycc,cc-one.sh,sdk.sh,...} to exist, so stage
  # the cuda-shim tree at $MIRROR/cuda-shim as well; EGPU_ROOT points there and the obj/log
  # dirs land inside it (build-ggml-cuda.sh reads TINYCC_GGML_MAC for the source tree).
  rm -rf "$MIRROR/cuda-shim" && mkdir -p "$MIRROR/cuda-shim"
  # the kit's scripts live in cuda-shim/build/ (tinycc, cc-one.sh, sdk.sh) and are REQUIRED
  # there by build-ggml-cuda.sh's $R/cuda-shim/build/... paths, so `build` is copied; only
  # the generated obj-*/logs-*/archive dirs are excluded.
  rsync -a --exclude 'third_party' --exclude '.git' \
    --exclude 'obj-*' --exclude 'logs-*' --exclude 'libggml-cuda*.a' \
    "$MACUDA/cuda-shim/" "$MIRROR/cuda-shim/"
  # tinycc resolves its CUDA headers and the nvcc-version stamp from $R/cuda-shim/cuda-13;
  # the fetched headers live at the mirror root, so link them into the nested tree.
  rm -rf "$MIRROR/cuda-shim/cuda-13" "$MIRROR/cuda-shim/cuda-12.8" "$MIRROR/cuda-shim/cuda-13.0"
  ln -sfn ../cuda-13 "$MIRROR/cuda-shim/cuda-13"
  ln -sfn cuda-13 "$MIRROR/cuda-shim/cuda-12.8"
  ln -sfn cuda-13 "$MIRROR/cuda-shim/cuda-13.0"
  ARCH="$CUDA_ARCH" LLVM_PREFIX="$LLVM_PREFIX" TINYCC_GGML_MAC="$GGML_MIRROR" JOBS="$(sysctl -n hw.ncpu)" \
    EGPU_ROOT="$MIRROR" \
    sh "$SHIM_SRC/build/build-ggml-cuda.sh"
  L="$BUILD" GGML_BUILD="$MIRROR/cuda-shim/build" \
    sh "$SHIM_SRC/build/build-backend-reg.sh" cuda-metal
fi

if [ -z "${SKIP_LINK:-}" ]; then
  echo "=== link"
  # build-ggml-cuda.sh archives into $R/cuda-shim/build (R=EGPU_ROOT=$MIRROR), not the shim
  # root the link step used to look at.
  GA="$MIRROR/cuda-shim/build/libggml-cuda.$CUDA_ARCH.a"
  [ -f "$GA" ] || { echo "no $GA: run the cuda step (or SKIP_CUDA=0)" >&2; exit 1; }
  L="$BUILD" \
  GGML_ARCHIVE="$GA" \
  SHIM_DIR="$MIRROR/build/shim$SUF" \
  REG="$MIRROR/cuda-shim/build/ggml-backend-reg.cuda-metal.o" \
  DEMANGLE_LIB="$LLVM_PREFIX/lib/libLLVMDemangle.a" \
    sh "$SHIM_SRC/build/link-null.sh" examples/cli sd-cli "$BUILD/bin/sd-cli"
  echo "CUDA image engine ready at $BUILD/bin/sd-cli (arch: $CUDA_ARCH)"
  echo "the app looks for bin-image-mc/sd-cli (or legacy bin-image/sd-cli) or vendor/stable-diffusion.cpp/build-cuda/bin/sd-cli;"
  echo "copy it over the Metal sd-cli only on a machine with the TinyGPUCompat driver installed."
fi