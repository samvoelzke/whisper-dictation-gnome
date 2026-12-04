"""Shared core for Whisper Dictation.

Single source of truth for everything the daemon, the long-form recorder and
the GTK settings app all need: config schema + robust load/save, hotkey
specs, model tables, the Ollama chat client and the OpenVINO pipeline loader.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any


def _env_dir(var: str, default: Path) -> Path:
    """Directory from an environment override (tests, a second profile),
    else the XDG default. Unset/empty variables keep the normal paths."""
    value = os.environ.get(var, "").strip()
    return Path(value).expanduser() if value else default


CONFIG_DIR = _env_dir("WHISPER_DICTATION_CONFIG_DIR", Path.home() / ".config" / "whisper-dictation")
CONFIG_FILE = CONFIG_DIR / "config.json"
CACHE_DIR = _env_dir("WHISPER_DICTATION_CACHE_DIR", Path.home() / ".cache" / "whisper-dictation")
# Append-only history of dictations (JSON lines), read by the GUI "Verlauf" tab.
HISTORY_FILE = CACHE_DIR / "history.jsonl"
# Library root: recordings/, inbox/, tasks.json, assistant.json (same layout
# as the Whisper Hub on the NAS, so files mirror 1:1).
DATA_DIR = _env_dir("WHISPER_DICTATION_DATA_DIR",
                    Path.home() / ".local" / "share" / "whisper-dictation")
RECORDINGS_DIR = DATA_DIR / "recordings"
LOG_FILE = CACHE_DIR / "daemon.log"


def _ipc_socket_path() -> Path:
    """Unix socket for GUI <-> daemon IPC.

    XDG_RUNTIME_DIR is per-user and 0700. Without it, fall back to a private
    per-uid directory instead of world-writable /tmp directly, so no other
    local user can pre-create/hijack the socket path.
    """
    run_dir = os.environ.get("XDG_RUNTIME_DIR")
    if run_dir:
        return Path(run_dir) / "whisper-dictation.sock"
    fallback = Path(tempfile.gettempdir()) / f"whisper-dictation-{os.getuid()}"
    fallback.mkdir(mode=0o700, exist_ok=True)
    try:
        fallback.chmod(0o700)
    except OSError:
        pass
    return fallback / "whisper-dictation.sock"


IPC_SOCKET = _ipc_socket_path()

DEFAULT_CONFIG: dict[str, Any] = {
    "double_tap_key": "ctrl_r",
    # "double_tap": double-tap to start/stop. "push_to_talk": hold to record.
    "hotkey_mode": "double_tap",
    "double_tap_window_ms": 400,
    "language": "de",
    "model": "turbo",
    # "auto": openvino when available, else faster-whisper.
    "backend": "auto",
    # OpenVINO device: AUTO prefers GPU > NPU > CPU (GPU is fastest + reliable
    # for dictation; NPU is opt-in via "NPU" and falls back to GPU if it can't
    # compile the Whisper graph).
    "ov_device": "AUTO",
    "beam_size": 5,
    # VAD trims silence before transcription: fewer hallucinations + less compute.
    "vad_filter": True,
    # Comma-separated domain words to bias recognition (names, jargon).
    "hotwords": "",
    # Audible feedback on record start / text inserted (no tray on GNOME).
    "sound_cue": True,
    # Replace spoken formatting commands ("neue Zeile" -> newline). Off by default.
    "voice_commands": False,
    # Save & restore the clipboard around paste so dictation doesn't clobber it.
    # Skipped automatically while a clipboard manager (Vicinae, ...) is running.
    "restore_clipboard": True,
    # Keep a history of dictations (for the GUI "Verlauf" tab).
    "save_history": True,
    "paste_mode": "auto",
    "record_device": "default",
    "max_record_seconds": 180,
    "initial_prompt": (
        "Diktat auf Deutsch, teils mit englischen Fachbegriffen wie Pull Request, "
        "Deployment, Bug, Backend, Repository, Meeting."
    ),
    "ollama_postprocess": False,
    # Which AI answers all text features (cleanup, notes, tasks, titles):
    # "ollama" = local model, "claude" = Claude via the logged-in Claude CLI
    # (your Claude subscription, no API key). claude_model: haiku|sonnet|opus.
    "llm_provider": "ollama",
    "claude_model": "sonnet",
    # Who the AI works for: name in prompts (empty = first name of the system
    # account) and an optional short self-description.
    "user_name": "",
    "user_about": "",
    "ollama_model": "qwen2.5:7b",
    "ollama_host": "http://localhost:11434",
    # Optional override for the built-in cleanup system prompt ("" = default).
    "ollama_system_prompt": "",
    # Let thinking-capable Ollama models think before answering (slower).
    "ollama_thinking": False,
    # How long Ollama keeps the model in RAM after a request ("0" = unload
    # immediately, costs a few seconds reload on the next request; the model
    # is ~5 GB resident while warm).
    "ollama_keep_alive": "10m",
    # Double-tap this key to toggle Ollama cleanup on/off ("" = disabled).
    # Must differ from double_tap_key. Same value set as double_tap_key.
    "llm_toggle_key": "",
    # Command mode: double-tap this key, speak an instruction, and the AI
    # rewrites the currently selected text in place ("" = disabled).
    "command_key": "",
    # Long-form recorder (lectures/calls) — separate from live dictation.
    # Default audio source: "both" (mic + system) | "system" | "mic".
    "recorder_source": "both",
    # Whisper model for recordings (large-v3 = most accurate, slower).
    "recorder_model": "large-v3",
    # Transcription chunk length in seconds (crash-safe partial saves).
    "recorder_chunk_seconds": 300,
    # Recorder language ("" = fall back to the global `language`).
    "recorder_language": "",
    # Preferred capture devices for the recorder ("" = system default).
    "recorder_mic_device": "",
    "recorder_monitor_device": "",
    # GUI live audio visualization: "waves" | "bar" | "none".
    "audio_visualizer": "waves",
    # Opus bitrate; 32k mono is plenty for speech and tiny for hour-long files.
    "recorder_bitrate": "32k",
    # When on, stopping a recording auto-runs transcription (+ summary if a
    # focus prompt is set in the GUI).
    "recorder_auto_process": False,
    # After transcription, let Ollama suggest a short title when the
    # recording still has the default one.
    "recorder_auto_title": True,
    # After transcription, let Ollama detect topic chapters (clickable
    # jump marks under the player). Only for recordings >= 2 min.
    "recorder_auto_chapters": True,
    # After transcription, run speaker diarization automatically (no-op
    # unless speaker_enabled is on and the models are present).
    "recorder_auto_speakers": True,
    # After transcription, classify the recording (Meeting/Vorlesung/Memo)
    # and auto-create the fitting note (Protokoll/Lernnotizen/Zusammenfassung).
    "recorder_auto_note": True,
    # Obsidian vault folder for exporting transcripts/notes ("" = ask once).
    "obsidian_vault": "",
    # Per-app dictation modes: auto-pick the mode by focused app (needs the
    # 'Focused Window D-Bus' GNOME extension). {"wm_class_substring": mode}.
    "per_app_enabled": False,
    "per_app_modes": {},
    # Offer to learn recurring word corrections from Werkbank edits.
    "learn_corrections": True,
    # Speaker recognition: learn the user's voice from dictations, then label
    # "Ich" vs other speakers in recordings. Opt-in (needs the embedder model).
    "speaker_enabled": False,
    # Enroll the user's voice automatically from dictation audio.
    "speaker_autolearn": True,
    # Personal dictionary: names/jargon (list of strings). Biases recognition
    # via hotwords + initial prompt so custom terms are spelled correctly.
    "dictionary": [],
    # Hard post-transcription corrections: {"wrong": "right"} (whole words,
    # case-insensitive). For terms Whisper keeps getting wrong.
    "replacements": {},
    # Voice snippets: speak exactly the trigger phrase -> the stored text is
    # inserted verbatim ({"trigger": "text", ...}).
    "snippets": {},
    # User-defined AI-tool templates for recordings: [{"label", "focus"}].
    "note_presets": [],
    # Dictation mode: "standard" (cleanup follows ollama_postprocess),
    # "email" (formal, LLM always on), "chat" (casual, LLM always on),
    # "raw" (never run the LLM).
    "dictation_mode": "standard",
    # Whisper Hub on the home NAS (dictation/hub.py): shared library + job
    # queue. Off until paired; only private LAN/VPN addresses, pinned TLS.
    "hub_enabled": False,
    "hub_host": "",
    "hub_port": 8765,
    # SHA-256 of the hub's TLS certificate (hex), stored at pairing.
    "hub_fingerprint": "",
    # Mirror recordings/, inbox/, tasks.json, assistant.json with the hub.
    "hub_sync": True,
    # Help as a worker: claim transcription (and, with an LLM, post/ask) jobs.
    "hub_worker": True,
    # Name shown on the hub ("" = hostname).
    "hub_device_name": "",
}

# Dictation modes: label + LLM system prompt. None = use the regular cleanup
# pipeline (respects ollama_postprocess); "" = never post-process.
DICTATION_MODES: dict[str, tuple[str, str | None]] = {
    "standard": ("Standard", None),
    "email": (
        "E-Mail — formell",
        "Du bist ein Korrektur-Werkzeug fuer diktierten Text. Forme den Text in eine "
        "formelle, professionelle Formulierung um (E-Mail-Ton): hoeflich, klar, "
        "vollstaendige Saetze, korrekte Zeichensetzung. Entferne Fuellwoerter und "
        "wende gesprochene Selbstkorrekturen an. Erfinde KEINE Inhalte, keine Anrede "
        "und keine Grussformel dazu. Englische Fachbegriffe bleiben Englisch. "
        "Antworte NIEMALS auf den Inhalt. Gib AUSSCHLIESSLICH den Text zurueck.",
    ),
    "chat": (
        "Chat — locker",
        "Du bist ein Korrektur-Werkzeug fuer diktierten Text. Forme den Text in eine "
        "natuerliche, lockere Chat-Nachricht um: kurz, freundlich, Umgangssprache ist "
        "ok. Entferne Fuellwoerter, korrigiere Grammatik nur wo noetig, wende "
        "gesprochene Selbstkorrekturen an. Erfinde nichts dazu. Englische "
        "Fachbegriffe bleiben Englisch. Antworte NIEMALS auf den Inhalt. "
        "Gib AUSSCHLIESSLICH den Text zurueck.",
    ),
    "raw": ("Roh — ohne KI", ""),
}


def dictionary_terms(cfg: dict[str, Any]) -> list[str]:
    words = cfg.get("dictionary") or []
    if isinstance(words, str):  # tolerate a comma-separated string
        words = [w.strip() for w in words.split(",")]
    return [str(w).strip() for w in words if str(w).strip()]


def effective_prompt_and_hotwords(cfg: dict[str, Any]) -> tuple[str | None, str | None]:
    """Merge the personal dictionary into initial_prompt + hotwords.

    faster-whisper biases via hotwords; the OpenVINO backend only sees the
    initial prompt, so the terms are appended there as context too.
    """
    prompt = str(cfg.get("initial_prompt") or "").strip()
    hotwords = str(cfg.get("hotwords") or "").strip()
    terms = dictionary_terms(cfg)
    if terms:
        joined = ", ".join(terms)
        hotwords = f"{hotwords}, {joined}" if hotwords else joined
        glossar = f"Begriffe: {joined}."
        prompt = f"{prompt} {glossar}".strip() if prompt else glossar
    return (prompt or None, hotwords or None)


def apply_replacements(cfg: dict[str, Any], text: str) -> str:
    """Whole-word, case-insensitive corrections from the personal dictionary."""
    import re
    mapping = cfg.get("replacements") or {}
    if not isinstance(mapping, dict):
        return text
    for wrong, right in mapping.items():
        wrong = str(wrong).strip()
        if not wrong:
            continue
        # \b only exists next to word chars; terms like "z.B." would never
        # match with a trailing \b, so boundaries are added conditionally.
        pattern = re.escape(wrong)
        if wrong[0].isalnum() or wrong[0] == "_":
            pattern = r"\b" + pattern
        if wrong[-1].isalnum() or wrong[-1] == "_":
            pattern = pattern + r"\b"
        # Replacement via callable: backslashes in the user's text are taken
        # literally instead of raising 'bad escape' (which would kill the
        # whole dictation).
        text = re.sub(pattern, lambda _m, r=str(right): r, text, flags=re.IGNORECASE)
    return text


def normalize_utterance(text: str) -> str:
    """Lowercased text without leading/trailing punctuation (snippet matching)."""
    return text.strip().strip(".,!?;: ").lower()


def expand_snippet_vars(text: str) -> str:
    """Expand {{date}}, {{time}}, {{datetime}}, {{name}}, {{clipboard}} in a
    snippet expansion. Unknown placeholders are left untouched."""
    import datetime as _dt

    def var(match: "re.Match") -> str:
        key = match.group(1).strip().lower()
        now = _dt.datetime.now()
        if key == "date":
            return now.strftime("%d.%m.%Y")
        if key == "time":
            return now.strftime("%H:%M")
        if key == "datetime":
            return now.strftime("%d.%m.%Y %H:%M")
        if key == "name":
            import os as _os
            return _os.environ.get("USER", "")
        if key == "clipboard":
            try:
                return subprocess.run(["wl-paste", "-n"], capture_output=True,
                                      timeout=2).stdout.decode("utf-8", "replace")
            except Exception:
                return ""
        return match.group(0)  # leave unknown placeholders as-is

    return re.sub(r"\{\{\s*([a-zA-Z_]+)\s*\}\}", var, text)


def learn_corrections(original: str, edited: str, max_pairs: int = 5) -> dict[str, str]:
    """Mine single-word substitutions from an original dictation vs. the
    user's edited version → replacement suggestions {wrong: right}.

    Only 1:1 word swaps of alphabetic tokens are kept (not insertions,
    deletions or punctuation churn), so it captures 'Fita→Vita' style
    recognition fixes without noise. Pure — unit-testable.
    """
    import difflib
    tok = re.compile(r"\w+", re.UNICODE)
    a = tok.findall(original)
    b = tok.findall(edited)
    pairs: dict[str, str] = {}
    sm = difflib.SequenceMatcher(a=a, b=b, autojunk=False)
    for op, i1, i2, j1, j2 in sm.get_opcodes():
        if op == "replace" and (i2 - i1) == (j2 - j1):
            for wrong, right in zip(a[i1:i2], b[j1:j2]):
                if (wrong.lower() != right.lower()
                        and wrong.isalpha() and right.isalpha()
                        and len(wrong) >= 3 and len(right) >= 3):
                    pairs[wrong] = right
                    if len(pairs) >= max_pairs:
                        return pairs
    return pairs


def match_snippet(cfg: dict[str, Any], text: str) -> str | None:
    """If the whole utterance equals a snippet trigger, return its expansion
    with variables ({{date}}, {{clipboard}}, …) resolved."""
    snippets = cfg.get("snippets") or {}
    if not isinstance(snippets, dict):
        return None
    spoken = normalize_utterance(text)
    if not spoken:
        return None
    for trigger, expansion in snippets.items():
        if normalize_utterance(str(trigger)) == spoken:
            return expand_snippet_vars(str(expansion))
    return None


def load_config() -> dict[str, Any]:
    """Read config.json over the defaults; never raises on a broken file.

    A corrupt file (e.g. crash mid-write before atomic saves existed) is moved
    aside as config.json.broken and replaced with defaults, so the daemon
    always comes up.
    """
    CONFIG_DIR.mkdir(parents=True, exist_ok=True)
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    config = dict(DEFAULT_CONFIG)

    if not CONFIG_FILE.exists():
        save_config(config)
        return config

    try:
        loaded = json.loads(CONFIG_FILE.read_text(encoding="utf-8"))
        if not isinstance(loaded, dict):
            raise ValueError("config.json is not a JSON object")
    except (ValueError, OSError) as exc:
        broken = CONFIG_FILE.with_name("config.json.broken")
        try:
            CONFIG_FILE.replace(broken)
        except OSError:
            pass
        print(
            f"[whisper-dictation] config.json unlesbar ({exc}); "
            f"Standardwerte aktiv, Original gesichert als {broken.name}",
            file=sys.stderr, flush=True,
        )
        save_config(config)
        return config

    config.update(loaded)
    return config


def atomic_write(path: Path, text: str) -> None:
    """Crash-safe write: a temp file in the same dir + os.replace (atomic on
    POSIX). A crash or full disk can never leave a half-written target."""
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=str(path.parent), prefix=f".{path.name}.", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(text)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def save_config(config: dict[str, Any]) -> None:
    """Atomic write (tmp + rename): a crash can never corrupt config.json."""
    atomic_write(CONFIG_FILE, json.dumps(config, indent=2, ensure_ascii=False) + "\n")


# ── History (shared, append-only + atomic, cross-process safe) ───────────────

def append_history(text: str, raw: str | None = None, limit: int = 500) -> None:
    """Append one dictation to history.jsonl under an flock, trimming to
    `limit` lines atomically. Daemon and GUI both touch this file, so the
    lock + atomic rewrite prevent interleaved-write corruption."""
    import fcntl
    if not text.strip():
        return
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    entry: dict[str, Any] = {"ts": time.time(), "text": text}
    if raw and raw.strip() and raw.strip() != text.strip():
        entry["raw"] = raw
    lock = CACHE_DIR / "history.lock"
    with open(lock, "w") as lf:
        fcntl.flock(lf, fcntl.LOCK_EX)
        try:
            lines = []
            if HISTORY_FILE.exists():
                lines = HISTORY_FILE.read_text(encoding="utf-8").splitlines()
            lines.append(json.dumps(entry, ensure_ascii=False))
            if len(lines) > limit:
                lines = lines[-limit:]
            atomic_write(HISTORY_FILE, "\n".join(lines) + "\n")
        finally:
            fcntl.flock(lf, fcntl.LOCK_UN)


def rewrite_history(lines: list[str]) -> None:
    """Replace history.jsonl atomically under the same lock (GUI delete/clear)."""
    import fcntl
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    lock = CACHE_DIR / "history.lock"
    with open(lock, "w") as lf:
        fcntl.flock(lf, fcntl.LOCK_EX)
        try:
            atomic_write(HISTORY_FILE, ("\n".join(lines) + "\n") if lines else "")
        finally:
            fcntl.flock(lf, fcntl.LOCK_UN)


# ── Hotkeys ──────────────────────────────────────────────────────────────────

# Hotkey spec per logical name: (label, evdev_ecode_name)
HOTKEY_SPECS: dict[str, tuple[str, str]] = {
    "ctrl_r": ("Right Ctrl", "KEY_RIGHTCTRL"),
    "ctrl_l": ("Left Ctrl", "KEY_LEFTCTRL"),
    "alt_r": ("Right Alt", "KEY_RIGHTALT"),
    "alt_l": ("Left Alt", "KEY_LEFTALT"),
    "f8": ("F8", "KEY_F8"),
    "f9": ("F9", "KEY_F9"),
    "f10": ("F10", "KEY_F10"),
    "pause": ("Pause", "KEY_PAUSE"),
}


def key_label(value: str) -> str:
    """Human label for a stored key (logical name / KEY_xxx / 'code:N[:label]')."""
    v = str(value or "")
    if not v:
        return ""
    if v.startswith("code:"):
        parts = v.split(":", 2)
        return parts[2] if len(parts) > 2 and parts[2] else f"Taste {parts[1] if len(parts) > 1 else '?'}"
    if v.lower() in HOTKEY_SPECS:
        return HOTKEY_SPECS[v.lower()][0]
    if v.startswith("KEY_"):
        return v[4:]
    return v


def evdev_code_for(value: str, ecodes: Any) -> int | None:
    """Map a stored key to its evdev code. Supports logical names from
    HOTKEY_SPECS, raw 'KEY_xxx' ecode names, and 'code:N[:label]' (captured)."""
    v = str(value or "")
    if not v:
        return None
    if v.startswith("code:"):
        try:
            return int(v.split(":")[1])
        except (IndexError, ValueError):
            return None
    if v.lower() in HOTKEY_SPECS:
        return getattr(ecodes, HOTKEY_SPECS[v.lower()][1], None)
    if v.startswith("KEY_"):
        return getattr(ecodes, v, None)
    return None


# ── Model tables ─────────────────────────────────────────────────────────────

# faster-whisper model id mapping (openai short names -> CTranslate2 ids).
FASTER_MODEL_MAP = {
    "turbo": "large-v3-turbo",
}

# Official, openvino-genai-2026-compatible pre-converted Whisper models.
# (Community exports often lack the `beam_idx` input and fail to load.)
# Only models listed here can use the OpenVINO backend; others fall back to
# faster-whisper. No torch/optimum needed at runtime.
OV_MODEL_REPOS = {
    "turbo": "OpenVINO/whisper-large-v3-turbo-fp16-ov",
    "large-v3-turbo": "OpenVINO/whisper-large-v3-turbo-fp16-ov",
    "large-v3": "OpenVINO/whisper-large-v3-int8-ov",
    "distil-large-v3": "OpenVINO/distil-whisper-large-v3-int8-ov",
}


def cuda_available() -> bool:
    try:
        import torch
        return bool(torch.cuda.is_available())
    except Exception:
        try:
            import ctranslate2
            return ctranslate2.get_cuda_device_count() > 0
        except Exception:
            return False


def load_ov_pipeline(cfg: dict[str, Any], model_name: str, tag: str,
                     notify: Any = None) -> tuple[Any, str]:
    """Load an openvino_genai WhisperPipeline, trying devices in order.

    AUTO prefers the iGPU: it is the fastest for dictation and compiles
    reliably. The NPU is more power efficient but its compiler may reject the
    Whisper graph on some drivers, so we fall back to GPU/CPU rather than to
    slow CPU whisper. Returns (pipeline, device); raises if none works.
    """
    import openvino as ov
    import openvino_genai as ov_genai
    from huggingface_hub import snapshot_download

    repo = OV_MODEL_REPOS[model_name]
    model_dir = snapshot_download(
        repo, local_dir=str(CACHE_DIR / "ov-models" / repo.replace("/", "__")),
    )

    available = ov.Core().available_devices
    want = str(cfg.get("ov_device", "AUTO")).upper()
    order = [want] if want != "AUTO" else []
    for d in ("GPU", "NPU", "CPU"):
        if d not in order:
            order.append(d)
    order = [d for d in order if d in available]

    last_err: Exception | None = None
    for device in order:
        kwargs: dict[str, Any] = {"STATIC_PIPELINE": True} if device == "NPU" else {}
        try:
            print(f"[{tag}] OpenVINO try device={device} model={repo}", flush=True)
            if notify is not None:
                notify("Lade Modell", f"OpenVINO {device}: {model_name}")
            pipe = ov_genai.WhisperPipeline(model_dir, device, **kwargs)
            print(f"[{tag}] OpenVINO using device={device}", flush=True)
            return pipe, device
        except Exception as exc:
            last_err = exc
            print(f"[{tag}] OpenVINO device={device} failed: {str(exc)[:160]}",
                  file=sys.stderr, flush=True)
    raise RuntimeError(f"No usable OpenVINO device (tried {order}): {last_err}")


# ── Ollama ───────────────────────────────────────────────────────────────────

def ollama_chat(cfg: dict[str, Any], messages: list[dict[str, str]], *,
                temperature: float = 0.3, timeout: int = 300,
                think: bool = False, json_schema: dict | None = None) -> str:
    """One chat call against the configured Ollama server; strips <think> tags."""
    import re
    import urllib.request

    host = str(cfg.get("ollama_host", "http://localhost:11434")).rstrip("/")
    model = str(cfg.get("ollama_model", "qwen2.5:7b"))
    payload = {
        "model": model,
        "messages": messages,
        "stream": False,
        "think": think,
        "keep_alive": str(cfg.get("ollama_keep_alive", "10m")),
        "options": {"temperature": temperature,
                    "num_ctx": ollama_context_size(messages)},
    }
    if json_schema is not None:
        payload["format"] = json_schema   # structured output (Ollama ≥ 0.5)
    req = urllib.request.Request(
        f"{host}/api/chat",
        data=json.dumps(payload).encode(),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        parsed = json.loads(resp.read())
    raw = str(parsed.get("message", {}).get("content", ""))
    return re.sub(r"<think>.*?</think>", "", raw, flags=re.DOTALL).strip()


# ── Claude via the Claude CLI (subscription login, no API key) ───────────────
# Same approach as aktenpilot: `claude -p` headless, JSON envelope, one turn,
# no tools, no session files. The prompt goes in on stdin, so long
# transcripts never hit the 128 KB per-argument limit.

CLAUDE_MODELS = {
    "haiku": "Haiku · schnell",
    "sonnet": "Sonnet · ausgewogen",
    "opus": "Opus · beste Qualität",
}


def claude_cli_path() -> str | None:
    import shutil
    found = shutil.which("claude")
    if found:
        return found
    home = Path.home()
    for cand in (home / ".local/bin/claude", home / ".claude/local/claude",
                 home / ".npm-global/bin/claude", home / ".bun/bin/claude",
                 home / ".volta/bin/claude", home / ".asdf/shims/claude"):
        if cand.exists() and os.access(cand, os.X_OK):
            return str(cand)
    return None


def claude_status(timeout: int = 10) -> tuple[bool, str]:
    """(usable, human message) — CLI present and answering."""
    path = claude_cli_path()
    if path is None:
        return False, "Claude-CLI nicht gefunden (installieren und einmal „claude“ starten zum Anmelden)"
    try:
        out = subprocess.run([path, "--version"], capture_output=True, text=True,
                             timeout=timeout, check=False)
    except Exception as exc:  # noqa: BLE001
        return False, f"Claude-CLI startet nicht: {exc}"
    if out.returncode != 0:
        return False, (out.stderr or out.stdout).strip()[:160] or "Claude-CLI meldet einen Fehler"
    return True, f"Claude-CLI {out.stdout.strip()}"


def claude_chat(cfg: dict[str, Any], system: str, user: str, *, timeout: int = 300,
                json_schema: dict | None = None, files: list | None = None):
    """One headless Claude call. Returns the text, or the parsed object
    when json_schema is given. `files` (e.g. a pasted screenshot) are made
    readable for Claude's Read tool; only their folder is shared."""
    path = claude_cli_path()
    if path is None:
        raise RuntimeError("Claude-CLI nicht gefunden. Installieren und einmal "
                           "„claude“ im Terminal starten, um dich mit deinem Abo anzumelden.")
    model = str(cfg.get("claude_model", "sonnet"))
    turns = "4" if files else "1"
    base = [path, "-p", "--output-format", "json", "--permission-mode", "dontAsk",
            "--model", model, "--max-turns", turns, "--no-session-persistence"]
    cwd = None
    if files:
        folders = sorted({str(Path(f).resolve().parent) for f in files})
        cwd = folders[0]
        base += ["--allowedTools", "Read"]
        for folder in folders:
            base += ["--add-dir", folder]
        user = ("Lies zuerst diese Datei(en) mit dem Read-Werkzeug: "
                + ", ".join(str(Path(f).resolve()) for f in files) + "\n\n" + user)
    if system:
        base += ["--append-system-prompt", system]
    if json_schema is not None:
        base += ["--json-schema", json.dumps(json_schema)]

    def run(extra: list[str]):
        return subprocess.run(base + extra, input=user, capture_output=True, text=True,
                              timeout=timeout, check=False, cwd=cwd)
    out = run(["--safe-mode"])
    if out.returncode != 0 and "safe-mode" in (out.stderr or ""):
        out = run([])  # older CLI without --safe-mode
    if claude_login_expired((out.stdout or "") + (out.stderr or "")):
        raise RuntimeError(CLAUDE_LOGIN_EXPIRED)
    if out.returncode != 0:
        raise RuntimeError(f"Claude-CLI Fehler {out.returncode}: "
                           f"{(out.stderr or out.stdout).strip()[:300]}")
    env = json.loads(out.stdout or "{}")
    if env.get("is_error"):
        raise RuntimeError(f"Claude meldet einen Fehler: {str(env.get('result', ''))[:300]}")
    if json_schema is not None:
        data = env.get("structured_output")
        if data is None:  # fall back to parsing the text answer
            data = parse_json_answer(str(env.get("result", "")))
        return data
    return str(env.get("result", "")).strip()


