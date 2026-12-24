#!/bin/bash
# Builds VpnClientFramework.xcframework, the engine inside the iPhone's packet tunnel: TrustTunnel Client at the
# commit engine/build-engine.sh pins, with
#   engine/upstream/0001 — only because 0003 is written on top of it; iOS has no application rules,
#   engine/upstream/0003 — dns_all_through_vpn: every DNS query to the configured servers through the VPN,
#   engine/upstream/0008 — TCP to blocked IPv6 is reset, so programs go on to IPv4 at once,
#   0101 (here)          — the bridge: traffic counters, the reason of a disconnect, no leak on reconnects.
# The other desktop patches are for macOS and Windows routing (libproc and net/route.h are not in the iOS SDK).
# Output: ios/engine/dist/VpnClientFramework.xcframework (iPhone and Apple Silicon simulator) and ENGINE-LICENSE.txt.
#
# Needs: Xcode, cmake, ninja, python3, rustup. The first build takes long (Conan builds BoringSSL and the rest
# for both platforms); later ones reuse the cache.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SRC="${ENGINE_SOURCE:-$ROOT/.build/engine-src-ios}"
OUT="$ROOT/ios/engine/dist"
COMMIT="$(sed -n 's/^COMMIT=//p' "$ROOT/engine/build-engine.sh")"
VERSION_LABEL="$(sed -n 's/.*public static let version = "\(.*\)"/\1/p' "$ROOT/Sources/NetlaneCore/EngineSpec.swift" | head -1)"
[ -n "$COMMIT" ] && [ -n "$VERSION_LABEL" ] || { echo "engine commit or version not found" >&2; exit 1; }

if [ ! -d "$SRC/.git" ]; then
    git clone --branch v1.3.0 --depth 1 https://github.com/TrustTunnel/TrustTunnelClient.git "$SRC"
fi
[ "$(git -C "$SRC" rev-parse HEAD)" = "$COMMIT" ] || { echo "unexpected upstream commit" >&2; exit 1; }

# Patches go onto a clean tree each time; the build cache stays.
git -C "$SRC" reset -q --hard "$COMMIT"
git -C "$SRC" clean -qfd -e 'build_*' -e env
for patch in "$ROOT"/engine/upstream/000{1,3,8}-*.patch "$ROOT"/ios/engine/0101-*.patch; do
    git -C "$SRC" apply --check "$patch"
    git -C "$SRC" apply "$patch"
done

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
rustup toolchain install "$RUST_TOOLCHAIN" --profile minimal --no-self-update --target aarch64-apple-ios,aarch64-apple-ios-sim

# The same CMake options as upstream's build_client.sh, without its macOS and Intel simulator slices.
framework() { # sysroot, upstream's TARGET_OS
    cmake -S platform/apple/VpnClient -B "build_$1" -GNinja -DCMAKE_BUILD_TYPE=RelWithDebInfo \
        -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$1" -DCMAKE_OSX_ARCHITECTURES=arm64 \
        -DTARGET_OS:STRING="$2" -DCMAKE_CXX_FLAGS=-stdlib=libc++
    ninja -C "build_$1" VpnClientFramework
    dsymutil -o "build_$1/VpnClientFramework.framework.dSYM" "build_$1/VpnClientFramework.framework/VpnClientFramework"
    strip -S -x "build_$1/VpnClientFramework.framework/VpnClientFramework"
}
framework iphoneos ios
framework iphonesimulator iphonesimulator

rm -rf "$OUT"
mkdir -p "$OUT"
xcodebuild -create-xcframework \
    -framework "$SRC/build_iphoneos/VpnClientFramework.framework" \
    -debug-symbols "$SRC/build_iphoneos/VpnClientFramework.framework.dSYM" \
    -framework "$SRC/build_iphonesimulator/VpnClientFramework.framework" \
    -debug-symbols "$SRC/build_iphonesimulator/VpnClientFramework.framework.dSYM" \
    -output "$OUT/VpnClientFramework.xcframework"
cp LICENSE "$OUT/ENGINE-LICENSE.txt"
echo "Engine $VERSION_LABEL: $OUT/VpnClientFramework.xcframework"
