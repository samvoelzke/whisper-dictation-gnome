"""Long-term memory across everything: recordings, AI chats, pasted mails.

Why this shape
--------------
An LLM gets *worse* when it is flooded with text, so the memory never hands
it "everything". Every question is answered from a small, targeted context:

1. Facts (a few dozen lines at most): durable knowledge distilled by the AI
   after each new recording / mail ("Björn ist Sams Chef bei Fuhrmann",
   "Delta-Report läuft über die externe Datenbank"). Facts are deduplicated
   and updated instead of piling up.
2. Passages (about ten): the best matching pieces of transcripts, notes,
   tasks, mails and earlier conversations, found by hybrid search:
   BM25 full text (SQLite FTS5) + semantic vectors, fused with RRF,
   at most three passages per source so one long meeting cannot crowd out
   the rest, plus a mild recency bonus.
3. Open tasks (compact list) for "what do I have to do" questions.

Scale
-----
* Full text: SQLite FTS5, fine for many millions of passages.
* Vectors: float16, normalised, kept in a memory-mapped matrix next to the
  database (``memory-vectors.npy``). A brute-force dot product over one
  million 384-d vectors takes well under 100 ms; beyond that the matrix can
  be swapped for an ANN index (HNSW) without touching callers.
* Indexing is incremental: every source has a signature (sizes + mtimes);
  only changed sources are re-chunked and re-embedded.

Embeddings are optional: Ollama (``bge-m3`` if pulled) or fastembed
(multilingual MiniLM) are used when available; without them search is BM25
only, which still works.
"""
from __future__ import annotations

import hashlib
import json
import re
import sqlite3
import time
from datetime import datetime
from pathlib import Path
from typing import Any, Iterable

from common import CACHE_DIR, RECORDINGS_DIR, load_config

DATA_DIR = RECORDINGS_DIR.parent
DB_PATH = DATA_DIR / "memory.db"
VEC_PATH = DATA_DIR / "memory-vectors.npy"
VEC_IDS_PATH = DATA_DIR / "memory-vector-ids.npy"
INBOX_DIR = DATA_DIR / "inbox"
MANUAL_TASKS = DATA_DIR / "tasks.json"
ASSISTANT_CHAT = DATA_DIR / "assistant.json"

CHUNK_WORDS = 110          # ~ one embedding window (128 tokens for MiniLM)
CHUNK_OVERLAP = 20
PER_ITEM_CAP = 3           # passages per source in one answer
RRF_K = 60
MAX_FACTS = 2000           # hard ceiling; low-value facts are pruned first

STOPWORDS = set("""
aber alle allem allen aller alles als also am an ander andere anderen auch auf aus bei bin
bis bist da dabei damit dann das dass dein deine dem den denn der des dich die dies diese
diesem diesen dieser dieses dir doch dort du durch ein eine einem einen einer eines er es
etwas euch euer für hab habe haben hat hatte hier hin hinter ich ihm ihn ihnen ihr im in
indem ins ist ja jede jedem jeden jeder jedes jetzt kann kein keine können man manche mein
meine mich mir mit muss musste nach nicht nichts noch nun nur ob oder ohne sehr sein seine
sich sie sind so solche soll sollte sondern sonst über um und uns unser unter vom von vor
war waren warum was weil welche wenn wer werde werden wie wieder will wir wird wo wurde
zu zum zur zwar zwischen gibt mal schon gerade eben halt also okay genau eigentlich
""".split())


# ── storage ─────────────────────────────────────────────────────────────────

def connect(db_path: Path | None = None) -> sqlite3.Connection:
    path = Path(db_path or DB_PATH)
    path.parent.mkdir(parents=True, exist_ok=True)
    con = sqlite3.connect(path, timeout=30)
    con.row_factory = sqlite3.Row
    con.execute("PRAGMA journal_mode=WAL")
    con.executescript("""
        CREATE TABLE IF NOT EXISTS items(
            id TEXT PRIMARY KEY, kind TEXT, ref TEXT, title TEXT,
            created TEXT, sig TEXT, learned TEXT);
        CREATE TABLE IF NOT EXISTS chunks(
            id INTEGER PRIMARY KEY, item_id TEXT, part TEXT, start REAL,
            speakers TEXT, text TEXT, vec BLOB);
        CREATE INDEX IF NOT EXISTS chunks_item ON chunks(item_id);
        CREATE VIRTUAL TABLE IF NOT EXISTS chunks_fts USING fts5(
            text, title, tokenize='unicode61 remove_diacritics 2');
        CREATE TABLE IF NOT EXISTS facts(
            id INTEGER PRIMARY KEY, subject TEXT, text TEXT, sources TEXT,
            created TEXT, updated TEXT, hits INTEGER DEFAULT 0, vec BLOB);
        CREATE VIRTUAL TABLE IF NOT EXISTS facts_fts USING fts5(
            subject, text, tokenize='unicode61 remove_diacritics 2');
        CREATE TABLE IF NOT EXISTS kv(k TEXT PRIMARY KEY, v TEXT);
        CREATE TABLE IF NOT EXISTS forgotten(origin TEXT PRIMARY KEY, at TEXT);
    """)
    cols = {r[1] for r in con.execute("PRAGMA table_info(facts)")}
    if "origin" not in cols:
        # origin = id of the fact on the machine that learned it (e.g. the
        # Mac); NULL for facts this machine learned itself
        con.execute("ALTER TABLE facts ADD COLUMN origin TEXT")
    return con


