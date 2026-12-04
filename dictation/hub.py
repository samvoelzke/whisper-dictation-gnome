#!/usr/bin/env python3
"""Whisper Hub client for the GNOME/Linux app (see hub/API.md).

The hub is a small service on the home NAS that stores the shared recordings
library and queues work (transcribe / post / ask). This module lets the Linux
laptop

  * pair with it            `hub.py pair --link 'whisperhub://pair?...'`
  * mirror the library      `hub.py sync`      (recordings/, inbox/, tasks.json,
                                                 assistant.json – two-way)
  * help as a worker        `hub.py worker`    (claims jobs, runs recorder.py)
  * do both in background   `hub.py run`       (systemd user service)

Security (hard requirements, enforced here, not just by convention):
  * Only private addresses (10/8, 172.16/12, 192.168/16, or *.local names that
    resolve to one) – traffic never leaves the home network. No proxies.
  * TLS with certificate pinning: the SHA-256 of the server's DER leaf
    certificate must equal the fingerprint saved at pairing. It is checked
    right after the handshake, before a single byte of request (or token) is
    sent. The system trust store is not involved.
  * The device token lives in libsecret (secret-tool) when available, else in
    ~/.config/whisper-dictation/hub-token with 0600 permissions.

Stdlib only (http.client/ssl/json) – no new dependencies.
"""
from __future__ import annotations

import argparse
import contextlib
import errno
import fcntl
import hashlib
import http.client
import ipaddress
import json
import os
import shutil
import signal
import socket
import ssl
import subprocess
import sys
import threading
import time
import urllib.parse
from datetime import datetime
from pathlib import Path
from typing import Any, Callable, Iterable

sys.path.insert(0, str(Path(__file__).resolve().parent))

from common import (  # noqa: E402
    CACHE_DIR, CONFIG_DIR, DATA_DIR, atomic_write, load_config, save_config,
)

PROJECT_ROOT = Path(__file__).resolve().parents[1]
RECORDER_SCRIPT = PROJECT_ROOT / "bin" / "whisper-recorder.sh"
STATE_FILE = CACHE_DIR / "hub-state.json"
LOCK_FILE = CACHE_DIR / "hub-sync.lock"
PENDING_FLAG = CACHE_DIR / "hub-sync.pending"
JOBS_DIR = CACHE_DIR / "hub-jobs"          # busy markers: <base> -> worker pid
RUN_PID_FILE = CACHE_DIR / "hub-run.pid"
RECORDER_STATE = CACHE_DIR / "recorder-state.json"
TOKEN_FILE = CONFIG_DIR / "hub-token"
SERVICE = "whisper-hub.service"
SECRET_ATTRS = ["service", "whisper-dictation-hub"]