# ── persona: the user's name in every prompt ────────────────────────────────

def persona_name(cfg: dict[str, Any] | None = None) -> str:
    """'user_name' from the config, else the first name of the system account,
    else 'der Nutzer'."""
    cfg = cfg if cfg is not None else load_config()
    name = str(cfg.get("user_name") or "").strip()
    if not name:
        try:
            import pwd
            gecos = pwd.getpwuid(os.getuid()).pw_gecos.split(",")[0].strip()
            name = gecos.split()[0] if gecos else ""
        except (KeyError, ImportError, IndexError):
            name = ""
    return name or "der Nutzer"


def persona_genitive(name: str) -> str:
    """German genitive: 'Sams', but 'Max'' for names ending in s/x/z/ß."""
    if name == "der Nutzer":
        return "des Nutzers"
    return name + "'" if name.endswith(("s", "x", "z", "ß")) else name + "s"


def persona_about(cfg: dict[str, Any] | None = None) -> str:
    """Optional self-description, ending in '. ' when set."""
    cfg = cfg if cfg is not None else load_config()
    about = str(cfg.get("user_about") or "").strip()
    if not about:
        return ""
    return about + (" " if about.endswith((".", "!", "?")) else ". ")


def persona_fill(template: str, cfg: dict[str, Any] | None = None) -> str:
    """Fill {N} (name), {G} (genitive) and {ABOUT} in a prompt template."""
    cfg = cfg if cfg is not None else load_config()
    name = persona_name(cfg)
    return (template.replace("{G}", persona_genitive(name)).replace("{N}", name)
            .replace("{ABOUT}", persona_about(cfg)))