def _kv(con, key: str, value: str | None = None) -> str | None:
    if value is None:
        row = con.execute("SELECT v FROM kv WHERE k=?", (key,)).fetchone()
        return row["v"] if row else None
    con.execute("INSERT OR REPLACE INTO kv(k, v) VALUES(?, ?)", (key, value))
    return value


# ── embeddings (optional) ───────────────────────────────────────────────────

class _Embedder:
    """Ollama 'bge-m3' (best, long context) → fastembed MiniLM → none."""

    def __init__(self) -> None:
        self.kind = ""
        self.name = ""
        self._fe = None
        self._cfg = load_config()

    def _try_ollama(self) -> bool:
        import urllib.request
        host = str(self._cfg.get("ollama_host", "http://localhost:11434")).rstrip("/")
        want = str(self._cfg.get("memory_embed_model", "bge-m3"))
        try:
            with urllib.request.urlopen(f"{host}/api/tags", timeout=2) as r:
                tags = json.loads(r.read())
        except Exception:
            return False
        names = {m.get("name", "").split(":")[0] for m in tags.get("models", [])}
        if want.split(":")[0] not in names:
            return False
        self.kind, self.name, self._host = "ollama", want, host
        return True

    def _try_fastembed(self) -> bool:
        try:
            from fastembed import TextEmbedding
            name = "sentence-transformers/paraphrase-multilingual-MiniLM-L12-v2"
            self._fe = TextEmbedding(name, cache_dir=str(CACHE_DIR / "embed-models"))
        except Exception:
            return False
        self.kind, self.name = "fastembed", name
        return True

    def ready(self) -> bool:
        if self.kind:
            return True
        if self._cfg.get("memory_embeddings", True) is False:
            return False
        return self._try_ollama() or self._try_fastembed()

    def embed(self, texts: list[str]):
        import numpy as np
        if self.kind == "ollama":
            import urllib.request
            req = urllib.request.Request(
                f"{self._host}/api/embed",
                data=json.dumps({"model": self.name, "input": texts}).encode(),
                headers={"Content-Type": "application/json"}, method="POST")
            with urllib.request.urlopen(req, timeout=300) as r:
                vecs = np.asarray(json.loads(r.read())["embeddings"], dtype=np.float32)
        else:
            vecs = np.asarray(list(self._fe.embed(texts)), dtype=np.float32)
        norms = np.linalg.norm(vecs, axis=1, keepdims=True)
        return (vecs / np.maximum(norms, 1e-9)).astype(np.float16)


_EMBEDDER: _Embedder | None = None


def embedder() -> _Embedder | None:
    global _EMBEDDER
    if _EMBEDDER is None:
        _EMBEDDER = _Embedder()
    return _EMBEDDER if _EMBEDDER.ready() else None


# ── sources → chunks ────────────────────────────────────────────────────────

_PARA_RE = re.compile(r"^\[(\d+):(\d{2})(?::(\d{2}))?\]\s*(?:([^:\n\[\]]{1,24}):\s+)?(.*)$",
                      re.DOTALL)


def _stamp_secs(m) -> float:
    a, b, c = m.group(1), m.group(2), m.group(3)
    return int(a) * 3600 + int(b) * 60 + int(c) if c else int(a) * 60 + int(b)


def chunk_transcript(text: str) -> list[dict]:
    """Paragraphs → overlapping ~CHUNK_WORDS windows that keep their start
    time and who spoke ('Björn: … Ich: …' stays in the text)."""
    words: list[tuple[str, float, str]] = []  # (word, start, speaker)
    for para in text.split("\n\n"):
        p = para.strip()
        if not p:
            continue
        m = _PARA_RE.match(p)
        start = _stamp_secs(m) if m else (words[-1][1] if words else 0.0)
        speaker = (m.group(4) or "").strip() if m else ""
        body = m.group(5) if m else p
        first = True
        for w in body.split():
            words.append((f"{speaker}: {w}" if first and speaker else w, start, speaker))
            first = False
    out, i = [], 0
    step = CHUNK_WORDS - CHUNK_OVERLAP
    while i < len(words):
        win = words[i:i + CHUNK_WORDS]
        speakers = sorted({s for _w, _t, s in win if s})
        out.append({"part": "transcript", "start": win[0][1],
                    "speakers": ", ".join(speakers),
                    "text": " ".join(w for w, _t, _s in win)})
        if i + CHUNK_WORDS >= len(words):
            break
        i += step
    return out


def chunk_plain(text: str, part: str) -> list[dict]:
    words = str(text).split()
    out, i = [], 0
    while i < len(words):
        out.append({"part": part, "start": None, "speakers": "",
                    "text": " ".join(words[i:i + CHUNK_WORDS])})
        i += CHUNK_WORDS - CHUNK_OVERLAP
    return out


