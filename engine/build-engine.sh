#!/bin/bash
# Builds the Netlane engine for macOS: TrustTunnel Client at a pinned commit with our patches
#   0001 — per-application routing and kill-switch retention (shared with the Windows client),
#   0002 — the macOS part: finding the process that owns a connection (libproc),
#   0003 — dns_all_through_vpn: every DNS query to the configured servers through the VPN,
#   0004 — bypass_routing and dns_allowed options, route selection (shared with the Windows client),
#   0005 — the macOS part: direct traffic by the unscoped system routes (NET_RT_DUMP),
#   0006 — [[via]] targets: destinations and applications through local SOCKS5 proxies of other
#          engines, for the panel's routes through other servers (shared with the Windows client),
#   0007 — the macOS part: direct traffic by the system routes also before the tunnel is up (beside L2TP),
#   0008 — TCP to blocked IPv6 is reset, so programs go on to IPv4 at once (shared with the Windows client).
# Output: engine/dist/trusttunnel_client (universal: arm64 + x86_64) and engine/dist/LICENSE.
#
# Needs: Xcode Command Line Tools, cmake, ninja, python3, rustup, LLVM 21 linters and markdownlint-cli.
# See README.md for the linter-only PATH setup; compilation uses Apple Clang.
# First build takes long (Conan builds OpenSSL and the other dependencies); later ones reuse the cache.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="${ENGINE_SOURCE:-$ROOT/.build/engine-src}"
COMMIT=232f151ea9864849a422666f1ce73ddc1bb4de3a
VERSION_LABEL="$(sed -n 's/.*public static let version = "\(.*\)"/\1/p' "$ROOT/Sources/NetlaneCore/EngineSpec.swift" | head -1)"
OUT="$ROOT/engine/dist"

if [ ! -d "$SRC/.git" ]; then
    git clone --branch v1.3.0 --depth 1 https://github.com/TrustTunnel/TrustTunnelClient.git "$SRC"
fi
[ "$(git -C "$SRC" rev-parse HEAD)" = "$COMMIT" ] || { echo "unexpected upstream commit" >&2; exit 1; }

# Patches go onto a clean tree each time; a previous build's tree is reset first (the build cache stays).
git -C "$SRC" reset -q --hard "$COMMIT"
git -C "$SRC" clean -qfd -e 'build_*' -e env
for patch in "$ROOT"/engine/upstream/*.patch; do
    git -C "$SRC" apply --check "$patch"
    git -C "$SRC" apply "$patch"
done
git -C "$SRC" add -N trusttunnel/include/vpn/trusttunnel/application_routes.h \
    trusttunnel/include/vpn/trusttunnel/session_policy.h \
    trusttunnel/src/application_routes.cpp trusttunnel/test/test_application_routes.cpp

cd "$SRC"
python3 -m venv env
# shellcheck disable=SC1091
. env/bin/activate
pip install -q -r requirements.txt "conan>=2.0.5,<3"
export SKIP_VENV=1 TT_CLIENT_VERSION="$VERSION_LABEL"
python3 scripts/bootstrap_conan_deps.py
conan profile detect --exist-ok >/dev/null
RUST_TOOLCHAIN="$(sed -n 's/^channel = "\(.*\)"/\1/p' rust-toolchain.toml)"
[ -n "$RUST_TOOLCHAIN" ] || { echo "missing upstream Rust toolchain" >&2; exit 1; }
rustup toolchain install "$RUST_TOOLCHAIN" --profile minimal --no-self-update \
    --component cargo,rustc,clippy,rustfmt --target aarch64-apple-darwin,x86_64-apple-darwin

for arch in arm64 x86_64; do
    make PRESET=clang-relwithdebinfo ARCH="$arch" BUILD_DIR="build_$arch" SKIP_BOOTSTRAP=1 build_trusttunnel_client
done
# All native tests on this Mac's own architecture (real sockets, real libproc).
HOST="$(uname -m)"
make PRESET=clang-relwithdebinfo ARCH="$HOST" BUILD_DIR="build_$HOST" SKIP_BOOTSTRAP=1 test
make PRESET=clang-relwithdebinfo ARCH="$HOST" BUILD_DIR="build_$HOST" SKIP_BOOTSTRAP=1 lint

mkdir -p "$OUT"
lipo -create -output "$OUT/trusttunnel_client" build_arm64/trusttunnel/trusttunnel_client build_x86_64/trusttunnel/trusttunnel_client
strip "$OUT/trusttunnel_client"
cp LICENSE "$OUT/LICENSE"
lipo -info "$OUT/trusttunnel_client"
echo "Engine $VERSION_LABEL: $OUT/trusttunnel_client"
