#!/usr/bin/env python3
"""Copy recorded sessions to the Supabase MIDI ingest function."""

import argparse
from contextlib import ExitStack, closing
from getpass import getpass
import json
from pathlib import Path
import re
import sqlite3
import subprocess
import sys
import time
from urllib.error import HTTPError
from urllib.request import HTTPRedirectHandler, Request, build_opener


DEFAULT_DB = Path.home() / "Library/Application Support/PianoListener/practice.sqlite3"
KEYCHAIN_SERVICE = "PianoListener MIDI upload"
BATCH_SIZE = 500
MAX_BYTES = 4 * 1024 * 1024
# The listener starts a new session only after a strictly longer gap.
SESSION_GAP_NS = 15 * 60 * 1_000_000_000


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def wire_row(row):
    # Keep SQLite's signed 64-bit IDs and nanoseconds exact through JavaScript.
    return {
        key: str(value) if value is not None and (key == "id" or key.endswith(("_id", "_ns"))) else value
        for key, value in dict(row).items()
    }


def encode_batches(session, connections, events):
    batch = {
        "session": session,
        "connections": [connections[key] for key in dict.fromkeys(e["connection_id"] for e in events)],
        "events": events,
    }
    payload = json.dumps(batch, separators=(",", ":")).encode()
    if len(payload) <= MAX_BYTES:
        yield payload, len(events), int(events[-1]["id"])
    elif len(events) == 1:
        raise ValueError("A single event exceeds the upload size limit.")
    else:
        mid = len(events) // 2
        yield from encode_batches(session, connections, events[:mid])
        yield from encode_batches(session, connections, events[mid:])


def read_batches(db, session_id, after_event_id):
    session = db.execute("SELECT * FROM sessions WHERE id = ?", (session_id,)).fetchone()
    if session is None:
        raise ValueError(f"Session {session_id} does not exist.")
    connections = {}
    for row in db.execute("""
        SELECT * FROM connections WHERE id IN (
            SELECT DISTINCT connection_id FROM events WHERE session_id = ? AND id > ?
        )
    """, (session_id, after_event_id)):
        connections[str(row["id"])] = wire_row(row)

    cursor = db.execute("""
        SELECT id, connection_id, received_ns, hex(raw) AS raw_hex, type,
               channel, note, velocity, controller, value
        FROM events WHERE session_id = ? AND id > ? ORDER BY id
    """, (session_id, after_event_id))
    while rows := cursor.fetchmany(BATCH_SIZE):
        yield from encode_batches(wire_row(session), connections, [wire_row(row) for row in rows])


def read_token(project_ref, allow_prompt):
    lookup = subprocess.run(
        ["/usr/bin/security", "find-generic-password", "-s", KEYCHAIN_SERVICE,
         "-a", project_ref, "-w"],
        capture_output=True, text=True, check=False, timeout=15,
    )
    if lookup.returncode == 0:
        token = lookup.stdout.strip()
    elif allow_prompt:
        token = getpass("MIDI upload token: ")
    else:
        raise ValueError("The MIDI upload token is unavailable in Keychain.")
    if not re.fullmatch(r"[0-9a-f]{64}", token):
        raise ValueError("The upload token must be 64 lowercase hexadecimal characters.")
    return token


def upload(opener, project_ref, token, payload, count):
    url = f"https://{project_ref}.supabase.co/functions/v1/midi-ingest"
    request = Request(url, data=payload, headers={
        "Authorization": f"Bearer {token}", "Content-Type": "application/json",
    })
    with opener.open(request, timeout=30) as response:
        if json.load(response).get("received") != count:
            raise ValueError("The server did not acknowledge the batch.")


def sync_state(path, dry_run):
    if dry_run and not path.exists():
        return None
    if dry_run:
        return sqlite3.connect(path.as_uri() + "?mode=ro", uri=True)

    state = sqlite3.connect(path)
    with state:
        state.execute("""
            CREATE TABLE IF NOT EXISTS sync_progress (
                project_ref TEXT NOT NULL,
                session_id INTEGER NOT NULL,
                event_id INTEGER NOT NULL,
                PRIMARY KEY (project_ref, session_id)
            )
        """)
    return state