def _sig(paths: Iterable[Path]) -> str:
    h = hashlib.sha1()
    for p in paths:
        try:
            st = p.stat()
            h.update(f"{p.name}:{st.st_size}:{int(st.st_mtime)}".encode())
        except OSError:
            h.update(f"{p.name}:-".encode())
    return h.hexdigest()


def _read_json(path: Path, default: Any) -> Any:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return default


def _tasks_text(tasks: list) -> str:
    lines = []
    for t in tasks or []:
        if not isinstance(t, dict):
            continue
        bits = [str(t.get("task", "")).strip()]
        if t.get("from"):
            bits.append(f"von {t['from']}")
        if t.get("owner") and not t.get("mine", True):
            bits.append(f"macht {t['owner']}")
        if t.get("due"):
            bits.append(f"bis {t['due']}")
        bits.append("erledigt" if t.get("done") else "offen")
        lines.append("- " + ", ".join(b for b in bits if b))
    return "\n".join(lines)


def _sources() -> Iterable[dict]:
    """Everything the memory knows about, as {id, kind, ref, title, created,
    paths, chunks()}."""
    for meta_path in sorted(RECORDINGS_DIR.glob("*.meta.json")):
        base = meta_path.name[:-len(".meta.json")]
        files = [meta_path] + [RECORDINGS_DIR / f"{base}{s}" for s in
                               (".txt", ".notes.json", ".summary.md", ".tasks.json",
                                ".chat.json")]

        def make(base=base, meta_path=meta_path):
            meta = _read_json(meta_path, {})
            out = []
            txt = RECORDINGS_DIR / f"{base}.txt"
            if txt.exists():
                out += chunk_transcript(txt.read_text(encoding="utf-8"))
            for note in _read_json(RECORDINGS_DIR / f"{base}.notes.json", []) or []:
                if isinstance(note, dict) and note.get("text"):
                    label = str(note.get("label") or "Notiz")
                    out += chunk_plain(f"{label}: {note['text']}", "note")
            legacy = RECORDINGS_DIR / f"{base}.summary.md"
            if legacy.exists():
                out += chunk_plain(legacy.read_text(encoding="utf-8"), "note")
            tasks = _read_json(RECORDINGS_DIR / f"{base}.tasks.json", {})
            if isinstance(tasks, dict) and tasks.get("tasks"):
                out += chunk_plain("Aufgaben: " + _tasks_text(tasks["tasks"]), "tasks")
            for qa in _read_json(RECORDINGS_DIR / f"{base}.chat.json", []) or []:
                if isinstance(qa, dict) and qa.get("a"):
                    out += chunk_plain(f"Frage: {qa.get('q', '')}\nAntwort: {qa['a']}", "chat")
            return meta, out

        meta = _read_json(meta_path, {})
        yield {"id": f"rec:{base}", "kind": "recording", "ref": base,
               "title": str(meta.get("title", base)), "created": str(meta.get("created", "")),
               "paths": files, "make": make}

    if INBOX_DIR.exists():
        for path in sorted(INBOX_DIR.glob("*.json")):
            def make_inbox(path=path):
                d = _read_json(path, {})
                text = f"{d.get('title', '')}\n{d.get('text', '')}\n" \
                       f"{d.get('image_text', '')}\nAufgaben:\n{_tasks_text(d.get('tasks', []))}"
                return d, chunk_plain(text, "inbox")
            d = _read_json(path, {})
            yield {"id": f"inbox:{path.stem}", "kind": "inbox", "ref": path.stem,
                   "title": str(d.get("title") or "Nachricht"),
                   "created": str(d.get("created", "")), "paths": [path], "make": make_inbox}

    if MANUAL_TASKS.exists():
        def make_manual():
            d = _read_json(MANUAL_TASKS, {})
            return d, chunk_plain("Eigene Aufgaben: " + _tasks_text(d.get("tasks", [])), "tasks")
        yield {"id": "tasks:manual", "kind": "tasks", "ref": "", "title": "Eigene Aufgaben",
               "created": "", "paths": [MANUAL_TASKS], "make": make_manual}

    if ASSISTANT_CHAT.exists():
        def make_assist():
            out = []
            for qa in _read_json(ASSISTANT_CHAT, []) or []:
                if isinstance(qa, dict) and qa.get("a"):
                    out += chunk_plain(f"[{qa.get('at', '')[:10]}] Frage: {qa.get('q', '')}\n"
                                       f"Antwort: {qa['a']}", "assistant")
            return {}, out
        yield {"id": "assistant", "kind": "assistant", "ref": "", "title": "Assistent",
               "created": "", "paths": [ASSISTANT_CHAT], "make": make_assist}


# ── sync ────────────────────────────────────────────────────────────────────