CLAUDE_LOGIN_EXPIRED = ("Claude-Anmeldung abgelaufen. Starte einmal „claude“ im Terminal "
                        "und melde dich mit /login neu an.")


def claude_login_expired(output: str) -> bool:
    """The CLI's answer when the subscription login (OAuth token) is gone."""
    return ("authentication_error" in output or '"api_error_status":401' in output
            or "OAuth access token has expired" in output)


def ollama_context_size(messages: list[dict[str, str]]) -> int:
    """Ollama's default context (4096 tokens) silently truncates long
    transcripts: size it to the prompt (≈ chars/3 + 1500, powers of two,
    4096 … 32768)."""
    tokens = sum(len(str(m.get("content", ""))) for m in messages) // 3 + 1500
    size = 4096
    while size < tokens and size < 32768:
        size *= 2
    return size


def parse_json_answer(text: str):
    """First JSON object/array in a model answer (tolerates ```json fences)."""
    import re
    m = re.search(r"(\{.*\}|\[.*\])", text, re.DOTALL)
    if not m:
        raise ValueError("Keine JSON-Antwort erhalten")
    return json.loads(m.group(1))


def _messages_to_prompt(messages: list[dict[str, str]]) -> tuple[str, str]:
    """Chat messages -> (system, user) for single-turn providers. Few-shot
    pairs are kept as labelled examples in front of the real input."""
    system = "\n\n".join(m["content"] for m in messages if m.get("role") == "system")
    rest = [m for m in messages if m.get("role") != "system"]
    if len(rest) == 1:
        return system, rest[0]["content"]
    parts = []
    for m in rest[:-1]:
        tag = "Beispiel-Eingabe" if m.get("role") == "user" else "Beispiel-Ausgabe"
        parts.append(f"<{tag}>\n{m['content']}\n</{tag}>")
    parts.append(f"<Eingabe>\n{rest[-1]['content']}\n</Eingabe>")
    return system, "\n\n".join(parts)


