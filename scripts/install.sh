#!/bin/bash
# Builds Murmur.app, installs it to ~/Applications and launches it (menu bar app).
set -euo pipefail
cd "$(dirname "$0")/.."

BUNDLE_ID="com.dreamx.murmur"
APP="$HOME/Applications/Murmur.app"

swift build -c release

# A stable local certificate keeps macOS permissions (mic, system audio) across rebuilds; with an ad-hoc
# signature every rebuild makes macOS ask again, and a prompt left unanswered leaves the recording silent.
SIGN_ID="$(security find-identity 2>/dev/null | awk '/"Murmur Local Signing"/ && !x {x=$2} END {print x}' || true)"
if [ -z "$SIGN_ID" ]; then
    echo "No \"Murmur Local Signing\" certificate: ad-hoc signature, macOS will ask for permissions again."
fi

# Build and sign the new bundle aside: if that fails, the installed app is untouched and keeps running.
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/Murmur.app/Contents/MacOS"
cp .build/release/murmur "$STAGE/Murmur.app/Contents/MacOS/murmur"
cp Resources/Info.plist "$STAGE/Murmur.app/Contents/Info.plist"
mkdir -p "$STAGE/Murmur.app/Contents/Resources/skills"
cp -R Resources/en.lproj Resources/ru.lproj "$STAGE/Murmur.app/Contents/Resources/"
cp -R skills/murmur-meeting-notes "$STAGE/Murmur.app/Contents/Resources/skills/"
codesign --force --sign "${SIGN_ID:--}" --identifier "$BUNDLE_ID" "$STAGE/Murmur.app"

# Copy next to the old one first, so that replacing it is just a rename.
mkdir -p "$(dirname "$APP")"
rm -rf "$APP.new"
ditto "$STAGE/Murmur.app" "$APP.new"

osascript -e "quit app id \"$BUNDLE_ID\"" 2>/dev/null || true
for _ in $(seq 1 60); do  # closing a recording may take a while
    pgrep -f "^$APP/Contents/MacOS/murmur" >/dev/null || break
    sleep 1
done
if pgrep -f "^$APP/Contents/MacOS/murmur" >/dev/null; then
    echo "Murmur is still running: quit it and run again. The installed version was not touched."
    rm -rf "$APP.new"
    exit 1
fi

rm -rf "$APP.old"
if [ -e "$APP" ]; then mv "$APP" "$APP.old"; fi
mv "$APP.new" "$APP"
rm -rf "$APP.old"

open "$APP"
echo "Installed $APP — look for the mic icon in the menu bar."
echo "Logs: tail -f ~/Library/Logs/Murmur.log"