def sync(progress=None) -> dict:
    """Bring the index up to date (only changed sources are rebuilt)."""
    con = connect()
    seen, changed = set(), 0
    for src in _sources():
        seen.add(src["id"])
        sig = _sig(src["paths"])
        row = con.execute("SELECT sig FROM items WHERE id=?", (src["id"],)).fetchone()
        if row and row["sig"] == sig:
            continue
        _meta, chunks = src["make"]()
        _drop_item(con, src["id"])
        con.execute("INSERT OR REPLACE INTO items(id, kind, ref, title, created, sig, learned) "
                    "VALUES(?,?,?,?,?,?, (SELECT learned FROM items WHERE id=?))",
                    (src["id"], src["kind"], src["ref"], src["title"], src["created"], sig,
                     src["id"]))
        for ch in chunks:
            cur = con.execute("INSERT INTO chunks(item_id, part, start, speakers, text) "
                              "VALUES(?,?,?,?,?)",
                              (src["id"], ch["part"], ch["start"], ch["speakers"], ch["text"]))
            con.execute("INSERT INTO chunks_fts(rowid, text, title) VALUES(?,?,?)",
                        (cur.lastrowid, ch["text"], src["title"]))
        changed += 1
        if progress:
            progress(f"indexiert: {src['title']}")
    for row in con.execute("SELECT id FROM items").fetchall():
        if row["id"] not in seen:
            _drop_item(con, row["id"])
            con.execute("DELETE FROM items WHERE id=?", (row["id"],))
            changed += 1
    con.commit()
    embedded = _embed_missing(con, progress)
    if changed or embedded:
        _write_matrix(con)
    n = con.execute("SELECT COUNT(*) FROM chunks").fetchone()[0]
    con.close()
    return {"changed": changed, "embedded": embedded, "chunks": n}


def _drop_item(con, item_id: str) -> None:
    ids = [r[0] for r in con.execute("SELECT id FROM chunks WHERE item_id=?", (item_id,))]
    for cid in ids:
        con.execute("DELETE FROM chunks_fts WHERE rowid=?", (cid,))
    con.execute("DELETE FROM chunks WHERE item_id=?", (item_id,))


def _embed_missing(con, progress=None) -> int:
    emb = embedder()
    if emb is None:
        return 0
    if _kv(con, "embed_model") != emb.name:  # model changed → re-embed all
        con.execute("UPDATE chunks SET vec=NULL")
        con.execute("UPDATE facts SET vec=NULL")
        _kv(con, "embed_model", emb.name)
        con.commit()
    done = 0
    for table in ("chunks", "facts"):
        while True:
            rows = con.execute(f"SELECT id, text FROM {table} WHERE vec IS NULL LIMIT 64").fetchall()
            if not rows:
                break
            try:
                vecs = emb.embed([r["text"] for r in rows])
            except Exception as exc:  # noqa: BLE001 — search falls back to BM25
                print(f"[memory] embedding failed: {exc}", flush=True)
                return done
            for r, v in zip(rows, vecs):
                con.execute(f"UPDATE {table} SET vec=? WHERE id=?", (v.tobytes(), r["id"]))
            con.commit()
            done += len(rows)
            if progress:
                progress(f"Vektoren: {done}")
    return done


def _write_matrix(con) -> None:
    import numpy as np
    rows = con.execute("SELECT id, vec FROM chunks WHERE vec IS NOT NULL ORDER BY id").fetchall()
    if not rows:
        VEC_PATH.unlink(missing_ok=True)
        VEC_IDS_PATH.unlink(missing_ok=True)
        return
    mat = np.vstack([np.frombuffer(r["vec"], dtype=np.float16) for r in rows])
    ids = np.asarray([r["id"] for r in rows], dtype=np.int64)
    tmp = VEC_PATH.with_suffix(".tmp.npy")
    np.save(tmp, mat)
    tmp.replace(VEC_PATH)
    tmp = VEC_IDS_PATH.with_suffix(".tmp.npy")
    np.save(tmp, ids)
    tmp.replace(VEC_IDS_PATH)


# ── search ──────────────────────────────────────────────────────────────────

def _fts_query(text: str) -> str:
    words = [w for w in re.findall(r"[\wäöüÄÖÜß]{3,}", text.lower()) if w not in STOPWORDS]
    words = list(dict.fromkeys(words))[:12]
    return " OR ".join(f'"{w}"*' if len(w) >= 5 else f'"{w}"' for w in words)


def _vector_hits(query: str, limit: int) -> list[tuple[int, float]]:
    import numpy as np
    if not VEC_PATH.exists():
        return []
    emb = embedder()
    if emb is None:
        return []
    try:
        mat = np.load(VEC_PATH, mmap_mode="r")
        ids = np.load(VEC_IDS_PATH)
        q = emb.embed([query])[0].astype(np.float32)
        if mat.shape[1] != q.shape[0]:
            return []
        scores = np.asarray(mat, dtype=np.float32) @ q
    except Exception:
        return []
    top = np.argsort(-scores)[:limit]
    return [(int(ids[i]), float(scores[i])) for i in top]


