# Whisper Hub – shared library and job queue on the home NAS

One always-on service on the NAS (`nas1`, Ubuntu + Docker) that every client talks to:
the macOS app, the GNOME/Linux app and the iPhone app. The hub **stores** recordings and all
derived files, **queues** work, and lets whichever machine is fastest do it. Laptops transcribe
when they are on; the NAS transcribes itself only as a fallback.

## Security (hard requirements)

- **Never leaves the home network.** The container publishes its port only on
  `192.168.178.22:8765` (LAN) and `10.66.66.1:8765` (own WireGuard VPN). No router port
  forward, no cloud, no third-party relay. Clients refuse any host that is not a private
  address (`192.168.0.0/16`, `10.0.0.0/8`, `172.16.0.0/12`) or `*.local`.
- **TLS with a pinned certificate.** The hub creates a self-signed certificate on first start.
  Clients store its SHA-256 fingerprint at pairing time and reject anything else
  (no system trust store involved).
- **Per-device tokens.** Every request carries `Authorization: Bearer <token>`. Tokens are
  created by pairing, stored hashed (SHA-256) on the hub, and can be revoked per device.
- **Pairing**: on the NAS run `docker exec whisper-hub hub pair "<device name>"`. It prints a
  one-time pairing code (valid 10 min) and a `whisperhub://` link / QR code containing
  `host`, `port`, `fingerprint`, `code`. The client calls `POST /v1/pair` with the code and
  receives its long-lived token.

## Data layout (identical on all machines)

`/data` (bind mount `/mnt/storage/whisper`) uses exactly the library format of the Mac/GNOME
apps, so files can be copied 1:1:

```
recordings/<base>.<ext>   audio (.m4a/.opus/.caf) + .meta.json .txt .segments.jsonl
                          .progress.json .notes.json .chapters.json .speakers.json
                          .tasks.json .chat.json
inbox/<id>.json (+ image) pasted mails / to-do lists
tasks.json                own tasks
assistant.json            assistant history
hub/                      hub.db (SQLite: devices, jobs, revisions), cert.pem, key.pem
```

`<base>` = `YYYYMMDD-HHMMSS_<SafeTitle>` (local time of the recording start).

## Revisions and sync

Every write bumps a global, monotonically increasing integer `rev`. Each file has the `rev`
of its last change and a SHA-256. Clients keep the highest `rev` they have seen and ask for
everything newer. Writes use optimistic locking: `PUT` with `If-Match: <rev>`; a stale rev
returns `409` with the current version, the client merges and retries.

## Endpoints (JSON over HTTPS, base path `/v1`)

| Method & path | Purpose |
|---|---|
| `GET /health` | `{"ok":true,"version","rev","workers":[...]}` – no auth needed except TLS |
| `POST /pair` `{"code","device","platform"}` | → `{"token","device_id"}` |
| `GET /changes?since=<rev>&wait=<s>` | long-poll (≤ 30 s). → `{"rev","files":[{"path","rev","sha256","size","deleted"}]}` |
| `GET /files/<path>` | download any file under `/data` (Range supported for audio) |
| `PUT /files/<path>` | upload/replace a file (`If-Match` optional), body = raw bytes |
| `DELETE /files/<path>` | delete a file |
| `POST /recordings` | create a recording: multipart `meta` (meta.json) + `audio`. The hub picks `<base>`, writes both, enqueues `transcribe`. → `{"base","rev","job_id"}`. Supports `Upload-Offset` resume via `PATCH /uploads/<id>` for large files |
| `DELETE /recordings/<base>` | delete every file of a recording |
| `POST /jobs/claim` `{"worker","kinds":["transcribe","post"],"speed":<x realtime>}` | → `204` or a job `{"id","kind","base","params","lease_s":600}` |
| `POST /jobs/<id>/progress` `{"percent","status"}` | extends the lease, mirrors into `.progress.json` |
| `POST /jobs/enqueue` `{"kind","base","params"}` | queue a job (`transcribe`, `post`, `ask`) → `{"job_id"}` |
| `GET /jobs/<id>` | job status `{"id","kind","base","status","worker","error","params"}` (`queued`/`claimed`/`done`/`failed`/`cancelled`) |
| `GET /jobs` | open jobs + jobs of the last 24 h |
| `POST /jobs/<id>/done` `{"post_done":bool}` | result files were already `PUT`; marks done. After `transcribe` the hub queues `post` unless `post_done` is true (the worker already ran the post steps) |
| `POST /jobs/<id>/fail` `{"error"}` | job goes back to the queue (max 3 attempts) |

### Jobs

- `transcribe` – Whisper over the audio; result files `.txt`, `.segments.jsonl`, `.progress.json`.
- `ask` – a question about one recording. `params = {"question": "...", "title": "<chip label or ''>"}`.
  The worker answers like the recording's AI bar and appends `{"q","a","title","at"}` to
  `recordings/<base>.chat.json` (PUT), then `done`. Clients see the answer through `/changes`.
- Global jobs (`base` = `""`), answered by a laptop worker with an LLM; when `done`,
  `GET /jobs/<id>` returns `result`:
  - `assistant` – `params {"question"}` → `result {"entry": {q,a,sources,at}}`; also appended to `assistant.json`.
  - `inbox` – `params {"text","image"}` (`image` = `inbox/uploads/<uuid>.png` uploaded first, or `""`)
    → `result {"id","title","mine","updated","summary","list"}`; writes `inbox/<id>.json`.
  - `task_ask` – `params {"task": "rec:<base>#<i>" | "inbox:<id>#<i>" | "manual#<i>", "question", "title"}`
    → `result {"answer"}`; the Q&A is appended to that task's `chat` array.
  - `forget_fact` – `params {"id"}`; `memory_learn` – `params {}`. The Mac publishes the facts as
    `memory/facts.json` = `[{"id","subject","text","updated"}]` (read-only for other clients).
- `post` – everything after transcription: speakers, organize (kind/title/folder), chapters,
  auto-note, tasks for meetings, memory. Needs an LLM, so only clients with Claude CLI or
  Ollama claim it.

**Scheduling.** A job is offered to workers in this order: the fastest online laptop worker
(highest `speed` with a heartbeat in the last 60 s). If no laptop worker claims a
`transcribe` job within `HUB_FALLBACK_AFTER` (default 15 min), the hub's own worker takes it
(faster-whisper `large-v3-turbo`, int8, CPU; OpenVINO on the Intel iGPU when available).
The hub never runs `post` itself unless `HUB_LLM_URL` points at an Ollama on the LAN.

## Clients

- **macOS app** – settings page *Heimserver*: pair, toggle "Bibliothek auf dem Heimserver",
  toggle "Als Rechner helfen". Local recordings are uploaded; the library view merges hub
  recordings; the worker claims jobs while the app runs.
- **GNOME/Linux app** – same, in Python (`dictation/hub.py`).
- **iPhone app** – records (AAC, 16 kHz mono, 32 kbit/s), keeps a local queue, uploads via
  `POST /recordings` whenever the hub is reachable (home Wi-Fi or the WireGuard VPN), shows
  the library, transcript, summary, chapters, tasks, and can ask questions about a
  recording through the hub (`post` worker answers).
