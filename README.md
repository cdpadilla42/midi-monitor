# Piano Listener

A Swift command-line tool for recording MIDI 1.0 input on macOS. It keeps practice history in SQLite and starts a new session on the first playing event after **more than 15 minutes** of inactivity. A short disconnect or listener restart can continue the same session. Each connection gets its own ID.

See which keys I’ve been playing on [Piano Heatmap](https://dev.chrisdpadilla.com/piano-heatmap), or browse the [Piano Heatmap source directory](https://github.com/cdpadilla42/chrisdpadilla.com/tree/main/features/piano-heatmap).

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

Each event has an increasing ID, UTC time in nanoseconds since the Unix epoch, connection ID, message bytes, type and channel where applicable. The note, velocity, controller and value columns decode common piano events. The raw column contains complete MIDI messages, including the status byte when running status was used. MIDI timing clock and Active Sensing are discarded. System messages outside an active session can have a null session ID. A zero-velocity Note On is classified as a release. Each connection stores the Core MIDI endpoint UID.

## Sync a session to Supabase

Sync is optional. The uploader opens SQLite read-only and sends up to 500 events per request, with their connection metadata. Use the same source UUID whenever you retry or resync the same SQLite database.

```sh
swift run piano-listener sync --session 1 --dry-run
swift run piano-listener sync --session 1 --project-ref YOUR_PROJECT_REF
```

The uploader reads the token from a generic password item in macOS Keychain named `PianoListener MIDI upload` with the project reference as its account. A manual run can prompt privately for the token if the item is absent.

### Automatic sync on macOS

When configured for sync, the listener runs its `sync` command in a separate process at startup and once a minute while your Mac is awake. The uploader sends a session after **more than 15 minutes** without playing activity. It records the last acknowledged event for each session in a separate local SQLite file and resumes from there on the next run after a failure. A check with nothing to upload makes zero cloud requests. Background sync uses the Keychain item.

```sh
# Preview which sessions would upload, starting at the chosen session ID.
swift run piano-listener sync --automatic --project-ref YOUR_PROJECT_REF --from-session 3 --dry-run
# Enable sync in the login service for session 3 and later. Omitting the ID includes all completed sessions.
scripts/install-agent.sh --sync-project YOUR_PROJECT_REF --sync-from-session 3
```

Add `--sync-live` to the install command to send new events once a minute during play. The listener still uses the 15-minute rule to start a new session. Live sync uses the same checkpoints and sends a batch only when there are new events.

Sync messages appear in the same `listener.log` as capture messages. Reinstalling with no arguments keeps the current sync configuration. To return to local-only capture:

```sh
scripts/install-agent.sh --local-only
```

### Configure hosting

Apply the checked-in migrations and deploy the ingest function using Supabase CLI v3:

```sh
supabase login
supabase db push --dry-run --remote=YOUR_PROJECT_REF
supabase db push --remote=YOUR_PROJECT_REF
supabase functions deploy midi-ingest --remote=YOUR_PROJECT_REF --use-api
```

Create your login under Authentication → Users in the Supabase dashboard. Copy its user ID for `MIDI_OWNER_ID`. Generate a one-time upload token, its hash, and a source UUID on your Mac:

```sh
token="$(openssl rand -hex 32)"
printf 'Upload token: %s\n' "$token"
printf 'MIDI_UPLOAD_TOKEN_SHA256: %s\n' "$(printf '%s' "$token" | shasum -a 256 | cut -d ' ' -f 1)"
printf 'MIDI_SOURCE_ID: %s\n' "$(uuidgen | tr '[:upper:]' '[:lower:]')"
unset token
```

Set `MIDI_OWNER_ID`, `MIDI_SOURCE_ID`, and `MIDI_UPLOAD_TOKEN_SHA256` in the dashboard under Edge Function Secrets. Keep the upload token in Keychain and rotate it by replacing its hash in Supabase. The function assigns every upload to that owner and source. Signed-in users have read access to their own rows. Use a separate project to rehearse with a different SQLite database.

This uses hosted Postgres, Auth, and one Edge Function on the Free plan. To monitor storage, check Database Size in the project's Usage view. A cloud outage or pause leaves the recording on SQLite, ready for the next upload attempt.

### Configure read-only access for Piano Heatmap

Piano Heatmap was previously called Piano Feed, and the database names still use the old name. The `midi_feed` schema gives `piano_feed_reader` access to two views for a single listener source. The login starts disabled. As a database administrator, add the owner and source IDs to `midi_feed.source`, set the reader password with `\password piano_feed_reader` in `psql`, then enable login with `alter role piano_feed_reader login;`.

Use that role with the Supabase transaction pooler in `MIDI_SUPABASE_DATABASE_URL` on the site server. Set `MIDI_SUPABASE_CA_CERT_BASE64` to the base64-encoded Supabase database root certificate so the client verifies TLS. The shared pooler username is `piano_feed_reader.<project-ref>`. Keep these settings on the server and enable them only for deployments that should show the heatmap. The role can read individual events, but the site counts key presses inside the database and publishes only a relative shade for each key.

## Export a local preview

The preview command writes up to three excerpts from completed sessions to JSON. Use it to inspect recordings offline. [Piano Heatmap](https://dev.chrisdpadilla.com/piano-heatmap) reads through Supabase and doesn't play recordings.

```sh
swift run piano-listener export-preview --output /tmp/practice-preview.json
```

## Develop

```sh
swift test
swift run piano-listener --list
swift run piano-listener --device 'Your MIDI port name' --db /tmp/piano-dev.sqlite3
```

Use the exact port name shown by `--list` with `--device`. Use Ctrl-C to drain the foreground listener and exit. Use a separate development database while the login service is running.

Start in [Capture](Sources/PianoListener/Capture) for MIDI input, decoding, and recording. [Sync](Sources/PianoListener/Sync) reads the recording in batches and saves progress after Supabase acknowledges each batch. [Preview](Sources/PianoListener/Preview) turns the local recording into playable excerpts.