def search(query: str, k: int = 10, *, kinds: tuple[str, ...] | None = None,
           exclude_item: str | None = None, recency: float = 0.15) -> list[dict]:
    """Hybrid BM25 + vector search, RRF-fused, diversified per source."""
    con = connect()
    ranked: dict[int, float] = {}
    fq = _fts_query(query)
    if fq:
        try:
            rows = con.execute("SELECT rowid FROM chunks_fts WHERE chunks_fts MATCH ? "
                               "ORDER BY bm25(chunks_fts) LIMIT 80", (fq,)).fetchall()
        except sqlite3.OperationalError:
            rows = []
        for rank, r in enumerate(rows):
            ranked[r[0]] = ranked.get(r[0], 0.0) + 1.0 / (RRF_K + rank)
    for rank, (cid, _s) in enumerate(_vector_hits(query, 80)):
        ranked[cid] = ranked.get(cid, 0.0) + 1.0 / (RRF_K + rank)
    if not ranked:
        con.close()
        return []
    marks = ",".join("?" * len(ranked))
    rows = con.execute(
        f"SELECT c.id, c.item_id, c.part, c.start, c.speakers, c.text, i.kind, i.ref, "
        f"i.title, i.created FROM chunks c JOIN items i ON i.id=c.item_id "
        f"WHERE c.id IN ({marks})", list(ranked)).fetchall()
    con.close()
    now = time.time()
    scored = []
    for r in rows:
        if kinds and r["kind"] not in kinds:
            continue
        if exclude_item and r["item_id"] == exclude_item:
            continue
        score = ranked[r["id"]]
        try:  # mild preference for recent things (half-life ~ 90 days)
            age_days = (now - datetime.fromisoformat(r["created"]).timestamp()) / 86400
            score *= 1.0 + recency * 0.5 ** (max(age_days, 0) / 90)
        except (ValueError, TypeError):
            pass
        scored.append((score, dict(r)))
    scored.sort(key=lambda x: -x[0])
    per_item: dict[str, int] = {}
    out = []
    for score, r in scored:
        if per_item.get(r["item_id"], 0) >= PER_ITEM_CAP:
            continue
        per_item[r["item_id"]] = per_item.get(r["item_id"], 0) + 1
        r["score"] = round(score, 5)
        out.append(r)
        if len(out) >= k:
            break
    return out


def relevant_facts(query: str, k: int = 15) -> list[dict]:
    con = connect()
    ranked: dict[int, float] = {}
    fq = _fts_query(query)
    if fq:
        try:
            rows = con.execute("SELECT rowid FROM facts_fts WHERE facts_fts MATCH ? "
                               "ORDER BY bm25(facts_fts) LIMIT 40", (fq,)).fetchall()
        except sqlite3.OperationalError:
            rows = []
        for rank, r in enumerate(rows):
            ranked[r[0]] = ranked.get(r[0], 0.0) + 1.0 / (RRF_K + rank)
    emb = embedder()
    if emb is not None:
        import numpy as np
        vrows = con.execute("SELECT id, vec FROM facts WHERE vec IS NOT NULL").fetchall()
        if vrows:
            q = emb.embed([query])[0].astype(np.float32)
            mat = np.vstack([np.frombuffer(r["vec"], dtype=np.float16) for r in vrows])
            if mat.shape[1] == q.shape[0]:
                sims = mat.astype(np.float32) @ q
                for rank, i in enumerate(np.argsort(-sims)[:40]):
                    fid = int(vrows[int(i)]["id"])
                    ranked[fid] = ranked.get(fid, 0.0) + 1.0 / (RRF_K + rank)
    # people & roles are always useful context ("wer ist Björn?")
    core = con.execute("SELECT id FROM facts ORDER BY hits DESC, updated DESC LIMIT 6").fetchall()
    for r in core:
        ranked[r[0]] = ranked.get(r[0], 0.0) + 0.5 / RRF_K
    ids = sorted(ranked, key=lambda i: -ranked[i])[:k]
    if not ids:
        con.close()
        return []
    marks = ",".join("?" * len(ids))
    rows = {r["id"]: dict(r) for r in con.execute(
        f"SELECT id, subject, text, updated FROM facts WHERE id IN ({marks})", ids)}
    con.executemany("UPDATE facts SET hits=hits+1 WHERE id=?", [(i,) for i in ids])
    con.commit()
    con.close()
    return [rows[i] for i in ids if i in rows]


def all_facts() -> list[dict]:
    con = connect()
    rows = [dict(r) for r in con.execute(
        "SELECT id, subject, text, sources, updated, origin FROM facts ORDER BY subject, id")]
    con.close()
    return rows


# ── shared memory: facts from the other machines (via the hub) ──────────────

def forgotten_origins(db_path: Path | None = None) -> set[str]:
    path = Path(db_path or DB_PATH)
    if not path.exists():
        return set()
    con = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=30)
    try:
        return {r[0] for r in con.execute("SELECT origin FROM forgotten")}
    except sqlite3.OperationalError:
        return set()
    finally:
        con.close()


