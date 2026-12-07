"""Whisper Hub – shared recordings library + job queue on the home NAS.

See ../API.md. Run as `hub serve` (container default) or `hub pair "<device>"`.
Only reachable inside the home network: docker publishes the port on the LAN and
WireGuard addresses only, TLS uses a self-signed certificate that clients pin.
"""

import asyncio
import datetime as dt
import hashlib
import ipaddress
import json
import os
import secrets
import shutil
import sqlite3
import sys
import threading
import time
from pathlib import Path
from typing import Any

DATA = Path(os.environ.get("HUB_DATA", "/data"))
HUB_DIR = DATA / "hub"
DB_PATH = HUB_DIR / "hub.db"
CERT = HUB_DIR / "cert.pem"
KEY = HUB_DIR / "key.pem"
PORT = int(os.environ.get("HUB_PORT", "8765"))
PUBLIC_HOST = os.environ.get("HUB_HOST", "192.168.178.22")
FALLBACK_AFTER = int(os.environ.get("HUB_FALLBACK_AFTER", "900"))  # seconds
VERSION = "1.0"
LEASE = 600

for d in (DATA / "recordings", DATA / "inbox", HUB_DIR):
    d.mkdir(parents=True, exist_ok=True)

# ── database ─────────────────────────────────────────────────────────────────

_lock = threading.RLock()


def db() -> sqlite3.Connection:
    conn = sqlite3.connect(DB_PATH, timeout=30, isolation_level=None, check_same_thread=False)
    conn.row_factory = sqlite3.Row
    return conn


_conn = db()
_conn.executescript(
    """
    PRAGMA journal_mode=WAL;
    CREATE TABLE IF NOT EXISTS kv(k TEXT PRIMARY KEY, v TEXT);
    CREATE TABLE IF NOT EXISTS devices(id TEXT PRIMARY KEY, name TEXT, platform TEXT, token_hash TEXT UNIQUE,
        created TEXT, last_seen TEXT, revoked INTEGER DEFAULT 0);
    CREATE TABLE IF NOT EXISTS pair_codes(code_hash TEXT PRIMARY KEY, device TEXT, expires REAL);
    CREATE TABLE IF NOT EXISTS files(path TEXT PRIMARY KEY, rev INTEGER, sha256 TEXT, size INTEGER, deleted INTEGER DEFAULT 0);
    CREATE INDEX IF NOT EXISTS files_rev ON files(rev);
    CREATE TABLE IF NOT EXISTS jobs(id INTEGER PRIMARY KEY, kind TEXT, base TEXT, params TEXT, status TEXT,
        worker TEXT, lease_until REAL, attempts INTEGER DEFAULT 0, created REAL, updated REAL, error TEXT);
    CREATE TABLE IF NOT EXISTS workers(name TEXT PRIMARY KEY, device_id TEXT, speed REAL, kinds TEXT, last_seen REAL);
    """
)
try:
    _conn.execute("ALTER TABLE jobs ADD COLUMN result TEXT")
except sqlite3.OperationalError:
    pass

RECORDING_KINDS = ("transcribe", "post", "ask")
GLOBAL_KINDS = ("assistant", "inbox", "task_ask", "forget_fact", "memory_learn")
ALL_KINDS = RECORDING_KINDS + GLOBAL_KINDS


def q(sql: str, args: tuple = ()) -> list[sqlite3.Row]:
    with _lock:
        return list(_conn.execute(sql, args))


def x(sql: str, args: tuple = ()) -> int:
    with _lock:
        cur = _conn.execute(sql, args)
        return cur.lastrowid or 0


def next_rev() -> int:
    with _lock:
        row = _conn.execute("SELECT v FROM kv WHERE k='rev'").fetchone()
        rev = int(row["v"]) + 1 if row else 1
        _conn.execute("INSERT OR REPLACE INTO kv(k, v) VALUES('rev', ?)", (str(rev),))
        return rev


def current_rev() -> int:
    row = q("SELECT v FROM kv WHERE k='rev'")
    return int(row[0]["v"]) if row else 0


