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

# (a2) init.rs: `detect_init_mode` returns InitMode only from per-OS cfg
#      blocks (macos/windows/linux). Android matches none of them, so the
#      function body falls through as `()` and rustc rejects it:
#        error[E0317]: `if` may be missing an `else` clause
#          --> crates/scryer/src/init.rs:99:5
#      Android has no `init` flow (the wrapper never runs `scryer init`), so
#      reuse the Docker variant to keep the function total on this target.
INIT_RS="${SRC_DIR}/crates/scryer/src/init.rs"
if ! grep -q 'target_os = "android"' "${INIT_RS}"; then
  python3 - "${INIT_RS}" <<'PYEOF'
import sys

path = sys.argv[1]
src = open(path, encoding="utf-8").read()
anchor = '''    #[cfg(target_os = "linux")]
    {
        InitMode::Linux
    }
}'''
shim = '''    #[cfg(target_os = "linux")]
    {
        InitMode::Linux
    }
    // Android: no init flow, see build_scryer_android.sh (a2).
    #[cfg(target_os = "android")]
    {
        InitMode::Docker
    }
}'''
if anchor not in src:
    sys.exit("init.rs: detect_init_mode tail anchor not found")
if 'target_os = "android"' in src:
    sys.exit(0)
open(path, "w", encoding="utf-8").write(src.replace(anchor, shim, 1))
print("patched init.rs for android")
PYEOF
fi
grep -q 'target_os = "android"' "${INIT_RS}" \
  || die "failed to patch crates/scryer/src/init.rs for android"

# (b) rustls-platform-verifier: its Android backend (src/verification/
#     android.rs) implements only `Verifier::new`; the cross-platform
#     constructor `new_with_extra_roots` that callers use does not exist on
#     Android, so the target fails with:
#       error[E0599]: no associated function `new_with_extra_roots` found
#     Vendor the crate and add the missing constructor (Android validates
#     against the OS trust store, so extra roots are accepted and ignored).
CARGO_HOME_DIR="${CARGO_HOME:-$HOME/.cargo}"
cargo fetch --target "${TARGET}" >/dev/null 2>&1 || true
RPV_SRC="$(find "${CARGO_HOME_DIR}/registry/src" -maxdepth 2 -type d \
  -name 'rustls-platform-verifier-0.7.*' 2>/dev/null | head -1)"
if [ -n "${RPV_SRC}" ]; then
  VENDOR_DIR="${SRC_DIR}/vendor/rustls-platform-verifier"
  rm -rf "${VENDOR_DIR}"
  mkdir -p "$(dirname "${VENDOR_DIR}")"
  cp -r "${RPV_SRC}" "${VENDOR_DIR}"
  chmod -R u+w "${VENDOR_DIR}"
  python3 - "${VENDOR_DIR}/src/verification/android.rs" <<'PYEOF'
import sys

path = sys.argv[1]
src = open(path, encoding="utf-8").read()
anchor = "impl Verifier {"
shim = """impl Verifier {
    /// Android shim: upstream's Android backend exposes only `new`, while
    /// callers use the cross-platform `new_with_extra_roots` constructor.
    /// Android verifies against the OS trust store, so extra roots are
    /// accepted for API compatibility and ignored.
    pub fn new_with_extra_roots(
        extra_roots: impl IntoIterator<Item = rustls::pki_types::CertificateDer<'static>>,
        crypto_provider: Arc<CryptoProvider>,
    ) -> Result<Self, TlsError> {
        let _ = extra_roots;
        Self::new(crypto_provider)
    }
"""
assert anchor in src, "android.rs: impl Verifier not found"
src = src.replace(anchor, shim, 1)
open(path, "w", encoding="utf-8").write(src)
print("patched android verifier")
PYEOF
  grep -q "new_with_extra_roots" "${VENDOR_DIR}/src/verification/android.rs" \
    || die "failed to patch rustls-platform-verifier android backend"
  if ! grep -q "patch.crates-io" "${SRC_DIR}/Cargo.toml"; then
    cat >> "${SRC_DIR}/Cargo.toml" <<'EOF'

[patch.crates-io]
rustls-platform-verifier = { path = "vendor/rustls-platform-verifier" }
EOF
  fi
fi

# (c) TLS: no OpenSSL in the tree. Scryer uses rustls with the aws-lc-rs
#     provider end to end (sqlx: tls-rustls-aws-lc-rs; scryer: rustls
#     "aws-lc-rs"). aws-lc-sys compiles its C core against the NDK via
#     cargo-ndk's environment; pre-generated bindings exist for this target.

# (d) SQLite: no rusqlite in the tree. sqlx uses "sqlite-bundled"
#     (libsqlite3-sys bundled mode), portable C compiled with the NDK.

# (e) wasmtime, mediaprobe, crc-turbo: pure Rust on this target.

# -----------------------------------------------------------------------------
# 3b. Materialize the gitignored build inputs under crates/scryer-plugins/builtins
#
# Upstream never commits these: the built-in Newznab/Torznab WASM plugins and
# the Sigstore trusted root are downloaded and cosign-verified by
# scripts/materialize-builtins.py (see .github/workflows/scryer.yml). Without
# them scryer-application fails to compile:
#   error: couldn't read .../builtins/sigstore-trusted-root.json
# -----------------------------------------------------------------------------
BUILTINS_DIR="${SRC_DIR}/crates/scryer-plugins/builtins"
mkdir -p "${BUILTINS_DIR}"

