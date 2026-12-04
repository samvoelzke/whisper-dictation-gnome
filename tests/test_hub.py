#!/usr/bin/env python3
"""Tests for dictation/hub.py: sync logic against an in-memory fake hub, and
the security checks (private addresses only, certificate pinning, token file).

Run:  python3 -m unittest discover -s tests
Stdlib only. The TLS pinning test needs the `openssl` CLI (skipped otherwise).
"""
import hashlib
import json
import os
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "dictation"))

import hub  # noqa: E402


class FakeHub:
    """Mimics the hub's file API: global rev counter, per-file rev + sha,
    If-Match optimistic locking (only checked when the path has a row)."""

    def __init__(self):
        self.rev = 0
        self.rows: dict[str, dict] = {}
        self.data: dict[str, bytes] = {}
        self.puts: list[tuple[str, object]] = []
        self.before_put = None      # hook to simulate a concurrent writer

    def _bump(self) -> int:
        self.rev += 1
        return self.rev

    # server-side helpers
    def write(self, path: str, data: bytes) -> int:
        rev = self._bump()
        self.data[path] = data
        self.rows[path] = {"path": path, "rev": rev, "sha256": hashlib.sha256(data).hexdigest(),
                           "size": len(data), "deleted": False}
        return rev

    def remove(self, path: str) -> int:
        rev = self._bump()
        self.data.pop(path, None)
        self.rows[path] = {"path": path, "rev": rev, "sha256": "", "size": 0, "deleted": True}
        return rev

    # client API used by SyncEngine
    def changes(self, since, wait=0):
        files = sorted((r for r in self.rows.values() if r["rev"] > since), key=lambda r: r["rev"])
        return {"rev": self.rev, "files": [dict(f) for f in files]}

    def fetch_to_part(self, path, dest: Path) -> str:
        if path not in self.data:
            raise hub.HubError("not found", 404)
        part = dest.with_name(dest.name + ".part")
        part.parent.mkdir(parents=True, exist_ok=True)
        part.write_bytes(self.data[path])
        return hashlib.sha256(self.data[path]).hexdigest()

    def put_file(self, path, data, if_match=None) -> int:
        if self.before_put:
            hook, self.before_put = self.before_put, None
            hook()
        if isinstance(data, Path):
            data = data.read_bytes()
        row = self.rows.get(path)
        if if_match is not None and row and row["rev"] != if_match:
            raise hub.ConflictError(row["rev"])
        self.puts.append((path, if_match))
        return self.write(path, data)

    def delete_file(self, path) -> int:
        return self.remove(path)


class SyncTestBase(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="hubtest-"))
        self.data = self.tmp / "data"
        (self.data / "recordings").mkdir(parents=True)
        (self.data / "inbox").mkdir()
        self.state = self.tmp / "state.json"
        self.fake = FakeHub()
        self.busy: set[str] = set()
        self.log = mock.patch.object(hub, "log").start()
        self.addCleanup(mock.patch.stopall)

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def engine(self):
        return hub.SyncEngine(self.fake, self.data, self.state, hub_id="test",
                              busy=lambda: set(self.busy))

    def sync(self, **kw):
        return self.engine().sync(**kw)

    def local(self, rel: str) -> Path:
        return self.data / rel

    def write_local(self, rel: str, text: str) -> None:
        p = self.local(rel)
        p.write_text(text)
        # make sure mtime changes even within the same clock tick
        st = p.stat()
        os.utime(p, ns=(st.st_atime_ns, st.st_mtime_ns + 1_000_000))


