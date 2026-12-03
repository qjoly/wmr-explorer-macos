#!/bin/sh
# Installs WMR Desk for the current user, from the folder `make dist` produced: the app, started at
# every login. Uses nothing but what macOS ships.
set -e
here=$(cd "$(dirname "$0")" && pwd)
app="$HOME/Applications/WMRDesk.app"

mkdir -p "$HOME/Applications"
# A previous version stops before it is replaced.
launchctl bootout "gui/$(id -u)/io.github.wmr-explorer.desk" 2>/dev/null || true
ditto "$here/WMRDesk.app" "$app"
# Marked as downloaded, macOS would refuse to open it.
xattr -dr com.apple.quarantine "$app" 2>/dev/null || true
"$app/Contents/MacOS/wmr_desk" --install-agent
echo "WMR Desk is installed. Grant it Screen Recording and Accessibility in System Settings > Privacy & Security."
