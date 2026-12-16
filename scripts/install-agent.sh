#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
label=local.piano-listener
domain="gui/$(id -u)"
support="$HOME/Library/Application Support/PianoListener"
agents="$HOME/Library/LaunchAgents"
plist="$agents/$label.plist"
swift build -c release
mkdir -p "$support" "$agents"
stage=$(mktemp -d "$support/install.XXXXXX")
trap 'rm -rf "$stage"' EXIT
install -m 755 "$(swift build -c release --show-bin-path)/piano-listener" "$stage/piano-listener"
config="$stage/agent.plist"
plutil -create xml1 "$config"
plutil -insert Label -string "$label" "$config"
plutil -insert ProgramArguments -json '[]' "$config"
plutil -insert ProgramArguments.0 -string "$support/piano-listener" "$config"
plutil -insert RunAtLoad -bool true "$config"
plutil -insert KeepAlive -bool true "$config"
plutil -insert StandardErrorPath -string "$support/listener.log" "$config"
plutil -lint "$config"
if launchctl print "$domain/$label" >/dev/null 2>&1; then
    launchctl bootout "$domain/$label"
    deadline=$((SECONDS + 20))
    while launchctl print "$domain/$label" >/dev/null 2>&1; do
        if (( SECONDS >= deadline )); then
            echo "Previous listener is still stopping" >&2
            exit 1
        fi
        sleep 0.2
    done
fi
mv -f "$stage/piano-listener" "$support/piano-listener"
install -m 644 "$config" "$plist"
launchctl enable "$domain/$label"
launchctl bootstrap "$domain" "$plist"
