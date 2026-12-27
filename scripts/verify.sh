#!/bin/bash
# Checks the finished disk image: contents, architectures, signatures and, for releases, Gatekeeper.
set -euo pipefail
cd "$(dirname "$0")/.."
DMG=${1:?usage: scripts/verify.sh dist/XeBar.dmg}
(cd "$(dirname "$DMG")" && shasum -a 256 -c "$(basename "$DMG").sha256")
hdiutil verify -quiet "$DMG"
mount=$(mktemp -d)
hdiutil attach -quiet -nobrowse -readonly -mountpoint "$mount" "$DMG"
trap 'hdiutil detach -quiet "$mount" || true' EXIT
app="$mount/XeBar.app"
[ "$(readlink "$mount/Applications")" = /Applications ]
[ "$(plutil -extract LSUIElement raw "$app/Contents/Info.plist")" = true ]
[ "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" = "$(cat VERSION)" ]
plutil -lint -s "$app/Contents/Library/LaunchDaemons/"*.plist
[ -s "$app/Contents/Resources/catalog.signed.json" ]

count=0
while IFS= read -r -d '' file; do
    file -b "$file" | grep -q Mach-O || continue
    lipo "$file" -verify_arch x86_64 || { echo "No Intel code in $file"; exit 1; }
    minimum=$(xcrun vtool -arch x86_64 -show-build "$file" | awk '/minos/ {print $2; exit}')
    echo "$(basename "$file"): $(lipo -archs "$file"), macOS $minimum or later"
    [ "${minimum%%.*}" -le 26 ]
    # Only system libraries may be linked: nothing has to be installed on the target.
    if otool -L "$file" | tail -n +2 | awk '/^\t/ {print $1}' | grep -vE '^(/usr/lib/|/System/Library/|@rpath/libswift)'; then echo "Unexpected dependency in $file"; exit 1; fi
    count=$((count + 1))
done < <(find "$app" -type f -print0)
[ "$count" -eq 2 ]
codesign --verify --deep --strict --verbose=2 "$app"

if codesign -dvv "$app" 2>&1 | grep -q 'Authority=Developer ID Application'; then
    codesign -dvv "$app/Contents/MacOS/XeBarHelper" 2>&1 | grep -q 'flags=.*runtime'
    xcrun stapler validate "$app"
    xcrun stapler validate "$DMG"
    spctl --assess --type execute --verbose "$app"
    spctl --assess --type open --context context:primary-signature --verbose "$DMG"
else
    echo "Development build: not signed with a Developer ID"
    [[ "$(basename "$DMG")" == *Unsigned* ]]
    # The helper must refuse to work without an identity it can check callers against.
    status=0; "$app/Contents/MacOS/XeBarHelper" 2>/dev/null || status=$?
    [ "$status" -eq 77 ]
    status=0; sudo -n "$app/Contents/MacOS/XeBarHelper" 2>/dev/null || status=$?
    if [ "${CI:-}" = true ]; then [ "$status" -eq 78 ]; fi
fi
echo "Verified $DMG"
