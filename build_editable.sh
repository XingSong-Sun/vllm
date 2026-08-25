#!/usr/bin/env bash
# Build and install this vLLM checkout as an editable package into the
# system Python environment (non-isolated), using all CPU cores.
#
# Machine-specific assumptions (this box):
#   - NVIDIA H20 GPUs, CUDA 13.0 toolkit at /usr/local/cuda
#   - torch 2.13.0+cu130 already installed in the system environment
#   - Internet access to codeload.github.com and rsproxy.cn
#
# The script is idempotent: toolchains, mirrors and third-party sources are
# only downloaded once; re-runs reuse everything under .deps/.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT_DIR"

PYTHON_BIN="${PYTHON_BIN:-/usr/bin/python3.12}"
MAX_JOBS="${MAX_JOBS:-$(nproc)}"
DEPS_DIR="$ROOT_DIR/.deps"
TARBALLS="$DEPS_DIR/tarballs"
LOCAL="$DEPS_DIR/local"

RUSTUP_DIST_SERVER="${RUSTUP_DIST_SERVER:-https://rsproxy.cn}"
RUSTUP_UPDATE_ROOT="${RUSTUP_UPDATE_ROOT:-https://rsproxy.cn/rustup}"
export RUSTUP_DIST_SERVER RUSTUP_UPDATE_ROOT

log()  { printf '\033[1;32m[build]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[build]\033[0m %s\n' "$*" >&2; }

command -v uv >/dev/null || {
  echo "uv is required but not found on PATH" >&2
  exit 1
}

# ---------------------------------------------------------------------------
# 1. Rust toolchain (1.95, pinned by rust-toolchain.toml) + crates.io mirror
# ---------------------------------------------------------------------------
CARGO_BIN="$HOME/.cargo/bin"
if [ ! -x "$CARGO_BIN/cargo" ]; then
  log "installing rustup (mirror: ${RUSTUP_DIST_SERVER})"
  curl --proto '=https' --tlsv1.2 -sSf \
    "$RUSTUP_UPDATE_ROOT/rustup-init.sh" \
    | sh -s -- -y --profile minimal --default-toolchain 1.95 --no-modify-path
fi
export PATH="$CARGO_BIN:$PATH"

if ! "$CARGO_BIN/rustup" toolchain list 2>/dev/null | grep -q '^1\.95'; then
  log "installing Rust toolchain 1.95"
  "$CARGO_BIN/rustup" toolchain install 1.95 --profile minimal --no-self-update
fi

CARGO_HOME_DIR="${CARGO_HOME:-$HOME/.cargo}"
CARGO_CONFIG="$CARGO_HOME_DIR/config.toml"
if [ ! -f "$CARGO_CONFIG" ]; then
  log "writing cargo mirror config -> $CARGO_CONFIG"
  mkdir -p "$CARGO_HOME_DIR"
  cat > "$CARGO_CONFIG" <<'EOF'
[source.crates-io]
replace-with = "rsproxy-sparse"

[source.rsproxy-sparse]
registry = "sparse+https://rsproxy.cn/index/"

[registries.rsproxy]
index = "sparse+https://rsproxy.cn/index/"

[net]
git-fetch-with-cli = true
EOF
fi

# ---------------------------------------------------------------------------
# 2. Third-party CMake/CUDA sources (pinned by this checkout)
#
# GitHub full clones stall on this network, so we fetch exact-commit tarballs
# from codeload and inject the local directories via *_SRC_DIR env vars.
# Submodules (cutlass/fmt) are tarballs too, since gitlink content is not
# included in repository tarballs.
# ---------------------------------------------------------------------------
fetch_and_extract() {
  local url="$1" tarname="$2" dest="$3" key="$4"
  if [ -e "$dest/$key" ]; then
    return 0
  fi
  log "fetching $tarname"
  mkdir -p "$TARBALLS" "$(dirname "$dest")"
  curl -fsSL --retry 8 --retry-delay 3 --retry-all-errors -C - \
    -o "$TARBALLS/$tarname" "$url"
  local tmp
  tmp="$(mktemp -d "$LOCAL/.extract.XXXXXX")"
  tar xzf "$TARBALLS/$tarname" --strip-components=1 -C "$tmp"
  mkdir -p "$dest"
  cp -a "$tmp"/. "$dest"/
  rm -r "$tmp"
}