if [ ! -f "${BUILTINS_DIR}/newznab_indexer.wasm.zst" ] && [ -f "${SRC_DIR}/scripts/materialize-builtins.py" ]; then
  log "Materializing verified built-in plugins (upstream script) ..."
  ( cd "${SRC_DIR}" && python3 scripts/materialize-builtins.py --repo-root "${SRC_DIR}" ) \
    || log "WARNING: materialize-builtins.py failed; continuing with fallbacks"
fi

if [ ! -f "${BUILTINS_DIR}/sigstore-trusted-root.json" ]; then
  log "Locating a Sigstore trusted root with its provenance receipt ..."
  # Preferred: the snapshot committed inside the artifact-trust dependency.
  # It is the one Scryer used before the release tooling began materializing
  # a fresher copy, and it ships with a matching receipt.
  TRUST_SRC_FILE="$(find "${CARGO_HOME_DIR:-$HOME/.cargo}/git/checkouts" \
      "${CARGO_HOME_DIR:-$HOME/.cargo}/registry/src" \
      -type f -path '*artifact-trust*/trust/sigstore-trusted-root.json' 2>/dev/null | head -1)"
  if [ -n "${TRUST_SRC_FILE}" ]; then
    cp "${TRUST_SRC_FILE}" "${BUILTINS_DIR}/sigstore-trusted-root.json"
    PROV="${TRUST_SRC_FILE%.json}.provenance.json"
    [ -f "${PROV}" ] && cp "${PROV}" "${BUILTINS_DIR}/sigstore-trusted-root.provenance.json"
    log "Using the trusted root from ${TRUST_SRC_FILE}"
  fi
fi

if [ ! -f "${BUILTINS_DIR}/sigstore-trusted-root.json" ]; then
  for TRUST_URL in \
    "https://tuf-repo-cdn.sigstore.dev/targets/trusted_root.json" \
    "https://tuf-repo-cdn.sigstore.dev/trusted_root.json"; do
    log "Trying ${TRUST_URL} ..."
    if curl -fsSL "${TRUST_URL}" -o "${BUILTINS_DIR}/sigstore-trusted-root.json"; then
      TRUST_SHA="$(sha256sum "${BUILTINS_DIR}/sigstore-trusted-root.json" | cut -d' ' -f1)"
      printf '{"schemaVersion":1,"sha256":"%s","source":"%s","target":"trusted_root.json"}\n' \
        "${TRUST_SHA}" "${TRUST_URL}" > "${BUILTINS_DIR}/sigstore-trusted-root.provenance.json"
      break
    fi
    rm -f "${BUILTINS_DIR}/sigstore-trusted-root.json"
  done
fi

# Last resort: a structurally valid but empty trust document, so the crate
# still compiles offline. Signature verification then fails closed.
if [ ! -f "${BUILTINS_DIR}/sigstore-trusted-root.json" ]; then
  log "WARNING: no Sigstore trusted root available; embedding an empty one"
  cat > "${BUILTINS_DIR}/sigstore-trusted-root.json" <<'EMPTYROOT'
{"mediaType":"application/vnd.dev.sigstore.trustedroot+json;version=0.1","tlogs":[],"certificateAuthorities":[],"ctlogs":[],"timestampAuthorities":[]}
EMPTYROOT
  TRUST_SHA="$(sha256sum "${BUILTINS_DIR}/sigstore-trusted-root.json" | cut -d' ' -f1)"
  printf '{"schemaVersion":1,"sha256":"%s","source":"embedded-empty","target":"trusted_root.json"}\n' \
    "${TRUST_SHA}" > "${BUILTINS_DIR}/sigstore-trusted-root.provenance.json"
fi

# Last-resort stubs so the crate graph compiles even offline. Built-in
# Newznab/Torznab will not work in such a build; catalog plugins still can.
for pair in newznab_indexer torznab_indexer; do
  [ -f "${BUILTINS_DIR}/${pair}.wasm.zst" ] || : > "${BUILTINS_DIR}/${pair}.wasm.zst"
  [ -f "${BUILTINS_DIR}/${pair}.descriptor.json" ] || echo '{}' > "${BUILTINS_DIR}/${pair}.descriptor.json"
  [ -f "${BUILTINS_DIR}/${pair}.description.txt" ] || echo 'built-in plugin asset not materialized' > "${BUILTINS_DIR}/${pair}.description.txt"
done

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

# cargo-ndk renames *shared libraries* to lib<name>.so in some versions; the
# `scryer` artifact is a plain executable, so it may land unrenamed or not at
# all. Copy it explicitly in every case.
if [ ! -f "${BUILT}" ]; then
  if [ -f "${OUT_DIR}/scryer" ]; then
    mv -f "${OUT_DIR}/scryer" "${BUILT}"
  else
    PROFILE_DIR="${SRC_DIR}/target/${TARGET}/release"
    SRC_BIN="$(find "${PROFILE_DIR}" -maxdepth 1 -type f -name 'scryer' 2>/dev/null | head -1)"
    [ -n "${SRC_BIN}" ] || die "scryer executable not found under ${PROFILE_DIR}"
    cp -f "${SRC_BIN}" "${BUILT}"
  fi
fi
chmod 0755 "${BUILT}"
[ -x "${BUILT}" ] || die "artifact is not executable: ${BUILT}"
file "${BUILT}" || true

log "Wrote ${BUILT} ($(du -h "${BUILT}" | cut -f1))"
log "Done. Now build the APK with: (cd ${PROJECT_ROOT} && gradle assembleDebug)"
