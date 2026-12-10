#!/bin/bash
# Builds LocalSend.app into macos-native/build.
#
#   ./build.sh             the app
#   ./build.sh --install   the app, installed to /Applications
#   ./build.sh --harness   a copy that tests can drive, see Sources/LocalSend/Harness.swift
set -euo pipefail
cd "$(dirname "$0")"

flags=()
scratch=.build
app=build/LocalSend.app
if [[ "${1:-}" == --harness ]]; then
    flags=(-Xswiftc -DHARNESS)
    scratch=.build-harness
    app=build/LocalSendHarness.app
fi

# Objects of C dependencies follow this, too.
export MACOSX_DEPLOYMENT_TARGET=26.0
# The app must not contain the folders of the Mac that built it. With --target,
# the flags do not apply to the tools of the build.
root="$(cd .. && pwd)"
cargo_home="${CARGO_HOME:-$HOME/.cargo}"
host="$(rustc -vV | sed -n 's/^host: //p')"
(
    cd ..
    RUSTFLAGS="--remap-path-prefix=$root=/localsend --remap-path-prefix=$cargo_home=/cargo" \
        cargo build --release --package localsend-bridge --target "$host"
    cp "target/$host/release/liblocalsend_bridge.a" target/release/
)

swift build --configuration release --scratch-path "$scratch" ${flags[@]+"${flags[@]}"}
binary="$(swift build --configuration release --scratch-path "$scratch" --show-bin-path)/LocalSend"

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$binary" "$app/Contents/MacOS/LocalSend"
strip -x "$app/Contents/MacOS/LocalSend"
cp Resources/Info.plist "$app/Contents/Info.plist"
cp ../LICENSE "$app/Contents/Resources/LICENSE"
cp Resources/MenuBarIcon.svg "$app/Contents/Resources/MenuBarIcon.svg"
xcrun actool Resources/AppIcon.icon --compile "$app/Contents/Resources" \
    --app-icon AppIcon --platform macosx --minimum-deployment-target 26.0 \
    --output-partial-info-plist "$(mktemp)" --errors >/dev/null

# extension <name> <framework>
extension() {
    local bundle="$app/Contents/PlugIns/$1.appex"
    mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
    cp "$1/Info.plist" "$bundle/Contents/Info.plist"
    xcrun swiftc -O -parse-as-library -application-extension -module-name "$1" \
        -target "$(uname -m)-apple-macos26.0" -framework Cocoa -framework "$2" \
        -Xlinker -e -Xlinker _NSExtensionMain "$1/$1.swift" -o "$bundle/Contents/MacOS/$1"
    if [[ "$1" == ShareExtension ]]; then
        cp "$app/Contents/Resources/AppIcon.icns" "$bundle/Contents/Resources/icon.icns"
    fi
    codesign --force --sign - --options runtime --entitlements "$1/$1.entitlements" "$bundle"
}

entitlements=Resources/LocalSend.entitlements
if [[ "$app" == *Harness* ]]; then
    # An app of its own, that does not touch the settings of the real one.
    plutil -replace CFBundleIdentifier -string org.localsend.localsendApp.harness "$app/Contents/Info.plist"
    plutil -remove NSServices "$app/Contents/Info.plist"
    entitlements="$(mktemp)"
    cp Resources/LocalSend.entitlements "$entitlements"
    # Where tests keep their files. The trailing slash includes what is inside.
    plutil -insert 'com\.apple\.security\.temporary-exception\.files\.absolute-path\.read-write' \
        -json "[\"${LOCALSEND_HARNESS_FILES:-/tmp}/\"]" "$entitlements"
else
    extension FinderExtension FinderSync
    extension ShareExtension Foundation
fi
codesign --force --sign - --options runtime --entitlements "$entitlements" "$app"
codesign --verify --strict "$app"

if [[ "${1:-}" == --install ]]; then
    # Replaced as a whole: a running copy keeps its files until it quits.
    rm -rf /Applications/LocalSend.app
    ditto "$app" /Applications/LocalSend.app
    app=/Applications/LocalSend.app
fi
echo "Built $app"