def import_foreign_facts(entries: list[dict], db_path: Path | None = None) -> int:
    """Mirror the facts other machines learned (the hub's memory/facts.json
    minus our own) into this memory, so the assistant here knows them too.
    Facts forgotten here stay forgotten; facts gone from the hub are removed.
    Returns the number of changed rows."""
    con = connect(db_path)
    forgotten = {r[0] for r in con.execute("SELECT origin FROM forgotten")}
    have = {r["origin"]: dict(r) for r in con.execute(
        "SELECT id, subject, text, updated, origin FROM facts WHERE origin IS NOT NULL")}
    seen: set[str] = set()
    changed = 0
    now = datetime.now().isoformat(timespec="seconds")
    for e in entries:
        origin = str(e.get("id") or "")
        text = str(e.get("text") or "").strip()
        subject = str(e.get("subject") or "").strip()[:60]
        if not origin or not text or origin in forgotten:
            continue
        seen.add(origin)
        row = have.get(origin)
        if row and row["text"] == text and row["subject"] == subject:
            continue
        if row:
            con.execute("UPDATE facts SET subject=?, text=?, updated=?, vec=NULL WHERE id=?",
                        (subject, text, str(e.get("updated") or now), row["id"]))
            con.execute("DELETE FROM facts_fts WHERE rowid=?", (row["id"],))
            fid = row["id"]
        else:
            cur = con.execute("INSERT INTO facts(subject, text, sources, created, updated, origin) "
                              "VALUES(?,?,?,?,?,?)",
                              (subject, text, "hub", now, str(e.get("updated") or now), origin))
            fid = cur.lastrowid
        con.execute("INSERT INTO facts_fts(rowid, subject, text) VALUES(?,?,?)",
                    (fid, subject, text))
        changed += 1
    for origin, row in have.items():
        if origin not in seen:
            con.execute("DELETE FROM facts WHERE id=?", (row["id"],))
            con.execute("DELETE FROM facts_fts WHERE rowid=?", (row["id"],))
            changed += 1
    con.commit()
    con.close()
    return changed


def export_facts(db_path: Path | None = None, id_prefix: str = "") -> bytes:
    """The learned facts as the hub's read-only view memory/facts.json:
    [{"id","subject","text","updated"}] (same shape the Mac publishes).
    Reads the database without creating it."""
    path = Path(db_path or DB_PATH)
    if not path.exists():
        return b"[]"
    con = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=30)
    try:
        rows = con.execute("SELECT id, subject, text, updated FROM facts "
                           "WHERE origin IS NULL ORDER BY subject, id").fetchall()
    except sqlite3.OperationalError:   # older database without the origin column
        try:
            rows = con.execute("SELECT id, subject, text, updated FROM facts "
                               "ORDER BY subject, id").fetchall()
        except sqlite3.OperationalError:
            rows = []
    finally:
        con.close()
    data = [{"id": f"{id_prefix}{i}", "subject": s or "", "text": t or "", "updated": u or ""}
            for i, s, t, u in rows]
    return json.dumps(data, ensure_ascii=False, indent=2, sort_keys=True).encode()


def forget_origin(origin: str) -> None:
    """Forget a fact by its id on the machine that learned it (forget_fact job
    for a fact that is not ours: hide it here and in the shared view)."""
    con = connect()
    con.execute("INSERT OR REPLACE INTO forgotten(origin, at) VALUES(?, ?)",
                (origin, datetime.now().isoformat(timespec="seconds")))
    for r in con.execute("SELECT id FROM facts WHERE origin=?", (origin,)).fetchall():
        con.execute("DELETE FROM facts WHERE id=?", (r["id"],))
        con.execute("DELETE FROM facts_fts WHERE rowid=?", (r["id"],))
    con.commit()
    con.close()


def delete_fact(fid: int) -> None:
    """Forget a fact. One that came from another machine is remembered as
    forgotten, so the next import does not bring it back."""
    con = connect()
    row = con.execute("SELECT origin FROM facts WHERE id=?", (fid,)).fetchone()
    if row and row["origin"]:
        con.execute("INSERT OR REPLACE INTO forgotten(origin, at) VALUES(?, ?)",
                    (row["origin"], datetime.now().isoformat(timespec="seconds")))
    con.execute("DELETE FROM facts WHERE id=?", (fid,))
    con.execute("DELETE FROM facts_fts WHERE rowid=?", (fid,))
    con.commit()
    con.close()


# ── learning: distil durable facts from new material ────────────────────────

FACTS_SCHEMA = {
    "type": "object",
    "properties": {
        "facts": {"type": "array", "items": {
            "type": "object",
            "properties": {
                "op": {"type": "string", "enum": ["add", "update"]},
                "id": {"type": "integer"},
                "subject": {"type": "string"},
                "text": {"type": "string"},
            },
            "required": ["op", "subject", "text"],
        }},
    },
    "required": ["facts"],
}

