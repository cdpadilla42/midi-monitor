# Piano Listener

A macOS background listener for the MIDI 1.0 input named `Portable Grand Port1`. It keeps practice history in SQLite and starts a new session on the first playing event after **more than 15 minutes** of inactivity. A short disconnect or listener restart can continue the same session. Each connection gets its own ID.

## Run at login

From this directory on macOS 13 or later with the Swift command-line tools installed:

```sh
scripts/install-agent.sh
launchctl print "gui/$(id -u)/local.piano-listener"
```

The installer builds the release executable, installs it under `~/Library/Application Support/PianoListener`, and starts a per-user LaunchAgent. Rerun it after a code change. The listener waits for its source when the keyboard is unplugged. Errors appear in `listener.log` alongside the database.

To stop the service and disable future automatic starts:

```sh
launchctl disable "gui/$(id -u)/local.piano-listener"
launchctl bootout "gui/$(id -u)/local.piano-listener"
```

## Read your data

```sh
db="$HOME/Library/Application Support/PianoListener/practice.sqlite3"
/usr/bin/sqlite3 -readonly -header -column "$db" \
  "SELECT id, device, datetime(first_ns / 1000000000, 'unixepoch', 'localtime') AS started,
          round((last_ns - first_ns) / 60000000000.0, 1) AS minutes
   FROM sessions ORDER BY id DESC LIMIT 10;"
/usr/bin/sqlite3 -readonly -header -column "$db" \
  "SELECT note, count(*) AS presses FROM events WHERE type='note_on'
   GROUP BY note ORDER BY presses DESC, note LIMIT 10;"
```

Each event has an increasing ID, UTC time in nanoseconds since the Unix epoch, connection ID, message bytes, type and channel where applicable. The note, velocity, controller and value columns decode common piano events. The raw column contains complete MIDI messages, including the status byte when running status was used. MIDI timing clock and Active Sensing are discarded. System messages outside an active session can have a null session ID. A zero-velocity Note On is classified as a release. The first iteration identifies the piano by its exact port display name and stores the Core MIDI endpoint UID on each connection.

## Develop

```sh
swift test
swift run piano-listener --list
swift run piano-listener --device 'Portable Grand Port1' --db /tmp/piano-dev.sqlite3
```

Use Ctrl-C to drain the foreground listener and exit. Use a separate development database while the login service is running. The capture design is in [docs/listener-design.md](docs/listener-design.md).