def now_iso() -> str:
    return dt.datetime.now().replace(microsecond=0).isoformat()


# ── files ────────────────────────────────────────────────────────────────────

def safe_path(rel: str) -> Path:
    rel = rel.strip("/")
    if not rel or ".." in Path(rel).parts or rel.startswith("hub/") or rel == "hub":
        raise ValueError("bad path")
    path = (DATA / rel).resolve()
    if DATA.resolve() not in path.parents:
        raise ValueError("bad path")
    return path


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def record_file(rel: str, deleted: bool = False) -> int:
    path = DATA / rel
    rev = next_rev()
    if deleted or not path.exists():
        x("INSERT OR REPLACE INTO files(path, rev, sha256, size, deleted) VALUES(?,?,?,?,1)", (rel, rev, "", 0))
    else:
        x("INSERT OR REPLACE INTO files(path, rev, sha256, size, deleted) VALUES(?,?,?,?,0)",
          (rel, rev, sha256_file(path), path.stat().st_size))
    return rev


def write_file_atomic(rel: str, data: bytes) -> int:
    path = safe_path(rel)
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".part")
    tmp.write_bytes(data)
    tmp.replace(path)
    return record_file(rel)


def scan_library() -> None:
    """Adopt files that appeared outside the API (e.g. copied onto the share)."""
    known = {r["path"]: r for r in q("SELECT path, size, deleted FROM files")}
    for path in DATA.rglob("*"):
        if not path.is_file() or HUB_DIR in path.parents or path.name.endswith(".part"):
            continue
        rel = str(path.relative_to(DATA))
        row = known.get(rel)
        if row is None or row["deleted"] or row["size"] != path.stat().st_size:
            record_file(rel)
    for rel, row in known.items():
        if not row["deleted"] and not (DATA / rel).exists():
            record_file(rel, deleted=True)


# ── devices & auth ───────────────────────────────────────────────────────────

def token_hash(token: str) -> str:
    return hashlib.sha256(token.encode()).hexdigest()


def create_pair_code(device: str) -> str:
    code = f"{secrets.randbelow(10**6):06d}"
    x("INSERT OR REPLACE INTO pair_codes(code_hash, device, expires) VALUES(?,?,?)",
      (token_hash(code), device, time.time() + 600))
    return code


def fingerprint() -> str:
    from cryptography import x509
    cert = x509.load_pem_x509_certificate(CERT.read_bytes())
    from cryptography.hazmat.primitives import hashes
    return cert.fingerprint(hashes.SHA256()).hex()


def ensure_cert() -> None:
    if CERT.exists() and KEY.exists():
        return
    from cryptography import x509
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec
    from cryptography.x509.oid import NameOID

    key = ec.generate_private_key(ec.SECP256R1())
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "whisper-hub")])
    sans = [x509.DNSName("whisper-hub.local"), x509.DNSName("localhost")]
    for ip in ("192.168.178.22", "10.66.66.1", "127.0.0.1"):
        sans.append(x509.IPAddress(ipaddress.ip_address(ip)))
    cert = (
        x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(key.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=1))
        .not_valid_after(dt.datetime.now(dt.timezone.utc) + dt.timedelta(days=3650))
        .add_extension(x509.SubjectAlternativeName(sans), critical=False)
        .sign(key, hashes.SHA256())
    )
    KEY.write_bytes(key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                      serialization.NoEncryption()))
    os.chmod(KEY, 0o600)
    CERT.write_bytes(cert.public_bytes(serialization.Encoding.PEM))


# ── jobs ─────────────────────────────────────────────────────────────────────

def enqueue(kind: str, base: str, params: dict | None = None) -> int:
    existing = [] if kind in ("ask",) + GLOBAL_KINDS else q("SELECT id FROM jobs WHERE kind=? AND base=? AND status IN ('queued','claimed')", (kind, base))
    if existing:
        return int(existing[0]["id"])
    t = time.time()
    return x("INSERT INTO jobs(kind, base, params, status, created, updated) VALUES(?,?,?,?,?,?)",
             (kind, base, json.dumps(params or {}), "queued", t, t))


