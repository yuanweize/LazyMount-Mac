#!/usr/bin/env bash
# Build the macOS app and its runtime tools.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/version.sh
ARCH="$(uname -m)"
# Keep a per-user signing pin outside the checkout. Missing keys must
# fail the build instead of silently changing the worker's Keychain ACL.
pin="$HOME/.config/lazymount/signing-identity"
identity="${LAZYMOUNT_SIGN_IDENTITY:-}"
if [[ -z "$identity" && -e "$pin" ]]; then
    [[ -f "$pin" && -O "$pin" && ! -L "$pin" ]] || exit 64
    identity="$(cat "$pin")"
    [[ -n "$identity" && "$identity" != - ]] || exit 64
fi
identity="${identity:--}"
if [[ "$identity" != - && ! "$identity" =~ ^[0-9A-Fa-f]{40}$ ]]; then
    echo "Expected a signing certificate fingerprint" >&2
    exit 64
fi
sign_code() {
    /usr/bin/codesign --force --sign "$identity" "$1"
}
# Swift Build can pass the macOS SDK as --sysroot at link time. Clang
# then records the deployment target as the SDK and AppKit uses older
# control styles. Give the linker driver the actual Apple SDK explicitly.
sdk="$(xcrun --sdk macosx --show-sdk-path)"
sdk_version="$(xcrun --sdk macosx --show-sdk-version)"
build_args=(-c release -Xswiftc -Xclang-linker -Xswiftc "-isysroot$sdk")
scratch="$PWD/.build"
output=preview
if [[ $# -eq 2 && "$1" == --arch && ( "$2" == x86_64 || "$2" == arm64 ) ]]; then
    ARCH="$2"
    scratch="$PWD/.build/arch-$ARCH"
    build_args+=(--scratch-path "$scratch" --triple "$ARCH-apple-macosx13.0")
    output="preview-$ARCH"
elif [[ $# -ne 0 ]]; then
    printf 'Usage: %s [--arch arm64|x86_64]\n' "$0" >&2
    exit 64
fi
swift build "${build_args[@]}"
BIN="$(swift build "${build_args[@]}" --show-bin-path)"
linked_sdk="$(otool -l "$BIN/lazymount-menu" | awk '$1 == "sdk" {print $2}')"
if [[ "$linked_sdk" != "$sdk_version" ]]; then
    printf 'Menu linked against SDK %s, expected %s\n' "$linked_sdk" "$sdk_version" >&2
    exit 1
fi
APP="$PWD/.build/$output/LazyMount.app"
if [[ -e "$APP" ]]; then
    old="$(mktemp -d "$PWD/.build/$output/previous.XXXXXXXX")"
    mv "$APP" "$old/"
fi
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Library/LaunchAgents"
cp Resources/RuntimeAgent.plist "$APP/Contents/Library/LaunchAgents/org.lazymount.native.bundled.plist"
for product in lazymount-menu lazymount-observe lazymount-io lazymount-runtime lazymountctl; do
    cp "$BIN/$product" "$APP/Contents/MacOS/$product"
done
# SwiftPM links the SMB client dynamically using @loader_path.
cp "$BIN/libAMSMB2.dylib" "$APP/Contents/MacOS/"
# Remove the linker's local object paths before signing distribution builds.
if [[ "$identity" == - ]]; then
    for binary in "$APP/Contents/MacOS/"*; do
        /usr/bin/strip -S -x "$binary"
        if LC_ALL=C /usr/bin/grep -aqF '/Users/' "$binary"; then
            echo "Unexpected home directory in $(basename "$binary")" >&2
            exit 1
        fi
    done
fi
sign_code "$APP/Contents/MacOS/libAMSMB2.dylib"
licenses="$APP/Contents/Resources/ThirdParty"
source_root="$scratch/checkouts/AMSMB2"
mkdir -p "$licenses"
/usr/bin/install -m 0644 ../LICENSE "$APP/Contents/Resources/LICENSE.txt"
/usr/bin/install -m 0644 "$source_root/LICENSE" "$licenses/AMSMB2-LICENSE.txt"
/usr/bin/install -m 0644 "$source_root/Dependencies/libsmb2/COPYING" "$licenses/libsmb2-COPYING.txt"
/usr/bin/install -m 0644 "$source_root/Dependencies/libsmb2/LICENCE-LGPL-2.1.txt" "$licenses/"
cat > "$licenses/Sources.txt" <<'NOTICE'
AMSMB2, Copyright 2018 Mousavian and contributors
https://github.com/amosavian/AMSMB2/tree/8d8e19ebeaf71cca1f66b3689034b58ba333c44f
libsmb2, Copyright 2016 Ronnie Sahlberg, 2017 Primary Data Inc. and contributors
https://github.com/sahlberg/libsmb2/tree/aedafb2c8742c83188e27841e270fdaad6035d41
See the accompanying license texts and the individual source file headers.
NOTICE
/usr/bin/install -m 0644 scripts/install-runtime.py "$APP/Contents/Resources/install-runtime.py"
cp Resources/MenuTemplate.svg "$APP/Contents/Resources/"
/usr/bin/xcrun xcstringstool compile --language en --language zh-Hans --language zh-Hant --language cs --language de --language fr --language es --language ja --language ko \
    --output-directory "$APP/Contents/Resources" Resources/Localizable.xcstrings
# Use Apple's SVG decoder. Some ImageMagick builds drop gradient-filled paths.
ICONSET="$PWD/.build/$output/LazyMount.iconset"
mkdir -p "$ICONSET"
render_svg() {
    /usr/bin/sips -s format png -z "$2" "$2" "$1" --out "$3" >/dev/null
}
for size in 16 32 128 256 512; do
    render_svg Resources/AppIcon.svg "$size" "$ICONSET/icon_${size}x${size}.png"
    render_svg Resources/AppIcon.svg "$((size * 2))" "$ICONSET/icon_${size}x${size}@2x.png"
done
/usr/bin/iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
ASSETS="$APP/Contents/Resources"
render_svg Resources/MenuTemplate.svg 20 "$ASSETS/MenuTemplate.png"
render_svg Resources/MenuTemplate.svg 40 "$ASSETS/MenuTemplate@2x.png"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleLocalizations</key><array><string>en</string><string>zh-Hans</string><string>zh-Hant</string><string>cs</string><string>de</string><string>fr</string><string>es</string><string>ja</string><string>ko</string></array>
<key>CFBundleExecutable</key><string>lazymount-menu</string>
<key>CFBundleIdentifier</key><string>org.lazymount.native.preview</string>
<key>CFBundleName</key><string>LazyMount</string>
<key>CFBundleDisplayName</key><string>LazyMount</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$LAZYMOUNT_VERSION</string>
<key>CFBundleVersion</key><string>$LAZYMOUNT_BUILD</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
<key>NSNetworkVolumesUsageDescription</key><string>LazyMount reads configured volumes to show storage status and available capacity.</string>
</dict></plist>
PLIST
/usr/bin/plutil -lint "$APP/Contents/Info.plist"
for helper in lazymount-observe lazymount-io lazymount-runtime lazymountctl; do
    sign_code "$APP/Contents/MacOS/$helper"
done
sign_code "$APP"
/usr/bin/codesign --verify --deep --strict --verbose=2 "$APP"
DIST="$PWD/.build/dist"
[[ "$identity" == - ]] || DIST="$DIST/local"
mkdir -p "$DIST"
PACKAGE="$DIST/LazyMount-$LAZYMOUNT_VERSION-$ARCH.zip"
stage="$(mktemp -d "$DIST/package.XXXXXXXX")"
/usr/bin/ditto -c -k --norsrc --keepParent "$APP" "$stage/app.zip"
mv "$stage/app.zip" "$PACKAGE"
rmdir "$stage"
/usr/bin/shasum -a 256 "$PACKAGE" | awk '{print $1 "  " path}' path="$(basename "$PACKAGE")" > "$PACKAGE.sha256"
printf 'Local package: %s\n' "$PACKAGE"
printf 'Local app: %s\n' "$APP"
printf 'Open manually: open "%s"\n' "$APP"
