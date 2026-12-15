#!/usr/bin/env bash
# =============================================================================
# build_scryer_android.sh
# Cross-compiles Scryer (https://github.com/scryer-media/scryer) for
# aarch64-linux-android (arm64-v8a, API 30) and installs the binary into the
# Android wrapper project as a jniLibs "shared library".
#
# Host requirements: Rust (rustup), cargo-ndk, Android NDK, Node 22+, cmake,
# ninja, and a Brotli CLI (or the brotli npm package).
#
# Usage: ./build_scryer_android.sh [project-root]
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
log "Active Rust toolchain: ${ACTIVE_TOOLCHAIN}"
rustup target add --toolchain "${ACTIVE_TOOLCHAIN}" "${TARGET}" \
  || rustup target add "${TARGET}"
rustup target list --toolchain "${ACTIVE_TOOLCHAIN}" --installed

# -----------------------------------------------------------------------------
# 2. Build the web UI (apps/scryer-web) and embed it.
#
# crates/scryer/build.rs embeds the UI only when SCRYER_EMBED_UI_DIR points at a
# dist directory containing index.html. Compressible assets additionally need
# pre-compressed ".br" brotli sidecars.
# -----------------------------------------------------------------------------
WEB_DIR="${SRC_DIR}/apps/scryer-web"
if [ ! -f "${WEB_DIR}/dist/index.html" ]; then
  log "Building web UI (npm install --legacy-peer-deps && npm run build) ..."
  # apps/scryer-web/.npmrc sets legacy-peer-deps=true, which only npm honours;
  # pnpm leaves the graphiql peer tree unhoisted, so Vite cannot resolve
  # "@graphiql/react".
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
            const fs = require("fs");
            const zlib = require("zlib");
            const [,, inPath, outPath] = process.argv;
            fs.writeFileSync(outPath, zlib.brotliCompressSync(fs.readFileSync(inPath)));
          ' "${file}" "${sidecar}"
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
#     Skipping jemalloc on Android drops an entire C build and uses Bionic's
#     allocator. Set KEEP_JEMALLOC=1 to keep upstream behaviour.
if [ "${KEEP_JEMALLOC:-0}" != "1" ]; then
  sed -i 's/#\[cfg(not(target_os = "windows"))\]/#[cfg(all(not(target_os = "windows"), not(target_os = "android")))]/g' \
    "${SRC_DIR}/crates/scryer/src/main.rs"
  sed -i "s/cfg(not(windows))/cfg(all(not(windows), not(target_os = \"android\")))/" \
    "${SRC_DIR}/crates/scryer/Cargo.toml"
fi

# (b) rustls-platform-verifier: its Android backend (src/verification/
#     android.rs) is compiled for target_os="android" and uses the `jni`
#     crate, but scryer declares the dependency with default-features = false,
#     leaving the `jni` feature off. That produces:
#       error[E0599]: no associated function `new` found for `Verifier`
OUTBOUND_MANIFEST="${SRC_DIR}/crates/scryer-outbound-http/Cargo.toml"
if [ -f "${OUTBOUND_MANIFEST}" ]; then
  sed -i 's|rustls-platform-verifier = { version = "0.7", default-features = false }|rustls-platform-verifier = { version = "0.7", default-features = false, features = ["jni"] }|' \
    "${OUTBOUND_MANIFEST}"
  grep -q 'rustls-platform-verifier.*features = \["jni"\]' "${OUTBOUND_MANIFEST}" \
    || die "failed to enable rustls-platform-verifier/jni"
fi

# (c) TLS: no OpenSSL in the tree. Scryer uses rustls with the aws-lc-rs
#     provider end to end (sqlx: tls-rustls-aws-lc-rs; scryer: rustls
#     "aws-lc-rs"). aws-lc-sys compiles its C core against the NDK via
#     cargo-ndk's environment; pre-generated bindings exist for this target.

# (d) SQLite: no rusqlite in the tree. sqlx uses "sqlite-bundled"
#     (libsqlite3-sys bundled mode), portable C compiled with the NDK.

# (e) wasmtime, mediaprobe, crc-turbo: pure Rust on this target.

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

BUILT="${OUT_DIR}/libscryer.so"
[ -f "${BUILT}" ] || die "expected artifact not found: ${BUILT}"

log "Wrote ${BUILT} ($(du -h "${BUILT}" | cut -f1))"
log "Done. Now build the APK with: (cd ${PROJECT_ROOT} && gradle assembleDebug)"
