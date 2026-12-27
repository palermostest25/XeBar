#!/bin/bash
# Builds dist/XeBar.app and a disk image. Requires Xcode; nothing here is needed on the target computer.
#
#   scripts/build.sh                      development build: ad-hoc signed, inspection only
#   SIGN_IDENTITY="Developer ID Application: …" scripts/build.sh
#                                         release build: Developer ID, hardened runtime
#   NOTARY_PROFILE=name                   also notarize and staple with that notarytool keychain profile
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION=$(cat VERSION)
BUILD=$(git rev-list --count HEAD 2>/dev/null || echo 1)
IDENTITY=${SIGN_IDENTITY:--}
APP=dist/XeBar.app
ARCHS=(x86_64 arm64)
flags=(-c release -Xswiftc -DXEBAR_APP_BUNDLE)
for arch in "${ARCHS[@]}"; do flags+=(--arch "$arch"); done

swift build "${flags[@]}" --product XeBar
swift build "${flags[@]}" --product XeBarHelper
BIN=$(swift build "${flags[@]}" --show-bin-path)

rm -rf dist
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Library/LaunchDaemons"
cp "$BIN/XeBar" "$BIN/XeBarHelper" "$APP/Contents/MacOS/"
cp Sources/XeBarCore/Resources/catalog.signed.json LICENSE THIRD_PARTY.md "$APP/Contents/Resources/"
cp Resources/io.github.palermostest25.XeBar.Helper.plist "$APP/Contents/Library/LaunchDaemons/"
sed -e "s/@VERSION@/$VERSION/" -e "s/@BUILD@/$BUILD/" Resources/Info.plist > "$APP/Contents/Info.plist"

iconset=$(mktemp -d)/AppIcon.iconset
mkdir "$iconset"
for size in 16 32 128 256 512; do
    sips -z $size $size Resources/AppIcon.png --out "$iconset/icon_${size}x${size}.png" >/dev/null
    sips -z $((size * 2)) $((size * 2)) Resources/AppIcon.png --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$APP/Contents/Resources/AppIcon.icns"
xattr -cr "$APP"

# Sign from the inside out.
sign=(codesign --force --options runtime --sign "$IDENTITY")
[ "$IDENTITY" = - ] || sign+=(--timestamp)
"${sign[@]}" --identifier io.github.palermostest25.XeBar.Helper "$APP/Contents/MacOS/XeBarHelper"
"${sign[@]}" --entitlements Resources/XeBar.entitlements "$APP"

if [ "$IDENTITY" = - ]; then DMG=dist/XeBar-Development-Unsigned.dmg; VOLUME="XeBar Development"; else DMG=dist/XeBar.dmg; VOLUME=XeBar; fi

notarize() {
    [ -n "${NOTARY_PROFILE:-}" ] || return 0
    xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait
}
if [ "$IDENTITY" != - ] && [ -n "${NOTARY_PROFILE:-}" ]; then
    ditto -c -k --keepParent "$APP" dist/app.zip
    notarize dist/app.zip
    xcrun stapler staple "$APP"
    rm dist/app.zip
fi

staging=$(mktemp -d)
ditto "$APP" "$staging/XeBar.app"
ln -s /Applications "$staging/Applications"
[ "$IDENTITY" != - ] || printf 'Development build. It is not signed with a Developer ID and can only inspect a computer.\n' > "$staging/READ ME FIRST.txt"
for try in 1 2 3; do hdiutil create -volname "$VOLUME" -srcfolder "$staging" -fs HFS+ -format UDZO -ov "$DMG" && break; [ $try -lt 3 ]; sleep 5; done
if [ "$IDENTITY" != - ]; then
    codesign --force --timestamp --sign "$IDENTITY" "$DMG"
    if [ -n "${NOTARY_PROFILE:-}" ]; then notarize "$DMG"; xcrun stapler staple "$DMG"; fi
fi
(cd dist && shasum -a 256 "$(basename "$DMG")" > "$(basename "$DMG").sha256")
echo "$DMG"
