#!/usr/bin/env bash
# =============================================================================
# build_scryer_android.sh
# Cross-compiles Scryer (https://github.com/scryer-media/scryer) for
# aarch64-linux-android (arm64-v8a, API 30) and installs the binary into the
# Android wrapper project as a jniLibs "shared library".
#
# Requirements on the host:
#   - Rust (rustup; the repo pins a toolchain in rust-toolchain.toml)
#   - cargo-ndk            -> cargo install cargo-ndk
#   - Android NDK r26+     -> ANDROID_NDK_HOME / ANDROID_NDK_ROOT must be set
#   - Node.js >= 20 + pnpm  -> to build the embedded web UI (apps/scryer-web)
#   - cmake, ninja, a C compiler (for aws-lc-rs and bundled SQLite)
#   - brotli CLI (optional) -> to pre-compress web assets (falls back to node)
#
# Usage:
#   ./build_scryer_android.sh [path-to-project-root]
# Project root defaults to the directory containing this script.
# =============================================================================
set -euo pipefail

PROJECT_ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
SRC_DIR="${PROJECT_ROOT}/scryer-src"
OUT_DIR="${PROJECT_ROOT}/app/src/main/jniLibs/arm64-v8a"
API_LEVEL=30
TARGET=aarch64-linux-android
SCRYER_REF="${SCRYER_REF:-default}"

log() { printf '\033[1;32m[scryer-android]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[scryer-android] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

command -v cargo >/dev/null || die "cargo not found; install Rust via rustup"
command -v cargo-ndk >/dev/null || die "cargo-ndk not found; run: cargo install cargo-ndk"
: "${ANDROID_NDK_HOME:=${ANDROID_NDK_ROOT:-}}"
: "${ANDROID_NDK_HOME:?ANDROID_NDK_HOME or ANDROID_NDK_ROOT must point at an NDK}"
# cargo-ndk warns (and may pick another NDK) when the two differ.
export ANDROID_NDK_ROOT="${ANDROID_NDK_HOME}"

# -----------------------------------------------------------------------------
# 1. Fetch Scryer sources
# -----------------------------------------------------------------------------
if [ ! -d "${SRC_DIR}/.git" ] && [ ! -f "${SRC_DIR}/Cargo.toml" ]; then
  log "Cloning scryer-media/scryer ..."
  # Clone the default branch first, then optionally pin a ref. This avoids
  # "remote branch not found" (git exit 128) when the default branch is renamed.
  git clone --depth 1 https://github.com/scryer-media/scryer "${SRC_DIR}"
  if [ -n "${SCRYER_REF}" ] && [ "${SCRYER_REF}" != "default" ]; then
    ( cd "${SRC_DIR}" \
      && git fetch --depth 1 origin "${SCRYER_REF}" \
      && git checkout -q FETCH_HEAD ) \
      || die "cannot check out ref '${SCRYER_REF}'"
  fi
fi
cd "${SRC_DIR}"

# The repo pins its toolchain in rust-toolchain.toml, so the Android target
# must be added to *that* toolchain, not just to the default one.
ACTIVE_TOOLCHAIN="$(rustup show active-toolchain | awk '{print $1}')"
echo "Active Rust toolchain: ${ACTIVE_TOOLCHAIN}"
rustup target add --toolchain "${ACTIVE_TOOLCHAIN}" "${TARGET}" \
  || rustup target add "${TARGET}"
rustup target list --toolchain "${ACTIVE_TOOLCHAIN}" --installed

# -----------------------------------------------------------------------------
# 2. Build the web UI (apps/scryer-web, Vite + pnpm) and embed it.
#
# crates/scryer/build.rs embeds the UI only when SCRYER_EMBED_UI_DIR points at a
# dist directory containing index.html. Compressible assets additionally need
# pre-compressed ".br" brotli sidecars (the server derives gzip/identity from
# them), so we generate any missing sidecars here.
# -----------------------------------------------------------------------------
WEB_DIR="${SRC_DIR}/apps/scryer-web"
if [ ! -f "${WEB_DIR}/dist/index.html" ]; then
  log "Building web UI (npm install --legacy-peer-deps && npm run build) ..."
  # apps/scryer-web/.npmrc sets legacy-peer-deps=true, which only npm honours;
  # pnpm leaves the graphiql peer tree unhoisted and Vite then cannot resolve
  # "@graphiql/react". npm installs a flat, hoisted tree like upstream does.
  ( cd "${WEB_DIR}" \
    && npm install --legacy-peer-deps --no-audit --no-fund \
    && npm run build )
fi
[ -f "${WEB_DIR}/dist/index.html" ] || die "web UI build did not produce dist/index.html"

log "Generating missing .br brotli sidecars for embeddable assets ..."
generate_br_sidecars() {
  local file sidecar
  find "${WEB_DIR}/dist" -type f ! -name '*.br' ! -name '*.gz' | while read -r file; do
    sidecar="${file}.br"
    [ -e "${sidecar}" ] && continue
    case "${file}" in
      *.html|*.js|*.css|*.svg|*.json|*.woff2|*.txt|*.webmanifest)
        if command -v brotli >/dev/null; then
          brotli -f -q 11 -o "${sidecar}" "${file}"
        else
          node -e '
            const b = require("brotli");
            const fs = require("fs");
            const [,, inPath, outPath] = process.argv;
            fs.writeFileSync(outPath, Buffer.from(b.compress(fs.readFileSync(inPath), { mode: 11, quality: 11 })));
          ' "${file}" "${sidecar}" 2>/dev/null \
            || die "brotli CLI or the brotli npm package is required to compress ${file}"
        fi
        ;;
    esac
  done
}
generate_br_sidecars
export SCRYER_EMBED_UI_DIR="${WEB_DIR}/dist"

