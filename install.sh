#!/bin/bash
# Installs, updates or removes XeBar.
#
#   curl -fsSL https://raw.githubusercontent.com/palermostest25/XeBar/main/install.sh | bash
#   curl -fsSL https://raw.githubusercontent.com/palermostest25/XeBar/main/install.sh | bash -s -- --uninstall
#
# It downloads one file, compares it with the SHA-256 below and checks who signed it before anything is installed.
# No certificate is added to this Mac and no macOS security setting is changed.
VERSION=0.2.0
SHA256=18d01a4d8d9a234cdccaa38728cc25f367be4a369c6dd175531b663c253407ad
CERTIFICATE=72c4420cd55f8dd601b42e9c8b248ec722d03bc8
URL="https://github.com/palermostest25/XeBar/releases/download/personal-$VERSION/XeBar.zip"

APP_ID=io.github.palermostest25.XeBar
HELPER_ID=$APP_ID.Helper
APP=/Applications/XeBar.app
HELPER_FOLDER=/Library/PrivilegedHelperTools/$HELPER_ID
HELPER=$HELPER_FOLDER/XeBarHelper
PLIST=/Library/LaunchDaemons/$HELPER_ID.plist
STORE="/Library/Application Support/XeBar"

set -euo pipefail

say() { printf '%s\n' "$*"; }
stop() { printf 'XeBar was not installed: %s\n' "$*" >&2; exit 1; }

signed() { # path, identifier
    /usr/bin/codesign --verify --strict -R="identifier \"$2\" and certificate leaf = H\"$CERTIFICATE\"" "$1" 2>/dev/null
}

# Replacing the helper is safe between restarts, but not while it is writing.
refuse_while_working() {
    local phase
    phase=$(sudo /usr/bin/plutil -extract phase raw -o - "$STORE/journal.json" 2>/dev/null || true)
    case $phase in
        preparing | backingUp | staging | swapping | installingGraphics | restoring)
            sudo /bin/launchctl print "system/$HELPER_ID" 2>/dev/null | grep -q 'pid = ' || return 0
            stop "an update is running. Wait for it to finish, then run this command again." ;;
    esac
}

stop_xebar() {
    /usr/bin/pkill -x XeBar || true
    if sudo /bin/launchctl print "system/$HELPER_ID" >/dev/null 2>&1; then
        sudo /bin/launchctl bootout "system/$HELPER_ID" 2>/dev/null || true
        for _ in 1 2 3 4 5 6 7 8 9 10; do
            sudo /bin/launchctl print "system/$HELPER_ID" >/dev/null 2>&1 || break
            sleep 1
        done
    fi
}

uninstall() {
    refuse_while_working
    stop_xebar
    sudo /bin/rm -rf "$PLIST" "$HELPER_FOLDER" "$APP"
    say "XeBar was removed. The graphics drivers stay installed, and your backups stay in $STORE."
}

# Never waits longer than two minutes for an answer.
helper_answers() {
    local check waited=0
    "$APP/Contents/MacOS/XeBar" --check-helper &
    check=$!
    while kill -0 "$check" 2>/dev/null; do
        [ "$waited" -lt 120 ] || { kill -9 "$check" 2>/dev/null; wait "$check" 2>/dev/null; return 1; }
        sleep 1
        waited=$((waited + 1))
    done
    wait "$check"
}

install_xebar() {
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
    say "Downloading XeBar $VERSION..."
    /usr/bin/curl -fsSL --retry 3 --connect-timeout 20 --speed-limit 1000 --speed-time 60 -o "$work/XeBar.zip" "$URL" || stop "the download failed. Check the internet connection and try again."
    [ "$(/usr/bin/shasum -a 256 "$work/XeBar.zip" | cut -d ' ' -f 1)" = "$SHA256" ] || stop "the downloaded file is not the published one."
    /usr/bin/ditto -x -k "$work/XeBar.zip" "$work/files"

    say "Installing. macOS asks for your administrator password."
    refuse_while_working
    # From here on root owns the files, so nothing can swap them between the check and the installation.
    staged=$(sudo /usr/bin/mktemp -d /Library/PrivilegedHelperTools/.XeBar.XXXXXX 2>/dev/null) || {
        sudo /usr/bin/install -d -o root -g wheel -m 755 /Library/PrivilegedHelperTools
        staged=$(sudo /usr/bin/mktemp -d /Library/PrivilegedHelperTools/.XeBar.XXXXXX)
    }
    trap 'rm -rf "$work"; sudo /bin/rm -rf "$staged"' EXIT
    sudo /bin/chmod 755 "$staged"
    sudo /usr/bin/ditto "$work/files/XeBar.app" "$staged/XeBar.app"
    sudo /usr/sbin/chown -R root:wheel "$staged/XeBar.app"
    sudo /bin/chmod -R go-w "$staged/XeBar.app"
    signed "$staged/XeBar.app" "$APP_ID" || stop "the app does not carry the expected signature."
    signed "$staged/XeBar.app/Contents/MacOS/XeBarHelper" "$HELPER_ID" || stop "the helper does not carry the expected signature."

    stop_xebar
    sudo /bin/rm -rf "$HELPER_FOLDER"
    sudo /usr/bin/install -d -o root -g wheel -m 755 "$HELPER_FOLDER"
    sudo /usr/bin/install -o root -g wheel -m 755 "$staged/XeBar.app/Contents/MacOS/XeBarHelper" "$HELPER"
    sudo /usr/bin/install -o root -g wheel -m 644 "$staged/XeBar.app/Contents/Resources/catalog.signed.json" "$HELPER_FOLDER/catalog.signed.json"
    sudo /usr/bin/tee "$PLIST" >/dev/null <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key><string>$HELPER_ID</string>
	<key>Program</key><string>$HELPER</string>
	<key>MachServices</key><dict><key>$HELPER_ID</key><true/></dict>
	<key>AssociatedBundleIdentifiers</key><array><string>$APP_ID</string></array>
	<key>RunAtLoad</key><true/>
	<key>ProcessType</key><string>Interactive</string>
</dict>
</plist>
PLIST
    sudo /usr/sbin/chown root:wheel "$PLIST"
    sudo /bin/chmod 644 "$PLIST"
    sudo /bin/rm -rf "$APP"
    sudo /bin/mv "$staged/XeBar.app" "$APP"
    sudo /bin/launchctl enable "system/$HELPER_ID"
    sudo /bin/launchctl bootstrap system "$PLIST" || stop "macOS did not start the helper. Restart this Mac and run this command again."

    say "Checking the helper..."
    helper_answers || stop "the helper does not answer. Restart this Mac and run this command again."
    /usr/bin/open "$APP"
    say "XeBar $VERSION is installed. Look for the chip in the menu bar."
}

# Everything runs from here, so a download that is cut short does nothing.
main() {
    [ "$(uname -s)" = Darwin ] || stop "this is not a Mac."
    [ "$(/usr/bin/sw_vers -productVersion | cut -d . -f 1)" -ge 14 ] || stop "it needs macOS 14 or later."
    [ "$(id -u)" -ne 0 ] || stop "run the command without sudo."
    case ${1:-} in
        --uninstall) uninstall ;;
        "") install_xebar ;;
        *) stop "unknown option $1" ;;
    esac
}
main "$@"