def llm_chat(cfg: dict[str, Any], messages: list[dict[str, str]], *,
             temperature: float = 0.3, timeout: int = 300, think: bool = False,
             json_schema: dict | None = None, files: list | None = None):
    """Chat with whichever AI the user picked (Settings → KI-Anbieter).
    Images (`files`) only work with Claude; the local model gets text only."""
    if str(cfg.get("llm_provider", "ollama")) == "claude":
        system, user = _messages_to_prompt(messages)
        return claude_chat(cfg, system, user, timeout=timeout, json_schema=json_schema,
                           files=files)
    if files:
        raise RuntimeError("Bilder kann nur Claude lesen. Bitte den Text einfügen "
                           "oder unter Einstellungen → KI-Anbieter Claude wählen.")
    text = ollama_chat(cfg, messages, temperature=temperature, timeout=timeout, think=think,
                       json_schema=json_schema)
    return parse_json_answer(text) if json_schema is not None else text


# ── Clipboard managers ───────────────────────────────────────────────────────

# Clipboard managers with their own history (process names, matched whole).
# Restoring the previous clipboard after a paste would land as the newest
# entry in their history and push the fresh dictation down to slot 2 — so
# the restore is skipped while one of these is running (the previous content
# is preserved in the manager's history anyway).
_CLIPBOARD_MANAGERS = r"vicinae-server|vicinae|copyq|gpaste-daemon|cliphist|clipman|clipse|parcellite"