FACTS_SYSTEM = (
    "Du pflegst das Langzeitgedaechtnis eines persoenlichen Arbeits-Assistenten "
    "fuer {N} (im Text oft 'Ich'). Aus neuem Material ziehst du nur DAUERHAFT "
    "nuetzliches Wissen: Personen und ihre Rolle/Beziehung zu {N}, Firmen, "
    "Projekte, Systeme und Werkzeuge, getroffene Entscheidungen, Zustaendigkeiten, "
    "wiederkehrende Ablaeufe, feste Termine und Fristen. KEINE Kleinigkeiten aus "
    "dem Gespraechsverlauf, keine einmaligen Aufgaben (die werden separat "
    "verwaltet), keine Vermutungen. Jeder Fakt ist ein kurzer, eigenstaendiger "
    "deutscher Satz mit Namen statt Pronomen. 'subject' ist die Person, Firma "
    "oder das Projekt, um das es geht. Wenn ein bekannter Fakt (mit id) sich "
    "aendert oder genauer wird, liefere op='update' mit dieser id und dem neuen "
    "Text, statt einen neuen anzulegen. Liefere hoechstens 8 Fakten; lieber "
    "keinen als einen unwichtigen."
)


def _item_digest(item_id: str, max_words: int = 2500) -> tuple[str, str, str]:
    """(title, created, text) for learning: notes and tasks first, then as
    much transcript as fits."""
    con = connect()
    item = con.execute("SELECT * FROM items WHERE id=?", (item_id,)).fetchone()
    if item is None:
        con.close()
        return "", "", ""
    rows = con.execute("SELECT part, text FROM chunks WHERE item_id=? ORDER BY "
                       "CASE part WHEN 'note' THEN 0 WHEN 'tasks' THEN 1 WHEN 'inbox' THEN 1 "
                       "ELSE 2 END, id", (item_id,)).fetchall()
    con.close()
    words, parts = 0, []
    last_tr = None
    for r in rows:
        text = r["text"]
        if r["part"] == "transcript":  # skip the overlap of neighbouring windows
            if last_tr is not None:
                text = " ".join(text.split()[CHUNK_OVERLAP:])
            last_tr = r
        n = len(text.split())
        if words + n > max_words:
            break
        parts.append(text)
        words += n
    return item["title"], item["created"], "\n".join(parts)


def learn(item_id: str, cfg: dict | None = None, llm=None) -> dict:
    """Distil facts from one source and merge them into the memory."""
    cfg = cfg or load_config()
    if llm is None:
        from common import llm_chat as llm
    title, created, digest = _item_digest(item_id)
    if len(digest.split()) < 30:
        return {"item": item_id, "facts": 0, "skipped": "zu kurz"}
    known = relevant_facts(f"{title}\n{digest[:1500]}", k=25)
    known_txt = "\n".join(f"[id {f['id']}] {f['subject']}: {f['text']}" for f in known) or "(noch keine)"
    user = (f"Bekannte Fakten:\n{known_txt}\n\nNeues Material ({title}, {created[:10]}):\n"
            f"{digest}")
    from common import persona_fill
    result = llm(cfg, [{"role": "system", "content": persona_fill(FACTS_SYSTEM, cfg)},
                       {"role": "user", "content": user}],
                 temperature=0.1, timeout=600, json_schema=FACTS_SCHEMA)
    facts = result.get("facts", []) if isinstance(result, dict) else []
    now = datetime.now().isoformat(timespec="seconds")
    con = connect()
    n = 0
    known_ids = {f["id"] for f in known}
    for f in facts[:8]:
        text = str(f.get("text", "")).strip()
        subject = str(f.get("subject", "")).strip()[:60]
        if not text:
            continue
        fid = f.get("id")
        foreign = isinstance(fid, int) and con.execute(
            "SELECT 1 FROM facts WHERE id=? AND origin IS NOT NULL", (fid,)).fetchone()
        if f.get("op") == "update" and isinstance(fid, int) and fid in known_ids and not foreign:
            row = con.execute("SELECT sources FROM facts WHERE id=?", (fid,)).fetchone()
            sources = sorted(set((row["sources"] or "").split(",")) | {item_id}) if row else [item_id]
            con.execute("UPDATE facts SET subject=?, text=?, sources=?, updated=?, vec=NULL "
                        "WHERE id=?", (subject, text, ",".join(s for s in sources if s), now, fid))
            con.execute("DELETE FROM facts_fts WHERE rowid=?", (fid,))
            con.execute("INSERT INTO facts_fts(rowid, subject, text) VALUES(?,?,?)",
                        (fid, subject, text))
        else:
            dup = con.execute("SELECT id FROM facts WHERE lower(text)=lower(?)", (text,)).fetchone()
            if dup:
                continue
            cur = con.execute("INSERT INTO facts(subject, text, sources, created, updated) "
                              "VALUES(?,?,?,?,?)", (subject, text, item_id, now, now))
            con.execute("INSERT INTO facts_fts(rowid, subject, text) VALUES(?,?,?)",
                        (cur.lastrowid, subject, text))
        n += 1
    con.execute("UPDATE items SET learned=? WHERE id=?", (now, item_id))
    total = con.execute("SELECT COUNT(*) FROM facts").fetchone()[0]
    if total > MAX_FACTS:  # forget the least used, oldest facts first
        con.execute("DELETE FROM facts WHERE id IN (SELECT id FROM facts ORDER BY hits, "
                    "updated LIMIT ?)", (total - MAX_FACTS,))
    con.commit()
    _embed_missing(con)
    con.close()
    return {"item": item_id, "facts": n}