def expire_leases() -> None:
    t = time.time()
    x("UPDATE jobs SET status='queued', worker=NULL WHERE status='claimed' AND lease_until < ?", (t,))


def laptop_online(kind: str) -> bool:
    t = time.time() - 60
    for w in q("SELECT kinds FROM workers WHERE last_seen > ? AND name != 'hub'", (t,)):
        if kind in json.loads(w["kinds"] or "[]"):
            return True
    return False


def claim(worker: str, kinds: list[str], speed: float, device_id: str) -> dict | None:
    expire_leases()
    x("INSERT OR REPLACE INTO workers(name, device_id, speed, kinds, last_seen) VALUES(?,?,?,?,?)",
      (worker, device_id, speed, json.dumps(kinds), time.time()))
    # Let the fastest online worker win: a slower one waits while a faster one is polling.
    faster = q("SELECT name FROM workers WHERE last_seen > ? AND speed > ? AND name != ?",
               (time.time() - 30, speed, worker))
    with _lock:
        for kind in kinds:
            if worker == "hub":
                rows = q("SELECT * FROM jobs WHERE kind=? AND status='queued' AND created < ? ORDER BY id LIMIT 1",
                         (kind, time.time() - FALLBACK_AFTER))
                if rows and laptop_online(kind):
                    rows = []
            else:
                rows = [] if faster else q("SELECT * FROM jobs WHERE kind=? AND status='queued' ORDER BY id LIMIT 1", (kind,))
                if faster and not rows:
                    # still take jobs that waited long – the faster worker may be busy with something else
                    rows = q("SELECT * FROM jobs WHERE kind=? AND status='queued' AND created < ? ORDER BY id LIMIT 1",
                             (kind, time.time() - 120))
            if rows:
                job = rows[0]
                x("UPDATE jobs SET status='claimed', worker=?, lease_until=?, attempts=attempts+1, updated=? WHERE id=?",
                  (worker, time.time() + LEASE, time.time(), job["id"]))
                return {"id": job["id"], "kind": job["kind"], "base": job["base"],
                        "params": json.loads(job["params"] or "{}"), "lease_s": LEASE}
    return None


def write_progress(base: str, **fields: Any) -> None:
    rel = f"recordings/{base}.progress.json"
    path = DATA / rel
    data: dict[str, Any] = {}
    if path.exists():
        try:
            data = json.loads(path.read_text())
        except Exception:
            data = {}
    data.update(fields)
    write_file_atomic(rel, json.dumps(data, indent=2, ensure_ascii=False).encode())


def finish(job_id: int, post_done: bool = False, result: dict | None = None) -> None:
    rows = q("SELECT * FROM jobs WHERE id=?", (job_id,))
    if not rows:
        return
    job = rows[0]
    x("UPDATE jobs SET status='done', updated=?, result=? WHERE id=?",
      (time.time(), json.dumps(result, ensure_ascii=False) if result is not None else None, job_id))
    if job["kind"] == "transcribe" and not post_done:
        enqueue("post", job["base"])


def fail(job_id: int, error: str) -> None:
    rows = q("SELECT attempts FROM jobs WHERE id=?", (job_id,))
    status = "failed" if rows and rows[0]["attempts"] >= 3 else "queued"
    x("UPDATE jobs SET status=?, worker=NULL, error=?, updated=? WHERE id=?", (status, error[:500], time.time(), job_id))


# ── base names ───────────────────────────────────────────────────────────────

def make_base(title: str, created: str | None) -> str:
    try:
        when = dt.datetime.fromisoformat((created or "")[:19])
    except ValueError:
        when = dt.datetime.now()
    safe = "".join(c if c.isalnum() or c in " -_" else "_" for c in (title or "Aufnahme")).strip().replace(" ", "_")[:60]
    base = f"{when:%Y%m%d-%H%M%S}_{safe or 'Aufnahme'}"
    stem, n = base, 2
    while (DATA / "recordings" / f"{base}.meta.json").exists():
        base, n = f"{stem}-{n}", n + 1
    return base