def ready_sessions(db, state, project_ref, from_session, before_ns):
    progress = {}
    if state is not None:
        progress = dict(state.execute(
            "SELECT session_id, event_id FROM sync_progress WHERE project_ref = ?",
            (project_ref,),
        ))
    rows = db.execute("""
        SELECT s.id, (SELECT max(e.id) FROM events e WHERE e.session_id = s.id)
        FROM sessions s
        WHERE s.id >= :from_session AND (:before_ns IS NULL OR s.last_ns < :before_ns)
        ORDER BY s.id
    """, {"from_session": from_session, "before_ns": before_ns})
    return [
        (session_id, progress.get(session_id, 0))
        for session_id, last_event_id in rows
        if last_event_id is not None and last_event_id > progress.get(session_id, 0)
    ]


def acknowledge(state, project_ref, session_id, event_id):
    with state:
        state.execute("""
            INSERT INTO sync_progress VALUES (?, ?, ?)
            ON CONFLICT (project_ref, session_id) DO UPDATE
            SET event_id = max(sync_progress.event_id, excluded.event_id)
        """, (project_ref, session_id, event_id))


def session_number(value):
    number = int(value)
    if not 1 <= number < 2**63:
        raise argparse.ArgumentTypeError("Session IDs must be positive 64-bit integers.")
    return number


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--db", type=Path, default=DEFAULT_DB)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--session", type=session_number)
    mode.add_argument("--automatic", action="store_true", help="Sync sessions idle for over 15 minutes.")
    parser.add_argument("--include-active", action="store_true",
                        help="Include in-progress sessions in automatic sync.")
    parser.add_argument("--from-session", type=session_number, default=1, metavar="ID",
                        help="Earliest session to include in automatic sync.")
    parser.add_argument("--project-ref")
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    if args.include_active and not args.automatic:
        parser.error("--include-active requires --automatic.")
    if (args.automatic or not args.dry_run) and not re.fullmatch(r"[a-z0-9]{20}", args.project_ref or ""):
        parser.error("--project-ref must be a 20-character Supabase project reference.")

    events = 0
    token = None
    opener = build_opener(NoRedirect())
    try:
        path = args.db.expanduser().resolve()
        with ExitStack() as stack:
            db = stack.enter_context(closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True)))
            db.row_factory = sqlite3.Row
            db.execute("BEGIN")
            state = None
            if args.automatic:
                state = sync_state(path.with_suffix(path.suffix + ".sync-state"), args.dry_run)
                if state is not None:
                    stack.enter_context(closing(state))
                cutoff = None if args.include_active else time.time_ns() - SESSION_GAP_NS
                sessions = ready_sessions(db, state, args.project_ref, args.from_session, cutoff)
            else:
                sessions = [(args.session, 0)]
            if not sessions and args.dry_run:
                print("No sessions need syncing.")
            for session_id, after_event_id in sessions:
                session_events = batches = 0
                for payload, count, last_event_id in read_batches(db, session_id, after_event_id):
                    if not args.dry_run:
                        if token is None:
                            token = read_token(args.project_ref, allow_prompt=not args.automatic)
                        upload(opener, args.project_ref, token, payload, count)
                        if state is not None:
                            acknowledge(state, args.project_ref, session_id, last_event_id)
                    events += count
                    session_events += count
                    batches += 1
                verb = "would upload" if args.dry_run else "uploaded"
                print(f"Session {session_id}: {verb} {session_events} events in {batches} batches.")
    except HTTPError as error:
        retry = "Automatic sync will retry on its next run." if args.automatic else "Rerun to retry."
        sys.exit(f"Upload stopped after {events} acknowledged events (HTTP {error.code}). "
                 + retry)
    except (OSError, ValueError, sqlite3.Error, subprocess.TimeoutExpired) as error:
        sys.exit(f"Sync stopped after {events} acknowledged events: {error}")


if __name__ == "__main__":
    main()