class TestSyncEngine(SyncTestBase):
    def test_upload_new_local_files_then_noop(self):
        self.write_local("recordings/20260101-100000_A.opus", "AUDIO")
        self.write_local("recordings/20260101-100000_A.meta.json", "{}")
        self.write_local("tasks.json", "[]")
        st = self.sync()
        self.assertEqual(st.get("uploaded"), 3)
        self.assertEqual(self.fake.data["tasks.json"], b"[]")
        # meta.json goes last so other clients never list a recording without audio
        self.assertEqual(self.fake.puts[-1][0], "recordings/20260101-100000_A.meta.json")
        self.assertEqual(self.sync(), {})

    def test_download_new_remote_files(self):
        self.fake.write("recordings/20260101-100000_B.m4a", b"M4A")
        self.fake.write("recordings/20260101-100000_B.meta.json", b'{"audio": "x"}')
        self.fake.write("inbox/abc.json", b"{}")
        self.fake.write("assistant.json", b"[]")
        st = self.sync()
        self.assertEqual(st.get("downloaded"), 4)
        self.assertEqual(self.local("recordings/20260101-100000_B.m4a").read_bytes(), b"M4A")
        self.assertFalse(list(self.data.rglob("*.part")))
        self.assertEqual(self.sync(), {})

    def test_remote_change_downloads_when_local_unchanged(self):
        self.fake.write("tasks.json", b"v1")
        self.sync()
        self.fake.write("tasks.json", b"v2")
        self.assertEqual(self.sync().get("downloaded"), 1)
        self.assertEqual(self.local("tasks.json").read_text(), "v2")

    def test_local_change_uploads_with_if_match(self):
        rev = self.fake.write("tasks.json", b"v1")
        self.sync()
        self.write_local("tasks.json", "v2-local")
        self.assertEqual(self.sync().get("uploaded"), 1)
        self.assertEqual(self.fake.data["tasks.json"], b"v2-local")
        self.assertEqual(self.fake.puts[-1], ("tasks.json", rev))

    def test_remote_delete_removes_unchanged_local(self):
        self.fake.write("inbox/x.json", b"{}")
        self.sync()
        self.fake.remove("inbox/x.json")
        self.assertEqual(self.sync().get("deleted_local"), 1)
        self.assertFalse(self.local("inbox/x.json").exists())

    def test_local_delete_removes_remote(self):
        self.fake.write("inbox/y.json", b"{}")
        self.sync()
        self.local("inbox/y.json").unlink()
        self.assertEqual(self.sync().get("deleted_remote"), 1)
        self.assertTrue(self.fake.rows["inbox/y.json"]["deleted"])

    def test_remote_delete_but_local_edit_is_kept_and_reuploaded(self):
        self.fake.write("tasks.json", b"v1")
        self.sync()
        self.fake.remove("tasks.json")
        self.write_local("tasks.json", "edited")
        self.assertEqual(self.sync().get("uploaded"), 1)
        self.assertEqual(self.fake.data["tasks.json"], b"edited")

    def test_both_changed_remote_wins_local_kept_as_conflict_copy(self):
        self.fake.write("tasks.json", b"v1")
        self.sync()
        self.fake.write("tasks.json", b"remote-v2")
        self.write_local("tasks.json", "local-v2")
        st = self.sync()
        self.assertEqual(st.get("conflicts"), 1)
        self.assertEqual(self.local("tasks.json").read_text(), "remote-v2")
        copies = list(self.data.glob("tasks.json.conflict-*"))
        self.assertEqual(len(copies), 1)
        self.assertEqual(copies[0].read_text(), "local-v2")
        # conflict copies are never uploaded
        self.assertEqual(self.sync(), {})
        self.assertNotIn(copies[0].name, self.fake.data)

    def test_409_on_put_keeps_both(self):
        self.fake.write("assistant.json", b"v1")
        self.sync()
        self.write_local("assistant.json", "local")
        # another device writes between our /changes and our PUT
        self.fake.before_put = lambda: self.fake.write("assistant.json", b"other-device")
        st = self.sync()
        self.assertEqual(st.get("conflicts"), 1)
        self.assertEqual(self.local("assistant.json").read_text(), "other-device")
        self.assertEqual(self.fake.data["assistant.json"], b"other-device")
        self.assertTrue(list(self.data.glob("assistant.json.conflict-*")))

    def test_busy_recording_is_skipped(self):
        self.busy = {"20260101-100000_Live"}
        self.write_local("recordings/20260101-100000_Live.opus", "growing")
        self.write_local("recordings/20260101-100000_Live-2.opus", "other")
        st = self.sync()
        self.assertEqual(st.get("skipped_busy"), 1)
        self.assertNotIn("recordings/20260101-100000_Live.opus", self.fake.data)
        self.assertIn("recordings/20260101-100000_Live-2.opus", self.fake.data)
        self.busy = set()
        self.assertEqual(self.sync().get("uploaded"), 1)

    def test_temp_and_foreign_files_ignored(self):
        for name in ("recordings/a.opus.part", "recordings/.x.json.123.tmp",
                     "recordings/b.json.conflict-20260101-000000", "memory.db", "config.json"):
            self.write_local(name, "x")
        (self.data / "hub").mkdir()
        self.write_local("hub/hub.db", "secret")
        self.fake.write("hub/cert.pem", b"x")         # must never be pulled either
        self.assertEqual(self.sync(), {})
        self.assertEqual(self.fake.puts, [])
        self.assertFalse((self.data / "hub" / "cert.pem").exists())

    def test_local_wins_for_job_results(self):
        base = "recordings/20260101-100000_C"
        self.fake.write(f"{base}.progress.json", b'{"status":"queued"}')
        self.sync()
        self.fake.write(f"{base}.progress.json", b'{"status":"running","percent":50}')
        self.write_local(f"{base}.progress.json", '{"status":"done"}')
        st = self.sync(prefix=f"{base}.", local_wins=True)
        self.assertEqual(st.get("uploaded"), 1)
        self.assertEqual(self.fake.data[f"{base}.progress.json"], b'{"status":"done"}')
        self.assertFalse(list(self.data.rglob("*.conflict-*")))

    def test_prefix_limits_scope(self):
        self.write_local("recordings/20260101-100000_D.txt", "d")
        self.write_local("tasks.json", "t")
        self.sync(prefix="recordings/20260101-100000_D.")
        self.assertIn("recordings/20260101-100000_D.txt", self.fake.data)
        self.assertNotIn("tasks.json", self.fake.data)

    def test_state_file_and_hash_cache(self):
        self.write_local("tasks.json", "t")
        self.sync()
        st = json.loads(self.state.read_text())
        self.assertEqual(st["synced"]["tasks.json"]["sha256"], hashlib.sha256(b"t").hexdigest())
        with mock.patch.object(hub.hashlib, "sha256", side_effect=AssertionError("re-hashed")):
            # unchanged size+mtime: served from the cache, no hashing
            self.assertEqual(self.sync(), {})
        # the cursor only moves via /changes (never skips foreign writes)
        self.assertEqual(json.loads(self.state.read_text())["rev"], self.fake.rev)

    def test_hub_reset_never_deletes_local_files(self):
        self.fake.write("inbox/keep.json", b"{}")
        self.fake.write("tasks.json", b"t")
        self.sync()
        fresh = FakeHub()                   # hub restored empty: rev went backwards
        fresh.write("tasks.json", b"t")
        self.fake = fresh
        self.sync()
        self.assertTrue(self.local("inbox/keep.json").exists())
        self.assertEqual(fresh.data.get("inbox/keep.json"), b"{}")  # uploaded again

    def test_changes_paging(self):
        with mock.patch.object(hub, "CHANGES_PAGE", 2):
            orig = self.fake.changes

            def paged(since, wait=0):
                r = orig(since, wait)
                r["files"] = r["files"][:2]
                return r
            self.fake.changes = paged
            for i in range(5):
                self.fake.write(f"inbox/{i}.json", b"{}")
            self.assertEqual(self.sync().get("downloaded"), 5)