# (timestamp, result) — whether a manager runs changes ~never within a daemon
# lifetime, so one pgrep per minute is plenty (instead of one per paste).
_clip_mgr_cache: tuple[float, bool] | None = None


# ── Focused window (per-app dictation modes, Wayland) ────────────────────────

# The only portable way to read the focused window's app id on GNOME Wayland
# is a shell extension. We support the common "Focused Window D-Bus" one; if
# it isn't installed, detection returns None and per-app modes stay inactive.
_FOCUSED_WINDOW_UNAVAILABLE = False


def focused_window_class() -> str | None:
    """Best-effort WM_CLASS/app-id of the focused window, or None.

    Uses the 'Focused Window D-Bus' GNOME extension when present. Cached-off:
    once it errors we stop calling gdbus so a missing extension costs nothing.
    """
    global _FOCUSED_WINDOW_UNAVAILABLE
    if _FOCUSED_WINDOW_UNAVAILABLE:
        return None
    try:
        out = subprocess.run(
            ["gdbus", "call", "--session", "--dest", "org.gnome.Shell",
             "--object-path", "/org/gnome/Shell/Extensions/FocusedWindow",
             "--method", "org.gnome.Shell.Extensions.FocusedWindow.Get"],
            capture_output=True, text=True, timeout=2,
        )
    except (FileNotFoundError, subprocess.TimeoutExpired):
        _FOCUSED_WINDOW_UNAVAILABLE = True
        return None
    if out.returncode != 0:
        _FOCUSED_WINDOW_UNAVAILABLE = True
        return None
    # Returns a JSON string wrapped in a GVariant tuple: ('{"wm_class":...}',)
    m = re.search(r'"wm_class"\s*:\s*"([^"]*)"', out.stdout)
    if m:
        return m.group(1)
    m = re.search(r'"wm_class_instance"\s*:\s*"([^"]*)"', out.stdout)
    return m.group(1) if m else None


