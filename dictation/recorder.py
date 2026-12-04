#!/usr/bin/env python3
"""Long-form recorder for Whisper Dictation (lectures, calls, meetings).

This is *additive*: the live dictation daemon (daemon.py) is untouched. The
recorder is built for hour-long sessions where losing everything on a crash is
unacceptable, so it works in three robust, separately triggerable phases:

  1. record   - ffmpeg writes Opus to disk *continuously* (crash = keep so far).
                Source: mic, system audio (PipeWire monitor) or both mixed.
  2. transcribe - 5-minute chunks through the existing Whisper backend; the
                partial transcript + progress are saved after *every* chunk,
                so an abort loses at most one chunk and can be resumed.
  3. summarize - Ollama map-reduce over the transcript with a user focus prompt.

The GUI drives these via bin/whisper-recorder.sh. Run with the project venv
python (faster-whisper / openvino-genai live there).
"""
from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time
from datetime import datetime
from pathlib import Path
from typing import TYPE_CHECKING, Any

if TYPE_CHECKING:  # annotations only; numpy itself is imported lazily
    import numpy as np

os.environ.setdefault("HF_HUB_DISABLE_XET", "1")

# numpy is imported *lazily* inside the transcribe path only. That keeps
# lightweight commands — the ones the GUI calls on every tab switch
# (record-status, list, devices) — at ~50 ms startup instead of ~300 ms
# (numpy alone is ~160 ms). common.py is import-cheap (stdlib only).
sys.path.insert(0, str(Path(__file__).resolve().parent))

from common import (CACHE_DIR, RECORDINGS_DIR, llm_chat, load_config, persona_fill,
                    persona_name, trigger_hub_sync)

STATE_FILE = CACHE_DIR / "recorder-state.json"
CHUNK_SECONDS = 300  # 5-minute transcription chunks
SEGMENTS_SUFFIX = ".segments.jsonl"  # raw Whisper segments (absolute times)
SAMPLE_RATE = 16000  # Whisper expects 16 kHz mono


# ── small helpers ────────────────────────────────────────────────────────────

def _notify(summary: str, body: str = "") -> None:
    try:
        subprocess.run(
            ["notify-send", "-a", "Whisper Dictation", "-i",
             "io.voelzke.WhisperDictation", summary, body],
            check=False,
        )
    except FileNotFoundError:
        pass


def _read_json(path: Path, default: Any) -> Any:
    try:
        return json.loads(path.read_text())
    except (FileNotFoundError, json.JSONDecodeError):
        return default


def _write_json(path: Path, data: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(data, indent=2, ensure_ascii=False))
    tmp.replace(path)


def _pactl(*args: str) -> str:
    try:
        out = subprocess.run(["pactl", *args], capture_output=True, text=True, check=True)
        return out.stdout.strip()
    except (FileNotFoundError, subprocess.CalledProcessError):
        return ""


def _default_source() -> str:
    return _pactl("get-default-source")


def _monitor_source() -> str:
    sink = _pactl("get-default-sink")
    return f"{sink}.monitor" if sink else ""


def _list_audio_devices() -> dict[str, Any]:
    """Return {'mics':[...], 'monitors':[...]} with name/description/default,
    parsed from `pactl list sources`. Monitors = system-audio capture points."""
    default_src = _default_source()
    default_mon = _monitor_source()
    mics: list[dict[str, Any]] = []
    monitors: list[dict[str, Any]] = []
    name = desc = ""
    is_monitor = False
    text = _pactl("list", "sources")
    for raw in text.splitlines() + ["Source #__end"]:
        line = raw.strip()
        if line.startswith("Source #") or line.startswith("Sink #"):
            if name:
                entry = {"name": name, "desc": desc or name}
                if is_monitor:
                    entry["default"] = (name == default_mon)
                    monitors.append(entry)
                else:
                    entry["default"] = (name == default_src)
                    mics.append(entry)
            name = desc = ""
            is_monitor = False
        elif line.startswith("Name:"):
            name = line.split("Name:", 1)[1].strip()
            is_monitor = name.endswith(".monitor")
        elif line.startswith("Description:"):
            desc = line.split("Description:", 1)[1].strip()
    return {"mics": mics, "monitors": monitors,
            "default_mic": default_src, "default_monitor": default_mon}


def cmd_devices(_args: argparse.Namespace) -> int:
    print(json.dumps(_list_audio_devices()))
    return 0


def _probe_duration(audio: Path) -> float:
    try:
        out = subprocess.run(
            ["ffprobe", "-v", "quiet", "-show_entries", "format=duration",
             "-of", "csv=p=0", str(audio)],
            capture_output=True, text=True, check=True, timeout=30,
        )
        return float(out.stdout.strip() or 0.0)
    except (FileNotFoundError, subprocess.CalledProcessError, ValueError,
            subprocess.TimeoutExpired):
        return 0.0


def _audio_path(base: str) -> Path:
    """Audio file of a recording. Local recordings are always <base>.opus;
    recordings that came from the Whisper Hub (iPhone, Mac) may be .m4a/.caf,
    named in meta.json "audio". ffmpeg decodes all of them."""
    opus = RECORDINGS_DIR / f"{base}.opus"
    if opus.exists():
        return opus
    name = str(_read_json(RECORDINGS_DIR / f"{base}.meta.json", {}).get("audio") or "")
    if name and "/" not in name and name.startswith(base + "."):
        other = RECORDINGS_DIR / name
        if other.exists():
            return other
    return opus


def _pid_alive(pid: int) -> bool:
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True  # exists but owned by another user
    except OSError:
        return False
    return True


# ── phase 1: recording ───────────────────────────────────────────────────────

def _ffmpeg_input_args(source: str, mic_dev: str = "", monitor_dev: str = "") -> list[str]:
    """Build ffmpeg -f pulse inputs for mic / system / both, honouring explicit
    device names (empty = system default)."""
    mic = mic_dev or _default_source()
    monitor = monitor_dev or _monitor_source()
    if source == "mic":
        if not mic:
            raise RuntimeError("Kein Standard-Mikrofon gefunden (pactl).")
        return ["-f", "pulse", "-i", mic]
    if source == "system":
        if not monitor:
            raise RuntimeError("Keine System-Audio-Quelle (Monitor) gefunden.")
        return ["-f", "pulse", "-i", monitor]
    # both: mix mic + system into one mono track
    if not mic or not monitor:
        raise RuntimeError("Mikrofon oder System-Audio nicht verfuegbar fuer 'both'.")
    # aresample=async keeps the two independent clocks (mic vs. monitor) in sync
    # over long recordings instead of drifting / producing non-monotonic DTS.
    return [
        "-f", "pulse", "-i", mic,
        "-f", "pulse", "-i", monitor,
        "-filter_complex",
        "[0:a]aresample=async=1000[a0];[1:a]aresample=async=1000[a1];"
        "[a0][a1]amix=inputs=2:duration=longest:normalize=0",
    ]


def cmd_record_start(args: argparse.Namespace) -> int:
    state = _read_json(STATE_FILE, {})
    if state.get("pid") and _pid_alive(int(state["pid"])):
        print(json.dumps({"error": "already_recording", "base": state.get("base")}))
        return 1

    RECORDINGS_DIR.mkdir(parents=True, exist_ok=True)
    stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
    title = (args.title or "Aufnahme").strip()
    safe = "".join(c if c.isalnum() or c in " -_" else "_" for c in title).strip().replace(" ", "_")
    base = f"{stamp}_{safe}" if safe else stamp
    audio = RECORDINGS_DIR / f"{base}.opus"

    try:
        inputs = _ffmpeg_input_args(args.source, getattr(args, "mic_device", "") or "",
                                    getattr(args, "monitor_device", "") or "")
    except RuntimeError as exc:
        print(json.dumps({"error": str(exc)}))
        return 1

    bitrate = str(args.bitrate or "32k")
    cmd = [
        "ffmpeg", "-nostdin", "-y", "-loglevel", "warning",
        *inputs,
        "-ac", "1", "-c:a", "libopus", "-b:a", bitrate, "-application", "voip",
        str(audio),
    ]
    # Keep the laptop awake for the whole (possibly multi-hour) recording so it
    # cannot suspend mid-meeting and cut the file off. systemd-inhibit holds the
    # lock exactly as long as its child (ffmpeg) runs.
    if shutil.which("systemd-inhibit"):
        cmd = ["systemd-inhibit", "--what=sleep:idle", "--who=Whisper Dictation",
               "--why=Langaufnahme laeuft", "--mode=block", *cmd]
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    with open(CACHE_DIR / "recorder-ffmpeg.log", "ab") as log:
        proc = subprocess.Popen(
            cmd, stdin=subprocess.DEVNULL, stdout=log, stderr=log,
            start_new_session=True,
        )

    _write_json(RECORDINGS_DIR / f"{base}.meta.json", {
        "title": title, "source": args.source, "created": datetime.now().isoformat(),
        "audio": audio.name, "duration_seconds": 0,
    })
    _write_json(STATE_FILE, {
        "pid": proc.pid, "base": base, "audio": str(audio),
        "source": args.source, "title": title, "started": time.time(),
        "paused": False, "paused_accum": 0.0,
    })
    print(json.dumps({"base": base, "audio": str(audio), "source": args.source}))
    return 0


def cmd_record_stop(_args: argparse.Namespace) -> int:
    state = _read_json(STATE_FILE, {})
    pid = int(state.get("pid", 0) or 0)
    base = state.get("base")
    if not pid or not _pid_alive(pid):
        STATE_FILE.unlink(missing_ok=True)
        print(json.dumps({"error": "not_recording", "base": base}))
        return 1

    # SIGINT lets ffmpeg finalise the Opus/Ogg container cleanly. We signal the
    # whole process group (pid is the group leader via start_new_session) so it
    # also reaches ffmpeg when wrapped in systemd-inhibit.
    def _signal_group(sig: int) -> None:
        try:
            os.killpg(pid, sig)
        except OSError:
            try:
                os.kill(pid, sig)
            except OSError:
                pass

    # If paused (SIGSTOP'd), resume first — a stopped process can't act on SIGINT
    # — and let it settle briefly so a just-started ffmpeg can open + flush the
    # output before we ask it to finalise.
    if state.get("paused"):
        _signal_group(signal.SIGCONT)
        time.sleep(0.3)
    _signal_group(signal.SIGINT)
    for _ in range(80):  # wait up to ~8s for ffmpeg to write the trailer
        if not _pid_alive(pid):
            break
        time.sleep(0.1)
    else:
        _signal_group(signal.SIGKILL)

    STATE_FILE.unlink(missing_ok=True)
    duration = 0.0
    if base:
        audio = RECORDINGS_DIR / f"{base}.opus"
        duration = _probe_duration(audio)
        meta_path = RECORDINGS_DIR / f"{base}.meta.json"
        meta = _read_json(meta_path, {})
        meta["duration_seconds"] = round(duration, 1)
        _write_json(meta_path, meta)
    print(json.dumps({"base": base, "duration_seconds": round(duration, 1)}))
    trigger_hub_sync()
    return 0


def _elapsed_audio(state: dict[str, Any]) -> float:
    """Recorded audio seconds so far, excluding paused time."""
    now = time.time()
    el = now - float(state.get("started", now)) - float(state.get("paused_accum", 0.0))
    if state.get("paused"):
        el -= now - float(state.get("paused_at", now))
    return max(0.0, el)


def cmd_record_status(_args: argparse.Namespace) -> int:
    state = _read_json(STATE_FILE, {})
    pid = int(state.get("pid", 0) or 0)
    if pid and _pid_alive(pid):
        print(json.dumps({
            "recording": True, "base": state.get("base"),
            "title": state.get("title"), "source": state.get("source"),
            "paused": bool(state.get("paused", False)),
            "elapsed": round(_elapsed_audio(state), 1),
        }))
    else:
        print(json.dumps({"recording": False}))
    return 0


def _signal_recording_group(state: dict[str, Any], sig: int) -> bool:
    pid = int(state.get("pid", 0) or 0)
    if not pid or not _pid_alive(pid):
        return False
    try:
        os.killpg(pid, sig)
    except OSError:
        try:
            os.kill(pid, sig)
        except OSError:
            return False
    return True


def cmd_record_pause(_args: argparse.Namespace) -> int:
    state = _read_json(STATE_FILE, {})
    if not (int(state.get("pid", 0) or 0) and _pid_alive(int(state.get("pid", 0) or 0))):
        print(json.dumps({"error": "not_recording"}))
        return 1
    if state.get("paused"):
        print(json.dumps({"base": state.get("base"), "paused": True}))
        return 0
    # SIGSTOP freezes ffmpeg; the paused span is simply dropped from the audio.
    _signal_recording_group(state, signal.SIGSTOP)
    state["paused"] = True
    state["paused_at"] = time.time()
    _write_json(STATE_FILE, state)
    print(json.dumps({"base": state.get("base"), "paused": True}))
    return 0


def cmd_record_resume(_args: argparse.Namespace) -> int:
    state = _read_json(STATE_FILE, {})
    if not (int(state.get("pid", 0) or 0) and _pid_alive(int(state.get("pid", 0) or 0))):
        print(json.dumps({"error": "not_recording"}))
        return 1
    if not state.get("paused"):
        print(json.dumps({"base": state.get("base"), "paused": False}))
        return 0
    state["paused_accum"] = float(state.get("paused_accum", 0.0)) + (
        time.time() - float(state.get("paused_at", time.time())))
    state["paused"] = False
    state["paused_at"] = 0
    _write_json(STATE_FILE, state)
    _signal_recording_group(state, signal.SIGCONT)
    print(json.dumps({"base": state.get("base"), "paused": False}))
    return 0


def cmd_import(args: argparse.Namespace) -> int:
    """Import any audio/video file into the recordings library: ffmpeg
    transcodes it to the usual mono Opus (it decodes practically every
    format), after that the whole pipeline works as if it were recorded."""
    src = Path(args.path).expanduser()
    if not src.is_file():
        print(json.dumps({"error": "file_not_found", "path": str(src)}))
        return 1
    RECORDINGS_DIR.mkdir(parents=True, exist_ok=True)
    stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
    title = (args.title or src.stem).strip()[:80] or "Import"
    # Unique base even when several files arrive in the same second
    # (multi-select import).
    base, n = f"{stamp}_Import", 1
    while (RECORDINGS_DIR / f"{base}.opus").exists() \
            or (RECORDINGS_DIR / f"{base}.meta.json").exists():
        n += 1
        base = f"{stamp}_Import-{n}"
    audio = RECORDINGS_DIR / f"{base}.opus"
    cfg = load_config()
    bitrate = str(cfg.get("recorder_bitrate", "32k") or "32k")
    cmd = ["ffmpeg", "-nostdin", "-y", "-loglevel", "error", "-i", str(src),
           "-vn", "-ac", "1", "-ar", "48000",
           "-c:a", "libopus", "-b:a", bitrate, str(audio)]
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=1800)
    except (subprocess.TimeoutExpired, OSError) as exc:
        audio.unlink(missing_ok=True)
        print(json.dumps({"error": f"ffmpeg: {exc}", "path": str(src)}))
        return 1
    if proc.returncode != 0 or not audio.exists():
        audio.unlink(missing_ok=True)
        err = (proc.stderr or "").strip().splitlines()
        print(json.dumps({"error": err[-1] if err else "ffmpeg_failed",
                          "path": str(src)}))
        return 1
    duration = _probe_duration(audio)
    _write_json(RECORDINGS_DIR / f"{base}.meta.json", {
        "title": title, "source": "import", "created": datetime.now().isoformat(),
        "audio": audio.name, "duration_seconds": round(duration, 1),
        "imported_from": str(src),
    })
    print(json.dumps({"base": base, "title": title,
                      "duration_seconds": round(duration, 1)}))
    trigger_hub_sync(cfg)
    return 0


