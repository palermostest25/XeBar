#!/bin/bash
# Signs a finished XeBar.app with the owner's certificate and packs dist/XeBar.zip. Needs only the command line tools.
#
#   KEYCHAIN_PASSWORD=… scripts/sign-personal.sh path/to/XeBar.app path/to/XeBar-Signing.keychain-db
set -euo pipefail
cd "$(dirname "$0")/.."
SOURCE=${1:?usage: sign-personal.sh app keychain} KEYCHAIN=${2:?}
: "${KEYCHAIN_PASSWORD:?}"
FINGERPRINT=$(sed -n 's/.*personalCertificate = "\(.*\)"/\1/p' Sources/XeBarCore/HelperAPI.swift)
work=$(mktemp -d)
# codesign finds identities only in the search list. Restore the list afterwards.
previous=()
while IFS= read -r line; do previous+=("$line"); done < <(security list-keychains -d user | sed 's/^ *"//; s/"$//')
trap 'security list-keychains -d user -s "${previous[@]}"; security lock-keychain "$KEYCHAIN" || true; rm -rf "$work"' EXIT
security list-keychains -d user -s "${previous[@]}" "$KEYCHAIN"
security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
ditto "$SOURCE" "$work/XeBar.app"
xattr -cr "$work/XeBar.app"
# The install command writes its own launchd file for the personal build.
rm -rf "$work/XeBar.app/Contents/Library"
sign=(codesign --force --options runtime --timestamp=none --keychain "$KEYCHAIN" --sign "$FINGERPRINT")
"${sign[@]}" --identifier io.github.palermostest25.XeBar.Helper "$work/XeBar.app/Contents/MacOS/XeBarHelper"
"${sign[@]}" --entitlements Resources/XeBar.entitlements "$work/XeBar.app"
codesign --verify --deep --strict -R="identifier \"io.github.palermostest25.XeBar\" and certificate leaf = H\"$FINGERPRINT\"" "$work/XeBar.app"
mkdir -p dist
rm -f dist/XeBar.zip
ditto -c -k --keepParent "$work/XeBar.app" dist/XeBar.zip
(cd dist && shasum -a 256 XeBar.zip | tee XeBar.zip.sha256)