def unlearned_items() -> list[str]:
    con = connect()
    rows = con.execute("SELECT id FROM items WHERE kind IN ('recording','inbox') AND "
                       "(learned IS NULL OR learned='') ORDER BY created").fetchall()
    con.close()
    return [r[0] for r in rows]


def _task_sources() -> list[tuple[str, str, Path, dict]]:
    """(id-prefix, title, path, data) for every task file."""
    out = []
    for meta_path in RECORDINGS_DIR.glob("*.meta.json"):
        base = meta_path.name[:-len(".meta.json")]
        path = RECORDINGS_DIR / f"{base}.tasks.json"
        data = _read_json(path, None)
        if isinstance(data, dict):
            out.append((f"rec:{base}", str(_read_json(meta_path, {}).get("title", base)),
                        path, data))
    for path in sorted(INBOX_DIR.glob("*.json")) if INBOX_DIR.exists() else []:
        data = _read_json(path, None)
        if isinstance(data, dict):
            out.append((f"inbox:{path.stem}", f"Nachricht: {data.get('title', '')}", path, data))
    data = _read_json(MANUAL_TASKS, None)
    if isinstance(data, dict):
        out.append(("manual", "eigene Aufgabe", MANUAL_TASKS, data))
    return out


def open_tasks(limit: int = 80) -> list[dict]:
    """Sam's open tasks with stable ids ('rec:<base>#3'), newest sources first."""
    rows = []
    for prefix, title, path, data in _task_sources():
        for i, t in enumerate(data.get("tasks", [])):
            if isinstance(t, dict) and t.get("mine", True) and not t.get("done"):
                rows.append({"id": f"{prefix}#{i}", "task": str(t.get("task", "")),
                             "from": t.get("from", ""), "due": t.get("due", ""),
                             "due_date": t.get("due_date", ""), "priority": t.get("priority", ""),
                             "source_title": title,
                             "mtime": path.stat().st_mtime if path.exists() else 0})
    rows.sort(key=lambda r: -r["mtime"])
    return rows[:limit]


def update_task(task_id: str, changes: dict) -> str:
    """Apply changes to one task by id; returns its text ('' if not found).
    None values are ignored."""
    prefix, _, idx = task_id.rpartition("#")
    for pfx, _title, path, data in _task_sources():
        if pfx != prefix:
            continue
        try:
            task = data.get("tasks", [])[int(idx)]
        except (ValueError, IndexError):
            return ""
        for key, value in changes.items():
            if value is not None:
                task[key] = value
        tmp = path.with_suffix(path.suffix + ".tmp")
        tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")
        tmp.replace(path)
        return str(task.get("task", ""))
    return ""


def open_tasks_text(limit: int = 25) -> str:
    """Compact list of Sam's open tasks across all sources, by priority."""
    rank = {"hoch": 0, "mittel": 1, "niedrig": 2}
    items = []
    for meta_path in RECORDINGS_DIR.glob("*.meta.json"):
        base = meta_path.name[:-len(".meta.json")]
        data = _read_json(RECORDINGS_DIR / f"{base}.tasks.json", {})
        if not isinstance(data, dict):
            continue
        title = str(_read_json(meta_path, {}).get("title", base))
        for t in data.get("tasks", []):
            items.append((t, title))
    for path in INBOX_DIR.glob("*.json") if INBOX_DIR.exists() else []:
        d = _read_json(path, {})
        for t in d.get("tasks", []):
            items.append((t, f"Nachricht: {d.get('title', '')}"))
    for t in _read_json(MANUAL_TASKS, {}).get("tasks", []):
        items.append((t, "eigene Aufgabe"))
    items = [(t, s) for t, s in items if isinstance(t, dict) and t.get("mine", True)
             and not t.get("done")]
    items.sort(key=lambda x: rank.get(x[0].get("priority"), 1))
    lines = []
    for t, src in items[:limit]:
        due = t.get("due_date") or t.get("due")
        extra = ", ".join(b for b in (f"von {t['from']}" if t.get("from") else "",
                                      f"bis {due}" if due else "",
                                      f"Reihenfolge {t['order']}" if t.get("order") else "")
                          if b)
        lines.append(f"- [{t.get('priority', 'mittel')}] {t.get('task', '')}"
                     f"{' (' + extra + ')' if extra else ''} — aus {src}")
    return "\n".join(lines)


def fmt_passage(i: int, p: dict) -> str:
    when = (p.get("created") or "")[:10]
    where = p["title"]
    if p.get("start") is not None and p["kind"] == "recording":
        s = int(p["start"])
        where += f" bei {s // 60:02d}:{s % 60:02d}" if s < 3600 else \
                 f" bei {s // 3600}:{s % 3600 // 60:02d}:{s % 60:02d}"
    kind = {"recording": "Aufnahme", "inbox": "Nachricht", "assistant": "frueheres Gespraech",
            "tasks": "Aufgabenliste"}.get(p["kind"], p["kind"])
    return f"[Q{i}] {kind}: {where} ({when})\n{p['text']}"
