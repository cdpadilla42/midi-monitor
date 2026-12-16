# Local MIDI listener

A Swift command-line program runs as a per-user background service at login. It subscribes to the selected piano through Core MIDI and writes to a local SQLite database. The observed input is Portable Grand Port1. The same executable can run in the foreground during development.

## Sessions

The first playing event opens a session. Note presses, note releases and performance controls such as pedal changes count as activity. Start a new session when the next playing event arrives more than 15 minutes after the previous one. Exactly 15 minutes belongs to the same session. Compare timestamps on arrival, so the service needs no recurring session timer. Use the last playing event as the session end for reporting.

Device attachment and MIDI maintenance traffic, including Active Sensing and clock, do not start or extend sessions. By default, discard repetitive maintenance messages before storage. Observe device changes and reconnect to the selected source when available. On a reconnect or process restart, consult the most recent committed activity for that piano and apply the same gap rule. Record connection interruptions so later analysis can leave interrupted note durations unknown.

## Capture and storage

Copy each incoming packet and its timestamp into a bounded queue. A worker decodes individual messages, preserves their order within each packet, and inserts them in small SQLite transactions. Wake the writer when data arrives. Flush a partial batch promptly and drain pending events on a normal shutdown. Surface queue overflow or storage errors so a gap in the record is visible.

Use a sessions table for the session ID, device identity, and first and last playing timestamps. Use an events table for the session ID, event order, receive time, original message bytes and decoded fields. Store UTC time for comparisons across restarts and retain high-resolution timing for musical analysis. Update the session and insert its events in the same transaction. Represent a zero-velocity MIDI 1.0 Note On as a release while retaining the original bytes.

## Verification

Check a repeated note under sustain, an idle keyboard sending Active Sensing, a short reconnect, and gaps just below, exactly at, and just above 15 minutes. Verify the boundary with supplied event timestamps. Measure CPU and resident memory with the piano disconnected, connected but idle, and during sustained playing. Check that memory stays bounded and idle traffic causes no recurring database writes.