class TestPaths(unittest.TestCase):
    def test_is_synced_path(self):
        ok = ["tasks.json", "assistant.json", "recordings/20260101-1_A.opus",
              "recordings/x.meta.json", "inbox/abc.json", "inbox/abc.png"]
        bad = ["hub/hub.db", "hub", "recordings/../x", "../etc/passwd", "/abs",
               "recordings/sub/x", "recordings/.hidden", "recordings/a.part",
               "inbox/a.tmp", "memory.db", "", "recordings/", "tasks.json.conflict-1"]
        for p in ok:
            self.assertTrue(hub.is_synced_path(p), p)
        for p in bad:
            self.assertFalse(hub.is_synced_path(p), p)


class TestSecurity(unittest.TestCase):
    FP = "ab" * 32

    def test_only_private_hosts(self):
        for host in ("192.168.178.22", "10.66.66.1", "172.16.0.5", "172.31.255.1", "nas.local"):
            self.assertTrue(hub.check_host(host))
        for host in ("8.8.8.8", "172.32.0.1", "127.0.0.1", "example.com", "nas.fritz.box",
                     "192.169.0.1", "::1", "2001:db8::1", "", "evil.local.example.com"):
            with self.assertRaises(hub.NotPrivateError, msg=host):
                hub.check_host(host)

    def test_client_refuses_public_host(self):
        with self.assertRaises(hub.NotPrivateError):
            hub.HubClient("1.1.1.1", 8765, self.FP, "tok")

    def test_local_name_resolving_public_is_refused(self):
        c = hub.HubClient("nas.local", 8765, self.FP, "tok")
        with mock.patch.object(hub.socket, "getaddrinfo",
                               return_value=[(2, 1, 6, "", ("93.184.216.34", 8765))]):
            with self.assertRaises(hub.NotPrivateError):
                c.health()

    def test_fingerprint_format(self):
        self.assertEqual(hub.normalize_fingerprint("AB:" * 31 + "AB"), self.FP)
        with self.assertRaises(hub.HubError):
            hub.normalize_fingerprint("abcd")

    def test_parse_link(self):
        info = hub.parse_link("whisperhub://pair?host=192.168.178.22&port=8765&fp="
                              + self.FP + "&code=123456&name=Linux%20Test")
        self.assertEqual(info, {"host": "192.168.178.22", "port": 8765, "fingerprint": self.FP,
                                "code": "123456", "name": "Linux Test"})
        with self.assertRaises(hub.HubError):
            hub.parse_link("https://example.com/pair?host=x")

    def test_token_file_is_private(self):
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp, True)
        with mock.patch.object(hub, "TOKEN_FILE", tmp / "hub-token"), \
                mock.patch.dict(os.environ, {"WHISPER_HUB_TOKEN_STORE": "file"}):
            self.assertEqual(hub.save_token("secret-token"), "file")
            self.assertEqual((tmp / "hub-token").stat().st_mode & 0o777, 0o600)
            self.assertEqual(hub.load_token(), "secret-token")
            hub.delete_token()
            self.assertFalse((tmp / "hub-token").exists())