DEFAULT_PORT = 8765
CHANGES_PAGE = 5000                        # hub returns at most this many rows
SMALL_FILE = 16 << 20                      # read into memory below this size
PRIVATE_NETS = tuple(ipaddress.ip_network(n) for n in
                     ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"))
SYNC_TOP_FILES = ("tasks.json", "assistant.json")
SYNC_DIRS = ("recordings", "inbox")


def log(msg: str) -> None:
    print(f"[hub {datetime.now():%H:%M:%S}] {msg}", file=sys.stderr, flush=True)


# ── errors ───────────────────────────────────────────────────────────────────

class HubError(Exception):
    def __init__(self, msg: str, status: int = 0):
        super().__init__(msg)
        self.status = status


class NotPrivateError(HubError):
    """Host is not inside the home network – refused before connecting."""


class PinError(HubError):
    """TLS certificate does not match the pinned fingerprint."""


class ConflictError(HubError):
    def __init__(self, rev: int | None):
        super().__init__("conflict", 409)
        self.rev = rev


class LeaseLost(HubError):
    pass


class NotPaired(HubError):
    pass


# ── address + fingerprint checks ─────────────────────────────────────────────

def is_private_ip(addr: str) -> bool:
    try:
        ip = ipaddress.ip_address(addr.split("%", 1)[0])
    except ValueError:
        return False
    if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped:
        ip = ip.ipv4_mapped
    return isinstance(ip, ipaddress.IPv4Address) and any(ip in n for n in PRIVATE_NETS)


def check_host(host: str) -> str:
    """Accept only a private IPv4 literal or an mDNS *.local name (whose
    resolved address is checked again at connect time)."""
    host = (host or "").strip().strip("[]").lower()
    if not host:
        raise NotPrivateError("Kein Server angegeben")
    try:
        ipaddress.ip_address(host)
        is_ip = True
    except ValueError:
        is_ip = False
    if is_ip:
        if not is_private_ip(host):
            raise NotPrivateError(f"{host} ist keine Adresse im Heimnetz")
        return host
    if host.endswith(".local") and all(p and p.replace("-", "").isalnum() for p in host.split(".")):
        return host
    raise NotPrivateError(f"{host} ist keine Adresse im Heimnetz (nur 10/8, 172.16/12, 192.168/16, *.local)")


def normalize_fingerprint(fp: str) -> str:
    fp = "".join(c for c in (fp or "").lower() if c in "0123456789abcdef")
    if len(fp) != 64:
        raise HubError("Fingerabdruck muss ein SHA-256-Wert sein (64 Hex-Zeichen)")
    return fp


def parse_link(link: str) -> dict[str, Any]:
    """whisperhub://pair?host=…&port=…&fp=…&code=…&name=…"""
    u = urllib.parse.urlsplit((link or "").strip())
    if u.scheme != "whisperhub" or (u.netloc or u.path.strip("/")) != "pair":
        raise HubError("Kein gültiger whisperhub://pair-Link")
    q = {k: v[0] for k, v in urllib.parse.parse_qs(u.query).items() if v}
    if not all(q.get(k) for k in ("host", "fp", "code")):
        raise HubError("Link unvollständig (host, fp, code fehlen)")
    return {"host": q["host"], "port": int(q.get("port") or DEFAULT_PORT),
            "fingerprint": q["fp"], "code": q["code"], "name": q.get("name", "")}


# ── token storage (libsecret, else 0600 file) ────────────────────────────────

def _secret_tool() -> str | None:
    if os.environ.get("WHISPER_HUB_TOKEN_STORE") == "file":
        return None
    return shutil.which("secret-tool")


def save_token(token: str) -> str:
    tool = _secret_tool()
    if tool:
        try:
            r = subprocess.run([tool, "store", "--label=Whisper Hub", *SECRET_ATTRS],
                               input=token, text=True, capture_output=True, timeout=15)
            if r.returncode == 0:
                TOKEN_FILE.unlink(missing_ok=True)
                return "libsecret"
        except (OSError, subprocess.TimeoutExpired):
            pass
    TOKEN_FILE.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(TOKEN_FILE, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        os.fchmod(fd, 0o600)
        os.write(fd, token.encode())
    finally:
        os.close(fd)
    return "file"


def load_token() -> str:
    if TOKEN_FILE.exists():
        try:
            if TOKEN_FILE.stat().st_mode & 0o077:
                os.chmod(TOKEN_FILE, 0o600)
            return TOKEN_FILE.read_text().strip()
        except OSError:
            pass
    tool = _secret_tool()
    if tool:
        try:
            r = subprocess.run([tool, "lookup", *SECRET_ATTRS], capture_output=True,
                               text=True, timeout=15)
            if r.returncode == 0 and r.stdout.strip():
                return r.stdout.strip()
        except (OSError, subprocess.TimeoutExpired):
            pass
    return ""


def delete_token() -> None:
    TOKEN_FILE.unlink(missing_ok=True)
    tool = _secret_tool()
    if tool:
        with contextlib.suppress(OSError, subprocess.TimeoutExpired):
            subprocess.run([tool, "clear", *SECRET_ATTRS], capture_output=True, timeout=15)


# ── HTTP client ──────────────────────────────────────────────────────────────

class _HashingReader:
    """File wrapper for http.client: hashes exactly the bytes that get sent."""

    def __init__(self, fh):
        self.fh = fh
        self.sha = hashlib.sha256()

    def read(self, n: int = -1) -> bytes:
        data = self.fh.read(n)
        self.sha.update(data)
        return data


class HubClient:
    def __init__(self, host: str, port: int, fingerprint: str, token: str | None = None,
                 timeout: float = 30.0):
        self.host = check_host(host)
        self.port = int(port or DEFAULT_PORT)
        self.fingerprint = normalize_fingerprint(fingerprint)
        self.token = token or ""
        self.timeout = timeout

    # -- transport ------------------------------------------------------------
    def _connect(self, timeout: float) -> http.client.HTTPSConnection:
        try:
            infos = socket.getaddrinfo(self.host, self.port, socket.AF_INET, socket.SOCK_STREAM)
        except OSError as exc:
            raise HubError(f"Heimserver nicht erreichbar: {exc}") from exc
        addrs = [i[4][0] for i in infos if is_private_ip(i[4][0])]
        if not addrs:
            raise NotPrivateError(f"{self.host} zeigt nicht ins Heimnetz – Verbindung verweigert")
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        ctx.minimum_version = ssl.TLSVersion.TLSv1_2
        # Self-signed certificate: trust comes from the pinned fingerprint
        # below, never from a CA store.
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        conn = http.client.HTTPSConnection(addrs[0], self.port, timeout=timeout, context=ctx)
        try:
            conn.connect()
            peer = conn.sock.getpeername()[0]
            if not is_private_ip(peer):
                raise NotPrivateError(f"Gegenstelle {peer} liegt nicht im Heimnetz")
            der = conn.sock.getpeercert(binary_form=True) or b""
            got = hashlib.sha256(der).hexdigest()
            if not der or got != self.fingerprint:
                raise PinError("Zertifikat des Heimservers passt nicht zum gespeicherten "
                               f"Fingerabdruck (erwartet {self.fingerprint[:16]}…, "
                               f"erhalten {got[:16]}…) – Verbindung abgebrochen")
        except HubError:
            conn.close()
            raise
        except (OSError, ssl.SSLError) as exc:
            conn.close()
            raise HubError(f"Heimserver nicht erreichbar: {exc}") from exc
        return conn

    def request(self, method: str, path: str, body: Any = None, *, auth: bool = True,
                headers: dict | None = None, timeout: float | None = None,
                stream_to: Path | None = None) -> tuple[int, Any]:
        """One pinned request. Returns (status, parsed JSON / bytes / sha256 when
        streamed to a file)."""
        if auth and not self.token:
            raise NotPaired("Nicht mit dem Heimserver gekoppelt")
        conn = self._connect(timeout or self.timeout)
        try:
            h = {"User-Agent": "whisper-dictation-linux", "Accept": "application/json"}
            if auth:
                h["Authorization"] = f"Bearer {self.token}"
            h.update(headers or {})
            reader = None
            if isinstance(body, (dict, list)):
                body = json.dumps(body).encode()
                h["Content-Type"] = "application/json"
            elif isinstance(body, Path):
                h["Content-Length"] = str(body.stat().st_size)
                h["Content-Type"] = "application/octet-stream"
                reader = _HashingReader(body.open("rb"))
                body = reader
            elif isinstance(body, bytes):
                h["Content-Type"] = "application/octet-stream"
            try:
                conn.request(method, "/v1" + path, body=body, headers=h)
                resp = conn.getresponse()
                if stream_to is not None and resp.status == 200:
                    return resp.status, self._stream(resp, stream_to)
                raw = resp.read()
            finally:
                if reader is not None:
                    reader.fh.close()
            if reader is not None:
                self.last_upload_sha = reader.sha.hexdigest()
            ctype = resp.getheader("Content-Type", "")
            if raw and "json" in ctype:
                try:
                    return resp.status, json.loads(raw)
                except ValueError:
                    pass
            return resp.status, raw
        except (OSError, http.client.HTTPException) as exc:
            raise HubError(f"Verbindung zum Heimserver unterbrochen: {exc}") from exc
        finally:
            conn.close()

    @staticmethod
    def _stream(resp, dest: Path) -> str:
        dest.parent.mkdir(parents=True, exist_ok=True)
        part = dest.with_name(dest.name + ".part")
        sha = hashlib.sha256()
        with part.open("wb") as fh:
            while chunk := resp.read(1 << 20):
                sha.update(chunk)
                fh.write(chunk)
        return sha.hexdigest()

    def _json(self, method: str, path: str, body: Any = None, *, ok=(200,), **kw) -> Any:
        status, data = self.request(method, path, body, **kw)
        if status not in ok:
            raise self._error(status, data)
        return data

    @staticmethod
    def _error(status: int, data: Any) -> HubError:
        detail = data.get("detail") if isinstance(data, dict) else (data[:200].decode("utf-8", "replace")
                                                                    if isinstance(data, bytes) else data)
        if status == 401:
            return NotPaired("Heimserver lehnt das Gerät ab (Token ungültig oder gesperrt)", 401)
        if status == 410:
            return LeaseLost("Auftrag wurde einem anderen Rechner übergeben", 410)
        return HubError(f"Heimserver-Fehler {status}: {detail}", status)

    @staticmethod
    def _q(path: str) -> str:
        return urllib.parse.quote(path.strip("/"), safe="/")

    # -- API --------------------------------------------------------------------
    def health(self) -> dict:
        return self._json("GET", "/health", auth=False, timeout=10)

    def pair(self, code: str, device: str, platform: str = "linux") -> dict:
        return self._json("POST", "/pair", {"code": str(code).strip(), "device": device,
                                            "platform": platform}, auth=False)

    def changes(self, since: int = 0, wait: int = 0) -> dict:
        wait = max(0, min(int(wait), 30))
        return self._json("GET", f"/changes?since={int(since)}&wait={wait}", timeout=wait + 20)

    def get_file(self, path: str, dest: Path) -> str:
        """Stream a file to `dest` (via dest.part + atomic rename); returns its
        SHA-256. Raises HubError(404) when it is gone."""
        part = dest.with_name(dest.name + ".part")
        try:
            status, data = self.request("GET", "/files/" + self._q(path), stream_to=dest,
                                        timeout=120)
            if status != 200:
                raise self._error(status, data)
            os.replace(part, dest)
            return data
        finally:
            part.unlink(missing_ok=True)

    def fetch_to_part(self, path: str, dest: Path) -> str:
        """Like get_file but leaves the result at dest.part for the caller to
        commit (lets the sync engine re-check the local file first)."""
        status, data = self.request("GET", "/files/" + self._q(path), stream_to=dest, timeout=120)
        if status != 200:
            dest.with_name(dest.name + ".part").unlink(missing_ok=True)
            raise self._error(status, data)
        return data

    def put_file(self, path: str, data: bytes | Path, if_match: int | None = None) -> int:
        headers = {"If-Match": str(if_match)} if if_match is not None else {}
        status, res = self.request("PUT", "/files/" + self._q(path), data, headers=headers,
                                   timeout=600)
        if status == 409:
            raise ConflictError(res.get("rev") if isinstance(res, dict) else None)
        if status != 200:
            raise self._error(status, res)
        return int(res["rev"])

    def delete_file(self, path: str) -> int:
        return int(self._json("DELETE", "/files/" + self._q(path))["rev"])

    def delete_recording(self, base: str) -> dict:
        return self._json("DELETE", "/recordings/" + urllib.parse.quote(base, safe=""))

    def claim(self, worker: str, kinds: list[str], speed: float) -> dict | None:
        status, data = self.request("POST", "/jobs/claim",
                                    {"worker": worker, "kinds": kinds, "speed": float(speed)})
        if status == 204:
            return None
        if status != 200:
            raise self._error(status, data)
        return data

    def progress(self, job_id: int, **fields: Any) -> None:
        self._json("POST", f"/jobs/{int(job_id)}/progress", fields)

    def done(self, job_id: int, post_done: bool = False, result: dict | None = None) -> None:
        body: dict[str, Any] = {"post_done": bool(post_done)}
        if result is not None:
            body["result"] = result
        self._json("POST", f"/jobs/{int(job_id)}/done", body)

    def fail(self, job_id: int, error: str) -> None:
        self._json("POST", f"/jobs/{int(job_id)}/fail", {"error": str(error)[:500]})

    def enqueue(self, kind: str, base: str, params: dict | None = None) -> int:
        return int(self._json("POST", "/jobs/enqueue",
                              {"kind": kind, "base": base, "params": params or {}})["job_id"])

    def job(self, job_id: int) -> dict:
        return self._json("GET", f"/jobs/{int(job_id)}")


_token_cache: dict[str, Any] = {"token": "", "at": 0.0}


def cached_token() -> str:
    """load_token() may spawn secret-tool; the worker asks every few seconds."""
    if not _token_cache["token"] or time.time() - _token_cache["at"] > 600:
        _token_cache.update(token=load_token(), at=time.time())
    return _token_cache["token"]


def client_from_config(cfg: dict | None = None) -> HubClient:
    cfg = cfg if cfg is not None else load_config()
    if not cfg.get("hub_host") or not cfg.get("hub_fingerprint"):
        raise NotPaired("Nicht mit dem Heimserver gekoppelt")
    token = cached_token()
    if not token:
        raise NotPaired("Kein Geräte-Token gespeichert – bitte neu koppeln")
    return HubClient(cfg["hub_host"], int(cfg.get("hub_port") or DEFAULT_PORT),
                     cfg["hub_fingerprint"], token)


def device_name(cfg: dict) -> str:
    return (str(cfg.get("hub_device_name") or "").strip() or socket.gethostname()
            or "Linux")[:60]


# ── pairing ──────────────────────────────────────────────────────────────────

def pair(host: str, code: str, fingerprint: str, port: int = DEFAULT_PORT,
         device: str = "") -> dict:
    """Pair this device: verify the pinned certificate (health), redeem the
    one-time code, store token + settings. Returns a summary dict."""
    fp = normalize_fingerprint(fingerprint)
    client = HubClient(host, port, fp)
    health = client.health()            # pin is checked before the code is sent
    cfg = load_config()
    name = (device or str(cfg.get("hub_device_name") or "") or socket.gethostname() or "Linux")[:60]
    res = client.pair(code, name)
    store = save_token(str(res["token"]))
    _token_cache.update(token=str(res["token"]), at=time.time())
    old = (cfg.get("hub_host"), int(cfg.get("hub_port") or DEFAULT_PORT), cfg.get("hub_fingerprint"))
    cfg.update({"hub_enabled": True, "hub_host": client.host, "hub_port": client.port,
                "hub_fingerprint": fp, "hub_device_name": name})
    save_config(cfg)
    if old != (client.host, client.port, fp):
        STATE_FILE.unlink(missing_ok=True)   # another hub: start the mirror fresh
    return {"paired": True, "device": name, "device_id": res.get("device_id"),
            "host": client.host, "port": client.port, "token_store": store,
            "version": health.get("version")}


def unpair() -> None:
    """Forget the hub on this device (token, settings, sync state). The token
    stays valid on the NAS until revoked there (`hub revoke <name>`)."""
    delete_token()
    _token_cache.update(token="", at=0.0)
    cfg = load_config()
    cfg.update({"hub_enabled": False, "hub_host": "", "hub_fingerprint": ""})
    save_config(cfg)
    STATE_FILE.unlink(missing_ok=True)


def status(cfg: dict | None = None) -> dict:
    """Health + online workers for the GUI status row. Never raises."""
    cfg = cfg if cfg is not None else load_config()
    out: dict[str, Any] = {"paired": bool(cfg.get("hub_host") and cfg.get("hub_fingerprint")),
                           "enabled": bool(cfg.get("hub_enabled")),
                           "host": cfg.get("hub_host", ""), "port": cfg.get("hub_port", DEFAULT_PORT)}
    if not out["paired"]:
        return out
    try:
        client = HubClient(cfg["hub_host"], int(cfg.get("hub_port") or DEFAULT_PORT),
                           cfg["hub_fingerprint"])
        h = client.health()
        out.update(ok=bool(h.get("ok")), version=h.get("version"), rev=h.get("rev"),
                   workers=[w for w in h.get("workers", []) if w.get("online")])
        st = _read_json(STATE_FILE, {})
        out["last_sync"] = st.get("last_sync", "")
        out["synced_files"] = len(st.get("synced", {}))
    except HubError as exc:
        out.update(ok=False, error=str(exc), pin_error=isinstance(exc, PinError))
    return out


# ── sync engine ──────────────────────────────────────────────────────────────

def _read_json(path: Path, default: Any) -> Any:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return default


def _pid_alive(pid: int) -> bool:
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False
    return True


def is_synced_path(rel: str) -> bool:
    """Library files that are mirrored. Never hub/, never temp/partial files,
    never conflict copies (those stay local for the user to look at)."""
    if not rel or "\x00" in rel or "\\" in rel or rel.startswith("/"):
        return False
    parts = rel.split("/")
    if any(p in ("", ".", "..") for p in parts) or parts[0] == "hub":
        return False
    if len(parts) == 1:
        return rel in SYNC_TOP_FILES
    if len(parts) == 2 and parts[0] in SYNC_DIRS:
        name = parts[1]
        return not (name.startswith(".") or name.endswith((".part", ".tmp"))
                    or ".conflict-" in name)
    return False


def busy_bases(ignore: Iterable[str] = ()) -> set[str]:
    """Recordings that are being written right now and must not be synced:
    the live recording, recorder.py processes working on a base (Linux /proc)
    and jobs the hub worker is processing."""
    out: set[str] = set()
    st = _read_json(RECORDER_STATE, {})
    if st.get("base") and _pid_alive(int(st.get("pid", 0) or 0)):
        out.add(str(st["base"]))
    if JOBS_DIR.is_dir():
        for marker in JOBS_DIR.iterdir():
            try:
                if _pid_alive(int(marker.read_text().strip() or 0)):
                    out.add(marker.name)
                else:
                    marker.unlink(missing_ok=True)
            except (OSError, ValueError):
                pass
    proc = Path("/proc")
    if proc.is_dir():
        for d in proc.iterdir():
            if not d.name.isdigit() or int(d.name) == os.getpid():
                continue
            try:
                argv = (d / "cmdline").read_bytes().split(b"\x00")
            except OSError:
                continue
            if not any(a.endswith(b"recorder.py") for a in argv):
                continue
            for a in argv:
                s = a.decode("utf-8", "replace")
                if len(s) > 16 and s[:8].isdigit() and s[8:9] == "-" and "/" not in s:
                    out.add(s)
    return out - set(ignore)


class SyncLock:
    """Cross-process lock (flock) so the hook-triggered `hub.py sync`, the
    background service and the GUI never sync at the same time."""

    def __init__(self, wait: float = 0.0):
        self.wait = wait
        self.fh = None

    def __enter__(self) -> bool:
        LOCK_FILE.parent.mkdir(parents=True, exist_ok=True)
        self.fh = open(LOCK_FILE, "a+")
        deadline = time.time() + self.wait
        while True:
            try:
                fcntl.flock(self.fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return True
            except OSError as exc:
                if exc.errno not in (errno.EAGAIN, errno.EACCES) or time.time() >= deadline:
                    return False
                time.sleep(0.5)

    def __exit__(self, *_exc) -> None:
        if self.fh:
            with contextlib.suppress(OSError):
                fcntl.flock(self.fh, fcntl.LOCK_UN)
            self.fh.close()


class SyncEngine:
    """Two-way mirror between the local data dir and the hub.

    State (hub-state.json):
      rev     – highest hub revision seen (cursor for /changes)
      remote  – latest known hub version per path {rev, sha256, deleted}
      synced  – version both sides agreed on at the last sync {rev, sha256}
      local   – hash cache {size, mtime_ns, sha256} so unchanged files are not
                re-hashed (audio can be hundreds of MB)

    Per path, local (L), remote (R) and last-synced (S) hashes decide:
      L == R                → in sync
      only R changed        → download (or delete locally if deleted remotely)
      only L changed        → upload with If-Match (or delete remotely)
      both changed          → remote wins, local copy kept as <name>.conflict-<ts>
                              (exception: deleted remotely but edited locally →
                              the local edit is uploaded again)
    """

    def __init__(self, client: Any, data_dir: Path | None = None,
                 state_path: Path | None = None, hub_id: str = "",
                 busy: Callable[[], set[str]] | None = None):
        self.client = client
        self.data = Path(data_dir or DATA_DIR)
        self.state_path = Path(state_path or STATE_FILE)
        self.hub_id = hub_id
        self.busy = busy or busy_bases
        self.state: dict[str, Any] = {}
        self.stats: dict[str, int] = {}
        self._dirty = 0

    # -- state ------------------------------------------------------------------
    def load_state(self) -> None:
        st = _read_json(self.state_path, {})
        if not isinstance(st, dict) or (self.hub_id and st.get("hub") != self.hub_id):
            st = {}
        st.setdefault("hub", self.hub_id)
        st.setdefault("rev", 0)
        for k in ("remote", "synced", "local"):
            st.setdefault(k, {})
        self.state = st

    def save_state(self) -> None:
        self.state["last_sync"] = datetime.now().isoformat(timespec="seconds")
        self.state_path.parent.mkdir(parents=True, exist_ok=True)
        atomic_write(self.state_path, json.dumps(self.state, ensure_ascii=False))
        self._dirty = 0

    def _touch(self) -> None:
        self._dirty += 1
        if self._dirty >= 20:
            self.save_state()

    def _count(self, key: str) -> None:
        self.stats[key] = self.stats.get(key, 0) + 1

    # -- remote index -----------------------------------------------------------
    def fetch_changes(self) -> None:
        since = int(self.state.get("rev", 0))
        remote = self.state["remote"]
        while True:
            res = self.client.changes(since, 0)
            if int(res.get("rev", 0)) < since:
                # The hub's revision went backwards (restored/reset): our cursor
                # and "last synced" knowledge are meaningless now. Start over –
                # without synced entries nothing is deleted locally, missing
                # files are uploaded again instead.
                log("Heimserver-Revision ist zurückgesprungen – vollständiger Neuabgleich")
                self.state.update(rev=0, remote={}, synced={})
                remote = self.state["remote"]
                since = 0
                continue
            files = res.get("files", [])
            for f in files:
                path = str(f.get("path", ""))
                if path == "memory/facts.json":
                    self.state["facts_remote"] = {"rev": int(f["rev"]),
                                                  "sha256": f.get("sha256") or "",
                                                  "deleted": bool(f.get("deleted"))}
                if is_synced_path(path):
                    remote[path] = {"rev": int(f["rev"]), "sha256": f.get("sha256") or "",
                                    "deleted": bool(f.get("deleted"))}
            if len(files) >= CHANGES_PAGE:
                since = max(int(f["rev"]) for f in files)
                continue
            self.state["rev"] = max(int(res.get("rev", since)), since)
            return

    # -- local index ------------------------------------------------------------
    def scan_local(self) -> dict[str, os.stat_result]:
        out: dict[str, os.stat_result] = {}
        for name in SYNC_TOP_FILES:
            p = self.data / name
            if p.is_file() and not p.is_symlink():
                out[name] = p.stat()
        for d in SYNC_DIRS:
            folder = self.data / d
            if not folder.is_dir():
                continue
            for p in folder.iterdir():
                rel = f"{d}/{p.name}"
                if is_synced_path(rel) and p.is_file() and not p.is_symlink():
                    out[rel] = p.stat()
        return out

    def local_sha(self, rel: str, st: os.stat_result | None) -> str | None:
        if st is None:
            return None
        cache = self.state["local"].get(rel)
        if cache and cache.get("size") == st.st_size and cache.get("mtime_ns") == st.st_mtime_ns:
            return cache["sha256"]
        h = hashlib.sha256()
        with (self.data / rel).open("rb") as fh:
            for chunk in iter(lambda: fh.read(1 << 20), b""):
                h.update(chunk)
        sha = h.hexdigest()
        self._cache_local(rel, st, sha)
        return sha

    def _cache_local(self, rel: str, st: os.stat_result, sha: str) -> None:
        self.state["local"][rel] = {"size": st.st_size, "mtime_ns": st.st_mtime_ns, "sha256": sha}

    # -- main entry -------------------------------------------------------------
    def sync(self, prefix: str = "", local_wins: bool = False,
             ignore_busy: Iterable[str] = ()) -> dict[str, int]:
        """One full pass. `prefix` limits it to some paths (e.g. one recording);
        `local_wins` makes local versions authoritative (the worker pushing the
        results of a job it holds the lease for)."""
        self.stats = {}
        self.load_state()
        self.fetch_changes()
        local = self.scan_local()
        remote = self.state["remote"]
        synced = self.state["synced"]
        paths = set(local) | {p for p, r in remote.items() if not r["deleted"]} | set(synced)
        paths = {p for p in paths if p.startswith(prefix) and is_synced_path(p)}
        busy = self.busy() - set(ignore_busy)
        for p in list(synced):          # forget entries that are gone everywhere
            if p not in local and (p not in remote or remote[p]["deleted"]) and p.startswith(prefix):
                synced.pop(p, None)
                self.state["local"].pop(p, None)
        # Audio before meta.json: other clients list a recording as soon as
        # its meta.json exists, so it must arrive last.
        for rel in sorted(paths, key=lambda p: (p.endswith(".meta.json"), p)):
            name = rel.split("/", 1)[-1]
            if rel.startswith("recordings/") and any(name.startswith(b + ".") for b in busy):
                self._count("skipped_busy")
                continue
            try:
                self._reconcile(rel, local.get(rel), local_wins)
            except (NotPaired, PinError, NotPrivateError):
                self.save_state()
                raise
            except HubError as exc:
                if exc.status == 0:     # connection lost: stop this pass
                    self.save_state()
                    raise
                log(f"{rel}: {exc}")
                self._count("errors")
            except OSError as exc:
                log(f"{rel}: {exc}")
                self._count("errors")
        self.save_state()
        return self.stats

    def _reconcile(self, rel: str, st: os.stat_result | None, local_wins: bool) -> None:
        L = self.local_sha(rel, st)
        R = self.state["remote"].get(rel)
        R_sha = R["sha256"] if R and not R["deleted"] else None
        S = self.state["synced"].get(rel)
        S_sha = S["sha256"] if S else None
        if L == R_sha:
            if L is None:
                self.state["synced"].pop(rel, None)
            elif not S or S.get("rev") != R["rev"] or S_sha != L:
                self.state["synced"][rel] = {"rev": R["rev"], "sha256": L}
            return
        local_changed = L != S_sha
        remote_changed = R_sha != S_sha
        if local_wins and local_changed:
            self._push(rel, L, force=True)
        elif remote_changed and not local_changed:
            self._apply_remote(rel, st)
        elif local_changed and not remote_changed:
            self._push(rel, L)
        elif R_sha is None:             # deleted remotely, edited locally: keep the edit
            self._push(rel, L)
        elif L is None:                 # deleted locally, changed remotely: remote wins
            self._apply_remote(rel, st)
        else:
            self._conflict(rel)
            self._apply_remote(rel, None)

    def _conflict(self, rel: str) -> None:
        src = self.data / rel
        if not src.exists():
            return
        stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
        dest = src.with_name(f"{src.name}.conflict-{stamp}")
        shutil.copy2(src, dest)
        log(f"Konflikt: {rel} wurde hier und auf dem Heimserver geändert – "
            f"Heimserver-Version übernommen, lokale Fassung gesichert als {dest.name}")
        self._count("conflicts")

    def _apply_remote(self, rel: str, expected: os.stat_result | None) -> None:
        R = self.state["remote"].get(rel)
        dest = self.data / rel
        if not R or R["deleted"]:
            if dest.exists():
                dest.unlink()
                self._count("deleted_local")
            self.state["synced"].pop(rel, None)
            self.state["local"].pop(rel, None)
            self._touch()
            return
        try:
            sha = self.client.fetch_to_part(rel, dest)
        except HubError as exc:
            if exc.status == 404:       # gone meanwhile; the next /changes says so
                return
            raise
        part = dest.with_name(dest.name + ".part")
        # Never clobber an edit made while the download ran.
        now = dest.stat() if dest.exists() else None
        if expected is not None and (now is None or now.st_mtime_ns != expected.st_mtime_ns
                                     or now.st_size != expected.st_size):
            part.unlink(missing_ok=True)
            self._count("skipped_changed")
            return
        if expected is None and now is not None and rel not in self.state["synced"]:
            # A file appeared locally during the download: let the next pass decide.
            if self.local_sha(rel, now) != sha:
                part.unlink(missing_ok=True)
                self._count("skipped_changed")
                return
        os.replace(part, dest)
        self._cache_local(rel, dest.stat(), sha)
        # If the hub changed again during the download, `sha` is newer than R:
        # local == synced, so the next pass simply sees the remote as changed
        # (newer rev from /changes) and fetches again – never a false upload.
        self.state["synced"][rel] = {"rev": R["rev"], "sha256": sha}
        self._count("downloaded")
        self._touch()

    def _push(self, rel: str, L: str | None, force: bool = False) -> None:
        R = self.state["remote"].get(rel)
        if L is None:
            if R and not R["deleted"]:
                rev = self.client.delete_file(rel)
                self.state["remote"][rel] = {"rev": rev, "sha256": "", "deleted": True}
                self._count("deleted_remote")
            self.state["synced"].pop(rel, None)
            self.state["local"].pop(rel, None)
            self._touch()
            return
        path = self.data / rel
        st = path.stat()
        if st.st_size < SMALL_FILE:
            body: bytes | Path = path.read_bytes()
            sent_sha = hashlib.sha256(body).hexdigest()
        else:
            body, sent_sha = path, ""
        if_match = None if (force or not R) else R["rev"]
        try:
            rev = self.client.put_file(rel, body, if_match)
        except ConflictError:
            # Someone else wrote it meanwhile: refresh and treat as a conflict.
            self.fetch_changes()
            R = self.state["remote"].get(rel)
            if R and not R["deleted"] and R["sha256"] == L:
                self.state["synced"][rel] = {"rev": R["rev"], "sha256": L}
                return
            self._conflict(rel)
            self._apply_remote(rel, None)
            return
        if not sent_sha:
            sent_sha = getattr(self.client, "last_upload_sha", "") or L
        self.state["remote"][rel] = {"rev": rev, "sha256": sent_sha, "deleted": False}
        self.state["synced"][rel] = {"rev": rev, "sha256": sent_sha}
        if sent_sha != L:               # file changed between hash and upload
            self.state["local"].pop(rel, None)
        self._count("uploaded")
        self._touch()

    def record_synced(self, rel: str, rev: int, data: bytes) -> None:
        """Note a version the caller itself wrote both locally and remotely."""
        self.load_state()
        sha = hashlib.sha256(data).hexdigest()
        self.state["remote"][rel] = {"rev": rev, "sha256": sha, "deleted": False}
        self.state["synced"][rel] = {"rev": rev, "sha256": sha}
        p = self.data / rel
        if p.exists():
            self._cache_local(rel, p.stat(), sha)
        self.save_state()


def hub_id(cfg: dict) -> str:
    return f"{cfg.get('hub_host')}:{cfg.get('hub_port')}:{cfg.get('hub_fingerprint')}"


def engine_from_config(cfg: dict | None = None, data_dir: Path | None = None) -> SyncEngine:
    cfg = cfg if cfg is not None else load_config()
    return SyncEngine(client_from_config(cfg), data_dir=data_dir, hub_id=hub_id(cfg))


def sync_once(cfg: dict | None = None, data_dir: Path | None = None, wait: float = 0.0,
              prefix: str = "", local_wins: bool = False,
              ignore_busy: Iterable[str] = ()) -> dict:
    """Run a sync under the cross-process lock. When another sync holds the
    lock, leave a flag so it runs once more instead of piling up processes.
    The GUI calls this from a worker thread."""
    cfg = cfg if cfg is not None else load_config()
    if not cfg.get("hub_enabled"):
        return {"skipped": "disabled"}
    with SyncLock(wait) as got:
        if not got:
            PENDING_FLAG.parent.mkdir(parents=True, exist_ok=True)
            PENDING_FLAG.touch()
            return {"skipped": "busy"}
        engine = engine_from_config(cfg, data_dir)
        total: dict[str, int] = {}
        for _ in range(3):
            PENDING_FLAG.unlink(missing_ok=True)
            for k, v in engine.sync(prefix, local_wins, ignore_busy).items():
                total[k] = total.get(k, 0) + v
            if prefix or not PENDING_FLAG.exists():
                break
        return total


# ── worker ───────────────────────────────────────────────────────────────────

# Library-wide jobs (base = ""), answered by a worker with an LLM; see API.md.
GLOBAL_KINDS = ("assistant", "inbox", "task_ask", "forget_fact", "memory_learn")
FACTS_REL = "memory/facts.json"

_llm_cache: dict[str, Any] = {}


def llm_available(cfg: dict) -> bool:
    """post/ask need the text AI: the Claude CLI or a reachable Ollama.
    Cached for 5 minutes (the worker polls every 10 s)."""
    if os.environ.get("WHISPER_HUB_FAKE_TRANSCRIBE"):
        return False
    key = f"{cfg.get('llm_provider')}|{cfg.get('ollama_host')}"
    hit = _llm_cache.get(key)
    if hit and time.time() - hit[1] < 300:
        return hit[0]
    ok = _llm_check(cfg)
    _llm_cache[key] = (ok, time.time())
    return ok


def _llm_check(cfg: dict) -> bool:
    if cfg.get("llm_provider") == "claude":
        from common import claude_cli_path
        return claude_cli_path() is not None
    import urllib.request
    host = str(cfg.get("ollama_host") or "http://localhost:11434").rstrip("/")
    try:
        with urllib.request.urlopen(host + "/api/tags", timeout=3) as resp:
            return resp.status == 200
    except Exception:  # noqa: BLE001
        return False


def _has_openvino() -> bool:
    import importlib.util
    if importlib.util.find_spec("openvino_genai") is not None:
        return True
    return any((PROJECT_ROOT / ".venv" / "lib").glob("python*/site-packages/openvino_genai"))


def estimate_speed(cfg: dict) -> float:
    """Rough x-realtime estimate so the hub hands jobs to the fastest machine:
    OpenVINO on the Intel GPU ≈ 8, faster-whisper on CPU ≈ 1.5."""
    with contextlib.suppress(TypeError, ValueError):
        if float(cfg.get("hub_worker_speed") or 0) > 0:
            return float(cfg["hub_worker_speed"])
    from common import OV_MODEL_REPOS, cuda_available
    model = str(cfg.get("recorder_model") or "large-v3")
    backend = str(cfg.get("backend") or "auto")
    if backend != "faster" and model in OV_MODEL_REPOS and _has_openvino():
        dev = str(cfg.get("ov_device") or "AUTO").upper()
        speed = 2.0 if dev == "CPU" else 6.0 if dev == "NPU" else 8.0
    else:
        if "cuda" not in _llm_cache:
            _llm_cache["cuda"] = cuda_available()
        speed = 10.0 if _llm_cache["cuda"] else 1.5
    if model in ("large-v3", "large-v2", "large"):
        speed *= 0.6
    elif model in ("small", "base", "tiny", "distil-large-v3"):
        speed *= 1.5
    return round(speed, 1)


class _Busy:
    """Marks a recording as being processed by this worker (see busy_bases)."""

    def __init__(self, base: str):
        self.path = JOBS_DIR / base

    def __enter__(self):
        JOBS_DIR.mkdir(parents=True, exist_ok=True)
        self.path.write_text(str(os.getpid()))
        return self

    def __exit__(self, *_exc):
        self.path.unlink(missing_ok=True)


class Worker:
    def __init__(self, stop: threading.Event | None = None, data_dir: Path | None = None):
        self.stop = stop or threading.Event()
        self.data = Path(data_dir or DATA_DIR)
        self.proc: subprocess.Popen | None = None
        self.lease_lost = False
        self.interval = float(os.environ.get("WHISPER_HUB_PROGRESS_INTERVAL", "20"))

    @property
    def rec_dir(self) -> Path:
        return self.data / "recordings"

    def run_forever(self, once: bool = False) -> int:
        last_err = ""
        handled = 0
        while not self.stop.is_set():
            cfg = load_config()
            if not (cfg.get("hub_enabled") and cfg.get("hub_worker", True)):
                if once:
                    return handled
                self.stop.wait(30)
                continue
            try:
                client = client_from_config(cfg)
                kinds = ["transcribe"]
                if llm_available(cfg):
                    kinds += ["post", "ask", *GLOBAL_KINDS]
                job = client.claim(device_name(cfg), kinds, estimate_speed(cfg))
                last_err = ""
            except HubError as exc:
                if str(exc) != last_err:
                    log(f"Worker: {exc}")
                    last_err = str(exc)
                if once:
                    return handled
                self.stop.wait(60)
                continue
            if job:
                self.handle(client, job, cfg)
                handled += 1
                continue
            if once:
                return handled
            self.stop.wait(10)          # heartbeat: hub counts us online for 60 s
        return handled

    # -- one job ------------------------------------------------------------------
    def handle(self, client: HubClient, job: dict, cfg: dict) -> None:
        job_id, kind, base = int(job["id"]), str(job["kind"]), str(job.get("base") or "")
        if kind in GLOBAL_KINDS:
            self.handle_global(client, job, cfg)
            return
        if not base or "/" in base or base.startswith("."):
            client.fail(job_id, "bad base")
            return
        log(f"Auftrag {job_id}: {kind} {base}")
        self.lease_lost = False
        engine = SyncEngine(client, self.data, hub_id=hub_id(cfg))
        prefix = f"recordings/{base}."
        hb_stop = threading.Event()
        hb = threading.Thread(target=self._heartbeat, args=(client, job_id, base, hb_stop),
                              daemon=True)
        try:
            with _Busy(base):
                hb.start()              # keeps the lease alive during a big download too
                with SyncLock(wait=300) as got:
                    if not got:
                        raise HubError("Abgleich blockiert")
                    engine.sync(prefix=prefix, ignore_busy={base})
                if kind == "transcribe":
                    post_done = self._transcribe(base, cfg)
                elif kind == "post":
                    self._run_recorder(["post", base])
                    post_done = True
                elif kind == "ask":
                    self._ask(client, engine, base, job.get("params") or {})
                    post_done = False
                else:
                    raise HubError(f"unbekannte Auftragsart {kind}")
                hb_stop.set()
                hb.join(timeout=30)
                if self.lease_lost:
                    log(f"Auftrag {job_id}: Lease verloren – Ergebnis verworfen")
                    return
                if kind != "ask":
                    with SyncLock(wait=300):
                        st = engine.sync(prefix=prefix, local_wins=True, ignore_busy={base})
                    log(f"Auftrag {job_id}: Ergebnisse hochgeladen {st}")
            client.done(job_id, post_done=post_done)
            log(f"Auftrag {job_id}: fertig")
        except Exception as exc:  # noqa: BLE001 — report every failure to the hub
            hb_stop.set()
            log(f"Auftrag {job_id} fehlgeschlagen: {exc}")
            if not self.lease_lost:
                with contextlib.suppress(HubError):
                    client.fail(job_id, str(exc))

    # -- library-wide jobs ---------------------------------------------------------
    def handle_global(self, client: HubClient, job: dict, cfg: dict) -> None:
        """assistant / inbox / task_ask / forget_fact / memory_learn: sync the
        whole library first (the answer needs every transcript and task), run
        the matching recorder command, upload what changed, then report the
        result in `done` (format: hub/API.md, "Global jobs")."""
        job_id, kind = int(job["id"]), str(job["kind"])
        params = job.get("params") or {}
        log(f"Auftrag {job_id}: {kind}")
        self.lease_lost = False
        engine = SyncEngine(client, self.data, hub_id=hub_id(cfg))
        hb_stop = threading.Event()
        hb = threading.Thread(target=self._heartbeat, args=(client, job_id, "", hb_stop),
                              daemon=True)
        tmp_image: Path | None = None
        try:
            hb.start()
            with SyncLock(wait=300) as got:
                if not got:
                    raise HubError("Abgleich blockiert")
                engine.sync()
            if kind == "assistant":
                question = str(params.get("question") or "").strip()
                if not question:
                    raise HubError("leere Frage")
                entry = self._run_recorder(["assistant", "--question", question], timeout=900)
                result: dict = {"entry": {k: entry.get(k) for k in ("q", "a", "sources", "at")}}
            elif kind == "inbox":
                args = ["inbox-add", "--no-learn"]
                text = str(params.get("text") or "")
                tmp_text = CACHE_DIR / f"hub-inbox-{job_id}.txt"
                CACHE_DIR.mkdir(parents=True, exist_ok=True)
                tmp_text.write_text(text, encoding="utf-8")
                args += ["--text-file", str(tmp_text)]
                image = str(params.get("image") or "")
                if image:
                    if not image.startswith("inbox/") or ".." in image.split("/"):
                        raise HubError("ungültiger Bildpfad")
                    tmp_image = CACHE_DIR / f"hub-inbox-{job_id}{Path(image).suffix or '.png'}"
                    client.get_file(image, tmp_image)
                    args += ["--image", str(tmp_image)]
                try:
                    r = self._run_recorder(args, timeout=900)
                finally:
                    tmp_text.unlink(missing_ok=True)
                result = {k: r.get(k) for k in ("id", "title", "mine", "updated", "summary", "list")}
            elif kind == "task_ask":
                task_id = str(params.get("task") or "")
                question = str(params.get("question") or "").strip()
                if not task_id or not question:
                    raise HubError("Aufgabe oder Frage fehlt")
                r = self._run_recorder(["task-ask", "--task-id", task_id, "--question", question,
                                        "--title", str(params.get("title") or "")], timeout=900)
                result = {"answer": r.get("answer", "")}
            elif kind == "forget_fact":
                raw = str(params.get("id") or "").strip()
                if not raw:
                    raise HubError("Fakten-id fehlt")
                if raw.startswith(FACT_ID_PREFIX):
                    try:
                        fid = int(raw[len(FACT_ID_PREFIX):])
                    except ValueError as exc:
                        raise HubError("ungültige Fakten-id") from exc
                    self._run_recorder(["memory-forget", "--id", str(fid)], timeout=120)
                else:
                    # learned by another machine: forget it here and drop it
                    # from the shared list (that machine removes it from its
                    # own memory when it handles such a job itself)
                    self._run_recorder(["memory-forget", "--origin", raw], timeout=120)
                result = {}
            else:  # memory_learn
                r = self._run_recorder(["memory-sync", "--learn"], timeout=3600)
                result = {"facts": int(r.get("facts") or 0)}
            hb_stop.set()
            hb.join(timeout=30)
            if self.lease_lost:
                log(f"Auftrag {job_id}: Lease verloren – Ergebnis verworfen")
                return
            with SyncLock(wait=300):
                st = engine.sync()
            sync_facts(client, self.data, engine.state)
            engine.save_state()
            log(f"Auftrag {job_id}: Ergebnisse hochgeladen {st}")
            client.done(job_id, post_done=True, result=result)
            log(f"Auftrag {job_id}: fertig")
            if kind == "inbox":
                self._learn_later()
        except Exception as exc:  # noqa: BLE001 — report every failure to the hub
            hb_stop.set()
            log(f"Auftrag {job_id} fehlgeschlagen: {exc}")
            if not self.lease_lost:
                with contextlib.suppress(HubError):
                    client.fail(job_id, str(exc))
        finally:
            if tmp_image is not None:
                tmp_image.unlink(missing_ok=True)

    def _learn_later(self) -> None:
        """Distil facts from a pasted message after its result is out (keeps
        the inbox job fast); the next sync round publishes them."""
        env = dict(os.environ, WHISPER_HUB_NO_AUTOSYNC="1",
                   WHISPER_DICTATION_DATA_DIR=str(self.data))
        with contextlib.suppress(OSError):
            subprocess.Popen([*self._recorder_cmd(), "memory-sync", "--learn", "--max-learn", "3"],
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env,
                             start_new_session=True)

    def _heartbeat(self, client: HubClient, job_id: int, base: str, stop: threading.Event) -> None:
        prog_path = self.rec_dir / f"{base}.progress.json" if base else None
        while not stop.wait(self.interval):
            prog = _read_json(prog_path, {}) if prog_path else {}
            fields = {k: prog[k] for k in ("status", "percent", "seconds_done", "duration", "model")
                      if prog.get(k) is not None}
            try:
                client.progress(job_id, **fields)
            except LeaseLost:
                self.lease_lost = True
                if self.proc and self.proc.poll() is None:
                    with contextlib.suppress(OSError):
                        os.killpg(self.proc.pid, signal.SIGTERM)
                return
            except HubError as exc:
                log(f"Fortschritt {job_id}: {exc}")

    def _recorder_cmd(self) -> list[str]:
        override = os.environ.get("WHISPER_HUB_RECORDER")
        if override:
            return override.split()
        if RECORDER_SCRIPT.exists():
            return [str(RECORDER_SCRIPT)]
        return [sys.executable, str(PROJECT_ROOT / "dictation" / "recorder.py")]

    def _run_recorder(self, args: list[str], timeout: float = 6 * 3600) -> dict:
        env = dict(os.environ, WHISPER_HUB_NO_AUTOSYNC="1",
                   WHISPER_DICTATION_DATA_DIR=str(self.data))
        self.proc = subprocess.Popen([*self._recorder_cmd(), *args], stdout=subprocess.PIPE,
                                     stderr=sys.stderr, text=True, env=env,
                                     start_new_session=True)
        try:
            out, _ = self.proc.communicate(timeout=timeout)
        except subprocess.TimeoutExpired:
            os.killpg(self.proc.pid, signal.SIGKILL)
            raise HubError("Zeitüberschreitung")
        if self.lease_lost:
            raise LeaseLost("Lease verloren", 410)
        result: dict = {}
        for line in reversed((out or "").strip().splitlines()):
            if line.startswith("{"):
                with contextlib.suppress(ValueError):
                    result = json.loads(line)
                    break
        if self.proc.returncode != 0 or result.get("error"):
            raise HubError(f"recorder {args[0]}: {result.get('error') or self.proc.returncode}")
        return result

    def _transcribe(self, base: str, cfg: dict) -> bool:
        """Returns post_done: True when the post steps ran here (LLM present)."""
        if os.environ.get("WHISPER_HUB_FAKE_TRANSCRIBE"):
            self._fake_transcribe(base)
            return True
        # --restart: never resume from a progress.json another machine wrote.
        self._run_recorder(["transcribe", base, "--restart"])
        return llm_available(cfg)

    def _fake_transcribe(self, base: str) -> None:
        """Test stub (WHISPER_HUB_FAKE_TRANSCRIBE=1): proves claim → progress →
        done without Whisper. Writes the same files the recorder would."""
        rec = self.rec_dir
        meta = _read_json(rec / f"{base}.meta.json", {})
        audio = rec / str(meta.get("audio") or "")
        if not meta or not audio.is_file():
            raise HubError("audio_not_found")
        steps = max(1, int(float(os.environ.get("WHISPER_HUB_FAKE_SECONDS", "3"))))
        dur = float(meta.get("duration_seconds") or 10)
        prog = rec / f"{base}.progress.json"
        for i in range(steps + 1):
            atomic_write(prog, json.dumps({
                "seconds_done": round(dur * i / steps, 1), "duration": dur,
                "percent": int(100 * i / steps), "status": "running" if i < steps else "done",
                "model": "fake", "backend": "test"}))
            if i < steps:
                time.sleep(1)
        atomic_write(rec / f"{base}.txt", f"[00:00] Test-Transkript von {socket.gethostname()}.\n\n")
        atomic_write(rec / f"{base}.segments.jsonl", json.dumps([0.0, dur, "Test-Transkript."]) + "\n")

    def _ask(self, client: HubClient, engine: SyncEngine, base: str, params: dict) -> None:
        question = str(params.get("question") or "").strip()
        if not question:
            raise HubError("leere Frage")
        res = self._run_recorder(["ask", base, "--question", question], timeout=900)
        entry = {"q": question, "a": str(res.get("answer", "")), "title": str(params.get("title") or ""),
                 "at": datetime.now().isoformat(timespec="seconds")}
        rel = f"recordings/{base}.chat.json"
        for _ in range(4):
            with SyncLock(wait=120):
                engine.sync(prefix=rel, ignore_busy={base})     # newest chat first
            path = self.data / rel
            chat = _read_json(path, [])
            chat = (chat if isinstance(chat, list) else []) + [entry]
            data = json.dumps(chat[-50:], ensure_ascii=False, indent=2).encode()
            R = engine.state["remote"].get(rel)
            try:
                rev = client.put_file(rel, data, R["rev"] if R else None)
            except ConflictError:
                continue
            atomic_write(path, data.decode())
            with SyncLock(wait=120):
                engine.record_synced(rel, rev, data)
            return
        raise HubError("chat.json: zu viele gleichzeitige Änderungen")


FACTS_MARKER = CACHE_DIR / "hub-facts.json"
FACT_ID_PREFIX = "linux:"


def _facts_marker() -> dict:
    return _read_json(FACTS_MARKER, {}) or {}


def _facts_remote(client: Any, state: dict) -> dict:
    """Latest known hub version of memory/facts.json ({} = not on the hub).
    Older state files never recorded it: look it up once."""
    if "facts_remote" not in state:
        info: dict = {}
        for f in client.changes(0).get("files", []):
            if f.get("path") == FACTS_REL:
                info = {"rev": int(f["rev"]), "sha256": f.get("sha256") or "",
                        "deleted": bool(f.get("deleted"))}
        state["facts_remote"] = info
    r = state.get("facts_remote") or {}
    return {} if not r or r.get("deleted") else r


def sync_facts(client: Any, data_dir: Path | None = None,
               state: dict | None = None) -> bool:
    """One shared memory across all machines. memory/facts.json on the hub
    holds the facts every machine learned (the Mac's with numeric ids, this
    laptop's as 'linux:<n>'). Each round: take over what the others learned
    into the local memory (so the assistant here knows it), then publish the
    merged list (theirs + ours) with If-Match, so nothing of theirs is lost.
    Returns True if a new version was uploaded."""
    data_dir = Path(data_dir or DATA_DIR)
    db = data_dir / "memory.db"
    if not db.exists():
        return False
    state = state if state is not None else _read_json(STATE_FILE, {}) or {}
    try:
        import memory
        remote = _facts_remote(client, state)
        marker = _facts_marker()
        foreign_path = CACHE_DIR / "hub-facts-foreign.json"
        foreign = _read_json(foreign_path, []) or []
        if remote and remote.get("sha256") != marker.get("sha256"):
            # someone else changed the shared list: read it
            tmp = CACHE_DIR / "hub-facts.download"
            CACHE_DIR.mkdir(parents=True, exist_ok=True)
            client.get_file(FACTS_REL, tmp)
            try:
                listed = json.loads(tmp.read_text(encoding="utf-8"))
            except (OSError, ValueError):
                listed = []
            finally:
                tmp.unlink(missing_ok=True)
            foreign = [e for e in listed if isinstance(e, dict)
                       and not str(e.get("id", "")).startswith(FACT_ID_PREFIX)]
            for e in foreign:
                e["id"] = str(e.get("id", ""))
            atomic_write(foreign_path, json.dumps(foreign, ensure_ascii=False))
            n = memory.import_foreign_facts(foreign, db)
            if n:
                log(f"Gedächtnis: {n} Fakten von anderen Rechnern übernommen")
        gone = memory.forgotten_origins(db)
        own = json.loads(memory.export_facts(db, id_prefix=FACT_ID_PREFIX))
        merged = [e for e in foreign if e.get("id") not in gone] + own
        merged.sort(key=lambda e: (str(e.get("subject", "")).lower(), str(e.get("id", ""))))
        data = json.dumps(merged, ensure_ascii=False, indent=2, sort_keys=True).encode()
    except HubError:
        raise
    except Exception as exc:  # noqa: BLE001 — never break the sync loop
        log(f"Gedächtnis: {exc}")
        return False
    sha = hashlib.sha256(data).hexdigest()
    if remote and remote.get("sha256") == sha:
        if marker.get("sha256") != sha:
            atomic_write(FACTS_MARKER, json.dumps({"sha256": sha, "rev": remote.get("rev")}))
        return False
    if not merged and not remote:
        return False
    try:
        rev = client.put_file(FACTS_REL, data, int(remote["rev"]) if remote else None)
    except ConflictError:
        state.pop("facts_remote", None)   # changed meanwhile: merge again next round
        return False
    local = data_dir / FACTS_REL
    local.parent.mkdir(parents=True, exist_ok=True)
    atomic_write(local, data.decode())
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    atomic_write(FACTS_MARKER, json.dumps({"sha256": sha, "rev": rev}))
    state["facts_remote"] = {"rev": rev, "sha256": sha, "deleted": False}
    return True


# ── background service (`hub.py run`) ───────────────────────────────────────

def sync_loop(stop: threading.Event, data_dir: Path | None = None) -> None:
    last_err = ""
    while not stop.is_set():
        cfg = load_config()
        if not (cfg.get("hub_enabled") and cfg.get("hub_sync", True)):
            stop.wait(30)
            continue
        try:
            st = sync_once(cfg, data_dir)
            moved = {k: v for k, v in st.items() if k not in ("skipped",)}
            if moved:
                log(f"Abgleich: {moved}")
            last_err = ""
            engine = engine_from_config(cfg, data_dir)
            engine.load_state()
            if sync_facts(engine.client, data_dir, engine.state):
                log("Gedächtnis geteilt (memory/facts.json)")
                engine.save_state()
            # Long-poll: returns early as soon as the hub has something new;
            # local edits are picked up on the next pass (≤ 25 s).
            engine.load_state()
            engine.client.changes(int(engine.state.get("rev", 0)), 25)
        except HubError as exc:
            if str(exc) != last_err:
                log(f"Abgleich: {exc}")
                last_err = str(exc)
            stop.wait(60)


def cmd_run(args: argparse.Namespace) -> int:
    stop = threading.Event()
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, lambda *_: stop.set())
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    RUN_PID_FILE.write_text(str(os.getpid()))
    data_dir = Path(args.data_dir) if args.data_dir else None
    log("Heimserver-Dienst gestartet")
    threads = [threading.Thread(target=sync_loop, args=(stop, data_dir), daemon=True),
               threading.Thread(target=Worker(stop, data_dir).run_forever, daemon=True)]
    for t in threads:
        t.start()
    while not stop.wait(1):
        pass
    RUN_PID_FILE.unlink(missing_ok=True)
    return 0


def _have_unit() -> bool:
    if not shutil.which("systemctl"):
        return False
    r = subprocess.run(["systemctl", "--user", "cat", SERVICE], capture_output=True)
    return r.returncode == 0


def ensure_background(cfg: dict | None = None) -> str:
    """Start (or leave running) the background service when sync or worker is
    wanted. Uses the systemd user unit when installed, else a detached process.
    The service re-reads the config each round, so toggles apply live."""
    cfg = cfg if cfg is not None else load_config()
    want = bool(cfg.get("hub_enabled") and (cfg.get("hub_sync", True) or cfg.get("hub_worker", True)))
    if _have_unit():
        subprocess.run(["systemctl", "--user", "enable" if want else "disable", "--now", SERVICE],
                       capture_output=True)
        return "systemd"
    pid = 0
    with contextlib.suppress(OSError, ValueError):
        pid = int(RUN_PID_FILE.read_text().strip())
    if want and not _pid_alive(pid):
        CACHE_DIR.mkdir(parents=True, exist_ok=True)
        with open(CACHE_DIR / "hub.log", "ab") as logf:
            subprocess.Popen([sys.executable, str(Path(__file__).resolve()), "run"],
                             stdin=subprocess.DEVNULL, stdout=logf, stderr=logf,
                             start_new_session=True)
        return "started"
    if not want and _pid_alive(pid):
        with contextlib.suppress(OSError):
            os.kill(pid, signal.SIGTERM)
        return "stopped"
    return "running" if want else "off"


# ── CLI ──────────────────────────────────────────────────────────────────────

def _print(obj: Any) -> None:
    print(json.dumps(obj, ensure_ascii=False))


def cmd_pair(args: argparse.Namespace) -> int:
    try:
        if args.link:
            info = parse_link(args.link)
            res = pair(info["host"], info["code"], args.fingerprint or info["fingerprint"],
                       info["port"], args.name or info["name"])
        else:
            if not (args.host and args.code and args.fingerprint):
                raise HubError("--host, --code und --fingerprint (oder --link) angeben")
            res = pair(args.host, args.code, args.fingerprint, args.port, args.name)
    except HubError as exc:
        _print({"error": str(exc)})
        return 1
    _print(res)
    if not args.no_service:
        ensure_background()
    return 0


def cmd_unpair(_args: argparse.Namespace) -> int:
    unpair()
    ensure_background()
    _print({"paired": False})
    return 0


def cmd_status(_args: argparse.Namespace) -> int:
    _print(status())
    return 0


def cmd_sync(args: argparse.Namespace) -> int:
    try:
        res = sync_once(data_dir=Path(args.data_dir) if args.data_dir else None,
                        wait=args.wait, prefix=args.prefix)
    except HubError as exc:
        if not args.quiet:
            _print({"error": str(exc)})
        else:
            log(f"Abgleich: {exc}")
        return 1
    if args.quiet:
        if any(k != "skipped" for k in res):
            log(f"Abgleich: {res}")
    else:
        _print(res)
    return 0


def cmd_worker(args: argparse.Namespace) -> int:
    stop = threading.Event()
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, lambda *_: stop.set())
    n = Worker(stop, Path(args.data_dir) if args.data_dir else None).run_forever(once=args.once)
    if args.once:
        _print({"jobs": n})
    return 0


def selftest(sample: str = "", timeout: float = 900.0, keep: bool = False,
             say=print) -> dict:
    """Real end-to-end test against the paired hub: copy a short recording as
    '<now>_Hubtest', upload it, queue a transcribe job, wait until a worker
    (normally this laptop) reports it done, check the transcript arrived,
    then delete the test recording everywhere."""
    cfg = load_config()
    client = client_from_config(cfg)
    health = client.health()
    say(f"Hub erreichbar: Version {health.get('version')}, Rechner: "
        + ", ".join(f"{w.get('name')} ({w.get('speed')}×)" for w in health.get("workers", [])
                    if w.get("online")))
    rec = DATA_DIR / "recordings"
    candidates = []
    for meta_path in rec.glob("*.meta.json"):
        b = meta_path.name[:-len(".meta.json")]
        meta = _read_json(meta_path, {})
        audio = rec / str(meta.get("audio") or "")
        dur = float(meta.get("duration_seconds") or 0)
        if (sample and b != sample) or not audio.is_file() or "_Hubtest" in b:
            continue
        if sample or 3 <= dur <= 120:
            candidates.append((dur, b, audio, meta))
    if not candidates:
        raise HubError("Keine kurze Aufnahme (3–120 s) als Testvorlage gefunden (--sample BASE)")
    dur, src, audio, meta = sorted(candidates)[0]
    base = datetime.now().strftime("%Y%m%d-%H%M%S") + "_Hubtest"
    test_audio = rec / f"{base}{audio.suffix}"
    shutil.copy2(audio, test_audio)
    atomic_write(rec / f"{base}.meta.json", json.dumps({
        "title": "Hubtest (wird gleich gelöscht)", "source": "import",
        "created": datetime.now().isoformat(timespec="seconds"),
        "audio": test_audio.name, "duration_seconds": dur}, ensure_ascii=False))
    say(f"Testaufnahme {base} aus {src} ({dur:.0f} s)")
    out: dict[str, Any] = {"base": base, "source": src}
    try:
        engine = engine_from_config(cfg)
        with SyncLock(wait=120) as got:
            if not got:
                raise HubError("Abgleich blockiert")
            engine.sync(prefix=f"recordings/{base}.")
        say("hochgeladen, Auftrag 'transcribe' wird gestellt …")
        job_id = client.enqueue("transcribe", base)
        out["job_id"] = job_id
        t0, last = time.time(), ""
        while time.time() - t0 < timeout:
            job = client.job(job_id)
            line = f"{job.get('status')} {job.get('worker') or ''}".strip()
            if line != last:
                say(f"  Auftrag {job_id}: {line}")
                last = line
            if job.get("status") in ("done", "failed", "cancelled"):
                break
            time.sleep(3)
        out.update(status=job.get("status"), worker=job.get("worker"), error=job.get("error"),
                   seconds=round(time.time() - t0))
        if job.get("status") == "done":
            with SyncLock(wait=120):
                engine_from_config(cfg).sync(prefix=f"recordings/{base}.")
            txt = rec / f"{base}.txt"
            out["transcript"] = txt.read_text(encoding="utf-8")[:200] if txt.exists() else ""
            say(f"Transkript angekommen: {out['transcript'][:120]!r}")
    finally:
        if not keep:
            with contextlib.suppress(HubError):
                client.delete_recording(base)
            for f in rec.glob(f"{base}.*"):
                f.unlink(missing_ok=True)
            with SyncLock(wait=120):
                with contextlib.suppress(HubError):
                    engine_from_config(cfg).sync(prefix=f"recordings/{base}.")
            gone = not any(rec.glob(f"{base}.*"))
            remote = engine_from_config(cfg)
            remote.load_state()
            remote.fetch_changes()
            left = [p for p, r in remote.state["remote"].items()
                    if p.startswith(f"recordings/{base}.") and not r.get("deleted")]
            out["cleaned_up"] = gone and not left
            say("Testdaten gelöscht" if out["cleaned_up"] else f"Reste auf dem Hub: {left}")
    out["ok"] = out.get("status") == "done" and bool(out.get("transcript"))
    return out


def selftest_assistant(question: str, timeout: float = 600.0, say=print) -> dict:
    """Real test of a library-wide job: ask the assistant through the hub
    (like the iPhone does) and wait for whichever laptop answers."""
    client = client_from_config(load_config())
    job_id = client.enqueue("assistant", "", {"question": question})
    say(f"Frage über den Heimserver gestellt (Auftrag {job_id}) …")
    t0, last, job = time.time(), "", {}
    while time.time() - t0 < timeout:
        job = client.job(job_id)
        line = f"{job.get('status')} {job.get('worker') or ''}".strip()
        if line != last:
            say(f"  Auftrag {job_id}: {line}")
            last = line
        if job.get("status") in ("done", "failed", "cancelled"):
            break
        time.sleep(3)
    entry = ((job.get("result") or {}).get("entry") or {})
    out = {"job_id": job_id, "status": job.get("status"), "worker": job.get("worker"),
           "error": job.get("error"), "seconds": round(time.time() - t0),
           "answer": str(entry.get("a") or "")[:600]}
    out["ok"] = out["status"] == "done" and bool(out["answer"])
    return out


def cmd_selftest(args: argparse.Namespace) -> int:
    say = lambda m: print(m, file=sys.stderr, flush=True)  # noqa: E731
    if args.assistant is not None:
        try:
            res = selftest_assistant(args.assistant or "Was steht bei mir als Nächstes an?",
                                     args.timeout, say=say)
        except HubError as exc:
            _print({"error": str(exc)})
            return 1
        _print(res)
        return 0 if res.get("ok") else 1
    try:
        res = selftest(args.sample, args.timeout, args.keep, say=say)
    except HubError as exc:
        _print({"error": str(exc)})
        return 1
    _print(res)
    return 0 if res.get("ok") else 1


def cmd_delete_recording(args: argparse.Namespace) -> int:
    try:
        _print(client_from_config().delete_recording(args.base))
    except HubError as exc:
        _print({"error": str(exc)})
        return 1
    return 0


def main() -> int:
    p = argparse.ArgumentParser(description="Whisper Hub (Heimserver) client")
    sub = p.add_subparsers(dest="cmd", required=True)

    s = sub.add_parser("pair", help="mit dem Heimserver koppeln")
    s.add_argument("--link", default="", help="whisperhub://pair?... Link")
    s.add_argument("--host", default="")
    s.add_argument("--port", type=int, default=DEFAULT_PORT)
    s.add_argument("--code", default="")
    s.add_argument("--fingerprint", default="")
    s.add_argument("--name", default="", help="Gerätename (Standard: Hostname)")
    s.add_argument("--no-service", action="store_true", help="Hintergrunddienst nicht starten")
    s.set_defaults(func=cmd_pair)

    sub.add_parser("unpair").set_defaults(func=cmd_unpair)
    sub.add_parser("status").set_defaults(func=cmd_status)

    s = sub.add_parser("sync", help="Bibliothek einmal abgleichen")
    s.add_argument("--quiet", action="store_true")
    s.add_argument("--data-dir", default="")
    s.add_argument("--prefix", default="", help="nur Pfade mit diesem Anfang")
    s.add_argument("--wait", type=float, default=0.0, help="Sekunden auf die Sperre warten")
    s.set_defaults(func=cmd_sync)

    s = sub.add_parser("worker", help="Aufträge vom Heimserver bearbeiten")
    s.add_argument("--once", action="store_true", help="höchstens einen Auftrag, dann beenden")
    s.add_argument("--data-dir", default="")
    s.set_defaults(func=cmd_worker)

    s = sub.add_parser("run", help="Abgleich + Worker im Hintergrund (systemd)")
    s.add_argument("--data-dir", default="")
    s.set_defaults(func=cmd_run)

    s = sub.add_parser("selftest", help="echter Ende-zu-Ende-Test: hochladen, "
                                        "transkribieren lassen, wieder löschen")
    s.add_argument("--sample", default="", help="Vorlage-Aufnahme (Standard: kürzeste 3–120 s)")
    s.add_argument("--timeout", type=float, default=900.0)
    s.add_argument("--keep", action="store_true", help="Testaufnahme nicht löschen")
    s.add_argument("--assistant", nargs="?", const="", default=None, metavar="FRAGE",
                   help="stattdessen eine Assistent-Frage über den Heimserver stellen")
    s.set_defaults(func=cmd_selftest)

    s = sub.add_parser("delete-recording", help="Aufnahme auf dem Heimserver löschen")
    s.add_argument("base")
    s.set_defaults(func=cmd_delete_recording)

    args = p.parse_args()
    return int(args.func(args))


if __name__ == "__main__":
    raise SystemExit(main())