def cmd_rename(args: argparse.Namespace) -> int:
    meta_path = RECORDINGS_DIR / f"{args.base}.meta.json"
    if not meta_path.exists():
        print(json.dumps({"error": "not_found", "base": args.base}))
        return 1
    meta = _read_json(meta_path, {})
    meta["title"] = (args.title or "").strip() or meta.get("title", args.base)
    # A title the user typed is never overwritten by auto-organize.
    meta["title_source"] = "user"
    _write_json(meta_path, meta)
    print(json.dumps({"base": args.base, "title": meta["title"]}))
    return 0


# ── phase 2: transcription (chunked + resumable) ─────────────────────────────

class _Backend:
    """Loads large-v3 via OpenVINO (Intel GPU/NPU) with faster-whisper fallback."""

    def __init__(self, cfg: dict[str, Any], model_name: str):
        self.cfg = cfg
        self.model_name = model_name
        self.kind = ""
        self.ov_pipe = None
        self.fw_model = None
        # Word timings of the last transcribe_segments() call, one list per
        # segment ([(start, end, word), ...]) or None when the backend has
        # none. Lets diarization split a segment that spans two speakers.
        self.last_words: list | None = None
        self._load()

    def _load(self) -> None:
        from common import OV_MODEL_REPOS
        want_backend = str(self.cfg.get("backend", "auto"))
        if want_backend != "faster" and self.model_name in OV_MODEL_REPOS:
            try:
                from common import load_ov_pipeline
                self.ov_pipe, _device = load_ov_pipeline(self.cfg, self.model_name, "recorder")
                self.kind = "openvino"
                return
            except Exception as exc:  # noqa: BLE001
                print(f"[recorder] OpenVINO load failed ({str(exc)[:160]}); "
                      f"falling back to faster-whisper", file=sys.stderr, flush=True)
        self._load_faster()
        self.kind = "faster"

    def _load_faster(self) -> None:
        from faster_whisper import WhisperModel
        from common import FASTER_MODEL_MAP, cuda_available
        fw_name = FASTER_MODEL_MAP.get(self.model_name, self.model_name)
        device, compute = ("cuda", "float16") if cuda_available() else ("cpu", "int8")
        print(f"[recorder] faster-whisper {fw_name} on {device}", flush=True)
        self.fw_model = WhisperModel(
            fw_name, device=device, compute_type=compute,
            download_root=str(CACHE_DIR / "models-faster"))

    def transcribe(self, audio: np.ndarray) -> str:
        return "".join(text for _s, _e, text in self.transcribe_segments(audio))

    def transcribe_segments(self, audio: np.ndarray) -> list[tuple[float, float, str]]:
        """Transcribe one chunk into (start, end, text) segments.

        Times are relative to the chunk start; the caller offsets them.
        Timestamps feed the click-to-seek markers in the GUI transcript.
        """
        # "" / "auto" = real auto-detection. Deliberately NO fallback to the
        # global dictation language: recordings (YouTube, calls, lectures)
        # are foreign-language far more often than dictation, and forcing
        # 'de' on English audio collapses into hallucinations
        # ("Bis zum nächsten Mal.") — verified on a real recording.
        lang = str(self.cfg.get("recorder_language") or "").strip().lower()
        language = None if lang in ("", "auto") else lang
        if language:
            from common import effective_prompt_and_hotwords
            prompt, hotwords = effective_prompt_and_hotwords(self.cfg)
        else:
            # The (German) context prompt also poisons auto-detection
            # ("Thank you for watching.") — only bias when the language
            # is set explicitly.
            prompt, hotwords = None, None
        self.last_words = None
        if self.kind == "openvino":
            kwargs: dict[str, Any] = {"task": "transcribe"}
            if language:
                kwargs["language"] = f"<|{language}|>"
            if prompt:
                kwargs["initial_prompt"] = prompt
            try:
                result = self.ov_pipe.generate(  # type: ignore[union-attr]
                    audio, return_timestamps=True, **kwargs)
                chunks = getattr(result, "chunks", None)
                if chunks:
                    return [
                        (float(c.start_ts), float(c.end_ts), str(c.text))
                        for c in chunks
                    ]
                return [(0.0, len(audio) / SAMPLE_RATE, str(result))]
            except Exception:
                # Older openvino-genai without timestamp support.
                result = self.ov_pipe.generate(audio, **kwargs)  # type: ignore[union-attr]
                return [(0.0, len(audio) / SAMPLE_RATE, str(result))]
        segments, _ = self.fw_model.transcribe(  # type: ignore[union-attr]
            audio, language=language, initial_prompt=prompt, hotwords=hotwords,
            beam_size=int(self.cfg.get("beam_size", 5)),
            condition_on_previous_text=False,
            vad_filter=bool(self.cfg.get("vad_filter", True)),
            # word times cost ~10-20 % extra and are only needed to place
            # speaker changes; without speaker recognition skip them
            word_timestamps=bool(self.cfg.get("speaker_enabled")),
        )
        segments = list(segments)
        self.last_words = [
            [(float(w.start), float(w.end), str(w.word)) for w in (s.words or [])]
            for s in segments] if self.cfg.get("speaker_enabled") else None
        return [(float(s.start), float(s.end), str(s.text)) for s in segments]


def _fmt_ts(seconds: float) -> str:
    s = int(seconds)
    h, rem = divmod(s, 3600)
    m, sec = divmod(rem, 60)
    return f"{h}:{m:02d}:{sec:02d}" if h else f"{m:02d}:{sec:02d}"


def _strip_markers(text: str) -> str:
    """Remove [mm:ss] paragraph markers (for LLM input / auto-title)."""
    import re
    return re.sub(r"\[\d+:\d{2}(?::\d{2})?\] ?", "", text)


def _segments_to_paragraphs(segments: list[tuple[float, float, str]], offset: float,
                            max_span: float = 45.0, gap: float = 2.0,
                            ) -> list[tuple[float, str]]:
    """Group whisper segments into paragraphs: break on a speech gap or when a
    paragraph exceeds ~45 s. Returns [(absolute_start_seconds, text), ...]."""
    paras: list[tuple[float, str]] = []
    cur_start: float | None = None
    cur_text: list[str] = []
    prev_end = 0.0
    for start, end, text in segments:
        text = text.strip()
        if not text:
            continue
        if cur_start is None:
            cur_start = start
        elif (start - prev_end) > gap or (end - cur_start) > max_span:
            paras.append((offset + cur_start, " ".join(cur_text)))
            cur_start, cur_text = start, []
        cur_text.append(text)
        prev_end = end
    if cur_start is not None and cur_text:
        paras.append((offset + cur_start, " ".join(cur_text)))
    return paras


def _maybe_auto_title(base: str, cfg: dict[str, Any]) -> None:
    """Let Ollama suggest a short title while the recording has the default
    one. Best effort — a missing Ollama server never fails the transcription."""
    if not cfg.get("recorder_auto_title", True):
        return
    meta_path = RECORDINGS_DIR / f"{base}.meta.json"
    meta = _read_json(meta_path, {})
    if str(meta.get("title", "")).strip() not in ("", "Aufnahme"):
        return
    try:
        excerpt = _strip_markers(
            (RECORDINGS_DIR / f"{base}.txt").read_text(encoding="utf-8"))[:2500]
        if len(excerpt.split()) < 20:
            return
        title = _ollama_chat(
            cfg,
            "Du benennst Audio-Aufnahmen. Antworte NUR mit einem kurzen, praegnanten "
            "Titel (3-6 Woerter, keine Anfuehrungszeichen). WICHTIG: Der Titel muss "
            "in DERSELBEN Sprache sein wie das Transkript — englisches Transkript = "
            "englischer Titel. Erfinde keine Woerter.",
            f"Transkript-Anfang:\n{excerpt}", timeout=60)
        title = title.strip().strip('"„“').splitlines()[0].strip()[:80]
        if title:
            meta["title"] = title
            _write_json(meta_path, meta)
            print(f"[recorder] auto-title: {title}", flush=True)
    except Exception as exc:  # noqa: BLE001
        print(f"[recorder] auto-title skipped: {exc}", file=sys.stderr, flush=True)


# ── speaker-aware AI: diarization feeds through into every LLM feature ───────

_SPK_PREFIX_RE = re.compile(r"^\[\d+:\d{2}(?::\d{2})?\]\s+([^:\n]{1,20}):\s", re.MULTILINE)


def _speaker_names(transcript: str) -> list[str]:
    """Distinct '[mm:ss] Name:' speaker prefixes, in order of appearance."""
    names: list[str] = []
    for m in _SPK_PREFIX_RE.finditer(transcript):
        name = m.group(1).strip()
        if name and name not in names:
            names.append(name)
    return names


def _speaker_hint(raw_transcript: str) -> str:
    """Extra system-prompt instruction once the transcript carries speaker
    labels — summaries, Protokolle, Aufgaben and Q&A all become
    speaker-aware through this single hook."""
    names = _speaker_names(raw_transcript)
    if not names:
        return ""
    return (
        " Im Transkript ist markiert, wer spricht ('Name: ...'); 'Ich' ist "
        f"der Nutzer selbst. Sprecher: {', '.join(names)}. Ordne Aussagen, "
        "Entscheidungen und Aufgaben immer der jeweiligen Person zu und "
        "trenne klar, was 'Ich' uebernimmt und was andere uebernehmen."
    )


# Auto-note: recording kind -> (note label, summarize focus). The focus texts
# mirror the GUI's FOCUS_PRESETS so auto-notes and hand-made notes get the
# same tab labels.
KIND_NOTES = {
    "meeting": ("Protokoll",
                "besprochene Themen und getroffene Entscheidungen — als Protokoll, "
                "mit einem Abschnitt 'Nächste Schritte' für die daraus "
                "resultierenden Aufgaben"),
    "vorlesung": ("Vorlesungsnotizen",
                  "prüfungsrelevante Inhalte, Definitionen und Beispiele — als "
                  "strukturierte Lernnotizen"),
    "memo": ("Zusammenfassung",
             "die wichtigsten Inhalte und Kernaussagen — als kompakte "
             "Zusammenfassung"),
}


def _classify_kind(base: str, cfg: dict[str, Any], duration: float) -> str:
    """meeting | vorlesung | memo — cheap heuristic first, then one small
    Ollama call on a condensed excerpt."""
    transcript = (RECORDINGS_DIR / f"{base}.txt").read_text(encoding="utf-8")
    speakers = _speaker_names(transcript)
    if duration < 180 and len(speakers) <= 1:
        return "memo"
    lines = [p.strip()[:120] for p in transcript.split("\n\n") if p.strip()]
    condensed = "\n".join(lines[:80])
    try:
        raw = _ollama_chat(
            cfg,
            "Du klassifizierst Audio-Aufnahmen anhand des Transkripts. Antworte "
            "mit GENAU EINEM Wort: 'meeting' (Gespraech/Call mit mehreren "
            "Personen), 'vorlesung' (Vortrag/Vorlesung/Lehrvideo — einer erklaert "
            "Stoff) oder 'memo' (kurze Sprachnotiz an sich selbst).",
            condensed, timeout=90).strip().lower()
    except Exception:  # noqa: BLE001 — Ollama down: fall through to heuristics
        raw = ""
    for kind in KIND_NOTES:
        if kind in raw:
            return kind
    if len(speakers) >= 2:
        return "meeting"
    return "vorlesung" if duration >= 900 else "memo"


def _maybe_auto_note(base: str, cfg: dict[str, Any], duration: float) -> None:
    """Classify the recording and auto-create the fitting first note
    (Meeting → Protokoll, Vorlesung → Lernnotizen, Memo → Zusammenfassung).
    Skips when notes already exist (e.g. after a re-transcription)."""
    if not cfg.get("recorder_auto_note", True):
        return
    txt_path = RECORDINGS_DIR / f"{base}.txt"
    if not txt_path.exists():
        return
    if _read_json(RECORDINGS_DIR / f"{base}.notes.json", []) or \
            (RECORDINGS_DIR / f"{base}.summary.md").exists():
        return
    if len(_strip_markers(txt_path.read_text(encoding="utf-8")).split()) < 40:
        return  # too short for a useful note
    meta_path = RECORDINGS_DIR / f"{base}.meta.json"
    meta = _read_json(meta_path, {})
    kind = meta.get("kind") if meta.get("kind") in KIND_NOTES else _classify_kind(base, cfg, duration)
    meta["kind"] = kind
    _write_json(meta_path, meta)
    label, focus = KIND_NOTES[kind]
    print(f"[recorder] auto-note: {kind} -> {label}", flush=True)
    try:
        cmd_summarize(argparse.Namespace(base=base, focus=focus, label=label,
                                         quiet=True))
    except Exception as exc:  # noqa: BLE001 — best effort
        print(f"[recorder] auto-note failed: {exc}", file=sys.stderr, flush=True)


ORGANIZE_SCHEMA = {
    "type": "object",
    "properties": {
        "kind": {"type": "string", "enum": ["meeting", "vorlesung", "memo"]},
        "title": {"type": "string"},
        "folder": {"type": "string"},
    },
    "required": ["kind", "title", "folder"],
    "additionalProperties": False,
}


def _known_folders() -> list[str]:
    folders = set()
    for meta_path in RECORDINGS_DIR.glob("*.meta.json"):
        f = normalize_folder(_read_json(meta_path, {}).get("folder", ""))
        if f:
            folders.add(f)
    try:
        folders |= {normalize_folder(f) for f in load_config().get("recorder_folders", [])}
    except Exception:  # noqa: BLE001
        pass
    folders.discard("")
    return sorted(folders, key=str.casefold)