fetch_and_extract \
  https://codeload.github.com/triton-lang/triton/tar.gz/refs/tags/v3.5.1 \
  triton.tar.gz "$LOCAL/triton" python/triton_kernels/triton_kernels/__init__.py
fetch_and_extract \
  https://codeload.github.com/vllm-project/DeepGEMM/tar.gz/e21c821f39a2056d68067a466c64ddc942200106 \
  deepgemm.tar.gz "$LOCAL/DeepGEMM" csrc/python_api.cpp
fetch_and_extract \
  https://codeload.github.com/vllm-project/MSA/tar.gz/087c161814d4d9c735b46c21212a09e5f8eb92fa \
  msa.tar.gz "$LOCAL/MSA" python/fmha_sm100/__init__.py
fetch_and_extract \
  https://codeload.github.com/vllm-project/FlashMLA/tar.gz/a8f794d1251cbfd88a5011445dd5582289c727e4 \
  flashmla.tar.gz "$LOCAL/FlashMLA" csrc/api/api.cpp
fetch_and_extract \
  https://codeload.github.com/vllm-project/FlashKDA/tar.gz/a3e42bbbece3bb38f7c426b880315294a336e82f \
  flashkda.tar.gz "$LOCAL/FlashKDA" csrc/flash_kda.cpp
fetch_and_extract \
  https://codeload.github.com/IST-DASLab/qutlass/tar.gz/e74319e3405ce6d71965732880f5dc1f52371f64 \
  qutlass.tar.gz "$LOCAL/qutlass" qutlass/csrc/bindings.cpp
fetch_and_extract \
  https://codeload.github.com/vllm-project/tml-fa4/tar.gz/b206834606ed5b5f21f8eed6b0683f528ea9cf7d \
  tmlfa4.tar.gz "$LOCAL/tml-fa4" flash_attn/cute/__init__.py
fetch_and_extract \
  https://codeload.github.com/vllm-project/flash-attention/tar.gz/28e862d21806bc3580207aa0ad4e2759151e9827 \
  flash_attn.tar.gz "$LOCAL/flash-attention" CMakeLists.txt

fetch_and_extract \
  https://codeload.github.com/NVIDIA/cutlass/tar.gz/f3fde58372d33e9a5650ba7b80fc48b3b49d40c8 \
  cutlass_dg.tar.gz "$LOCAL/DeepGEMM/third-party/cutlass" include/cutlass/cutlass.h
fetch_and_extract \
  https://codeload.github.com/fmtlib/fmt/tar.gz/553ec11ec06fbe0beebfbb45f9dc3c9eabd83d28 \
  fmt_dg.tar.gz "$LOCAL/DeepGEMM/third-party/fmt" include/fmt/core.h
fetch_and_extract \
  https://codeload.github.com/NVIDIA/cutlass/tar.gz/147f5673d0c1c3dcf66f78d677fd647e4a020219 \
  cutlass_mla.tar.gz "$LOCAL/FlashMLA/csrc/cutlass" include/cutlass/cutlass.h
fetch_and_extract \
  https://codeload.github.com/NVIDIA/cutlass/tar.gz/5c149f52a436782210263fb2f19b354443a61c6a \
  cutlass_kda.tar.gz "$LOCAL/FlashKDA/cutlass" include/cutlass/cutlass.h
fetch_and_extract \
  https://codeload.github.com/NVIDIA/cutlass/tar.gz/62750a2b75c802660e4894434dc55e839f322277 \
  cutlass_fa.tar.gz "$LOCAL/flash-attention/csrc/cutlass" include/cutlass/cutlass.h
fetch_and_extract \
  https://codeload.github.com/NVIDIA/cutlass/tar.gz/b2ca083d2bb96c41d9b3c5a930637c641f6669bf \
  cutlass_qt.tar.gz "$LOCAL/qutlass/third_party/cutlass" include/cutlass/cutlass.h
fetch_and_extract \
  https://codeload.github.com/NVIDIA/cutlass/tar.gz/eb61c911471867a5fd2466bfd8f29306cea6ebf8 \
  cutlass_msa.tar.gz "$LOCAL/MSA/python/fmha_sm100/cutlass" include/cutlass/cutlass.h