# ── HTTP API ─────────────────────────────────────────────────────────────────

def build_app():
    from fastapi import Depends, FastAPI, File, Form, Header, HTTPException, Request, UploadFile
    from fastapi.responses import FileResponse, JSONResponse, Response

    app = FastAPI(title="Whisper Hub", version=VERSION, docs_url=None, redoc_url=None, openapi_url=None)

    def client_allowed(request: Request) -> None:
        host = request.client.host if request.client else ""
        try:
            ip = ipaddress.ip_address(host)
        except ValueError:
            raise HTTPException(403, "forbidden")
        if not (ip.is_private or ip.is_loopback):
            raise HTTPException(403, "only home network")

    def auth(request: Request, authorization: str = Header("")) -> dict:
        client_allowed(request)
        token = authorization.removeprefix("Bearer ").strip()
        rows = q("SELECT * FROM devices WHERE token_hash=? AND revoked=0", (token_hash(token),)) if token else []
        if not rows:
            raise HTTPException(401, "unauthorized")
        x("UPDATE devices SET last_seen=? WHERE id=?", (now_iso(), rows[0]["id"]))
        return dict(rows[0])

    @app.get("/v1/health")
    def health(request: Request):
        client_allowed(request)
        workers = [{"name": w["name"], "speed": w["speed"], "online": w["last_seen"] > time.time() - 60}
                   for w in q("SELECT * FROM workers")]
        return {"ok": True, "version": VERSION, "rev": current_rev(), "workers": workers}

    @app.post("/v1/pair")
    async def pair(request: Request):
        client_allowed(request)
        body = await request.json()
        code = str(body.get("code", "")).strip()
        rows = q("SELECT * FROM pair_codes WHERE code_hash=? AND expires > ?", (token_hash(code), time.time()))
        if not rows:
            raise HTTPException(403, "invalid or expired code")
        x("DELETE FROM pair_codes WHERE code_hash=?", (token_hash(code),))
        token = secrets.token_urlsafe(32)
        device_id = secrets.token_hex(8)
        name = str(body.get("device") or rows[0]["device"])[:60]
        x("INSERT INTO devices(id, name, platform, token_hash, created, last_seen) VALUES(?,?,?,?,?,?)",
          (device_id, name, str(body.get("platform", ""))[:20], token_hash(token), now_iso(), now_iso()))
        return {"token": token, "device_id": device_id}

    @app.get("/v1/changes")
    async def changes(since: int = 0, wait: int = 0, dev: dict = Depends(auth)):
        deadline = time.time() + min(max(wait, 0), 30)
        while True:
            rows = q("SELECT path, rev, sha256, size, deleted FROM files WHERE rev > ? ORDER BY rev LIMIT 5000", (since,))
            if rows or time.time() >= deadline:
                return {"rev": current_rev(), "files": [dict(r) | {"deleted": bool(r["deleted"])} for r in rows]}
            await asyncio.sleep(0.5)

    @app.get("/v1/files/{path:path}")
    def get_file(path: str, dev: dict = Depends(auth)):
        try:
            p = safe_path(path)
        except ValueError:
            raise HTTPException(400, "bad path")
        if not p.is_file():
            raise HTTPException(404, "not found")
        return FileResponse(p)

    @app.put("/v1/files/{path:path}")
    async def put_file(path: str, request: Request, if_match: str = Header(""), dev: dict = Depends(auth)):
        try:
            safe_path(path)
        except ValueError:
            raise HTTPException(400, "bad path")
        if if_match:
            rows = q("SELECT rev FROM files WHERE path=?", (path,))
            if rows and str(rows[0]["rev"]) != if_match.strip('"'):
                return JSONResponse({"error": "conflict", "rev": rows[0]["rev"]}, status_code=409)
        data = await request.body()
        rev = write_file_atomic(path, data)
        return {"rev": rev}

    @app.delete("/v1/files/{path:path}")
    def delete_file(path: str, dev: dict = Depends(auth)):
        try:
            p = safe_path(path)
        except ValueError:
            raise HTTPException(400, "bad path")
        if p.exists():
            p.unlink()
        return {"rev": record_file(path, deleted=True)}

    @app.post("/v1/recordings")
    async def create_recording(meta: str = Form(...), audio: UploadFile = File(...), transcribe: bool = Form(True),
                               dev: dict = Depends(auth)):
        try:
            m = json.loads(meta)
        except json.JSONDecodeError:
            raise HTTPException(400, "bad meta")
        base = make_base(str(m.get("title", "Aufnahme")), m.get("created"))
        ext = Path(audio.filename or "audio.m4a").suffix.lower() or ".m4a"
        if ext not in (".m4a", ".caf", ".opus", ".wav", ".mp3", ".aac", ".mp4", ".mov"):
            ext = ".m4a"
        rel_audio = f"recordings/{base}{ext}"
        target = DATA / rel_audio
        tmp = target.with_name(target.name + ".part")
        with tmp.open("wb") as f:
            while chunk := await audio.read(1 << 20):
                f.write(chunk)
        tmp.replace(target)
        record_file(rel_audio)
        m.setdefault("title", "Aufnahme")
        m.setdefault("created", now_iso())
        m["audio"] = f"{base}{ext}"
        m.setdefault("source", "iphone" if dev.get("platform") == "ios" else "import")
        m.setdefault("duration_seconds", 0)
        rev = write_file_atomic(f"recordings/{base}.meta.json", json.dumps(m, indent=2, ensure_ascii=False).encode())
        job_id = enqueue("transcribe", base) if transcribe else None
        if job_id:
            write_progress(base, status="queued", seconds_done=0, duration=m.get("duration_seconds", 0))
        return {"base": base, "rev": rev, "job_id": job_id}

    @app.delete("/v1/recordings/{base}")
    def delete_recording(base: str, dev: dict = Depends(auth)):
        if "/" in base or ".." in base:
            raise HTTPException(400, "bad base")
        for p in (DATA / "recordings").glob(f"{base}.*"):
            p.unlink()
            record_file(str(p.relative_to(DATA)), deleted=True)
        x("UPDATE jobs SET status='cancelled' WHERE base=? AND status IN ('queued','claimed')", (base,))
        return {"rev": current_rev()}

    @app.post("/v1/jobs/enqueue")
    async def enqueue_job(request: Request, dev: dict = Depends(auth)):
        body = await request.json()
        kind, base = str(body.get("kind", "")), str(body.get("base", "") or "")
        if kind not in ALL_KINDS:
            raise HTTPException(400, "bad job")
        if kind in RECORDING_KINDS and ("/" in base or not (DATA / "recordings" / f"{base}.meta.json").exists()):
            raise HTTPException(400, "unknown recording")
        return {"job_id": enqueue(kind, base, body.get("params") or {})}

    @app.post("/v1/jobs/claim")
    async def claim_job(request: Request, dev: dict = Depends(auth)):
        body = await request.json()
        worker = str(body.get("worker") or dev["name"])[:60]
        if worker == "hub":
            worker = dev["name"]
        job = claim(worker, [k for k in body.get("kinds", []) if k in ALL_KINDS],
                    float(body.get("speed", 1)), dev["id"])
        return job if job else Response(status_code=204)

    @app.post("/v1/jobs/{job_id}/progress")
    async def job_progress(job_id: int, request: Request, dev: dict = Depends(auth)):
        body = await request.json()
        rows = q("SELECT base FROM jobs WHERE id=? AND status='claimed'", (job_id,))
        if not rows:
            raise HTTPException(410, "lease lost")
        x("UPDATE jobs SET lease_until=?, updated=? WHERE id=?", (time.time() + LEASE, time.time(), job_id))
        x("UPDATE workers SET last_seen=? WHERE device_id=?", (time.time(), dev["id"]))
        if body:
            write_progress(rows[0]["base"], **{k: v for k, v in body.items() if k in ("status", "percent", "seconds_done", "duration", "model")})
        return {"ok": True}

    @app.post("/v1/jobs/{job_id}/done")
    async def job_done(job_id: int, request: Request, dev: dict = Depends(auth)):
        body = {}
        try:
            body = await request.json()
        except Exception:
            pass
        result = body.get("result")
        finish(job_id, post_done=bool(body.get("post_done")), result=result if isinstance(result, dict) else None)
        return {"ok": True}

    @app.post("/v1/jobs/{job_id}/fail")
    async def job_fail(job_id: int, request: Request, dev: dict = Depends(auth)):
        body = await request.json()
        fail(job_id, str(body.get("error", "")))
        return {"ok": True}

    @app.get("/v1/jobs/{job_id}")
    def get_job(job_id: int, dev: dict = Depends(auth)):
        rows = q("SELECT id, kind, base, status, worker, attempts, error, params, result FROM jobs WHERE id=?", (job_id,))
        if not rows:
            raise HTTPException(404, "not found")
        r = rows[0]
        return dict(r) | {"params": json.loads(r["params"] or "{}"), "result": json.loads(r["result"]) if r["result"] else None}

    @app.get("/v1/jobs")
    def list_jobs(dev: dict = Depends(auth)):
        rows = q("SELECT id, kind, base, status, worker, attempts, error, created, updated FROM jobs "
                 "WHERE status IN ('queued','claimed') OR updated > ? ORDER BY id DESC LIMIT 200", (time.time() - 86400,))
        return {"jobs": [dict(r) for r in rows]}

    return app


