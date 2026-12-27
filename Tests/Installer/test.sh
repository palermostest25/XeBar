#!/bin/bash
# Installs, attacks, updates and removes XeBar on a disposable CI Mac. It changes the system, so it refuses to run anywhere else.
#   test.sh throwaway   builds and signs with a certificate made on the spot
#   test.sh published   runs the published install command
set -euo pipefail
[ "${CI:-}" = true ] && [ "${RUNNER_ENVIRONMENT:-}" = github-hosted ] || { echo "Only for disposable CI Macs"; exit 1; }
cd "$(dirname "$0")/../.."
MODE=$1 HELPER=io.github.palermostest25.XeBar.Helper APP_ID=io.github.palermostest25.XeBar
T=$(mktemp -d)
step() { printf '\n== %s\n' "$*"; }
fails() { if "$@"; then echo "should have failed: $*"; exit 1; fi; }

if [ "$MODE" = throwaway ]; then
    step "Certificate, build and signature"
    export KEYCHAIN_PASSWORD=$(openssl rand -hex 16)
    certificate=$(scripts/personal-certificate.sh "$T/signing.keychain-db")
    sed -i '' "s/personalCertificate = \"[0-9a-f]*\"/personalCertificate = \"$certificate\"/" Sources/XeBarCore/HelperAPI.swift
    scripts/build.sh | tail -2
    scripts/sign-personal.sh dist/XeBar.app "$T/signing.keychain-db"
    sed -e "s/^SHA256=.*/SHA256=$(cut -d ' ' -f 1 dist/XeBar.zip.sha256)/" -e "s/^CERTIFICATE=.*/CERTIFICATE=$certificate/" -e "s|^URL=.*|URL=file://$PWD/dist/XeBar.zip|" install.sh > "$T/install.sh"

    step "The installer refuses wrong files"
    sed "s/^SHA256=.*/SHA256=$(printf '0%.0s' {1..64})/" "$T/install.sh" > "$T/wrong-digest.sh"
    fails bash "$T/wrong-digest.sh"
    sed "s/^CERTIFICATE=.*/CERTIFICATE=$(printf 'a%.0s' {1..40})/" "$T/install.sh" > "$T/wrong-signer.sh"
    fails bash "$T/wrong-signer.sh"
    [ ! -e /Applications/XeBar.app ] && [ ! -e "/Library/LaunchDaemons/$HELPER.plist" ]
    run() { bash -s -- "$@" < "$T/install.sh"; }
else
    run() { curl -fsSL https://raw.githubusercontent.com/palermostest25/XeBar/main/install.sh | bash -s -- "$@"; }
fi

step "Install"
run || { sudo log show --last 3m --style compact --predicate "subsystem == '$HELPER' or process == 'XeBarHelper'" | tail -40; exit 1; }
sleep 5
pgrep -x XeBar
codesign -dvv /Applications/XeBar.app 2>&1 | grep -E 'Authority|Identifier|flags'
[ "$(stat -f '%Su:%Sg %Lp' "/Library/PrivilegedHelperTools/$HELPER/XeBarHelper")" = "root:wheel 755" ]
[ "$(stat -f '%Su:%Sg %Lp' "/Library/PrivilegedHelperTools/$HELPER")" = "root:wheel 755" ]
[ "$(stat -f '%Su:%Sg %Lp' "/Library/LaunchDaemons/$HELPER.plist")" = "root:wheel 644" ]
sudo launchctl print "system/$HELPER" | grep -E 'state|program|pid'
[ -z "$(ls -A /Library/PrivilegedHelperTools | grep '^.XeBar' || true)" ]

step "Only the app may talk to the helper"
swiftc -o "$T/caller" Tests/Installer/caller.swift
request='{"inspect":{}}'
cp "$T/caller" "$T/adhoc"; codesign --force --sign - --identifier "$APP_ID" "$T/adhoc"
status=0; "$T/adhoc" "$request" || status=$?; [ $status -eq 3 ]
KEYCHAIN_PASSWORD=other scripts/personal-certificate.sh "$T/other.keychain-db" > "$T/other"
sign_with() { # keychain, password, fingerprint, identifier, file
    security unlock-keychain -p "$2" "$1"
    security list-keychains -d user -s "$1" login.keychain-db
    codesign --force --timestamp=none --keychain "$1" --sign "$3" --identifier "$4" "$5"
}
cp "$T/caller" "$T/stranger"; sign_with "$T/other.keychain-db" other "$(cat "$T/other")" "$APP_ID" "$T/stranger"
status=0; "$T/stranger" "$request" || status=$?; [ $status -eq 3 ]
if [ "$MODE" = throwaway ]; then
    cp "$T/caller" "$T/wrongname"; sign_with "$T/signing.keychain-db" "$KEYCHAIN_PASSWORD" "$certificate" example.other "$T/wrongname"
    status=0; "$T/wrongname" "$request" || status=$?; [ $status -eq 3 ]
    # Control: the same program is answered when it is signed like the app, so the refusals above are about identity.
    cp "$T/caller" "$T/genuine"; sign_with "$T/signing.keychain-db" "$KEYCHAIN_PASSWORD" "$certificate" "$APP_ID" "$T/genuine"
    "$T/genuine" "$request" | grep '^answered' | cut -c 1-120
    # Even then, a change needs an administrator's authorization.
    "$T/genuine" '{"backup":{}}' | tee "$T/denied"; grep -q failure "$T/denied"
fi

step "Installing again replaces the running version"
run
/Applications/XeBar.app/Contents/MacOS/XeBar --check-helper

step "The helper starts again after a crash"
sudo pkill -9 -x XeBarHelper
sleep 11
/Applications/XeBar.app/Contents/MacOS/XeBar --check-helper

step "Remove"
run --uninstall
[ ! -e /Applications/XeBar.app ] && [ ! -e "/Library/LaunchDaemons/$HELPER.plist" ] && [ ! -e "/Library/PrivilegedHelperTools/$HELPER" ]
fails sudo launchctl print "system/$HELPER" >/dev/null 2>&1
echo "All installer checks passed"