@unittest.skipUnless(shutil.which("openssl"), "openssl CLI needed for a test certificate")
class TestPinning(unittest.TestCase):
    """A real local TLS server: a wrong fingerprint must abort the connection
    before any HTTP bytes (and thus the token) are sent."""

    @classmethod
    def setUpClass(cls):
        cls.tmp = Path(tempfile.mkdtemp())
        cert, key = cls.tmp / "c.pem", cls.tmp / "k.pem"
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout",
                        str(key), "-out", str(cert), "-days", "1", "-subj", "/CN=test"],
                       check=True, capture_output=True)
        cls.fp = hashlib.sha256(ssl.PEM_cert_to_DER_cert(cert.read_text())).hexdigest()
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(cert, key)
        cls.received: list[bytes] = []
        cls.sock = socket.socket()
        cls.sock.bind(("127.0.0.1", 0))
        cls.sock.listen(5)
        cls.port = cls.sock.getsockname()[1]

        def serve():
            while True:
                try:
                    raw, _ = cls.sock.accept()
                except OSError:
                    return
                try:
                    with ctx.wrap_socket(raw, server_side=True) as conn:
                        conn.settimeout(2)
                        data = b""
                        try:
                            while b"\r\n\r\n" not in data:
                                chunk = conn.recv(4096)
                                if not chunk:
                                    break
                                data += chunk
                        except (OSError, ssl.SSLError):
                            pass
                        cls.received.append(data)
                        if data:
                            body = b'{"ok": true, "version": "test", "rev": 1, "workers": []}'
                            conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
                                         b"Content-Length: " + str(len(body)).encode()
                                         + b"\r\nConnection: close\r\n\r\n" + body)
                except (OSError, ssl.SSLError):
                    cls.received.append(b"")
        threading.Thread(target=serve, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.sock.close()
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def setUp(self):
        # Loopback stands in for the LAN address in this test only.
        real = hub.is_private_ip
        p = mock.patch.object(hub, "is_private_ip", lambda a: a == "127.0.0.1" or real(a))
        p.start()
        self.addCleanup(p.stop)
        self.received.clear()

    def test_wrong_fingerprint_refused_before_sending(self):
        c = hub.HubClient("127.0.0.1", self.port, "00" * 32, "SECRET-TOKEN")
        with self.assertRaises(hub.PinError):
            c.changes(0)
        import time
        for _ in range(40):
            if self.received:
                break
            time.sleep(0.05)
        self.assertTrue(all(b"SECRET-TOKEN" not in r and b"GET" not in r for r in self.received))

    def test_correct_fingerprint_works(self):
        c = hub.HubClient("127.0.0.1", self.port, self.fp)
        self.assertEqual(c.health()["version"], "test")


class FakeJobHub(FakeHub):
    """FakeHub plus the job endpoints the worker uses."""

    def __init__(self):
        super().__init__()
        self.done_calls: list[tuple[int, bool, object]] = []
        self.fail_calls: list[tuple[int, str]] = []

    def done(self, job_id, post_done=False, result=None):
        self.done_calls.append((job_id, post_done, result))

    def fail(self, job_id, error):
        self.fail_calls.append((job_id, error))

    def progress(self, job_id, **fields):
        pass

    def get_file(self, path, dest: Path) -> str:
        if path not in self.data:
            raise hub.HubError("not found", 404)
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(self.data[path])
        return hashlib.sha256(self.data[path]).hexdigest()


class TestGlobalJobs(SyncTestBase):
    """assistant / inbox / task_ask / forget_fact / memory_learn on Linux."""

    def setUp(self):
        super().setUp()
        self.fake = FakeJobHub()
        for name, value in (("STATE_FILE", self.state), ("CACHE_DIR", self.tmp / "cache"),
                            ("FACTS_MARKER", self.tmp / "cache" / "hub-facts.json"),
                            ("JOBS_DIR", self.tmp / "jobs")):
            mock.patch.object(hub, name, value).start()
        self.calls: list[list[str]] = []
        self.answers: dict[str, dict] = {}

        def fake_run(worker, args, timeout=0):
            self.calls.append(list(args))
            return self.answers.get(args[0], {})
        mock.patch.object(hub.Worker, "_run_recorder", fake_run).start()
        mock.patch.object(hub.Worker, "_learn_later", lambda self: None).start()
        self.worker = hub.Worker(data_dir=self.data)

    def run_job(self, kind, params):
        self.worker.handle(self.fake, {"id": 7, "kind": kind, "base": "", "params": params},
                           {"hub_enabled": True})

    def test_assistant_reports_entry(self):
        entry = {"q": "Was steht an?", "a": "Reports [Q1]", "sources": [], "at": "x"}
        self.answers["assistant"] = dict(entry, extra=1)
        self.run_job("assistant", {"question": "Was steht an?"})
        self.assertEqual(self.calls[0], ["assistant", "--question", "Was steht an?"])
        self.assertEqual(self.fake.done_calls, [(7, True, {"entry": entry})])

    def test_inbox_downloads_image_and_reports_result(self):
        self.fake.write("inbox/uploads/abc.png", b"PNG")
        self.answers["inbox-add"] = {"id": "1", "title": "Mail", "mine": 2, "updated": 1,
                                     "summary": "s", "list": [], "tasks": 2}
        self.run_job("inbox", {"text": "Hallo", "image": "inbox/uploads/abc.png"})
        args = self.calls[0]
        self.assertIn("--image", args)
        self.assertEqual(self.fake.done_calls[0][2],
                         {"id": "1", "title": "Mail", "mine": 2, "updated": 1,
                          "summary": "s", "list": []})
        self.assertFalse(Path(args[args.index("--image") + 1]).exists())  # temp removed

    def test_inbox_rejects_paths_outside_inbox(self):
        self.run_job("inbox", {"text": "", "image": "../etc/passwd"})
        self.assertEqual(self.fake.done_calls, [])
        self.assertEqual(len(self.fake.fail_calls), 1)

    def test_task_ask_passes_id(self):
        self.answers["task-ask"] = {"answer": "So geht's"}
        self.run_job("task_ask", {"task": "rec:20261203-1_X#2", "question": "Wie?", "title": "T"})
        self.assertEqual(self.calls[0][:3], ["task-ask", "--task-id", "rec:20261203-1_X#2"])
        self.assertEqual(self.fake.done_calls[0][2], {"answer": "So geht's"})

    def test_forget_fact_own_and_foreign(self):
        self.run_job("forget_fact", {"id": "linux:5"})
        self.assertEqual(self.calls[0], ["memory-forget", "--id", "5"])
        self.run_job("forget_fact", {"id": "12"})           # learned on the Mac
        self.assertEqual(self.calls[1], ["memory-forget", "--origin", "12"])
        self.assertEqual(len(self.fake.done_calls), 2)

    def test_memory_learn_reports_count(self):
        self.answers["memory-sync"] = {"facts": 4}
        self.run_job("memory_learn", {})
        self.assertEqual(self.calls[0][:2], ["memory-sync", "--learn"])
        self.assertEqual(self.fake.done_calls[0][2], {"facts": 4})

    def _facts_db(self):
        sys.path.insert(0, str(ROOT / "dictation"))
        import memory
        con = memory.connect(self.data / "memory.db")
        con.execute("INSERT INTO facts(subject, text, updated) VALUES('Björn', "
                    "'Björn ist der Chef.', '2026-12-04')")
        con.commit()
        con.close()
        return memory

    def shared(self):
        return json.loads(self.fake.data["memory/facts.json"])

    def test_first_publish(self):
        self._facts_db()
        state = {}
        self.assertTrue(hub.sync_facts(self.fake, self.data, state))
        self.assertEqual(self.shared(), [{"id": "linux:1", "subject": "Björn",
                                          "text": "Björn ist der Chef.", "updated": "2026-12-04"}])
        self.assertFalse(hub.sync_facts(self.fake, self.data, state))  # unchanged

    def test_merges_with_the_macs_facts_and_learns_them(self):
        memory = self._facts_db()
        self.fake.write("memory/facts.json", json.dumps(
            [{"id": "3", "subject": "Kunde", "text": "Praxis Weber ist Kunde.",
              "updated": "2026-12-01"}]).encode())
        state = {}
        self.assertTrue(hub.sync_facts(self.fake, self.data, state))
        ids = [e["id"] for e in self.shared()]
        self.assertEqual(sorted(ids), ["3", "linux:1"])
        # the Mac's fact is now part of the local memory, ours stays ours
        con = memory.connect(self.data / "memory.db")
        rows = {r["text"]: r["origin"] for r in con.execute("SELECT text, origin FROM facts")}
        con.close()
        self.assertEqual(rows, {"Björn ist der Chef.": None, "Praxis Weber ist Kunde.": "3"})
        # export only contains our own facts (no echo of the Mac's)
        own = json.loads(memory.export_facts(self.data / "memory.db", "linux:"))
        self.assertEqual([e["id"] for e in own], ["linux:1"])

    def test_mac_overwrites_then_merge_again(self):
        self._facts_db()
        state = {}
        hub.sync_facts(self.fake, self.data, state)
        # the Mac exports only its own list
        rev = self.fake.write("memory/facts.json", json.dumps(
            [{"id": "7", "subject": "X", "text": "Neu vom Mac.", "updated": "u"}]).encode())
        state["facts_remote"] = {"rev": rev, "sha256": self.fake.rows["memory/facts.json"]["sha256"],
                                 "deleted": False}
        self.assertTrue(hub.sync_facts(self.fake, self.data, state))
        self.assertEqual(sorted(e["id"] for e in self.shared()), ["7", "linux:1"])

    def test_forgotten_foreign_fact_stays_out(self):
        memory = self._facts_db()
        self.fake.write("memory/facts.json", json.dumps(
            [{"id": "3", "subject": "K", "text": "Falsch.", "updated": "u"}]).encode())
        state = {}
        hub.sync_facts(self.fake, self.data, state)
        with mock.patch.object(memory, "DB_PATH", self.data / "memory.db"):
            memory.forget_origin("3")
        hub.sync_facts(self.fake, self.data, state)
        self.assertEqual([e["id"] for e in self.shared()], ["linux:1"])
        con = memory.connect(self.data / "memory.db")
        self.assertEqual(con.execute("SELECT COUNT(*) FROM facts WHERE origin='3'").fetchone()[0], 0)
        con.close()

    def test_concurrent_change_is_not_overwritten(self):
        self._facts_db()
        state = {}
        hub.sync_facts(self.fake, self.data, state)
        self.fake.before_put = lambda: self.fake.write("memory/facts.json", b'[{"id": "9"}]')
        con_path = self.data / "memory.db"
        import sqlite3
        c = sqlite3.connect(con_path)
        c.execute("INSERT INTO facts(subject, text, updated) VALUES('A','Neu.','x')")
        c.commit()
        c.close()
        self.assertFalse(hub.sync_facts(self.fake, self.data, state))
        self.assertEqual(self.fake.data["memory/facts.json"], b'[{"id": "9"}]')
        self.assertTrue(hub.sync_facts(self.fake, self.data, state))   # next round merges
        self.assertIn("9", [e["id"] for e in self.shared()])


if __name__ == "__main__":
    unittest.main()