# ── fallback worker (on the NAS itself) ──────────────────────────────────────

def paragraphs(segments: list[tuple[float, float, str]]) -> str:
    def stamp(s: float) -> str:
        s = int(s)
        h, m, sec = s // 3600, (s % 3600) // 60, s % 60
        return f"{h}:{m:02d}:{sec:02d}" if h else f"{m:02d}:{sec:02d}"
    out, cur, start, prev_end = [], [], 0.0, 0.0
    for s, e, t in segments:
        t = t.strip()
        if not t:
            continue
        if cur and (s - prev_end > 2.0 or e - start > 45.0):
            out.append(f"[{stamp(start)}] {' '.join(cur)}")
            cur = []
        if not cur:
            start = s
        cur.append(t)
        prev_end = e
    if cur:
        out.append(f"[{stamp(start)}] {' '.join(cur)}")
    return "\n\n".join(out) + ("\n\n" if out else "")


def decode_audio(path: Path):
    """Any audio/video → 16 kHz mono float32 via ffmpeg (avoids PyAV version issues)."""
    import subprocess
    import numpy as np
    raw = subprocess.run(["ffmpeg", "-nostdin", "-loglevel", "error", "-i", str(path), "-ac", "1", "-ar", "16000",
                          "-f", "f32le", "-"], capture_output=True, check=True).stdout
    return np.frombuffer(raw, dtype=np.float32).copy()


