#!/bin/sh
# Installs WMR Desk for the current user, from the folder `make dist` produced: the app, and the
# agent that starts it at login. Uses nothing but what macOS ships.
set -e
here=$(cd "$(dirname "$0")" && pwd)
label=io.github.wmr-explorer.desk
app="$HOME/Applications/WMRDesk.app"
agent="$HOME/Library/LaunchAgents/$label.plist"

mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents"
# A previous version stops before it is replaced.
launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
ditto "$here/WMRDesk.app" "$app"
# Marked as downloaded, macOS would refuse to open it.
xattr -dr com.apple.quarantine "$app" 2>/dev/null || true
sed -e "s|@APP@|$app|" -e "s|@HOME@|$HOME|" "$here/launchagent.plist.in" > "$agent"
launchctl bootstrap "gui/$(id -u)" "$agent"
# Makes macOS show the two privacy prompts.
open -n "$app" --args --request-permissions
echo "WMR Desk is installed. Grant it Screen Recording and Accessibility in System Settings > Privacy & Security."