def organize_recording(base: str, cfg: dict[str, Any], force: bool = False) -> dict:
    """One AI call that files a recording: kind (meeting/vorlesung/memo), a
    short title and a folder. Keeps a title the user typed and a folder the
    user picked. Returns what changed."""
    meta_path = RECORDINGS_DIR / f"{base}.meta.json"
    txt_path = RECORDINGS_DIR / f"{base}.txt"
    meta = _read_json(meta_path, {})
    if not meta or not txt_path.exists():
        return {"base": base, "skipped": "no_transcript"}
    transcript = txt_path.read_text(encoding="utf-8")
    words = _strip_markers(transcript).split()
    if len(words) < 15:
        return {"base": base, "skipped": "too_short"}
    duration = float(meta.get("duration_seconds", 0) or 0)
    speakers = _speaker_names(transcript)
    # Beginning + middle + end: titles need the topic, kind needs the shape.
    paras = [p.strip() for p in transcript.split("\n\n") if p.strip()]
    if len(paras) > 60:
        paras = paras[:30] + ["[…]"] + paras[len(paras) // 2: len(paras) // 2 + 15] \
            + ["[…]"] + paras[-15:]
    excerpt = "\n".join(p[:300] for p in paras)[:9000]
    folders = _known_folders()
    folder_hint = ("Vorhandene Ordner (Unterordner mit /): " + "; ".join(folders)
                   if folders else "Es gibt noch keine Ordner.")
    system = (
        "Du ordnest Audio-Aufnahmen ein. Antworte nur mit JSON: "
        '{"kind": "meeting|vorlesung|memo", "title": "...", "folder": "..."}.\n'
        "kind: meeting = Gespräch, Call oder Besprechung mit mehreren Personen; "
        "vorlesung = Vortrag, Vorlesung, Lehrvideo, Tutorial (einer erklärt Stoff); "
        "memo = kurze Sprachnotiz an sich selbst.\n"
        "title: 3 bis 7 Wörter, konkret und sachlich, worum es geht (Thema, Kunde, "
        "Fach), in der Sprache des Transkripts, ohne Datum, ohne Anführungszeichen. "
        "Erfinde keine Namen.\n"
        "folder: Nimm einen vorhandenen Ordner, wenn er klar passt (auch einen "
        "Unterordner). Sonst schlage einen kurzen neuen Ordner vor, aber nur für "
        "ein klar wiederkehrendes Thema wie eine Firma, einen Kunden oder ein "
        "Studienfach. Im Zweifel leerer String.\n" + folder_hint)
    user = (f"Dauer: {int(duration // 60)} Minuten. Sprecher: "
            f"{', '.join(speakers) if speakers else 'unbekannt'}.\n\n"
            f"Transkript (Auszug):\n{excerpt}")
    data = llm_chat(cfg, [{"role": "system", "content": system},
                          {"role": "user", "content": user}],
                    temperature=0.2, timeout=180, json_schema=ORGANIZE_SCHEMA)
    if not isinstance(data, dict):
        raise ValueError("unerwartete KI-Antwort")
    changes: dict[str, str] = {}
    kind = str(data.get("kind", "")).strip().lower()
    if kind in KIND_NOTES and kind != meta.get("kind"):
        meta["kind"] = changes["kind"] = kind
    title = str(data.get("title", "")).strip().strip('"„“').splitlines()[0][:80] \
        if str(data.get("title", "")).strip() else ""
    if title and meta.get("title_source") != "user" and title != meta.get("title"):
        meta["title"] = changes["title"] = title
        meta["title_source"] = "auto"
    folder = normalize_folder(str(data.get("folder", "")))
    if folder and cfg.get("recorder_auto_folder", True) \
            and (force or not meta.get("folder")) and meta.get("folder_source") != "user":
        if folder != meta.get("folder"):
            meta["folder"] = changes["folder"] = folder
            meta["folder_source"] = "auto"
    if changes:
        _write_json(meta_path, meta)
    return {"base": base, "changes": changes}


TASKS_SCHEMA = {
    "type": "object",
    "properties": {
        "tasks": {
            "type": "array",
            "items": {
                "type": "object",
                "properties": {
                    "task": {"type": "string"},
                    "priority": {"type": "string", "enum": ["hoch", "mittel", "niedrig"]},
                    "mine": {"type": "boolean"},
                    "owner": {"type": "string"},
                    "from": {"type": "string"},
                    "due": {"type": "string"},
                    "due_date": {"type": "string"},
                    "time": {"type": "string"},
                },
                "required": ["task", "priority", "mine", "owner", "from", "due", "due_date",
                             "time"],
                "additionalProperties": False,
            },
        },
    },
    "required": ["tasks"],
    "additionalProperties": False,
}

TASKS_SYSTEM = (
    "Du liest das Transkript einer Besprechung und listest die konkreten Aufgaben "
    "(To-dos), die darin vergeben oder zugesagt werden. Antworte nur mit JSON: "
    '{"tasks": [{"task", "priority", "mine", "owner", "from", "due", "due_date", "time"}]}.\n'
    "- task: eine klare, umsetzbare Aufgabe, beginnend mit einem Verb, max. 15 Wörter.\n"
    "- mine: true, wenn der Nutzer ('Ich' im Transkript) die Aufgabe erledigen soll "
    "oder sie zugesagt hat. Ohne Sprechermarkierung: true, wenn sie den Zuhörer betrifft.\n"
    "- owner: wer sie erledigt ('Ich' oder Name). from: wer sie vergeben hat, sonst ''.\n"
    "- priority: 'hoch' = ausdrücklich dringend, wichtig oder mit naher Frist, oder vom "
    "Chef/Kunden klar gefordert; 'mittel' = normale Arbeitsaufgabe; 'niedrig' = "
    "nice to have, optional, 'wenn Zeit ist'.\n"
    "- due: genannte Frist wörtlich ('bis Freitag'), sonst ''.\n"
    + "- due_date: dieselbe Frist als Datum YYYY-MM-DD. Relative Angaben rechnest du vom "
    "Datum der Aufnahme aus um (es steht unten): 'heute', 'morgen', 'bis Freitag' (der "
    "naechste Freitag), 'naechste Woche' (Freitag der Folgewoche), 'Ende des Monats', "
    "'in zwei Wochen'. Sagt jemand 'moeglichst heute' oder 'asap', ist es das Datum der "
    "Aufnahme. Keine Frist genannt: ''.\n"
    "- time: [mm:ss]-Marke der Stelle im Transkript, sonst ''.\n"
    "Nur echte Aufgaben, keine bloßen Themen oder Feststellungen. Keine Duplikate. "
    "Leere Liste, wenn es keine gibt."
)


WEEKDAYS_DE = ("Montag", "Dienstag", "Mittwoch", "Donnerstag", "Freitag", "Samstag",
               "Sonntag")


def _date_context(when: datetime, what: str) -> str:
    return (f"{what} ist vom {WEEKDAYS_DE[when.weekday()]}, {when:%d.%m.%Y} "
            f"(ISO {when:%Y-%m-%d}). Heute ist {datetime.now():%d.%m.%Y}.")


def _norm_due_date(value: Any) -> str:
    """'2026-12-05' stays, anything unparsable becomes ''."""
    text = str(value or "").strip()
    m = re.match(r"^(\d{4})-(\d{2})-(\d{2})", text)
    if not m:
        m2 = re.match(r"^(\d{1,2})\.(\d{1,2})\.(\d{4})", text)
        if not m2:
            return ""
        d, mo, y = m2.groups()
        text = f"{y}-{int(mo):02d}-{int(d):02d}"
    try:
        return datetime.strptime(text[:10], "%Y-%m-%d").strftime("%Y-%m-%d")
    except ValueError:
        return ""


def _recording_date(base: str) -> datetime:
    meta = _read_json(RECORDINGS_DIR / f"{base}.meta.json", {})
    try:
        return datetime.fromisoformat(str(meta.get("created", "")))
    except ValueError:
        m = re.match(r"(\d{8})-(\d{6})", base)
        return datetime.strptime(m.group(0), "%Y%m%d-%H%M%S") if m else datetime.now()


def extract_tasks(base: str, cfg: dict[str, Any]) -> dict:
    """Ask the AI for the to-dos of a recording, keep done-flags of tasks that
    survive a re-run, store <base>.tasks.json."""
    txt_path = RECORDINGS_DIR / f"{base}.txt"
    if not txt_path.exists():
        return {"error": "transcript_not_found", "base": base}
    transcript = txt_path.read_text(encoding="utf-8").strip()
    when = _date_context(_recording_date(base), "Die Aufnahme")
    found: list[dict] = []
    for block in _split_words(transcript, 6000):
        data = llm_chat(cfg, [{"role": "system", "content": TASKS_SYSTEM + _speaker_hint(transcript)},
                              {"role": "user", "content": f"{when}\n\nTranskript:\n{block}"}],
                        temperature=0.2, timeout=300, json_schema=TASKS_SCHEMA)
        items = data.get("tasks", []) if isinstance(data, dict) else data
        for it in items or []:
            if isinstance(it, dict) and str(it.get("task", "")).strip():
                found.append(it)
    path = RECORDINGS_DIR / f"{base}.tasks.json"
    old = _read_json(path, {})
    # what Sam did with a task (ticked, noted, talked to the AI, changed the
    # deadline or the order) survives a re-run
    kept = {str(t.get("task", "")).strip().lower(): t for t in old.get("tasks", [])
            if isinstance(t, dict)}
    seen, tasks = set(), []
    for it in found:
        text = str(it.get("task", "")).strip()
        key = text.lower()
        if key in seen:
            continue
        seen.add(key)
        prio = str(it.get("priority", "mittel")).lower()
        entry = {
            "task": text,
            "priority": prio if prio in ("hoch", "mittel", "niedrig") else "mittel",
            "mine": bool(it.get("mine", True)),
            "owner": str(it.get("owner", "")).strip(),
            "from": str(it.get("from", "")).strip(),
            "due": str(it.get("due", "")).strip(),
            "due_date": _norm_due_date(it.get("due_date")),
            "time": str(it.get("time", "")).strip(),
            "done": False,
        }
        before = kept.get(key)
        if before:
            for field in ("done", "note", "chat", "order", "confirmed_by"):
                if field in before:
                    entry[field] = before[field]
            if before.get("edited"):
                for field in ("priority", "due", "due_date"):
                    entry[field] = before.get(field, entry[field])
                entry["edited"] = True
        tasks.append(entry)
    out = {"tasks": tasks, "created": datetime.now().isoformat(timespec="seconds"),
           "provider": str(cfg.get("llm_provider", "ollama"))}
    _write_json(path, out)
    return {"base": base, "tasks": len(tasks),
            "mine": sum(1 for x in tasks if x["mine"])}


def cmd_tasks(args: argparse.Namespace) -> int:
    try:
        r = extract_tasks(args.base, load_config())
    except Exception as exc:  # noqa: BLE001
        r = {"error": str(exc)[:300], "base": args.base}
    print(json.dumps(r, ensure_ascii=False))
    return 1 if "error" in r else 0


def cmd_organize(args: argparse.Namespace) -> int:
    """Auto-file one recording or all of them (kind, title, folder)."""
    cfg = load_config()
    bases = [args.base] if args.base else sorted(
        (p.name[:-len(".meta.json")] for p in RECORDINGS_DIR.glob("*.meta.json")),
        reverse=True)
    results = []
    for base in bases:
        try:
            r = organize_recording(base, cfg, force=bool(args.force))
        except Exception as exc:  # noqa: BLE001 — keep going with the others
            r = {"base": base, "error": str(exc)[:200]}
        results.append(r)
        print(f"[recorder] organize {base}: {r}", file=sys.stderr, flush=True)
    changed = sum(1 for r in results if r.get("changes"))
    errors = [r for r in results if r.get("error")]
    out = {"organized": changed, "total": len(results), "results": results}
    if errors and not changed:
        out["error"] = errors[0]["error"]
    print(json.dumps(out, ensure_ascii=False))
    return 0 if not (errors and not changed) else 1


def _decode_chunk(audio: Path, start: float, length: float):
    import numpy as np
    cmd = [
        "ffmpeg", "-nostdin", "-v", "quiet",
        "-ss", str(start), "-t", str(length), "-i", str(audio),
        "-ar", str(SAMPLE_RATE), "-ac", "1", "-f", "f32le", "-",
    ]
    # Timeout so a corrupt Opus (e.g. after a crash) cannot hang transcription
    # forever; a hung decode is treated as end-of-file (empty array).
    try:
        raw = subprocess.run(cmd, capture_output=True, check=False,
                             timeout=max(60, length * 4)).stdout
    except subprocess.TimeoutExpired:
        print("[recorder] ffmpeg decode timed out — treating as end of file",
              file=sys.stderr, flush=True)
        raw = b""
    # .copy() makes the array writable (faster-whisper/ctranslate2 may need it).
    return np.frombuffer(raw, dtype=np.float32).copy()


def _find_silence_cut(audio: Path, target: float, window: float) -> float | None:
    """Find a silence near `target` (s) to cut on, so chunk boundaries land in
    pauses instead of mid-word. Returns an absolute cut time, or None if the
    window has no clear pause. Only a small window is decoded, so it's cheap."""
    lo = max(0.0, target - window)
    cmd = ["ffmpeg", "-nostdin", "-v", "info", "-ss", str(lo), "-t", str(2 * window),
           "-i", str(audio), "-af", "silencedetect=n=-35dB:d=0.35", "-f", "null", "-"]
    try:
        err = subprocess.run(cmd, capture_output=True, text=True, check=False,
                             timeout=60).stderr
    except subprocess.TimeoutExpired:
        return None  # no clean cut found; caller falls back to the target time
    events: list[tuple[str, float]] = []
    for line in err.splitlines():
        for kind, tag in (("s", "silence_start:"), ("e", "silence_end:")):
            if tag in line:
                try:
                    events.append((kind, float(line.split(tag)[1].split()[0])))
                except (ValueError, IndexError):
                    pass
    # Pair starts/ends into silence intervals (relative to lo); a window that
    # begins or ends inside a silence yields an unpaired end/start.
    intervals: list[tuple[float, float]] = []
    cur: float | None = None
    for kind, val in events:
        if kind == "s":
            cur = val
        else:
            intervals.append((cur if cur is not None else 0.0, val))
            cur = None
    if cur is not None:
        intervals.append((cur, cur + 0.4))
    cands = [lo + (s + e) / 2.0 for s, e in intervals]
    cands = [c for c in cands if c > lo + 0.2]
    if not cands:
        return None
    return min(cands, key=lambda c: abs(c - target))


def run_post_pipeline(base: str, cfg: dict[str, Any], total: float,
                      step=lambda _phase: None) -> None:
    """Everything after transcription: speakers, organize (kind/title/folder),
    chapters, auto-note, meeting tasks, memory. Every step is best effort and
    reports its phase via `step` so the GUI can narrate what's happening.
    Shared by `transcribe` and the Whisper Hub `post` job (`recorder.py post`)."""
    if cfg.get("speaker_enabled") and cfg.get("recorder_auto_speakers", True) \
            and total >= 20:
        step("speakers")
        try:
            cmd_diarize(argparse.Namespace(base=base, quiet=True))
        except Exception as exc:  # noqa: BLE001 — best effort
            print(f"[recorder] speakers skipped: {exc}", file=sys.stderr, flush=True)
    if cfg.get("recorder_auto_title", True):
        step("title")
        try:
            organize_recording(base, cfg)
        except Exception as exc:  # noqa: BLE001 — AI down never fails transcription
            print(f"[recorder] organize skipped: {exc}", file=sys.stderr, flush=True)
            _maybe_auto_title(base, cfg)
    if cfg.get("recorder_auto_chapters", True) and total >= 120:
        step("chapters")
        try:
            cmd_chapters(argparse.Namespace(base=base))
        except Exception as exc:  # noqa: BLE001 — best effort
            print(f"[recorder] chapters skipped: {exc}", file=sys.stderr, flush=True)
    if cfg.get("recorder_auto_note", True):
        step("note")
        try:
            _maybe_auto_note(base, cfg, total)
        except Exception as exc:  # noqa: BLE001 — best effort
            print(f"[recorder] auto-note skipped: {exc}", file=sys.stderr, flush=True)
    if cfg.get("recorder_auto_tasks", True) and \
            _read_json(RECORDINGS_DIR / f"{base}.meta.json", {}).get("kind") == "meeting":
        step("tasks")
        try:
            extract_tasks(base, cfg)
        except Exception as exc:  # noqa: BLE001 — best effort
            print(f"[recorder] tasks skipped: {exc}", file=sys.stderr, flush=True)
    if cfg.get("memory_enabled", True):
        step("memory")
        try:
            import memory
            memory.sync()
            memory.learn(f"rec:{base}", cfg)
        except Exception as exc:  # noqa: BLE001 — best effort
            print(f"[recorder] memory skipped: {exc}", file=sys.stderr, flush=True)


def cmd_transcribe(args: argparse.Namespace) -> int:
    base = args.base
    audio = _audio_path(base)
    if not audio.exists():
        print(json.dumps({"error": "audio_not_found", "base": base}))
        return 1
    txt_path = RECORDINGS_DIR / f"{base}.txt"
    prog_path = RECORDINGS_DIR / f"{base}.progress.json"

    cfg = load_config()
    prog = _read_json(prog_path, {})
    # Keep chunk size consistent across resumes: prefer the one stored at the
    # first run, else CLI flag, else config, else default.
    chunk = (int(prog.get("chunk_seconds", 0)) if not args.restart else 0) \
        or int(getattr(args, "chunk_seconds", 0) or 0) \
        or int(cfg.get("recorder_chunk_seconds", CHUNK_SECONDS) or CHUNK_SECONDS)
    chunk = max(5, chunk)

    # A cleanly-stopped file has a duration; a SIGKILL'd (crashed) recording may
    # not. When unknown, we drive the loop by decoding until the audio runs out
    # so a crashed recording is still transcribed *in full*, not just chunk 1.
    # Boundaries are snapped to nearby silences so words are never cut in half.
    duration = _probe_duration(audio)
    have_dur = duration > 0.5
    window = min(15.0, chunk / 3.0)
    start_pos = float(prog.get("seconds_done", 0.0)) if not args.restart else 0.0
    seg_path = RECORDINGS_DIR / f"{base}{SEGMENTS_SUFFIX}"
    if args.restart:
        txt_path.unlink(missing_ok=True)
        seg_path.unlink(missing_ok=True)
    if have_dur and start_pos >= duration - 0.5 and txt_path.exists():
        print(json.dumps({"base": base, "status": "already_done", "chars": len(txt_path.read_text())}))
        return 0

    model_name = args.model or str(cfg.get("recorder_model", "large-v3"))

    def _progress(pos: float, status: str, segs: int) -> None:
        pct = min(100, int(pos / duration * 100)) if have_dur and duration else None
        _write_json(prog_path, {
            "seconds_done": round(pos, 1), "duration": round(duration, 1),
            "percent": pct, "segments": segs, "chunk_seconds": chunk,
            "status": status, "model": model_name, "backend": getattr(backend, "kind", ""),
        })

    backend = None  # type: ignore[assignment]
    _progress(start_pos, "loading", 0)
    backend = _Backend(cfg, model_name)

    pos = start_pos
    segs = 0
    mode = "a" if start_pos > 0 else "w"
    if mode == "w":
        seg_path.unlink(missing_ok=True)
    with open(txt_path, mode, encoding="utf-8") as fh, \
            open(seg_path, "a", encoding="utf-8") as seg_fh:
        while True:
            if have_dur and pos >= duration - 0.5:
                break
            target = pos + chunk
            if have_dur and target >= duration:
                seg_end = duration
            else:
                cut = _find_silence_cut(audio, target, window)
                seg_end = cut if (cut and cut > pos + 1.0) else target
            length = max(1.0, seg_end - pos)
            audio_np = _decode_chunk(audio, pos, length)
            if audio_np.size < SAMPLE_RATE // 2:  # < 0.5s -> end of file
                break
            raw_segments = backend.transcribe_segments(audio_np)
            # Raw Whisper segments with absolute times: speaker diarization
            # later labels the transcript per sentence instead of per
            # paragraph (paragraphs often span several speakers).
            words = backend.last_words or [None] * len(raw_segments)
            for (s_start, s_end, s_text), s_words in zip(raw_segments, words):
                if not s_text.strip():
                    continue
                row: list = [round(pos + s_start, 2), round(pos + s_end, 2), s_text.strip()]
                if s_words:
                    row.append([[round(pos + ws, 2), round(pos + we, 2), w]
                                for ws, we, w in s_words])
                seg_fh.write(json.dumps(row, ensure_ascii=False) + "\n")
            seg_fh.flush()
            paragraphs = _segments_to_paragraphs(raw_segments, offset=pos)
            if paragraphs:
                fh.write("".join(
                    f"[{_fmt_ts(start)}] {text}\n\n" for start, text in paragraphs))
                fh.flush()
            pos = seg_end if have_dur else pos + length
            segs += 1
            _progress(pos, "running", segs)
            pct = f"{int(pos / duration * 100)}%" if have_dur and duration else f"{pos:.0f}s"
            print(f"[recorder] segment {segs} -> {pct} ({backend.kind})", flush=True)

    total = duration if have_dur else pos
    chars = len(txt_path.read_text()) if txt_path.exists() else 0
    # Post-analysis pipeline — every step is best effort and reports its
    # phase via progress.json so the GUI can narrate what's happening.
    run_post_pipeline(base, cfg, total, lambda phase: _progress(total, phase, segs))
    _progress(total, "done", segs)
    _notify("Transkription fertig", f"{base} ({chars} Zeichen)")
    print(json.dumps({"base": base, "status": "done", "chars": chars}))
    if args.then_summarize:
        ns = argparse.Namespace(base=base, focus=args.then_summarize)
        cmd_summarize(ns)
    trigger_hub_sync(cfg)
    return 0


def cmd_post(args: argparse.Namespace) -> int:
    """Run only the post-transcription pipeline for an already transcribed
    recording (Whisper Hub `post` job, e.g. an iPhone recording the NAS
    transcribed but cannot summarise)."""
    base = args.base
    txt_path = RECORDINGS_DIR / f"{base}.txt"
    if not txt_path.exists():
        print(json.dumps({"error": "transcript_not_found", "base": base}))
        return 1
    cfg = load_config()
    prog_path = RECORDINGS_DIR / f"{base}.progress.json"
    meta = _read_json(RECORDINGS_DIR / f"{base}.meta.json", {})
    total = float(meta.get("duration_seconds") or 0) or _probe_duration(_audio_path(base))

    def step(phase: str) -> None:
        prog = _read_json(prog_path, {})
        prog["status"] = phase
        _write_json(prog_path, prog)

    run_post_pipeline(base, cfg, total, step)
    step("done")
    print(json.dumps({"base": base, "status": "done"}))
    return 0


# ── phase 3: summarize via Ollama (map-reduce) ───────────────────────────────

def _ollama_chat(cfg: dict[str, Any], system: str, user: str, timeout: int = 300) -> str:
    """Text answer from the configured AI (Ollama or Claude, see llm_chat)."""
    return llm_chat(
        cfg,
        [{"role": "system", "content": system}, {"role": "user", "content": user}],
        temperature=0.3, timeout=timeout,
    )


def _split_words(text: str, max_words: int) -> list[str]:
    words = text.split()
    return [" ".join(words[i:i + max_words]) for i in range(0, len(words), max_words)] or [""]


def cmd_summarize(args: argparse.Namespace) -> int:
    base = args.base
    txt_path = RECORDINGS_DIR / f"{base}.txt"
    if not txt_path.exists():
        print(json.dumps({"error": "transcript_not_found", "base": base}))
        return 1
    transcript_raw = txt_path.read_text(encoding="utf-8")
    transcript = _strip_markers(transcript_raw).strip()
    if not transcript:
        print(json.dumps({"error": "empty_transcript", "base": base}))
        return 1
    focus = (args.focus or "").strip() or "die wichtigsten Inhalte, Kernaussagen und Action-Items"
    cfg = load_config()
    # Diarized transcripts keep their 'Name:' prefixes after marker stripping,
    # so one hint makes every note speaker-aware.
    hint = _speaker_hint(transcript_raw)

    # ~3000 words (~4k tokens) per map block: well within qwen2.5's 32k context,
    # while keeping the number of LLM calls (and latency) low on long transcripts.
    # Style rules keep the notes lean: no top-level title (the page already
    # shows it), scope follows the recording length, no empty boilerplate
    # sections on short recordings.
    style = (
        "Beginne DIREKT mit dem Inhalt — keine Hauptueberschrift, kein Titel, "
        "keine Vorrede. Passe den Umfang der Laenge an: kurze Aufnahme = wenige "
        "praegnante Stichpunkte ohne Gliederungs-Geruest; nur bei langen "
        "Aufnahmen ##-Abschnitte. Keine leeren oder inhaltslosen Abschnitte."
    )
    blocks = _split_words(transcript, 3000)
    try:
        if len(blocks) == 1:
            summary = _ollama_chat(cfg,
                "Du bist ein praeziser Notiz-Assistent. Antworte auf Deutsch, behalte "
                "englische Fachbegriffe bei und erfinde nichts. " + style + hint,
                f"Erstelle aus dieser Transkription kompakte Markdown-Notizen "
                f"(Stichpunkte, ggf. ##-Abschnitte). Fokus: {focus}.\n\n{transcript}")
        else:
            partials = []
            for idx, block in enumerate(blocks, 1):
                print(f"[recorder] summarize map {idx}/{len(blocks)}", flush=True)
                partials.append(_ollama_chat(cfg,
                    "Du bist ein praeziser Notiz-Assistent. Behalte englische Fachbegriffe bei, "
                    "erfinde nichts." + hint,
                    f"Fasse diesen Abschnitt einer laengeren Aufnahme stichpunktartig zusammen. "
                    f"Fokus: {focus}.\n\nAbschnitt {idx}/{len(blocks)}:\n{block}"))
            print("[recorder] summarize reduce", flush=True)
            summary = _ollama_chat(cfg,
                "Du bist ein praeziser Notiz-Assistent. Antworte auf Deutsch, behalte englische "
                "Fachbegriffe bei, erfinde nichts. " + style + hint,
                f"Hier sind Teil-Zusammenfassungen einer langen Aufnahme (in Reihenfolge). "
                f"Fuege sie zu EINER zusammenhaengenden, gut strukturierten Zusammenfassung "
                f"mit ##-Abschnitten und Stichpunkten zusammen. Fokus: {focus}.\n\n"
                + "\n\n".join(partials), timeout=420)
    except Exception as exc:  # noqa: BLE001 — Ollama down / network / timeout
        msg = "Ollama nicht erreichbar" if "urlopen" in str(exc) or "refused" in str(exc).lower() else str(exc)[:120]
        print(json.dumps({"error": msg, "base": base}))
        return 1
    if not summary.strip():
        print(json.dumps({"error": "leere Antwort von Ollama", "base": base}))
        return 1

    # Notes accumulate: several summaries with different foci can coexist
    # (Protokoll + Action-Items side by side). The GUI shows one card each.
    notes_path = RECORDINGS_DIR / f"{base}.notes.json"
    notes = _read_json(notes_path, [])
    if not isinstance(notes, list):
        notes = []
    notes.append({
        "label": (getattr(args, "label", "") or "Zusammenfassung").strip()[:30],
        "focus": focus,
        "created": datetime.now().isoformat(timespec="seconds"),
        "text": summary.strip(),
    })
    _write_json(notes_path, notes)
    if not getattr(args, "quiet", False):  # pipeline: one notification at the end
        _notify("Zusammenfassung fertig", base)
    print(json.dumps({"base": base, "status": "done", "notes": len(notes)}))
    return 0


CHAPTER_BUDGET = 14_000


def _chapter_digest(transcript: str, budget: int = CHAPTER_BUDGET) -> str:
    """Per paragraph the [mm:ss] mark + first words; very long recordings are
    evenly thinned so the prompt stays ~budget characters (otherwise the end
    of a 3-hour recording would never get a chapter)."""
    paras = [p.strip()[:160] for p in transcript.split("\n\n") if p.strip()]
    total = sum(len(p) + 1 for p in paras)
    if total > budget and paras:
        step = total / budget
        picked, x = [], 0.0
        while x < len(paras):
            picked.append(paras[int(x)])
            x += step
        paras = picked
    return "\n".join(paras)


def cmd_chapters(args: argparse.Namespace) -> int:
    """Detect topic chapters via Ollama -> base.chapters.json (jump marks)."""
    import re
    base = args.base
    txt_path = RECORDINGS_DIR / f"{base}.txt"
    if not txt_path.exists():
        print(json.dumps({"error": "transcript_not_found", "base": base}))
        return 1
    transcript = txt_path.read_text(encoding="utf-8").strip()
    if not transcript:
        print(json.dumps({"error": "empty_transcript", "base": base}))
        return 1
    cfg = load_config()

    # Condensed view: per paragraph only the [mm:ss] marker + the first words
    # — plenty for topic detection and tiny for the LLM context.
    condensed = _chapter_digest(transcript)
    raw = _ollama_chat(
        cfg,
        "Du erstellst Kapitelmarken fuer eine Audio-Aufnahme, wie YouTube-Kapitel. "
        "Antworte AUSSCHLIESSLICH mit einer JSON-Liste: "
        '[{"time": "mm:ss", "title": "..."}]. Verwende NUR Zeitmarken, die im '
        "Text vorkommen. 3 bis 8 Kapitel, Titel maximal 5 Woerter, in der "
        "Sprache des Inhalts. Das erste Kapitel beginnt bei der ersten Zeitmarke.",
        condensed, timeout=240)

    # Only timestamps that really exist in the transcript count — small
    # models happily invent plausible-looking ones otherwise.
    valid_stamps = {m.group(1) for m in re.finditer(r"\[(\d+:\d{2}(?::\d{2})?)\]", transcript)}
    chapters: list[dict[str, str]] = []
    match = re.search(r"\[.*\]", raw, re.DOTALL)
    if match:
        try:
            for c in json.loads(match.group(0)):
                t = str(c.get("time", "")).strip()
                title = str(c.get("title", "")).strip()
                if t in valid_stamps and title:
                    chapters.append({"time": t, "title": title[:60]})
        except (json.JSONDecodeError, TypeError, AttributeError):
            pass
    if not chapters:
        print(json.dumps({"error": "no_chapters", "base": base}))
        return 1
    _write_json(RECORDINGS_DIR / f"{base}.chapters.json", chapters)
    print(json.dumps({"base": base, "chapters": chapters}))
    return 0


_PARA_RE = re.compile(r"^(\[\d+:\d{2}(?::\d{2})?\])\s*(?:[^:\n]{1,20}:\s*)?(.*)$", re.DOTALL)


def _overlap_label(turns: list, start: float, end: float, max_gap: float = 2.0) -> str:
    """Speaker with the most overlap in [start, end]; else the nearest turn
    within max_gap seconds; else ''."""
    talk: dict[str, float] = {}
    for t_start, t_end, label in turns:
        ov = min(end, t_end) - max(start, t_start)
        if ov > 0:
            talk[label] = talk.get(label, 0.0) + ov
    if talk:
        return max(talk, key=talk.get)
    best, best_d = "", max_gap
    for t_start, t_end, label in turns:
        d = max(0.0, t_start - end, start - t_end)
        if d <= best_d:
            best, best_d = label, d
    return best


def _label_segments(segments: list, turns: list) -> list:
    """[(start, end, text[, words])] -> [(start, end, text, label)].

    With word timings a segment that spans a speaker change is split there;
    without, the whole segment goes to the speaker who talks most in it.
    Pieces without any nearby speech turn inherit the previous label.
    """
    out, prev = [], ""
    for seg in segments:
        start, end, text = float(seg[0]), float(seg[1]), seg[2]
        words = seg[3] if len(seg) > 3 and seg[3] else None
        if not words:
            label = _overlap_label(turns, start, end) or prev
            out.append((start, end, text, label))
            prev = label
            continue
        run: list = []
        run_label = None
        for ws, we, w in words:
            label = _overlap_label(turns, float(ws), float(we), max_gap=1.0) or run_label or prev
            if run and label != run_label:
                out.append((run[0][0], run[-1][1], "".join(x[2] for x in run).strip(), run_label))
                run = []
            run.append((float(ws), float(we), str(w)))
            run_label = label
        if run:
            out.append((run[0][0], run[-1][1], "".join(x[2] for x in run).strip(), run_label))
        prev = run_label or prev
    return _absorb_stray_words(out)


def _absorb_stray_words(labeled: list) -> list:
    """A single word between two other speakers is almost always timing
    jitter at a turn boundary ("Ich: Das" / "Sprecher 2: ist ein ...").
    Give it to the neighbour it is closer to in time."""
    out = list(labeled)
    for i, (start, end, text, label) in enumerate(out):
        if len(str(text).split()) > 1:
            continue
        prev_l = out[i - 1] if i > 0 else None
        next_l = out[i + 1] if i + 1 < len(out) else None
        if (prev_l is None or prev_l[3] != label) and (next_l is None or next_l[3] != label):
            gap_prev = start - prev_l[1] if prev_l else float("inf")
            gap_next = next_l[0] - end if next_l else float("inf")
            target = prev_l if gap_prev < gap_next else next_l
            if target is not None:
                out[i] = (start, end, text, target[3])
    return out


def _speaker_paragraphs(labeled: list, max_span: float = 45.0, gap: float = 2.0) -> list:
    """Group labelled segments into paragraphs; a new paragraph starts on a
    speaker change, a pause > gap or after ~max_span seconds."""
    paras: list[list] = []
    prev_end = 0.0
    for start, end, text, label in labeled:
        text = str(text).strip()
        if not text:
            continue
        if (not paras or label != paras[-1][1] or start - prev_end > gap
                or end - paras[-1][0] > max_span):
            paras.append([start, label, [text]])
        else:
            paras[-1][2].append(text)
        prev_end = end
    return [(s, label, " ".join(parts)) for s, label, parts in paras]


def _plain_words(text: str) -> list[str]:
    """Transcript words without [mm:ss] markers and speaker prefixes."""
    words: list[str] = []
    for para in text.split("\n\n"):
        p = para.strip()
        m = _PARA_RE.match(p)
        words.extend((m.group(2) if m else p).split())
    return words


def _load_asr_segments(base: str) -> list:
    path = RECORDINGS_DIR / f"{base}{SEGMENTS_SUFFIX}"
    out = []
    try:
        for line in path.read_text(encoding="utf-8").splitlines():
            if line.strip():
                row = json.loads(line)
                words = row[3] if len(row) > 3 else None
                out.append((float(row[0]), float(row[1]), str(row[2]), words))
    except Exception:  # noqa: BLE001 — missing/garbled sidecar = fallback
        return []
    return sorted(out, key=lambda x: x[0])


def _norm_words(words: list[str]) -> list[str]:
    """Tolerant comparison: only letters and digits, case-insensitive."""
    out = []
    for w in words:
        n = "".join(ch for ch in str(w).lower() if ch.isalnum())
        if n:
            out.append(n)
    return out


_SENTENCE_END = (".", "?", "!", "…")


def _spread_collapsed(seg_start: float, seg_end: float, next_start: float | None,
                      words: list) -> list:
    """Some backends put every word of a segment on the segment start. Spread
    such words by length over the time until the next segment."""
    collapsed = sum(1 for ws, we, _w in words if float(we) - float(ws) < 0.01)
    if collapsed * 2 <= len(words):
        return [(float(ws), float(we), str(w)) for ws, we, w in words]
    span_end = max(seg_end, next_start if next_start is not None else seg_end,
                   seg_start + 0.3 * len(words))
    total = sum(max(1, len(str(w).strip())) for _ws, _we, w in words)
    out, t = [], seg_start
    for _ws, _we, w in words:
        d = (span_end - seg_start) * max(1, len(str(w).strip())) / total
        out.append((t, t + d, str(w)))
        t += d
    return out


def _sentence_paragraphs(segments: list, turns: list, max_span: float = 45.0,
                         gap: float = 2.0) -> list:
    """Word level, snapped to sentences: every word gets the speaker whose
    turn overlaps it, then each sentence goes to the speaker with the largest
    share of its time. Speaker changes therefore only happen at sentence
    boundaries, never mid-sentence. → [(start, label, text)]"""
    words: list[tuple[float, float, str, str]] = []
    for i, seg in enumerate(segments):
        start, end, text = float(seg[0]), float(seg[1]), str(seg[2])
        ws = seg[3] if len(seg) > 3 and seg[3] else None
        if ws:
            nxt = float(segments[i + 1][0]) if i + 1 < len(segments) else None
            for a, b, w in _spread_collapsed(start, end, nxt, ws):
                words.append((a, b, w, _overlap_label(turns, a, b, max_gap=1.0)))
        else:
            words.append((start, end, " " + text, _overlap_label(turns, start, end)))

    sentences: list[list] = []   # [start, end, label, text]
    current: list = []
    prev_label = ""

    def close() -> None:
        nonlocal current, prev_label
        if not current:
            return
        weight: dict[str, float] = {}
        for a, b, _w, lab in current:
            if lab:
                weight[lab] = weight.get(lab, 0.0) + max(0.05, b - a)
        label = max(weight, key=weight.get) if weight else prev_label
        prev_label = label
        text = "".join(w for _a, _b, w, _l in current).strip()
        if text:
            sentences.append([current[0][0], current[-1][1], label, text])
        current = []

    for w in words:
        current.append(w)
        if w[2].strip().rstrip(" \"'“”„«»)").endswith(_SENTENCE_END):
            close()
    close()
    first = next((s[2] for s in sentences if s[2]), "")
    for s in sentences:
        if not s[2]:
            s[2] = first

    paras: list[list] = []
    prev_end = 0.0
    for start, end, label, text in sentences:
        if not paras or label != paras[-1][1] or start - prev_end > gap \
                or end - paras[-1][0] > max_span:
            paras.append([start, label, [text]])
        else:
            paras[-1][2].append(text)
        prev_end = end
    return [(s, label, " ".join(parts)) for s, label, parts in paras]


def _relabel_transcript(text: str, turns: list, segments: list) -> str:
    """Rewrite a transcript with speaker prefixes.

    With Whisper segments (new recordings) and an unedited transcript, every
    sentence is labelled and paragraphs are re-split at speaker changes.
    Otherwise (older recordings, or the user edited the text) each paragraph
    keeps its text and gets the speaker who talks most inside it.
    """
    if segments and _norm_words(_plain_words(text)) == _norm_words(
            " ".join(str(s[2]) for s in segments).split()):
        paras = _sentence_paragraphs(segments, turns)
        return "\n\n".join(
            f"[{_fmt_ts(start)}] {label + ': ' if label else ''}{body}".rstrip()
            for start, label, body in paras) + "\n"

    parsed = []  # (secs or None, stamp, body, raw)
    for para in text.split("\n\n"):
        p = para.strip()
        if not p:
            continue
        m = _PARA_RE.match(p)
        if m:
            parsed.append((_stamp_to_secs(m.group(1)), m.group(1), m.group(2), p))
        else:
            parsed.append((None, "", "", p))
    starts = [s for s, *_ in parsed if s is not None and s >= 0]
    last_end = max((e for _s, e, _l in turns), default=0.0)
    out = []
    for secs, stamp, body, raw in parsed:
        if secs is None or secs < 0:
            out.append(raw)
            continue
        later = [s for s in starts if s > secs]
        end = min(later) if later else max(secs + 45.0, last_end)
        who = _overlap_label(turns, secs, end)
        out.append(f"{stamp} {who + ': ' if who else ''}{body}".rstrip())
    return "\n\n".join(out) + "\n"


def _norm_word(w: str) -> str:
    return re.sub(r"[^\w]", "", w.lower())


def _align_paragraph(words: list[str], asr: list, start: float, end: float) -> list:
    """Give every transcript word a (start, end) from the timing pass.

    Words are matched to the fast model's words with difflib; unmatched
    words are spread evenly between their matched neighbours. Returns
    [[ws, we, " word"], ...] in transcript order.
    """
    import difflib
    a = [_norm_word(w) for w in words]
    b = [_norm_word(x[2]) for x in asr]
    times: list = [None] * len(words)
    sm = difflib.SequenceMatcher(None, a, b, autojunk=False)
    for i, j, n in sm.get_matching_blocks():
        for k in range(n):
            if a[i + k]:
                times[i + k] = (float(asr[j + k][0]), float(asr[j + k][1]))
    out, k = [], 0
    while k < len(words):
        if times[k] is not None:
            out.append([round(times[k][0], 2), round(times[k][1], 2), " " + words[k]])
            k += 1
            continue
        gap_end = k
        while gap_end < len(words) and times[gap_end] is None:
            gap_end += 1
        lo = out[-1][1] if out else start
        hi = times[gap_end][0] if gap_end < len(words) else max(end, lo)
        hi = max(hi, lo)
        step = (hi - lo) / (gap_end - k)
        for m in range(k, gap_end):
            ws = lo + (m - k) * step
            out.append([round(ws, 2), round(ws + step, 2), " " + words[m]])
        k = gap_end
    return out


def _timing_words(audio_path: Path, cfg: dict) -> list:
    """Word timestamps from a small, fast Whisper model (text is discarded;
    only the timing is used). Empty list if faster-whisper is missing."""
    try:
        from faster_whisper import WhisperModel
    except Exception:  # noqa: BLE001
        return []
    name = str(cfg.get("recorder_timing_model", "base"))
    model = WhisperModel(name, device="cpu", compute_type="int8",
                         cpu_threads=max(1, os.cpu_count() or 1),
                         download_root=str(CACHE_DIR / "models-faster"))
    lang = str(cfg.get("recorder_language") or "").strip().lower()
    segments, _ = model.transcribe(
        _decode_chunk(audio_path, 0.0, 10 * 3600),
        language=None if lang in ("", "auto") else lang,
        beam_size=1, word_timestamps=True, vad_filter=True,
        condition_on_previous_text=False)
    return [(float(w.start), float(w.end), str(w.word))
            for seg in segments for w in (seg.words or [])]


def ensure_word_timings(base: str, cfg: dict | None = None) -> bool:
    """Older recordings (and the OpenVINO backend) have no per-word times,
    so speaker labels could only be set per paragraph and conversations got
    lumped together. Run a quick timing pass and write a segments sidecar
    that carries the existing transcript text word for word, so nothing in
    the text changes. Returns True if word timings are available."""
    segs = _load_asr_segments(base)
    if any(s[3] for s in segs):
        return True
    txt_path = RECORDINGS_DIR / f"{base}.txt"
    audio_path = _audio_path(base)
    if not txt_path.exists() or not audio_path.exists():
        return False
    paras = []
    for para in txt_path.read_text(encoding="utf-8").split("\n\n"):
        m = _PARA_RE.match(para.strip())
        if m:
            paras.append((_stamp_to_secs(m.group(1)), m.group(2).split()))
        elif para.strip():
            return False  # unstamped text: cannot place it in time
    if not paras:
        return False
    asr = _timing_words(audio_path, cfg or load_config())
    if not asr:
        return False
    rows = []
    for idx, (start, words) in enumerate(paras):
        if not words:
            continue
        end = paras[idx + 1][0] if idx + 1 < len(paras) else (asr[-1][1] if asr else start + 30)
        window = [w for w in asr if w[1] >= start - 3.0 and w[0] <= end + 3.0]
        timed = _align_paragraph(words, window, start, end)
        rows.append([timed[0][0], timed[-1][1], " ".join(words), timed])
    from common import atomic_write
    atomic_write(RECORDINGS_DIR / f"{base}{SEGMENTS_SUFFIX}",
                 "".join(json.dumps(r, ensure_ascii=False) + "\n" for r in rows))
    return True


def cmd_diarize(args: argparse.Namespace) -> int:
    """Detect speakers, label the enrolled user as 'Ich', store speakers.json
    and rewrite the transcript with 'Sprecher:' prefixes."""
    if getattr(args, "all", False) or not args.base:
        return _diarize_all()
    base = args.base
    audio_path = _audio_path(base)
    txt_path = RECORDINGS_DIR / f"{base}.txt"
    if not audio_path.exists():
        print(json.dumps({"error": "audio_not_found", "base": base}))
        return 1
    try:
        import speaker
    except Exception as exc:  # noqa: BLE001
        print(json.dumps({"error": f"speaker module: {exc}", "base": base}))
        return 1
    if not speaker.available():
        print(json.dumps({"error": "speaker_models_missing", "base": base}))
        return 1

    samples = _decode_chunk(audio_path, 0.0, 10 * 3600)  # whole file, 16k mono
    if samples.size < 16000:
        print(json.dumps({"error": "audio_too_short", "base": base}))
        return 1
    num = int(getattr(args, "speakers", 0) or 0)
    if txt_path.exists():
        try:
            ensure_word_timings(base)
        except Exception as exc:  # noqa: BLE001 — paragraph labels as fallback
            print(f"[recorder] word timing pass failed: {exc}", file=sys.stderr)
    labels, voices = speaker.diarize_and_label(
        samples, 16000, num_speakers=num if num > 0 else None)
    if not labels:
        print(json.dumps({"error": "no_speakers", "base": base}))
        return 1
    # segments + one embedding per label: renaming a speaker later can then
    # store their voice in the global registry for auto-recognition.
    _write_json(RECORDINGS_DIR / f"{base}.speakers.json", {
        "segments": [{"start": round(s, 2), "end": round(e, 2), "label": l}
                     for s, e, l in labels],
        "voices": voices,
        # embeddings are only comparable within one model's vector space
        "model": speaker.model_key(),
    })

    if txt_path.exists():
        from common import atomic_write
        text = txt_path.read_text(encoding="utf-8")
        atomic_write(txt_path, _relabel_transcript(text, labels, _load_asr_segments(base)))

    n_speakers = len({l for _, _, l in labels})
    if not getattr(args, "quiet", False):  # pipeline: one notification at the end
        _notify("Sprecher erkannt", f"{base}: {n_speakers} Sprecher")
    print(json.dumps({"base": base, "speakers": n_speakers,
                      "has_me": any(l == "Ich" for _, _, l in labels)}))
    return 0


MIN_DIARIZE_SECONDS = 30.0


def _diarize_all() -> int:
    """Re-run speaker recognition on every transcribed recording, e.g. after
    the algorithm improved. Short clips are skipped."""
    import contextlib
    import io
    bases = sorted((p.name[:-len(".meta.json")] for p in RECORDINGS_DIR.glob("*.meta.json")),
                   reverse=True)
    done, results = 0, []
    for base in bases:
        if not (RECORDINGS_DIR / f"{base}.txt").exists() or \
                _probe_duration(_audio_path(base)) < MIN_DIARIZE_SECONDS:
            continue
        buf = io.StringIO()
        try:
            with contextlib.redirect_stdout(buf):
                rc = cmd_diarize(argparse.Namespace(base=base, speakers=0, quiet=True, all=False))
            lines = [ln for ln in buf.getvalue().splitlines() if ln.strip()]
            r = json.loads(lines[-1]) if lines else {"base": base, "error": "no output"}
        except Exception as exc:  # noqa: BLE001 — keep going with the others
            rc, r = 1, {"base": base, "error": str(exc)[:200]}
        done += rc == 0
        results.append(r)
        print(f"[recorder] diarize {base}: {r}", file=sys.stderr, flush=True)
    out = {"diarized": done, "total": len(results), "results": results}
    if results and not done:
        out["error"] = results[0].get("error", "failed")
    print(json.dumps(out, ensure_ascii=False))
    return 0 if done or not results else 1


def _rename_speaker_in_transcript(text: str, old: str, new: str) -> str:
    """Replace '[mm:ss] Old:' paragraph prefixes with the new name."""
    pat = re.compile(r"^(\[\d+:\d{2}(?::\d{2})?\]\s+)" + re.escape(old) + ":",
                     re.MULTILINE)
    return pat.sub(lambda m: m.group(1) + new + ":", text)


def _rename_in_recording(base: str, old: str, new: str) -> tuple[bool, dict]:
    """Rename one speaker label in speakers.json and the transcript.
    Returns (changed, speakers-data after the rename)."""
    spk_path = RECORDINGS_DIR / f"{base}.speakers.json"
    data = _read_json(spk_path, {})
    if isinstance(data, list):  # pre-registry format: bare segment list
        data = {"segments": data, "voices": {}}
    segments = data.get("segments") or []
    voices = data.get("voices") or {}
    changed = False
    for seg in segments:
        if seg.get("label") == old:
            seg["label"] = new
            changed = True
    if old in voices:
        voices[new] = voices.pop(old)
        changed = True
    txt_path = RECORDINGS_DIR / f"{base}.txt"
    if txt_path.exists():
        text = txt_path.read_text(encoding="utf-8")
        new_text = _rename_speaker_in_transcript(text, old, new)
        if new_text != text:
            from common import atomic_write
            atomic_write(txt_path, new_text)
            changed = True
    data = {"segments": segments, "voices": voices,
            "model": data.get("model", "campplus")}
    if changed:
        _write_json(spk_path, data)
    return changed, data


def _propagate_name(name: str, skip_base: str) -> list[str]:
    """After naming a voice, label the same person in all OTHER recordings
    where they are still an anonymous 'Sprecher N' — uses the per-speaker
    embeddings stored in speakers.json, no audio is re-processed."""
    import speaker
    registry = speaker.named_vectors()
    if name not in registry:
        return []
    key = speaker.model_key()
    renamed: list[str] = []
    for spk_path in sorted(RECORDINGS_DIR.glob("*.speakers.json")):
        base = spk_path.name[:-len(".speakers.json")]
        if base == skip_base:
            continue
        data = _read_json(spk_path, {})
        if not isinstance(data, dict) or str(data.get("model", "campplus")) != key:
            continue
        labels = {s.get("label") for s in data.get("segments") or []}
        if name in labels:
            continue
        candidates = {lbl: vec for lbl, vec in (data.get("voices") or {}).items()
                      if vec and str(lbl).startswith("Sprecher ") and lbl in labels}
        for lbl, who in speaker.match_names(candidates, registry).items():
            if who == name and _rename_in_recording(base, lbl, name)[0]:
                renamed.append(base)
    return renamed


def cmd_rename_speaker(args: argparse.Namespace) -> int:
    """Give a diarized speaker a real name: rewrites transcript + speakers.json,
    stores the voice in the global registry so future recordings recognize
    this person automatically, and names them in older recordings too."""
    base, old, new = args.base, args.old.strip(), args.new.strip()
    if not new or len(new) > 20 or ":" in new or "\n" in new or new == "Ich":
        print(json.dumps({"error": "bad_name", "base": base}))
        return 1
    changed, data = _rename_in_recording(base, old, new)
    if not changed:
        print(json.dumps({"error": "speaker_not_found", "base": base}))
        return 1
    voices = data.get("voices") or {}
    voice_saved = False
    also: list[str] = []
    if voices.get(new):
        try:
            import speaker
            if str(data.get("model", "campplus")) == speaker.model_key():
                voice_saved = speaker.save_named_voice(new, voices[new])
                if voice_saved and not getattr(args, "no_propagate", False):
                    also = _propagate_name(new, base)
        except Exception as exc:  # noqa: BLE001 — renaming still succeeded
            print(f"[recorder] voice registry skipped: {exc}",
                  file=sys.stderr, flush=True)
    print(json.dumps({"base": base, "renamed": old, "to": new,
                      "voice_saved": voice_saved, "also_renamed": also}))
    return 0


def _stamp_to_secs(stamp: str) -> float:
    m = re.match(r"^\[(\d+):(\d{2})(?::(\d{2}))?\]$", stamp.strip())
    if not m:
        return -1.0
    g = m.groups()
    if g[2] is not None:
        return int(g[0]) * 3600 + int(g[1]) * 60 + int(g[2])
    return int(g[0]) * 60 + int(g[1])


def cmd_reassign_speaker(args: argparse.Namespace) -> int:
    """Assign ONE transcript paragraph (picked by its [mm:ss] stamp) to a
    different or new speaker — fixes single diarization misses without
    touching the rest of the recording."""
    base, stamp, new = args.base, args.stamp.strip(), args.new.strip()
    if not new or len(new) > 20 or ":" in new or "\n" in new:
        print(json.dumps({"error": "bad_name", "base": base}))
        return 1
    start_secs = _stamp_to_secs(stamp)
    if start_secs < 0:
        print(json.dumps({"error": "bad_stamp", "base": base}))
        return 1
    txt_path = RECORDINGS_DIR / f"{base}.txt"
    if not txt_path.exists():
        print(json.dumps({"error": "transcript_not_found", "base": base}))
        return 1
    text = txt_path.read_text(encoding="utf-8")
    paras = text.split("\n\n")
    hit = None
    end_secs = None
    for i, para in enumerate(paras):
        p = para.strip()
        if not p.startswith(stamp):
            continue
        m = re.match(r"^(\[\d+:\d{2}(?::\d{2})?\])\s*(?:[^:\n]{1,20}:\s*)?(.*)$",
                     p, re.DOTALL)
        if m is None:
            break
        paras[i] = f"{m.group(1)} {new}: {m.group(2)}"
        hit = i
        for nxt in paras[i + 1:]:  # paragraph ends where the next one starts
            mm = re.match(r"^\[\d+:\d{2}(?::\d{2})?\]", nxt.strip())
            if mm:
                end_secs = _stamp_to_secs(mm.group(0))
                break
        break
    if hit is None:
        print(json.dumps({"error": "paragraph_not_found", "base": base}))
        return 1
    from common import atomic_write
    atomic_write(txt_path, "\n\n".join(paras))

    # Keep speakers.json in step: segments whose midpoint falls inside the
    # paragraph's time range move to the new label (talk-time chips stay true).
    spk_path = RECORDINGS_DIR / f"{base}.speakers.json"
    data = _read_json(spk_path, {})
    if isinstance(data, list):
        data = {"segments": data, "voices": {}}
    moved = 0
    for seg in data.get("segments") or []:
        mid = (float(seg.get("start", 0)) + float(seg.get("end", 0))) / 2
        if mid >= start_secs and (end_secs is None or mid < end_secs):
            seg["label"] = new
            moved += 1
    if data.get("segments"):
        _write_json(spk_path, {"segments": data["segments"],
                               "voices": data.get("voices") or {},
                               "model": data.get("model", "campplus")})
    print(json.dumps({"base": base, "stamp": stamp, "new": new,
                      "segments_moved": moved}))
    return 0


def cmd_mark_me(args: argparse.Namespace) -> int:
    """'Das bin ich': enroll a diarized speaker's stored embedding into the
    user's voice profile and relabel that speaker as 'Ich' — bootstraps the
    profile from existing recordings without re-dictating."""
    base, label = args.base, args.label.strip()
    spk_path = RECORDINGS_DIR / f"{base}.speakers.json"
    data = _read_json(spk_path, {})
    if isinstance(data, list):  # pre-registry format has no embeddings
        print(json.dumps({"error": "no_voice_data", "base": base}))
        return 1
    segments = data.get("segments") or []
    voices = data.get("voices") or {}
    if not voices.get(label):
        print(json.dumps({"error": "no_voice_data", "base": base}))
        return 1
    try:
        import speaker
        # embeddings from another model's run live in a different vector
        # space — enrolling them would poison the profile.
        stored = str(data.get("model", "campplus"))
        if stored != speaker.model_key():
            print(json.dumps({"error": "model_mismatch", "base": base}))
            return 1
        if not speaker.enroll_vector(voices[label]):
            print(json.dumps({"error": "enroll_failed", "base": base}))
            return 1
        speaker.add_me_prototype(voices[label])
        count = int(speaker.load_profile().get("count", 0))
    except Exception as exc:  # noqa: BLE001
        print(json.dumps({"error": f"speaker: {exc}", "base": base}))
        return 1

    txt_path = RECORDINGS_DIR / f"{base}.txt"
    text = txt_path.read_text(encoding="utf-8") if txt_path.exists() else ""
    if label != "Ich":
        # A previously (mis)matched 'Ich' cluster gets demoted first.
        if any(s.get("label") == "Ich" for s in segments):
            # NOTE: the demoted name must differ from the clicked label —
            # the transcript rewrite below runs by name, a reused number
            # would merge both speakers into 'Ich'.
            used = {s.get("label") for s in segments}
            n = 2
            while f"Sprecher {n}" in used:
                n += 1
            demoted = f"Sprecher {n}"
            for seg in segments:
                if seg.get("label") == "Ich":
                    seg["label"] = demoted
            if "Ich" in voices:
                voices[demoted] = voices.pop("Ich")
            text = _rename_speaker_in_transcript(text, "Ich", demoted)
        for seg in segments:
            if seg.get("label") == label:
                seg["label"] = "Ich"
        voices["Ich"] = voices.pop(label)
        text = _rename_speaker_in_transcript(text, label, "Ich")
        _write_json(spk_path, {"segments": segments, "voices": voices,
                               "model": data.get("model", "campplus")})
        if text:
            from common import atomic_write
            atomic_write(txt_path, text)
    print(json.dumps({"base": base, "marked": label, "profile_count": count}))
    return 0


def cmd_ask(args: argparse.Namespace) -> int:
    """Answer a content question strictly from the transcript (Q&A)."""
    base = args.base
    txt_path = RECORDINGS_DIR / f"{base}.txt"
    if not txt_path.exists():
        print(json.dumps({"error": "transcript_not_found", "base": base}))
        return 1
    # Markers stay in: the model cites [mm:ss] so the GUI can offer jumps.
    transcript = txt_path.read_text(encoding="utf-8").strip()
    question = (args.question or "").strip()
    if not transcript or not question:
        print(json.dumps({"error": "empty_transcript_or_question", "base": base}))
        return 1
    cfg = load_config()

    system = (
        "Du beantwortest Fragen zu einer Audio-Transkription oder erledigst "
        "Auftraege dazu (z. B. eine E-Mail entwerfen, eine Liste erstellen), "
        "praezise und NUR anhand des gegebenen Texts. Erfinde nichts dazu; steht "
        "etwas nicht im Text, sage das ehrlich. Antworte in der Sprache der "
        "Frage, kompakt und konkret. "
        "Nenne, wo passend, die [mm:ss]-Zeitmarke(n) aus dem Transkript, an "
        "denen die Stelle vorkommt."
    ) + _speaker_hint(transcript)
    system += _memory_context(question, exclude=f"rec:{base}", passages=4)
    blocks = _split_words(transcript, 3000)
    if len(blocks) == 1:
        answer = _ollama_chat(
            cfg, system, f"Transkript:\n{transcript}\n\nFrage: {question}")
    else:
        # Map: pull question-relevant passages per block; Reduce: answer.
        partials = []
        for idx, block in enumerate(blocks, 1):
            print(f"[recorder] ask map {idx}/{len(blocks)}", flush=True)
            partials.append(_ollama_chat(
                cfg,
                "Du extrahierst aus einem Transkript-Abschnitt alles, was zur "
                "Beantwortung einer Frage beitraegt. Gib nur Relevantes wieder; "
                "enthaelt der Abschnitt nichts Relevantes, antworte exakt: NICHTS.",
                f"Frage: {question}\n\nAbschnitt {idx}/{len(blocks)}:\n{block}"))
        relevant = [p for p in partials if p.strip().upper() != "NICHTS"]
        if not relevant:
            answer = "Dazu findet sich nichts im Transkript."
        else:
            answer = _ollama_chat(
                cfg, system,
                "Relevante Auszuege aus dem Transkript:\n\n"
                + "\n\n".join(relevant) + f"\n\nFrage: {question}",
                timeout=420)
    print(json.dumps({"base": base, "answer": answer}))
    return 0


# ── memory: assistant, pasted messages, sync ─────────────────────────────────

def _memory_context(question: str, exclude: str | None = None, passages: int = 4) -> str:
    """Background knowledge for the per-recording AI: a few facts and passages
    from OTHER recordings/messages. Empty when the memory is unavailable."""
    try:
        import memory
        facts = memory.relevant_facts(question, k=8)
        hits = memory.search(question, k=passages, exclude_item=exclude)
    except Exception:
        return ""
    if not facts and not hits:
        return ""
    out = [persona_fill("\n\nHintergrundwissen aus {G} Gedaechtnis (nur nutzen, wenn es "
                        "zur Frage passt; kennzeichne es dann als 'aus anderer "
                        "Aufnahme/Nachricht'):")]
    out += [f"- {f['subject']}: {f['text']}" for f in facts]
    out += [memory.fmt_passage(i + 1, p) for i, p in enumerate(hits)]
    return "\n".join(out)


ASSISTANT_SYSTEM = (
    "Du bist {G} persoenlicher Arbeits-Assistent mit Gedaechtnis. {ABOUT}"
    "In Transkripten ist {N} 'Ich'. "
    "Du kennst seine Aufnahmen (Meetings, Vorlesungen, Memos), eingefuegte Nachrichten "
    "(z. B. E-Mails vom Chef), Aufgaben und frueheren Gespraeche mit dir - aber nur "
    "ueber die unten mitgegebenen Fakten, Aufgaben und Quellen [Q1], [Q2] ... "
    "Antworte auf Deutsch, konkret und knapp. Stuetze jede inhaltliche Aussage auf die "
    "Quellen und nenne sie in eckigen Klammern, z. B. [Q2]. Wenn die Quellen etwas nicht "
    "hergeben, sag das ehrlich und schlag vor, wo es stehen koennte. Erfinde keine "
    "Termine, Namen oder Zahlen. Auftraege (E-Mail entwerfen, Plan machen, Liste "
    "erstellen) fuehrst du direkt aus."
)


def assistant_answer(question: str, cfg: dict[str, Any] | None = None) -> dict:
    import memory
    cfg = cfg or load_config()
    try:
        memory.sync()
    except Exception as exc:  # noqa: BLE001 — answer from what is indexed
        print(f"[assistant] sync failed: {exc}", file=sys.stderr, flush=True)
    history = _read_json(memory.ASSISTANT_CHAT, [])
    recent = history[-6:] if isinstance(history, list) else []
    # follow-up questions ("und bis wann?") need the previous turn for search
    query = question if not recent else f"{recent[-1].get('q', '')}\n{question}"
    facts = memory.relevant_facts(query, k=15)
    hits = memory.search(query, k=int(cfg.get("memory_passages", 10)),
                         kinds=None)
    tasks = memory.open_tasks_text(25)
    today = datetime.now()
    weekday = ("Montag", "Dienstag", "Mittwoch", "Donnerstag", "Freitag", "Samstag",
               "Sonntag")[today.weekday()]
    parts = [f"Heute ist {weekday}, der {today:%d.%m.%Y}."]
    if facts:
        parts.append("Bekannte Fakten:\n" + "\n".join(
            f"- {f['subject']}: {f['text']}" for f in facts))
    if tasks:
        parts.append(persona_fill("Offene Aufgaben von {N}:\n", cfg) + tasks)
    if hits:
        parts.append("Quellen:\n\n" + "\n\n".join(
            memory.fmt_passage(i + 1, p) for i, p in enumerate(hits)))
    else:
        parts.append("Quellen: (keine passenden gefunden)")
    if recent:
        parts.append("Bisheriges Gespraech (nur zum Verstaendnis von Rueckfragen):\n" +
                     "\n".join(f"{persona_name(cfg)}: {h.get('q', '')}\nDu: {str(h.get('a', ''))[:600]}"
                               for h in recent))
    user = "\n\n".join(parts) + persona_fill("\n\n{G} Frage: ", cfg) + question
    answer = llm_chat(cfg, [{"role": "system", "content": persona_fill(ASSISTANT_SYSTEM, cfg)},
                            {"role": "user", "content": user}],
                      temperature=0.3, timeout=600)
    sources = []
    for i, p in enumerate(hits, 1):
        if f"[Q{i}]" in str(answer):
            sources.append({"n": i, "kind": p["kind"], "ref": p["ref"], "title": p["title"],
                            "start": p.get("start"), "created": p.get("created", "")})
    entry = {"q": question, "a": str(answer).strip(), "sources": sources,
             "at": today.isoformat(timespec="seconds")}
    history = history if isinstance(history, list) else []
    history.append(entry)
    _write_json(memory.ASSISTANT_CHAT, history[-500:])
    return entry


TASK_SYSTEM = (
    "Du hilfst {N}, eine konkrete Aufgabe zu erledigen. Du bekommst die Aufgabe, die "
    "Stelle in der Quelle (Transkript-Ausschnitt oder Nachricht), passendes Wissen aus "
    "{G} Gedaechtnis und weitere Fundstellen [Q1], [Q2] ... Antworte auf Deutsch, "
    "konkret und handlungsorientiert. Stuetze Aussagen auf die Quelle bzw. die Fundstellen "
    "und nenne Zeitmarken [mm:ss] oder [Qn]. Erfinde keine Fakten; was unklar ist, "
    "benennst du als offene Frage. Auftraege (Mail entwerfen, Schritte planen, Code-Skizze) "
    "fuehrst du direkt aus."
)


def _transcript_window(base: str, stamp: str, before: float = 120, after: float = 240,
                       max_words: int = 900) -> str:
    """The part of a transcript around a [mm:ss] mark (whole text if no mark)."""
    path = RECORDINGS_DIR / f"{base}.txt"
    if not path.exists():
        return ""
    text = path.read_text(encoding="utf-8")
    m = re.match(r"\[?(\d+):(\d{2})(?::(\d{2}))?\]?$", stamp.strip()) if stamp else None
    if not m:
        return " ".join(text.split()[:max_words])
    a, b, c = m.groups()
    t = int(a) * 3600 + int(b) * 60 + int(c) if c else int(a) * 60 + int(b)
    out, words = [], 0
    for para in text.split("\n\n"):
        pm = re.match(r"\[(\d+):(\d{2})(?::(\d{2}))?\]", para.strip())
        if not pm:
            continue
        x, y, z = pm.groups()
        pt = int(x) * 3600 + int(y) * 60 + int(z) if z else int(x) * 60 + int(y)
        if t - before <= pt <= t + after:
            n = len(para.split())
            if words + n > max_words:
                break
            out.append(para.strip())
            words += n
    return "\n\n".join(out)


def task_answer(payload: dict, cfg: dict[str, Any] | None = None) -> dict:
    import memory
    cfg = cfg or load_config()
    task = payload.get("task") or {}
    question = str(payload.get("question", "")).strip()
    source, ref = payload.get("source"), str(payload.get("ref", ""))
    desc = [f"Aufgabe: {task.get('task', '')}",
            f"Wichtigkeit: {task.get('priority', 'mittel')}"]
    for key, label in (("from", "Vergeben von"), ("due", "Frist"),
                       ("note", persona_fill("Notiz von {N}", cfg))):
        if task.get(key):
            desc.append(f"{label}: {task[key]}")
    if source == "recording":
        excerpt = _transcript_window(ref, str(task.get("time", "")))
        origin = f"Quelle: Aufnahme '{payload.get('title', '')}'\n{excerpt}"
        exclude = f"rec:{ref}"
    elif source == "inbox":
        d = _read_json(memory.INBOX_DIR / f"{ref}.json", {})
        origin = f"Quelle: Nachricht '{d.get('title', '')}'\n{d.get('text', '')}\n" \
                 f"{d.get('image_text', '')}"
        exclude = f"inbox:{ref}"
    else:
        origin, exclude = persona_fill("Quelle: eigene Aufgabe von {N}", cfg), None
    try:
        memory.sync()
    except Exception:
        pass
    query = f"{task.get('task', '')}\n{question}"
    facts = memory.relevant_facts(query, k=12)
    hits = memory.search(query, k=6, exclude_item=exclude)
    parts = ["\n".join(desc), origin]
    if facts:
        parts.append("Wissen aus dem Gedaechtnis:\n" + "\n".join(
            f"- {f['subject']}: {f['text']}" for f in facts))
    if hits:
        parts.append("Weitere Fundstellen:\n\n" + "\n\n".join(
            memory.fmt_passage(i + 1, h) for i, h in enumerate(hits)))
    history = payload.get("history") or []
    if history:
        parts.append("Bisher zu dieser Aufgabe besprochen:\n" + "\n".join(
            f"{persona_name(cfg)}: {h.get('q', '')}\nDu: {str(h.get('a', ''))[:600]}" for h in history))
    answer = llm_chat(cfg, [{"role": "system", "content": persona_fill(TASK_SYSTEM, cfg)},
                            {"role": "user", "content": "\n\n".join(parts) +
                             persona_fill("\n\n{G} Frage: ", cfg) + question}],
                      temperature=0.3, timeout=600)
    return {"answer": str(answer).strip()}


def task_ask_by_id(task_id: str, question: str, title: str = "",
                   cfg: dict[str, Any] | None = None) -> dict:
    """Answer a question about the task with this id ('rec:<base>#3',
    'inbox:<id>#0', 'manual#2') and append the Q&A to the task's chat."""
    import memory
    prefix, _, idx = task_id.rpartition("#")
    for pfx, src_title, _path, data in memory._task_sources():
        if pfx != prefix:
            continue
        try:
            task = data.get("tasks", [])[int(idx)]
        except (ValueError, IndexError):
            break
        if prefix.startswith("rec:"):
            source, ref = "recording", prefix[4:]
            src_title = str(_read_json(RECORDINGS_DIR / f"{ref}.meta.json", {}).get("title", ref))
        elif prefix.startswith("inbox:"):
            source, ref = "inbox", prefix[6:]
        else:
            source, ref = "manual", ""
        answer = task_answer({"task": task, "source": source, "ref": ref, "title": src_title,
                              "question": question,
                              "history": (task.get("chat") or [])[-4:]}, cfg)["answer"]
        chat = list(task.get("chat") or []) + [
            {"q": question, "title": title, "a": answer,
             "at": datetime.now().isoformat(timespec="seconds")}]
        memory.update_task(task_id, {"chat": chat})
        return {"answer": answer}
    return {"error": f"Aufgabe {task_id} nicht gefunden"}


def cmd_task_ask(args: argparse.Namespace) -> int:
    try:
        if args.task_id:
            r = task_ask_by_id(args.task_id, args.question, args.title)
        else:
            payload = json.loads(Path(args.input).read_text(encoding="utf-8"))
            r = task_answer(payload)
    except Exception as exc:  # noqa: BLE001
        r = {"error": str(exc)[:300]}
    print(json.dumps(r, ensure_ascii=False))
    return 1 if "error" in r else 0


def cmd_assistant(args: argparse.Namespace) -> int:
    try:
        r = assistant_answer(args.question)
    except Exception as exc:  # noqa: BLE001
        r = {"error": str(exc)[:300]}
    print(json.dumps(r, ensure_ascii=False))
    return 1 if "error" in r else 0


_INBOX_TASK = {
    "type": "object",
    "properties": {
        "task": {"type": "string"},
        "priority": {"type": "string", "enum": ["hoch", "mittel", "niedrig"]},
        "mine": {"type": "boolean"},
        "owner": {"type": "string"},
        "from": {"type": "string"},
        "due": {"type": "string"},
        "due_date": {"type": "string"},
        "order": {"type": "integer"},
        "existing_id": {"type": "string"},
    },
    "required": ["task", "priority", "mine", "owner", "from", "due", "due_date", "order",
                 "existing_id"],
    "additionalProperties": False,
}

INBOX_SCHEMA = {
    "type": "object",
    "properties": {
        "title": {"type": "string"},
        "image_text": {"type": "string"},
        "summary": {"type": "string"},
        "tasks": {"type": "array", "items": _INBOX_TASK},
    },
    "required": ["title", "image_text", "summary", "tasks"],
    "additionalProperties": False,
}

INBOX_SYSTEM = (
    "Du bekommst eine Arbeitsanweisung, die {N} eingefuegt hat: meist eine E-Mail, "
    "Chatnachricht oder To-do-Liste (oft von seinem Chef), als Text und/oder Screenshot. "
    "Dazu bekommst du {G} bereits bekannte offene Aufgaben mit ihrer id. Antworte nur "
    "mit JSON: {title, image_text, summary, tasks: [{task, priority, mine, owner, from, "
    "due, due_date, order, existing_id}]}.\n"
    "- title: kurzer Betreff (max. 8 Woerter), z. B. 'Mail Björn: Reports freischalten'.\n"
    "- image_text: bei einem Bild der erkannte Text (auf das Wesentliche gekuerzt), sonst ''.\n"
    "- summary: 1-2 Saetze fuer {N}: was neu ist, was schon bekannt war, in welcher "
    "Reihenfolge er vorgehen soll.\n"
    "- Jede Aufgabe aus der Nachricht genau einmal. task: klar, beginnt mit Verb, max. "
    "15 Woerter. mine: true fuer {G} Aufgaben, false fuer andere (owner = Name). "
    "from: Absender.\n"
    "- existing_id: Ist die Aufgabe schon bekannt (dieselbe Sache, auch anders formuliert), "
    "die id der bekannten Aufgabe, sonst ''. Lieber zuordnen als doppelt anlegen, aber "
    "nur bei wirklich derselben Sache.\n"
    "- order: Reihenfolge, in der {N} die Aufgaben dieser Nachricht erledigen soll (1 = "
    "zuerst). Gibt die Nachricht eine vor (Nummerierung, 'zuerst', 'danach', 'am "
    "wichtigsten'), uebernimm sie; sonst leite eine sinnvolle ab (Fristen, Abhaengigkeiten, "
    "was der Absender betont). Aufgaben anderer: 0.\n"
    "- priority: 'hoch' = dringend, nahe Frist, vom Chef klar gefordert oder ganz vorne "
    "in der Reihenfolge; 'mittel' = normal; 'niedrig' = optional.\n"
    "- due: Frist wie genannt, sonst ''. due_date: als YYYY-MM-DD, relative Angaben vom "
    "Datum der Nachricht aus umrechnen ('bis Freitag' = naechster Freitag, 'naechste "
    "Woche' = Freitag der Folgewoche, 'asap'/'heute' = Datum der Nachricht), sonst ''. "
    "Hat eine bekannte Aufgabe noch keine Frist und die Nachricht nennt eine, setze sie."
)


def inbox_add(text: str, image: str | None, cfg: dict[str, Any] | None = None) -> dict:
    import shutil as _sh
    import memory
    cfg = cfg or load_config()
    text = (text or "").strip()
    if not text and not image:
        return {"error": "Nichts eingefügt"}
    memory.INBOX_DIR.mkdir(parents=True, exist_ok=True)
    now = datetime.now()
    item_id = now.strftime("%Y%m%d-%H%M%S")
    files = []
    image_name = ""
    if image:
        src = Path(image)
        image_name = f"{item_id}{src.suffix or '.png'}"
        dest = memory.INBOX_DIR / image_name
        _sh.copy2(src, dest)
        files.append(dest)
    known = memory.open_tasks(limit=80)
    known_txt = "\n".join(
        f"[{t['id']}] {t['task']}"
        + (f" (von {t['from']})" if t.get("from") else "")
        + (f" (Frist {t['due_date'] or t['due']})" if t.get("due_date") or t.get("due") else "")
        + f" - aus {t['source_title']}" for t in known) or "(keine)"
    background = _memory_context(text or "E-Mail Chef Aufgabe", passages=2)
    user = (f"{_date_context(now, 'Die Nachricht')}{background}\n\n"
            f"Bekannte offene Aufgaben:\n{known_txt}\n\n"
            f"Eingefuegte Nachricht:\n{text or '(nur Bild)'}")
    data = llm_chat(cfg, [{"role": "system", "content": persona_fill(INBOX_SYSTEM, cfg)},
                          {"role": "user", "content": user}],
                    temperature=0.2, timeout=600, json_schema=INBOX_SCHEMA,
                    files=files or None)
    data = data if isinstance(data, dict) else {}
    title = str(data.get("title") or "Nachricht").strip()[:80]
    known_ids = {t["id"] for t in known}
    tasks, listing, updated = [], [], 0
    for it in data.get("tasks", []) or []:
        if not isinstance(it, dict) or not str(it.get("task", "")).strip():
            continue
        prio = str(it.get("priority", "mittel")).lower()
        prio = prio if prio in ("hoch", "mittel", "niedrig") else "mittel"
        order = int(it.get("order") or 0)
        due, due_date = str(it.get("due", "")).strip(), _norm_due_date(it.get("due_date"))
        ex = str(it.get("existing_id", "")).strip()
        if ex in known_ids:
            changes = {"order": order or None, "confirmed_by": f"{item_id}:{title}"}
            if due_date:
                changes.update(due=due, due_date=due_date)
            if prio == "hoch":
                changes["priority"] = "hoch"
            done_text = memory.update_task(ex, changes)
            if done_text:
                updated += 1
                listing.append({"task": done_text, "status": "bekannt", "order": order,
                                "due_date": due_date, "id": ex})
                continue
        entry = {"task": str(it["task"]).strip(), "priority": prio,
                 "mine": bool(it.get("mine", True)),
                 "owner": str(it.get("owner", "")).strip(),
                 "from": str(it.get("from", "")).strip(),
                 "due": due, "due_date": due_date, "order": order or None,
                 "time": "", "done": False}
        tasks.append(entry)
        listing.append({"task": entry["task"], "status": "neu", "order": order,
                        "due_date": due_date})
    listing.sort(key=lambda x: (x["order"] or 999))
    item = {"id": item_id, "created": now.isoformat(timespec="seconds"), "title": title,
            "text": text, "image": image_name,
            "image_text": str(data.get("image_text", "")).strip(),
            "summary": str(data.get("summary", "")).strip(),
            "tasks": tasks, "list": listing, "provider": str(cfg.get("llm_provider", "ollama"))}
    _write_json(memory.INBOX_DIR / f"{item_id}.json", item)
    return {"id": item_id, "title": title, "tasks": len(tasks),
            "mine": sum(1 for t in tasks if t["mine"]), "updated": updated,
            "summary": item["summary"], "list": listing}


def cmd_inbox_add(args: argparse.Namespace) -> int:
    text = args.text or ""
    if args.text_file:
        text = Path(args.text_file).read_text(encoding="utf-8")
    try:
        r = inbox_add(text, args.image or None)
    except Exception as exc:  # noqa: BLE001
        r = {"error": str(exc)[:300]}
    print(json.dumps(r, ensure_ascii=False))
    if "error" not in r and not args.no_learn:
        try:  # remember who/what it was about (after the answer is out)
            import memory
            memory.sync()
            memory.learn(f"inbox:{r['id']}")
        except Exception as exc:  # noqa: BLE001
            print(f"[inbox] learning skipped: {exc}", file=sys.stderr, flush=True)
    return 1 if "error" in r else 0


def cmd_memory_sync(args: argparse.Namespace) -> int:
    import memory
    try:
        r = memory.sync()
        learned = 0
        if args.learn:
            cfg = load_config()
            for item_id in memory.unlearned_items()[: args.max_learn]:
                try:
                    memory.learn(item_id, cfg)
                    learned += 1
                except Exception as exc:  # noqa: BLE001 — keep going
                    print(f"[memory] learn {item_id}: {exc}", file=sys.stderr, flush=True)
        r["learned"] = learned
        r["facts"] = len(memory.all_facts())
    except Exception as exc:  # noqa: BLE001
        r = {"error": str(exc)[:300]}
    print(json.dumps(r, ensure_ascii=False))
    return 1 if "error" in r else 0


def cmd_memory_forget(args: argparse.Namespace) -> int:
    import memory
    if args.origin:
        memory.forget_origin(args.origin)
    else:
        memory.delete_fact(int(args.id))
    print(json.dumps({"forgotten": args.origin or int(args.id),
                      "facts": len(memory.all_facts())}))
    return 0


def cmd_memory_search(args: argparse.Namespace) -> int:
    import memory
    print(json.dumps({"facts": memory.relevant_facts(args.query, k=10),
                      "hits": [{k: v for k, v in h.items() if k != "text"} | {"text": h["text"][:200]}
                               for h in memory.search(args.query, k=args.k)]},
                     ensure_ascii=False, indent=2))
    return 0


# ── listing ──────────────────────────────────────────────────────────────────

def cmd_list(_args: argparse.Namespace) -> int:
    RECORDINGS_DIR.mkdir(parents=True, exist_ok=True)
    state = _read_json(STATE_FILE, {})
    active = state.get("base") if state.get("pid") and _pid_alive(int(state.get("pid", 0) or 0)) else None
    items = []
    for meta_path in sorted(RECORDINGS_DIR.glob("*.meta.json"), reverse=True):
        base = meta_path.name[: -len(".meta.json")]
        meta = _read_json(meta_path, {})
        prog = _read_json(RECORDINGS_DIR / f"{base}.progress.json", {})
        txt = RECORDINGS_DIR / f"{base}.txt"
        items.append({
            "base": base,
            "title": meta.get("title", base),
            "created": meta.get("created", ""),
            "source": meta.get("source", ""),
            "duration_seconds": meta.get("duration_seconds", 0),
            "kind": meta.get("kind", ""),
            "folder": str(meta.get("folder", "") or ""),
            "recording": base == active,
            "transcribed": txt.exists() and prog.get("status") == "done",
            "transcribe_status": prog.get("status", ""),
            "percent": prog.get("percent"),
            "summarized": (
                (RECORDINGS_DIR / f"{base}.summary.md").exists()
                or bool(_read_json(RECORDINGS_DIR / f"{base}.notes.json", []))
            ),
        })
    # Folders: every folder a recording sits in, plus empty ones the user
    # created in the GUI (kept in the config so they survive with 0 items).
    folders = {normalize_folder(i["folder"]) for i in items if i["folder"]}
    try:
        folders |= {normalize_folder(f) for f in load_config().get("recorder_folders", [])}
    except Exception:  # noqa: BLE001 — a broken config must not hide recordings
        pass
    # Every parent of a nested folder is a folder too ('Uni/VS' -> 'Uni').
    for f in list(folders):
        parts = f.split("/")
        folders.update("/".join(parts[:i]) for i in range(1, len(parts)))
    folders.discard("")
    print(json.dumps({"recordings": items, "active": active,
                      "folders": sorted(folders, key=str.casefold)}))
    return 0


def normalize_folder(path: str) -> str:
    """'Uni / Verteilte Systeme/' -> 'Uni/Verteilte Systeme'. Folders nest
    with '/'; empty segments and surrounding spaces are dropped."""
    return "/".join(seg.strip() for seg in str(path).split("/") if seg.strip())


def cmd_set_folder(args: argparse.Namespace) -> int:
    """Put a recording into a folder ('' takes it out of any folder)."""
    meta_path = RECORDINGS_DIR / f"{args.base}.meta.json"
    if not meta_path.exists():
        print(json.dumps({"error": "not_found", "base": args.base}))
        return 1
    folder = normalize_folder(args.folder or "")
    if len(folder) > 200 or "\n" in folder:
        print(json.dumps({"error": "bad_name", "base": args.base}))
        return 1
    meta = _read_json(meta_path, {})
    meta["folder_source"] = "user"  # auto-organize leaves this choice alone
    if folder:
        meta["folder"] = folder
    else:
        meta.pop("folder", None)
    _write_json(meta_path, meta)
    print(json.dumps({"base": args.base, "folder": folder}))
    return 0


def cmd_delete(args: argparse.Namespace) -> int:
    base = args.base
    _audio_path(base).unlink(missing_ok=True)  # .opus or a hub .m4a/.caf
    for suffix in (".opus", ".meta.json", ".txt", ".progress.json",
                   ".summary.md", ".notes.json", ".chapters.json", ".speakers.json",
                   ".tasks.json", ".chat.json", SEGMENTS_SUFFIX):
        (RECORDINGS_DIR / f"{base}{suffix}").unlink(missing_ok=True)
    print(json.dumps({"base": base, "status": "deleted"}))
    trigger_hub_sync()  # propagate the deletion to the hub (no-op if off)
    return 0


# ── CLI ──────────────────────────────────────────────────────────────────────

def main() -> int:
    p = argparse.ArgumentParser(description="Whisper Dictation long-form recorder")
    sub = p.add_subparsers(dest="cmd", required=True)

    s = sub.add_parser("record-start")
    s.add_argument("--source", choices=["mic", "system", "both"], default="both")
    s.add_argument("--title", default="")
    s.add_argument("--bitrate", default="32k")
    s.add_argument("--mic-device", default="", dest="mic_device")
    s.add_argument("--monitor-device", default="", dest="monitor_device")
    s.set_defaults(func=cmd_record_start)

    sub.add_parser("record-stop").set_defaults(func=cmd_record_stop)
    sub.add_parser("record-status").set_defaults(func=cmd_record_status)
    sub.add_parser("record-pause").set_defaults(func=cmd_record_pause)
    sub.add_parser("record-resume").set_defaults(func=cmd_record_resume)
    sub.add_parser("devices").set_defaults(func=cmd_devices)
    sub.add_parser("list").set_defaults(func=cmd_list)

    s = sub.add_parser("rename")
    s.add_argument("base")
    s.add_argument("--title", default="")
    s.set_defaults(func=cmd_rename)

    s = sub.add_parser("import")
    s.add_argument("path")
    s.add_argument("--title", default="")
    s.set_defaults(func=cmd_import)

    s = sub.add_parser("transcribe")
    s.add_argument("base")
    s.add_argument("--model", default="")
    s.add_argument("--restart", action="store_true")
    s.add_argument("--chunk-seconds", type=int, default=0, dest="chunk_seconds",
                   help="override chunk length (default: config recorder_chunk_seconds or 300)")
    s.add_argument("--then-summarize", default="", help="focus prompt; summarize after transcribe")
    s.set_defaults(func=cmd_transcribe)

    s = sub.add_parser("post", help="speakers/organize/chapters/note/tasks/memory only")
    s.add_argument("base")
    s.set_defaults(func=cmd_post)

    s = sub.add_parser("summarize")
    s.add_argument("base")
    s.add_argument("--focus", default="")
    s.add_argument("--label", default="", help="short tab label for the note")
    s.set_defaults(func=cmd_summarize)

    s = sub.add_parser("ask")
    s.add_argument("base")
    s.add_argument("--question", default="")
    s.set_defaults(func=cmd_ask)

    s = sub.add_parser("chapters")
    s.add_argument("base")
    s.set_defaults(func=cmd_chapters)

    s = sub.add_parser("rename-speaker")
    s.add_argument("--no-propagate", action="store_true",
                   help="don't name the same voice in other recordings")
    s.add_argument("base")
    s.add_argument("--old", required=True)
    s.add_argument("--new", required=True)
    s.set_defaults(func=cmd_rename_speaker)

    s = sub.add_parser("mark-me")
    s.add_argument("base")
    s.add_argument("--label", required=True)
    s.set_defaults(func=cmd_mark_me)

    s = sub.add_parser("reassign-speaker")
    s.add_argument("base")
    s.add_argument("--stamp", required=True)
    s.add_argument("--new", required=True)
    s.set_defaults(func=cmd_reassign_speaker)

    s = sub.add_parser("diarize")
    s.add_argument("base", nargs="?", default="")
    s.add_argument("--all", action="store_true", help="every transcribed recording")
    s.add_argument("--speakers", type=int, default=0,
                   help="exact number of speakers if known (0 = detect)")
    s.set_defaults(func=cmd_diarize)

    s = sub.add_parser("tasks")
    s.add_argument("base")
    s.set_defaults(func=cmd_tasks)

    s = sub.add_parser("assistant")
    s.add_argument("--question", required=True)
    s.set_defaults(func=cmd_assistant)

    s = sub.add_parser("task-ask")
    s.add_argument("--input", default="", help="JSON file: task, source, ref, question")
    s.add_argument("--task-id", default="", help="or: task id, answer is saved to its chat")
    s.add_argument("--question", default="")
    s.add_argument("--title", default="")
    s.set_defaults(func=cmd_task_ask)

    s = sub.add_parser("memory-forget")
    g = s.add_mutually_exclusive_group(required=True)
    g.add_argument("--id", type=int, help="eigener Fakt (Nummer hier)")
    g.add_argument("--origin", default="", help="Fakt eines anderen Rechners (seine id)")
    s.set_defaults(func=cmd_memory_forget)

    s = sub.add_parser("inbox-add")
    s.add_argument("--text", default="")
    s.add_argument("--text-file", default="")
    s.add_argument("--image", default="")
    s.add_argument("--no-learn", action="store_true")
    s.set_defaults(func=cmd_inbox_add)

    s = sub.add_parser("memory-sync")
    s.add_argument("--learn", action="store_true", help="also distil facts from new sources")
    s.add_argument("--max-learn", type=int, default=20)
    s.set_defaults(func=cmd_memory_sync)

    s = sub.add_parser("memory-search")
    s.add_argument("query")
    s.add_argument("-k", type=int, default=10)
    s.set_defaults(func=cmd_memory_search)

    s = sub.add_parser("organize")
    s.add_argument("base", nargs="?", default="")
    s.add_argument("--all", action="store_true", help="every recording")
    s.add_argument("--force", action="store_true", help="also re-file recordings that have a folder")
    s.set_defaults(func=cmd_organize)

    s = sub.add_parser("set-folder")
    s.add_argument("base")
    s.add_argument("--folder", default="")
    s.set_defaults(func=cmd_set_folder)

    s = sub.add_parser("delete")
    s.add_argument("base")
    s.set_defaults(func=cmd_delete)

    args = p.parse_args()
    # Heavy batch work (Whisper, diarization, LLM prep) runs at low priority:
    # same total compute, but typing/browsing stays smooth while it grinds.
    # record-* stays at normal priority — dropping live capture is worse.
    if args.cmd in ("transcribe", "post", "diarize", "summarize", "chapters",
                    "ask", "import", "organize", "tasks", "memory-sync"):
        try:
            os.nice(10)
        except OSError:
            pass
    try:
        return int(args.func(args))
    except KeyboardInterrupt:
        return 130


if __name__ == "__main__":
    raise SystemExit(main())