# FlashKDA has no root CMakeLists.txt; FetchContent_MakeAvailable still calls
# add_subdirectory on the source dir, so provide an empty one.
if [ ! -f "$LOCAL/FlashKDA/CMakeLists.txt" ]; then
  : > "$LOCAL/FlashKDA/CMakeLists.txt"
fi

# ---------------------------------------------------------------------------
# 3. CUDA toolkit fixes
#
# The local CUDA 13 install lacks the unversioned libnvrtc dev symlink and
# several headers (nvrtc.h, cusparse.h, ...). The pip cu13 wheels ship all of
# them, so symlink the missing pieces into the toolkit include/lib dirs.
# ---------------------------------------------------------------------------
if command -v nvcc >/dev/null 2>&1; then
  CUDA_HOME="$(dirname "$(dirname "$(command -v nvcc)")")"
  if [ -e "$CUDA_HOME/lib64/libnvrtc.so.13" ] &&
     [ ! -e "$CUDA_HOME/lib64/libnvrtc.so" ]; then
    ln -s libnvrtc.so.13 "$CUDA_HOME/lib64/libnvrtc.so"
    log "linked $CUDA_HOME/lib64/libnvrtc.so"
  fi
  if [ "$(id -u)" -eq 0 ]; then
    SITE="$("$PYTHON_BIN" -c 'import site; print(site.getsitepackages()[0])')"
    WHEEL_INC="$SITE/nvidia/cu13/include"
    TOOLKIT_INC="$CUDA_HOME/targets/x86_64-linux/include"
    if [ -d "$WHEEL_INC" ] && [ -d "$TOOLKIT_INC" ]; then
      linked=0
      for entry in "$WHEEL_INC"/*; do
        base="$(basename "$entry")"
        if [ ! -e "$TOOLKIT_INC/$base" ]; then
          ln -s "$entry" "$TOOLKIT_INC/$base"
          linked=$((linked + 1))
        fi
      done
      if [ "$linked" -gt 0 ]; then
        log "linked $linked missing CUDA headers from $WHEEL_INC"
      fi
    fi
  else
    warn "not root: skipping CUDA header/lib symlinks (nvrtc/cusparse may fail)"
  fi
fi

# ---------------------------------------------------------------------------
# Optional: prepare everything but skip the requirements install and build.
# ---------------------------------------------------------------------------
if [ "${SKIP_BUILD:-0}" = "1" ]; then
  log "SKIP_BUILD=1: preparation complete, stopping before install/build"
  exit 0
fi

# ---------------------------------------------------------------------------
# 4. Runtime + build requirements (idempotent; torch is reused, not redownloaded)
# ---------------------------------------------------------------------------
log "installing runtime/build requirements into system Python"
uv pip install --python "$PYTHON_BIN" \
  -r requirements/common.txt \
  -r requirements/cuda.txt \
  -r requirements/build/cuda.txt \
  --torch-backend=cu130

# Warm the cargo cache so the Rust frontend build does not hit the flaky
# GitHub connection for its two git dependencies.
log "warming cargo cache"
for attempt in 1 2 3; do
  if (cd "$ROOT_DIR/rust" && cargo fetch); then
    break
  fi
  warn "cargo fetch failed (attempt $attempt), retrying"
  sleep 5
done

# ---------------------------------------------------------------------------
# 5. Editable install (full C++/CUDA + Rust build)
# ---------------------------------------------------------------------------
export TRITON_KERNELS_SRC_DIR="$LOCAL/triton/python/triton_kernels/triton_kernels"
export DEEPGEMM_SRC_DIR="$LOCAL/DeepGEMM"
export FMHA_SM100_SRC_DIR="$LOCAL/MSA"
export FLASH_MLA_SRC_DIR="$LOCAL/FlashMLA"
export FLASH_KDA_SRC_DIR="$LOCAL/FlashKDA"
export QUTLASS_SRC_DIR="$LOCAL/qutlass"
export TML_FA4_SRC_DIR="$LOCAL/tml-fa4"
export VLLM_FLASH_ATTN_SRC_DIR="$LOCAL/flash-attention"

log "building editable vLLM with MAX_JOBS=$MAX_JOBS"
MAX_JOBS="$MAX_JOBS" uv pip install --python "$PYTHON_BIN" \
  -e "$ROOT_DIR" --no-build-isolation --torch-backend=cu130

log "done. verify with: $PYTHON_BIN -c 'import vllm; print(vllm.__version__)'"
