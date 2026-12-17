#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
label=local.piano-listener
domain="gui/$(id -u)"
support="$HOME/Library/Application Support/PianoListener"
agents="$HOME/Library/LaunchAgents"
plist="$agents/$label.plist"
arguments=("$support/piano-listener")
existing_arguments=""
usage="Usage: scripts/install-agent.sh [--local-only | --sync-project PROJECT_REF [--sync-from-session ID] [--sync-live]]"
case "${1:-}" in
    "")
        if [[ -f "$plist" ]]; then
            existing_arguments=$(plutil -extract ProgramArguments json -o - "$plist")
        fi
        ;;
    --local-only)
        if [[ $# -ne 1 ]]; then
            echo "--local-only takes no additional arguments" >&2
            exit 2
        fi
        ;;
    --sync-project)
        project="${2:-}"
        if [[ ! "$project" =~ ^[a-z0-9]{20}$ ]]; then
            echo "$usage" >&2
            exit 2
        fi
        shift 2
        first_session=1
        if [[ "${1:-}" == --sync-from-session ]]; then
            first_session="${2:-}"
            if [[ ! "$first_session" =~ ^[1-9][0-9]{0,18}$ ||
                ( ${#first_session} -eq 19 && "$first_session" > 9223372036854775807 ) ]]; then
                echo "$usage" >&2
                exit 2
            fi
            shift 2
        fi
        arguments+=(--sync-project "$project" --sync-from-session "$first_session")
        if [[ "${1:-}" == --sync-live ]]; then
            arguments+=(--sync-live)
            shift
        fi
        if [[ $# -ne 0 ]]; then
            echo "$usage" >&2
            exit 2
        fi
        ;;
    *)
        echo "$usage" >&2
        exit 2
        ;;
esac
swift build -c release
mkdir -p "$support" "$agents"
stage=$(mktemp -d "$support/install.XXXXXX")
trap 'rm -rf "$stage"' EXIT
install -m 755 "$(swift build -c release --show-bin-path)/piano-listener" "$stage/piano-listener"
install -m 644 scripts/sync-session.py "$stage/sync-session.py"
config="$stage/agent.plist"
plutil -create xml1 "$config"
plutil -insert Label -string "$label" "$config"
if [[ -n "${existing_arguments:-}" ]]; then
    plutil -insert ProgramArguments -json "$existing_arguments" "$config"
else
    plutil -insert ProgramArguments -json '[]' "$config"
    for index in "${!arguments[@]}"; do
        plutil -insert "ProgramArguments.$index" -string "${arguments[$index]}" "$config"
    done
fi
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
mv -f "$stage/sync-session.py" "$support/sync-session.py"
install -m 644 "$config" "$plist"
launchctl enable "$domain/$label"
launchctl bootstrap "$domain" "$plist"
