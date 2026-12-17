import importlib.util
import io
import json
from pathlib import Path
import sqlite3
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch
from urllib.error import HTTPError


path = Path(__file__).resolve().parents[1] / "scripts/sync-session.py"
spec = importlib.util.spec_from_file_location("sync_session", path)
sync = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sync)


class AutomaticSyncTest(unittest.TestCase):
    def test_resume_and_incremental_uploads(self):
        now = 1_797_523_272_000_000_003
        project = "a" * 20
        cutoff = now - sync.SESSION_GAP_NS
        with TemporaryDirectory() as workdir:
            db_path = Path(workdir) / "practice.sqlite3"
            with sqlite3.connect(db_path) as db:
                db.executescript("""
                    CREATE TABLE sessions (id, device, first_ns, last_ns);
                    CREATE TABLE connections (id, device, endpoint_uid, opened_ns, closed_ns, end_reason);
                    CREATE TABLE events (id, session_id, connection_id, received_ns, raw,
                                         type, channel, note, velocity, controller, value);
                    INSERT INTO connections VALUES (1, 'piano', -1, 1, NULL, NULL);
                """)
                db.executemany("INSERT INTO sessions VALUES (?, 'piano', 1, ?)", [
                    (1, cutoff - 2), (2, cutoff - 1), (3, cutoff), (4, cutoff + 1),
                ])
                db.executemany("""
                    INSERT INTO events VALUES (?, ?, 1, ?, x'904040', 'note_on', 1, 64, 64, NULL, NULL)
                """, [(1, 1, 1), (2, 2, cutoff - 2), (3, 2, cutoff - 1), (4, 2, cutoff - 1),
                      (5, 3, cutoff), (6, 4, cutoff + 1)])
            db.close()
            state = db_path.with_suffix(".sqlite3.sync-state")
            args = [
                str(path), "--automatic", "--project-ref", project, "--db", str(db_path),
                "--from-session", "2",
            ]
            uploads = []

            def send(_opener, _project, _token, payload, _count):
                events = json.loads(payload)["events"]
                uploads.append([int(event["id"]) for event in events])
                if uploads == [[2, 3], [4]]:
                    raise HTTPError("example", 503, "Unavailable", None, None)

            with patch.object(sys, "argv", args + ["--dry-run"]), \
                    patch.object(sync.time, "time_ns", return_value=now), \
                    patch.object(sync, "BATCH_SIZE", 2), \
                    patch.object(sync, "upload", side_effect=send), \
                    patch.object(sync, "read_token", return_value="test-token") as lookup, \
                    patch.object(sys, "stdout", new_callable=io.StringIO) as output:
                sync.main()
                self.assertIn("Session 2: would upload 3 events in 2 batches", output.getvalue())
                self.assertFalse(state.exists())
                self.assertEqual(uploads, [])
                lookup.assert_not_called()

                sys.argv.pop()
                with self.assertRaisesRegex(SystemExit, "2 acknowledged events"):
                    sync.main()
                self.assertEqual(uploads, [[2, 3], [4]])

                sync.main()
                self.assertEqual(uploads, [[2, 3], [4], [4]])
                lookup.reset_mock()
                sync.main()
                self.assertEqual(uploads, [[2, 3], [4], [4]])
                lookup.assert_not_called()

                # One nanosecond later, the session that was exactly at the boundary is due.
                with patch.object(sync.time, "time_ns", return_value=now + 1):
                    sync.main()
                self.assertEqual(uploads, [[2, 3], [4], [4], [5]])

                sys.argv.append("--include-active")
                sync.main()
                self.assertEqual(uploads, [[2, 3], [4], [4], [5], [6]])
                with sqlite3.connect(db_path) as db:
                    db.execute("UPDATE sessions SET last_ns = ? WHERE id = 4", (now,))
                    db.execute("""
                        INSERT INTO events VALUES (?, ?, ?, ?, x'904040', 'note_on', 1, 64, 64, NULL, NULL)
                    """, (7, 4, 1, now))
                db.close()
                sync.main()
                self.assertEqual(uploads, [[2, 3], [4], [4], [5], [6], [7]])
                lookup.reset_mock()
                sync.main()
                self.assertEqual(uploads, [[2, 3], [4], [4], [5], [6], [7]])
                lookup.assert_not_called()


if __name__ == "__main__":
    unittest.main()