# -----------------------------------------------------------------------------
# 3. Android/Bionic compatibility patches
# -----------------------------------------------------------------------------
log "Applying Android compatibility patches ..."

# (a) Allocator: the workspace forces tikv-jemalloc on every non-Windows build.
#     jemalloc does build on aarch64-linux-android, but Android's low-memory
#     app sandbox is happier with Bionic's own allocator (which Scryer's ratchet
#     problem was measured on glibc servers, not Bionic), and skipping jemalloc
#     removes an entire C build that often trips over NDK page-size configure
#     flags. Set KEEP_JEMALLOC=1 to keep the upstream allocator instead.
if [ "${KEEP_JEMALLOC:-0}" != "1" ]; then
  # main.rs: use jemalloc everywhere except Windows AND Android
  sed -i 's/#\[cfg(not(target_os = "windows"))\]/#[cfg(all(not(target_os = "windows"), not(target_os = "android")))]/g' \
    "${SRC_DIR}/crates/scryer/src/main.rs"
  # Cargo.toml: move the jemalloc dependency to a target section that excludes android
  sed -i "s/cfg(not(windows))/cfg(all(not(windows), not(target_os = \"android\")))/" \
    "${SRC_DIR}/crates/scryer/Cargo.toml"
fi

# (b) TLS: no OpenSSL in the tree. Scryer already uses rustls with the aws-lc-rs
#     provider end-to-end (sqlx: tls-rustls-aws-lc-rs; scryer crate: rustls
#     "aws-lc-rs" feature). aws-lc-sys compiles its C core against the NDK via
#     cargo-ndk's environment; pre-generated bindings exist for
#     aarch64-linux-android. No patch needed - verified in Cargo.toml.

# (c) SQLite: no rusqlite in the tree. sqlx is configured with
#     "sqlite-bundled" (libsqlite3-sys bundled mode), so SQLite is compiled in
#     as portable C with no Bionic-specific caveats. No patch needed.

# (d) signal-hook (dev tooling only) and wasmtime: pure Rust on this target.
#     mediaprobe: pure Rust. crc-turbo: SIMD in pure Rust. No patches needed.

# (e) `open` crate (SCRYER_OPEN_BROWSER): no-op without xdg-open; the wrapper
#     passes SCRYER_OPEN_BROWSER=false, so it is never invoked.

# -----------------------------------------------------------------------------
# 4. Cross-compile with cargo-ndk
# -----------------------------------------------------------------------------
mkdir -p "${OUT_DIR}"
log "Building scryer for ${TARGET} (API ${API_LEVEL}) ..."
cargo ndk \
  --target arm64-v8a \
  --platform "${API_LEVEL}" \
  --output-dir "${OUT_DIR}" \
  build --release -p scryer --bin scryer

# cargo-ndk names the artifact libscryer.so automatically (bin name + .so).
BUILT="${OUT_DIR}/libscryer.so"
[ -f "${BUILT}" ] || die "expected artifact not found: ${BUILT}"

# Strip is already applied by the workspace release profile (strip = true).
log "Wrote ${BUILT} ($(du -h "${BUILT}" | cut -f1))"
log "Done. Now build the APK with: (cd ${PROJECT_ROOT} && ./gradlew assembleDebug)"