def per_app_mode(cfg: dict[str, Any]) -> str | None:
    """Dictation mode to force based on the focused app, or None.

    Matching is case-insensitive substring on the WM_CLASS, so 'kitty' or
    'org.gnome.Console' map via a short key like 'console'/'kitty'.
    """
    if not cfg.get("per_app_enabled"):
        return None
    mapping = cfg.get("per_app_modes") or {}
    if not isinstance(mapping, dict) or not mapping:
        return None
    wm = focused_window_class()
    if not wm:
        return None
    wm_l = wm.lower()
    for needle, mode in mapping.items():
        if str(needle).strip().lower() in wm_l and str(mode) in DICTATION_MODES:
            return str(mode)
    return None


# Sensible starter table for the GUI (terminals=raw, mail=email, chat=chat).
DEFAULT_PER_APP_MODES = {
    "console": "raw", "kitty": "raw", "alacritty": "raw", "wezterm": "raw",
    "ptyxis": "raw", "foot": "raw", "code": "raw", "jetbrains": "raw",
    "thunderbird": "email", "geary": "email", "evolution": "email",
    "signal": "chat", "telegram": "chat", "discord": "chat", "element": "chat",
    "slack": "chat",
}


def clipboard_manager_running() -> bool:
    global _clip_mgr_cache
    import time
    now = time.monotonic()
    if _clip_mgr_cache is not None and now - _clip_mgr_cache[0] < 60.0:
        return _clip_mgr_cache[1]
    try:
        running = subprocess.run(
            ["pgrep", "-x", _CLIPBOARD_MANAGERS], capture_output=True,
        ).returncode == 0
    except FileNotFoundError:
        running = False
    _clip_mgr_cache = (now, running)
    return running


# ── Whisper Hub hook ─────────────────────────────────────────────────────────

def trigger_hub_sync(cfg: dict[str, Any] | None = None) -> bool:
    """Start a background library sync with the Whisper Hub (dictation/hub.py)
    after a recording/import/transcription finished. No-op unless the hub is
    paired and sync is on, so the local-only behaviour stays unchanged.
    Never raises: a missing hub must not break recording."""
    try:
        if os.environ.get("WHISPER_HUB_NO_AUTOSYNC"):
            return False  # the hub worker pushes its own results
        cfg = cfg if cfg is not None else load_config()
        if not (cfg.get("hub_enabled") and cfg.get("hub_sync", True) and cfg.get("hub_host")):
            return False
        hub_py = Path(__file__).resolve().parent / "hub.py"
        CACHE_DIR.mkdir(parents=True, exist_ok=True)
        with open(CACHE_DIR / "hub.log", "ab") as log:
            subprocess.Popen(
                [sys.executable or "python3", str(hub_py), "sync", "--quiet"],
                stdin=subprocess.DEVNULL, stdout=log, stderr=log,
                start_new_session=True,
            )
        return True
    except Exception:  # noqa: BLE001 — best effort
        return False