def fallback_worker() -> None:
    model = None
    while True:
        time.sleep(30)
        job = claim("hub", ["transcribe"], 0.1, "hub")
        if not job:
            continue
        base = job["base"]
        try:
            meta = json.loads((DATA / "recordings" / f"{base}.meta.json").read_text())
            audio = DATA / "recordings" / meta["audio"]
            if model is None:
                from faster_whisper import WhisperModel
                model = WhisperModel(os.environ.get("HUB_MODEL", "large-v3-turbo"), device="cpu", compute_type="int8",
                                     cpu_threads=os.cpu_count() or 4, download_root=str(HUB_DIR / "models"))
            # Default: detect the language per segment – German and English videos alike, nothing translated.
            lang = os.environ.get("HUB_LANGUAGE", "").strip() or None
            write_progress(base, status="running", model="large-v3-turbo (NAS)", backend="faster-whisper")
            segments, info = model.transcribe(decode_audio(audio), language=lang, multilingual=lang is None,
                                              vad_filter=True, beam_size=1, condition_on_previous_text=False)
            done: list[tuple[float, float, str]] = []
            lines = []
            for seg in segments:
                done.append((seg.start, seg.end, seg.text))
                lines.append(json.dumps([round(seg.start, 2), round(seg.end, 2), seg.text.strip()], ensure_ascii=False))
                pct = int(min(100, seg.end / max(info.duration, 1) * 100))
                x("UPDATE jobs SET lease_until=? WHERE id=?", (time.time() + LEASE, job["id"]))
                if len(done) % 20 == 0:
                    write_progress(base, status="running", percent=pct, seconds_done=round(seg.end, 1), duration=round(info.duration, 1))
            write_file_atomic(f"recordings/{base}.segments.jsonl", ("\n".join(lines) + "\n").encode())
            write_file_atomic(f"recordings/{base}.txt", paragraphs(done).encode())
            if not meta.get("duration_seconds"):
                meta["duration_seconds"] = round(info.duration, 1)
                write_file_atomic(f"recordings/{base}.meta.json", json.dumps(meta, indent=2, ensure_ascii=False).encode())
            write_progress(base, status="done", percent=100, seconds_done=round(info.duration, 1), duration=round(info.duration, 1))
            finish(job["id"])
        except Exception as exc:  # noqa: BLE001
            print(f"[hub] Transkription fehlgeschlagen ({base}): {exc}", file=sys.stderr, flush=True)
            fail(job["id"], str(exc))


# ── CLI ──────────────────────────────────────────────────────────────────────

def cmd_pair(device: str) -> None:
    ensure_cert()
    code = create_pair_code(device)
    fp = fingerprint()
    link = f"whisperhub://pair?host={PUBLIC_HOST}&port={PORT}&fp={fp}&code={code}&name={device.replace(' ', '%20')}"
    print(f"\nGerät: {device}\nKopplungscode: {code}  (10 Minuten gültig)\nServer: {PUBLIC_HOST}:{PORT}\nFingerabdruck: {fp}\n")
    try:
        import qrcode
        qr = qrcode.QRCode(border=1)
        qr.add_data(link)
        qr.print_ascii(invert=True)
    except Exception:
        pass
    print(f"\n{link}\n")


def cmd_devices() -> None:
    for d in q("SELECT id, name, platform, created, last_seen, revoked FROM devices ORDER BY created"):
        print(f"{d['id']}  {d['name']:<24} {d['platform']:<8} zuletzt {d['last_seen']}  {'GESPERRT' if d['revoked'] else ''}")


def cmd_revoke(device_id: str) -> None:
    x("UPDATE devices SET revoked=1 WHERE id=? OR name=?", (device_id, device_id))
    print("Gesperrt.")


def cmd_serve() -> None:
    import uvicorn
    ensure_cert()
    scan_library()
    threading.Thread(target=fallback_worker, daemon=True).start()
    print(f"[hub] Whisper Hub {VERSION} · Fingerabdruck {fingerprint()}", flush=True)
    uvicorn.run(build_app(), host="0.0.0.0", port=PORT, ssl_certfile=str(CERT), ssl_keyfile=str(KEY),
                log_level="warning", proxy_headers=False)


def main() -> None:
    args = sys.argv[1:] or ["serve"]
    if args[0] == "serve":
        cmd_serve()
    elif args[0] == "pair" and len(args) > 1:
        cmd_pair(" ".join(args[1:]))
    elif args[0] == "devices":
        cmd_devices()
    elif args[0] == "revoke" and len(args) > 1:
        cmd_revoke(args[1])
    elif args[0] == "fingerprint":
        ensure_cert()
        print(fingerprint())
    else:
        print("hub serve | hub pair <Gerät> | hub devices | hub revoke <id|Name> | hub fingerprint")


if __name__ == "__main__":
    main()
