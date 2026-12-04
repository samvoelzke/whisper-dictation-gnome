#!/usr/bin/env python3
"""Whisper Dictation settings — a libadwaita (GNOME) app.

Writes ~/.config/whisper-dictation/config.json and applies changes live via
`whisper-dictation.sh --reload` (no model reload unless model/device changed).
"""

from __future__ import annotations

import collections
import json
import math
import os
import re
import signal
import socket
import subprocess
import sys
import tempfile
from datetime import datetime
import threading
import time
from pathlib import Path

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Adw", "1")
from gi.repository import Adw, Gdk, Gio, GLib, Gtk, Pango


def detect_alsa_capture_devices() -> list[tuple[str, str]]:
    """Return list of (alsa_device_string, human_label) for all capture cards."""
    devices: list[tuple[str, str]] = [("default", "default (Systemstandard)")]
    try:
        out = subprocess.run(
            ["arecord", "--list-devices"],
            capture_output=True, text=True, check=False,
        ).stdout
        for line in out.splitlines():
            m = re.match(r"card\s+(\d+):\s+\S+\s+\[(.+?)\].*device\s+(\d+):\s+\S+\s+\[(.+?)\]", line)
            if m:
                card, card_name, dev, dev_name = m.group(1), m.group(2), m.group(3), m.group(4)
                hw = f"plughw:{card},{dev}"
                label = f"{hw}  —  {card_name} / {dev_name}"
                devices.append((hw, label))
    except Exception:
        pass
    return devices


PROJECT_ROOT = Path(__file__).resolve().parents[1]
# Config schema, load/save (atomic) and hotkey labels live in the shared core.
sys.path.insert(0, str(PROJECT_ROOT / "dictation"))
from common import (  # noqa: E402
    CLAUDE_MODELS,
    claude_status,
    DEFAULT_PER_APP_MODES,
    DICTATION_MODES,
    HISTORY_FILE,
    HOTKEY_SPECS,
    IPC_SOCKET,
    LOG_FILE,
    RECORDINGS_DIR,
    atomic_write,
    dictionary_terms,
    key_label,
    learn_corrections,
    load_config,
    rewrite_history,
    save_config,
)

DICT_MODE_OPTIONS = [(key, label) for key, (label, _prompt) in DICTATION_MODES.items()]


def ipc_call(req: dict, timeout: float = 200) -> dict:
    """Send one JSON request to the running daemon and return its reply."""
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(timeout)
    try:
        s.connect(str(IPC_SOCKET))
        s.sendall((json.dumps(req) + "\n").encode("utf-8"))
        buf = b""
        while b"\n" not in buf:
            chunk = s.recv(65536)
            if not chunk:
                break
            buf += chunk
        return json.loads(buf.decode("utf-8") or "{}")
    finally:
        s.close()


DAEMON_SCRIPT = PROJECT_ROOT / "bin" / "whisper-dictation.sh"


def read_history(limit: int = 100) -> list:
    if not HISTORY_FILE.exists():
        return []
    out = []
    try:
        for line in HISTORY_FILE.read_text(encoding="utf-8").splitlines()[-limit:]:
            line = line.strip()
            if line:
                try:
                    out.append(json.loads(line))
                except Exception:
                    pass
    except Exception:
        pass
    return out


def format_ts(ts) -> str:
    try:
        import datetime
        return datetime.datetime.fromtimestamp(float(ts)).strftime("%d.%m. %H:%M")
    except Exception:
        return ""

# turbo/large-v3/distil-large-v3 run on the OpenVINO backend (Intel GPU/NPU)
# when available; the others fall back to faster-whisper on CPU. The German
# finetune is a CTranslate2 HF model and always runs via faster-whisper.
DE_FINETUNE = "TheChola/whisper-large-v3-turbo-german-faster-whisper"
MODEL_OPTIONS = [
    ("turbo", "turbo (large-v3-turbo) — GPU"),
    (DE_FINETUNE, "Deutsch-Finetune (turbo, CPU)"),
    ("distil-large-v3", "distil-large-v3 (EN) — GPU"),
    ("large-v3", "large-v3 — GPU"),
    ("tiny", "tiny (CPU)"),
    ("base", "base (CPU)"),
    ("small", "small (CPU)"),
    ("medium", "medium (CPU)"),
    ("tiny.en", "tiny.en (CPU)"),
    ("base.en", "base.en (CPU)"),
    ("small.en", "small.en (CPU)"),
    ("medium.en", "medium.en (CPU)"),
    ("large-v2", "large-v2 (CPU)"),
]

MODEL_HINTS = {
    "turbo": "Beste Standardwahl: stark + multilingual (DE/EN gemischt), laeuft auf der Intel-GPU.",
    DE_FINETUNE: "Deutsch-Finetune (WER ~2.6%). Bestes Deutsch, aber CPU-only und schwaecher bei Englisch.",
    "distil-large-v3": "Nur Englisch, distilliert: am schnellsten. Laeuft auf der GPU.",
    "large-v3": "Hoechste Qualitaet, multilingual, GPU. Etwas langsamer als turbo.",
    "tiny": "Extrem schnell, aber die geringste Genauigkeit (CPU).",
    "base": "Etwas genauer als tiny, immer noch sehr leicht (CPU).",
    "small": "Guter Mittelweg (CPU).",
    "medium": "Deutlich genauer, aber merklich schwerer (CPU).",
    "tiny.en": "Nur Englisch, maximal leichtgewichtig (CPU).",
    "base.en": "Nur Englisch, kompakt (CPU).",
    "small.en": "Nur Englisch, guter Kompromiss (CPU).",
    "medium.en": "Nur Englisch, stark aber schwerer (CPU).",
    "large-v2": "Aelteres grosses Modell (CPU). Meist nur fuer Vergleiche.",
}

# Rich metadata for the model-picker subpage: quality/speed as 1-5 (rendered
# as real star icons, never truncated text), device, size, one-line note.
# quality/speed are relative guidance, not benchmarks.
WHISPER_MODEL_META = {
    "turbo":            {"quality": 5, "speed": 5, "device": "GPU", "size": "~1.5 GB",
                         "note": "Beste Standardwahl: stark + multilingual (DE/EN gemischt)."},
    DE_FINETUNE:        {"quality": 5, "speed": 2, "device": "CPU", "size": "~1.5 GB",
                         "note": "Deutsch-Finetune (WER ~2.6 %). Bestes Deutsch, schwächer bei EN."},
    "distil-large-v3":  {"quality": 4, "speed": 5, "device": "GPU", "size": "~1.4 GB",
                         "note": "Nur Englisch, distilliert — am schnellsten."},
    "large-v3":         {"quality": 5, "speed": 3, "device": "GPU", "size": "~3 GB",
                         "note": "Höchste Qualität, multilingual. Etwas langsamer als turbo."},
    "tiny":             {"quality": 1, "speed": 5, "device": "CPU", "size": "~75 MB",
                         "note": "Extrem schnell, geringste Genauigkeit."},
    "base":             {"quality": 2, "speed": 5, "device": "CPU", "size": "~140 MB",
                         "note": "Etwas genauer als tiny, sehr leicht."},
    "small":            {"quality": 3, "speed": 4, "device": "CPU", "size": "~460 MB",
                         "note": "Guter Mittelweg."},
    "medium":           {"quality": 4, "speed": 2, "device": "CPU", "size": "~1.5 GB",
                         "note": "Deutlich genauer, aber merklich schwerer."},
    "tiny.en":          {"quality": 1, "speed": 5, "device": "CPU", "size": "~75 MB",
                         "note": "Nur Englisch, maximal leichtgewichtig."},
    "base.en":          {"quality": 2, "speed": 5, "device": "CPU", "size": "~140 MB",
                         "note": "Nur Englisch, kompakt."},
    "small.en":         {"quality": 3, "speed": 4, "device": "CPU", "size": "~460 MB",
                         "note": "Nur Englisch, guter Kompromiss."},
    "medium.en":        {"quality": 4, "speed": 2, "device": "CPU", "size": "~1.5 GB",
                         "note": "Nur Englisch, stark aber schwerer."},
    "large-v2":         {"quality": 4, "speed": 2, "device": "CPU", "size": "~3 GB",
                         "note": "Älteres großes Modell. Meist nur für Vergleiche."},
}

# Ollama cleanup models: quality for the cleanup/notes task (1-5) + note.
LLM_MODEL_META = {
    "qwen2.5:7b":  {"quality": 5, "note": "empfohlen (DE+EN)"},
    "qwen2.5:14b": {"quality": 5, "note": "stärker, langsamer"},
    "gemma3:4b":   {"quality": 4, "note": "schnell, multilingual"},
    "qwen3:4b":    {"quality": 4, "note": "kompakt"},
    "qwen2.5:3b":  {"quality": 3, "note": "schnell"},
    "llama3.2:3b": {"quality": 2, "note": "sehr schnell, schwächer"},
}


def model_display_name(model_id: str) -> str:
    """Short human name for a model id (drops the HF org path)."""
    if model_id == DE_FINETUNE:
        return "Deutsch-Finetune (turbo)"
    return model_id


_TS_MARKER_RE = re.compile(r"^\[(\d+):(\d{2})(?::(\d{2}))?\]\s*(.*)$")


def _stamp_seconds(h_or_m: str, m_or_s: str, s: str | None) -> float:
    if s is not None:
        return int(h_or_m) * 3600 + int(m_or_s) * 60 + int(s)
    return int(h_or_m) * 60 + int(m_or_s)


def build_subtitles(transcript: str, fmt: str = "srt",
                    total_duration: float | None = None) -> str:
    """Turn a [mm:ss]-marked transcript into SRT or WebVTT. Each marked
    paragraph is one cue, running until the next paragraph's start (last cue
    to total_duration, or +5 s). Pure function — unit-testable."""
    cues: list[tuple[float, str]] = []
    for para in transcript.split("\n\n"):
        line = para.strip()
        if not line:
            continue
        m = _TS_MARKER_RE.match(line)
        if m:
            start = _stamp_seconds(m.group(1), m.group(2), m.group(3))
            text = m.group(4).strip()
        elif cues:
            # continuation without its own stamp: append to the last cue
            cues[-1] = (cues[-1][0], (cues[-1][1] + " " + line).strip())
            continue
        else:
            start, text = 0.0, line
        # strip any inline markers that survived
        text = re.sub(r"\[\d+:\d{2}(?::\d{2})?\]", "", text).strip()
        if text:
            cues.append((start, text))
    if not cues:
        return ""

    def fmt_time(sec: float, comma: bool) -> str:
        ms = int(round((sec - int(sec)) * 1000))
        s = int(sec)
        h, rem = divmod(s, 3600)
        mm, ss = divmod(rem, 60)
        sep = "," if comma else "."
        return f"{h:02d}:{mm:02d}:{ss:02d}{sep}{ms:03d}"

    comma = fmt == "srt"
    out: list[str] = [] if comma else ["WEBVTT", ""]
    for i, (start, text) in enumerate(cues):
        if i + 1 < len(cues):
            end = max(start + 1.2, cues[i + 1][0] - 0.05)
        else:
            end = start + 5.0 if total_duration is None else max(start + 1.2, total_duration)
        if comma:
            out.append(str(i + 1))
        out.append(f"{fmt_time(start, comma)} --> {fmt_time(end, comma)}")
        out.append(text)
        out.append("")
    return "\n".join(out) + "\n"


def apply_document_style(view: Gtk.TextView) -> None:
    """libadwaita 1.8 '.document' gives reading views the correct document
    font + line height automatically; '.doc-view' keeps the older custom look."""
    view.add_css_class("doc-view")
    view.add_css_class("document")  # harmless no-op on < 1.8


_TR_PARA_RE = re.compile(
    r"^\[(\d+:\d{2}(?::\d{2})?)\]\s*(?:([^:\n\[\]]{1,24}):\s+)?(.*)$", re.DOTALL)


def parse_transcript(text: str) -> list[tuple[str, str, str]]:
    """'[mm:ss] Name: text' paragraphs -> [(stamp, speaker or '', text)].
    A 'Name:' only counts as speaker if it is short (max. 3 words)."""
    out = []
    for para in text.split("\n\n"):
        p = para.strip()
        if not p:
            continue
        m = _TR_PARA_RE.match(p)
        if not m:
            out.append(("", "", p))
            continue
        stamp, name, body = m.group(1), (m.group(2) or "").strip(), m.group(3).strip()
        if name and len(name.split()) > 3:
            body, name = f"{name}: {body}", ""
        out.append((stamp, name, body))
    return out


def speaker_initials(name: str) -> str:
    if name.startswith("Sprecher ") and name[9:].strip().isdigit():
        return name[9:].strip()
    parts = [w for w in re.split(r"[\s\-]+", name) if w]
    if not parts:
        return "?"
    if name == "Ich":
        return "Ich"
    if len(parts) == 1:
        return parts[0][0].upper()
    return (parts[0][0] + parts[-1][0]).upper()


def speaker_color_classes(names: list[str]) -> dict[str, str]:
    """Stable color per speaker: 'Ich' = accent, the others in order of
    first appearance (same order as the transcript reads)."""
    classes, i = {}, 1
    for n in names:
        if n in classes:
            continue
        if n == "Ich":
            classes[n] = "spk-c0"
        else:
            classes[n] = f"spk-c{(i - 1) % 5 + 1}"
            i += 1
    return classes


def page_header(title: str, subtitle: str = "", end: Gtk.Widget | None = None):
    """Large left-aligned page title with a quiet subtitle (and optional
    actions on the right). Returns (box, subtitle_label)."""
    box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=16,
                  margin_bottom=12)
    texts = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2,
                    hexpand=True, valign=Gtk.Align.CENTER)
    head = Gtk.Label(label=title, xalign=0)
    head.add_css_class("page-title")
    texts.append(head)
    sub = Gtk.Label(label=subtitle, xalign=0, wrap=True)
    sub.add_css_class("page-subtitle")
    texts.append(sub)
    box.append(texts)
    if end is not None:
        end.set_valign(Gtk.Align.CENTER)
        box.append(end)
    return box, sub


def step_label(number: int, title: str, hint: str = "") -> Gtk.Widget:
    """'① Title  hint' — numbers a page's steps so the order is obvious."""
    box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=10)
    num = Gtk.Label(label=str(number), valign=Gtk.Align.CENTER)
    num.add_css_class("step-number")
    box.append(num)
    head = Gtk.Label(label=title, xalign=0)
    head.add_css_class("heading")
    box.append(head)
    if hint:
        sub = Gtk.Label(label=hint, xalign=0)
        sub.add_css_class("dimmed")
        box.append(sub)
    return box


def make_spinner(**kwargs):
    """Adw.Spinner (1.6+) — keeps animating under 'reduce animations' and
    stops computing when hidden — with a Gtk.Spinner fallback."""
    if hasattr(Adw, "Spinner"):
        sp = Adw.Spinner(**{k: v for k, v in kwargs.items() if k != "spinning"})
        return sp
    return Gtk.Spinner(**kwargs)


def star_box(filled: int, total: int = 5) -> Gtk.Box:
    """A row of real star icons — never truncates like text stars in a combo."""
    box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=1,
                  valign=Gtk.Align.CENTER)
    for i in range(total):
        star = Gtk.Image(icon_name="starred-symbolic" if i < filled
                         else "non-starred-symbolic")
        star.add_css_class("star-lit" if i < filled else "star-dim")
        box.append(star)
    return box


# backend + ov_device stay in config (defaults: auto -> OpenVINO GPU, with
# automatic fallback to faster-whisper CPU). They are not exposed in the GUI
# because "auto" is right for virtually everyone; power users can edit the JSON.

LANGUAGE_OPTIONS = [
    ("de", "Deutsch"),
    ("en", "English"),
    ("", "Auto-Erkennung"),
    ("fr", "Français"),
    ("es", "Español"),
    ("it", "Italiano"),
    ("nl", "Nederlands"),
    ("pt", "Português"),
]

HOTKEY_MODE_OPTIONS = [
    ("double_tap", "Doppel-Tap (start/stopp)"),
    ("push_to_talk", "Push-to-Talk (halten)"),
]

# Derived from the daemon's key table so GUI and daemon can never drift.
HOTKEY_OPTIONS = [(name, spec[0]) for name, spec in HOTKEY_SPECS.items()]

# Key whose double-tap toggles Ollama cleanup on/off ("" = disabled).
LLM_TOGGLE_OPTIONS = [("", "Aus")] + HOTKEY_OPTIONS

PASTE_OPTIONS = [
    ("auto", "Auto (Ctrl+V)"),
    ("ctrl_v", "Ctrl+V"),
    ("ctrl_shift_v", "Ctrl+Shift+V (Terminal)"),
    ("shift_insert", "Shift+Insert"),
]

# Ollama cleanup models: metadata in LLM_MODEL_META below (rendered as
# real star icons in the model expander, not truncating text).


# ── Long-form recorder (lectures / calls) ────────────────────────────────────
RECORDER_SCRIPT = PROJECT_ROOT / "bin" / "whisper-recorder.sh"


def rec_audio_path(base: str) -> Path:
    """Audio of a recording: <base>.opus for local ones; recordings synced from
    the Whisper Hub (iPhone/Mac) may be .m4a/.caf, named in meta.json."""
    opus = RECORDINGS_DIR / f"{base}.opus"
    if opus.exists():
        return opus
    try:
        name = str(json.loads((RECORDINGS_DIR / f"{base}.meta.json")
                              .read_text(encoding="utf-8")).get("audio") or "")
    except Exception:  # noqa: BLE001
        name = ""
    if name and "/" not in name and name.startswith(base + ".") \
            and (RECORDINGS_DIR / name).exists():
        return RECORDINGS_DIR / name
    return opus

REC_SOURCE_OPTIONS = [
    ("both", "Mikrofon + System-Ton (Meeting)"),
    ("system", "Nur System-Ton (Call/Video)"),
    ("mic", "Nur Mikrofon (Präsenz)"),
]
REC_SOURCE_SHORT = {"both": "Mic+System", "system": "System", "mic": "Mic",
                    "import": "Importiert"}

# Speaker-embedding models (see dictation/speaker.py EMBED_MODELS).
# Labels stay short — combo popups clip long text; details go in the subtitle.
SPK_MODEL_OPTIONS = [
    ("campplus", "Schnell (CAM++)"),
    ("eres2netv2", "Genauer (ERes2NetV2)"),
    ("resnet293", "Maximal (ResNet293)"),
]

# Recorder-specific model / quality choices, surfaced directly in the tab.
REC_MODEL_OPTIONS = [
    ("large-v3", "large-v3 — genau (empfohlen)"),
    ("turbo", "turbo — schnell"),
    ("distil-large-v3", "distil-large-v3 (nur EN)"),
]
REC_QUALITY_OPTIONS = [
    ("24k", "Sprache — klein (24 kbit)"),
    ("32k", "Standard (32 kbit)"),
    ("64k", "Hoch (64 kbit)"),
    ("96k", "Musik (96 kbit)"),
]

# Live audio visualization style (Werkbank + Rekorder).
VISUALIZER_OPTIONS = [
    ("waves", "Wellen (Lautstärke-Verlauf)"),
    ("bar", "Balken (Pegel)"),
    ("none", "Aus"),
]
_FALLBACK_ACCENT = (0.21, 0.52, 0.89)  # GNOME blue #3584e4
_accent_cache: tuple[float, float, float] | None = None
_accent_watching = False


def _invalidate_accent(*_a) -> None:
    global _accent_cache
    _accent_cache = None


def accent_rgb() -> tuple[float, float, float]:
    """The user's system accent color (GNOME setting), with a blue fallback.

    Cached: the meters redraw ~40×/s for hours, and the value only changes
    when the user picks a new accent (invalidated via notify::accent-color).
    """
    global _accent_cache, _accent_watching
    if _accent_cache is not None:
        return _accent_cache
    try:
        manager = Adw.StyleManager.get_default()
        rgba = manager.get_accent_color_rgba()
        _accent_cache = (rgba.red, rgba.green, rgba.blue)
        if not _accent_watching:
            manager.connect("notify::accent-color", _invalidate_accent)
            _accent_watching = True
    except Exception:
        _accent_cache = _FALLBACK_ACCENT
    return _accent_cache


def copy_to_clipboard(text: str) -> bool:
    """Copy via wl-copy; False if unavailable, so callers never show a false
    'kopiert ✓' toast."""
    try:
        subprocess.run(["wl-copy"], input=(text or "").encode("utf-8"), check=True)
        return True
    except (FileNotFoundError, subprocess.CalledProcessError):
        return False


def combo_row(title: str, options: list, current: str) -> Adw.ComboRow:
    row = Adw.ComboRow(title=title)
    row.set_model(Gtk.StringList.new([label for _, label in options]))
    row.set_selected(next((i for i, (v, _) in enumerate(options) if v == current), 0))
    return row


def combo_value(row: Adw.ComboRow, options: list) -> str:
    i = row.get_selected()
    return options[i][0] if 0 <= i < len(options) else ""


_APP_CSS_PROVIDER = None


def install_app_css() -> None:
    """Small app-local polish for free text editors.

    libadwaita already handles the main layout; this only makes large text
    fields look intentional instead of like plain embedded widgets.
    """
    global _APP_CSS_PROVIDER
    if _APP_CSS_PROVIDER is not None:
        return
    display = Gdk.Display.get_default()
    if display is None:
        return
    provider = Gtk.CssProvider()
    provider.load_from_data(b"""
        .editor-card {
          border: 1px solid @borders;
          border-radius: 14px;
          background: @view_bg_color;
        }
        .editor-card:focus-within {
          border-color: @accent_color;
        }
        .editor-card textview,
        .editor-card textview text {
          background: transparent;
        }
        .editor-card textview {
          padding: 4px;
        }
        /* Hero record buttons (GNOME-Sound-Recorder-style) */
        .record-circle {
          min-width: 76px;
          min-height: 76px;
          -gtk-icon-size: 30px;
        }
        .record-circle-small {
          min-width: 42px;
          min-height: 42px;
          -gtk-icon-size: 17px;
        }
        /* Idle record button: juicy solid red with a soft glow - THE button
           of the app. While recording it switches to destructive red with a
           stop icon and the sonar pulse. */
        .record-idle {
          color: #ffffff;
          background: linear-gradient(160deg, #f66151, #c01c28);
          box-shadow: 0 3px 14px alpha(#e01b24, 0.35);
        }
        .record-idle:hover {
          background: linear-gradient(160deg, #f0554a, #a51d2d);
        }
        .record-idle:active {
          background: linear-gradient(160deg, #d94b41, #8f1d28);
          box-shadow: 0 1px 6px alpha(#e01b24, 0.35);
        }
        /* Chat-style AI bar (Werkbank): one rounded pill holding the
           instruction entry and a round send button */
        .ai-bar {
          background: @view_bg_color;
          border: 1px solid alpha(@borders, 0.8);
          border-radius: 9999px;
          padding: 3px;
        }
        .ai-bar:focus-within {
          border-color: @accent_color;
        }
        .ai-bar entry,
        .ai-bar text {
          background: transparent;
          border: none;
          box-shadow: none;
        }
        .ai-send {
          min-width: 34px;
          min-height: 34px;
          -gtk-icon-size: 15px;
        }
        /* While recording: a soft sonar pulse around the button - visible
           from across the room that the mic is hot */
        @keyframes rec-pulse {
          from { box-shadow: 0 0 0 0 alpha(@error_color, 0.40); }
          to   { box-shadow: 0 0 0 16px alpha(@error_color, 0.0); }
        }
        .record-live {
          animation: rec-pulse 1.5s ease-out infinite;
        }
        /* Document-style reading views: no visible box, larger comfortable
           text - Transkript/Notizen read like an article, not a form field */
        textview.doc-view,
        textview.doc-view text {
          background: transparent;
        }
        textview.doc-view {
          font-size: 1.08em;
        }
        /* Ghost title entry in the hero: no gray box until it's used */
        entry.inline-title {
          background: transparent;
          border: none;
          box-shadow: none;
        }
        entry.inline-title:focus-within {
          background: alpha(@window_fg_color, 0.05);
          border-radius: 8px;
        }
        /* Preset chips: quiet pills instead of naked text */
        .chip {
          border-radius: 9999px;
          padding: 3px 12px;
          background: alpha(@window_fg_color, 0.07);
        }
        .chip:hover {
          color: @accent_color;
          background: alpha(@accent_bg_color, 0.12);
        }
        /* Accent-tinted chips: everything that jumps in the audio
           (chapters, cited timestamps) shares the accent color */
        .chip-accent {
          color: @accent_color;
          background: alpha(@accent_bg_color, 0.12);
        }
        .chip-accent:hover {
          background: alpha(@accent_bg_color, 0.22);
        }
        /* Model-picker star ratings (real icons, never truncate) */
        .star-lit {
          color: @accent_color;
          -gtk-icon-size: 13px;
        }
        .star-dim {
          opacity: 0.28;
          -gtk-icon-size: 13px;
        }
        .metric-caption {
          font-size: 0.82em;
        }
        /* Note tab label chip (accent pill above each note) */
        .note-chip {
          border-radius: 9999px;
          padding: 2px 10px;
          color: @accent_color;
          background: alpha(@accent_bg_color, 0.12);
          font-weight: 600;
          font-size: 0.85em;
        }
        .hero-timer {
          font-size: 2.2em;
          font-weight: 200;
        }
        .hero-hint {
          font-size: 0.85em;
        }
        /* Bottom player bar (podcast-style): the transcript is the hero,
           audio controls float in a slim rounded bar underneath */
        .player-bar {
          background: @view_bg_color;
          border: 1px solid alpha(@borders, 0.7);
          border-radius: 16px;
          padding: 2px 8px;
        }
        /* Speaker chips under the detail title (click = rename) */
        .spk-chip {
          border-radius: 9999px;
          padding: 2px 10px;
          font-size: 0.85em;
          background: alpha(@window_fg_color, 0.07);
        }
        .spk-chip:hover {
          background: alpha(@window_fg_color, 0.14);
        }
        .spk-chip-me {
          color: @accent_color;
          background: alpha(@accent_bg_color, 0.12);
        }
        .spk-chip-me:hover {
          background: alpha(@accent_bg_color, 0.22);
        }
        .head-record {
          color: #e01b24;
        }
        .player-pill {
          padding: 3px 12px 3px 3px;
          border-radius: 9999px;
          background: alpha(@window_fg_color, 0.05);
        }
        .play-btn {
          background: @accent_bg_color;
          color: @accent_fg_color;
        }
        .player-time {
          margin-left: 8px;
          font-size: 0.92em;
          opacity: 0.75;
        }
        .player-scrub {
          padding: 0;
          margin: 0 0 0 40px;
        }
        .player-scrub trough {
          min-height: 3px;
        }
        .player-scrub slider {
          min-width: 12px;
          min-height: 12px;
          margin: -5px;
        }
        .task-ai-pane {
          background: linear-gradient(160deg, alpha(@accent_bg_color, 0.06),
                                      alpha(#9141ac, 0.05));
          border-left: 1px solid alpha(@borders, 0.5);
        }
        .order-badge {
          padding: 2px 8px;
          border-radius: 9999px;
          font-size: 0.8em;
          font-weight: 700;
          color: @accent_color;
          background: alpha(@accent_bg_color, 0.12);
        }
        .task-excerpt {
          padding: 10px 12px;
          border-radius: 12px;
          background: @view_bg_color;
          font-size: 0.95em;
          line-height: 1.45;
        }
        .task-source {
          padding: 16px 18px;
          border-radius: 16px;
          background: alpha(@window_fg_color, 0.04);
        }
        .assistant-spark {
          font-size: 2.6em;
          color: @accent_color;
        }
        /* Recording detail: calm header, AI first */
        .detail-title {
          font-size: 1.75em;
          font-weight: 800;
          letter-spacing: -0.01em;
        }
        .people-btn {
          padding: 2px 8px;
          min-height: 0;
        }
        .mini-avatar {
          min-width: 22px;
          min-height: 22px;
          border-radius: 9999px;
          font-size: 0.68em;
          font-weight: 700;
          color: white;
        }
        .ov-title {
          font-weight: 700;
          font-size: 1.08em;
        }
        .ai-card {
          padding: 18px 20px;
          border-radius: 18px;
          background: linear-gradient(135deg, alpha(@accent_bg_color, 0.10),
                                      alpha(#9141ac, 0.08));
        }
        .ai-eyebrow {
          font-size: 0.78em;
          font-weight: 800;
          letter-spacing: 0.08em;
          color: @accent_color;
        }
        .ai-text {
          font-size: 1.04em;
          line-height: 1.5;
        }
        .ai-link {
          color: @accent_color;
          padding: 2px 6px;
          min-height: 0;
          font-weight: 600;
        }
        .ai-action {
          background: @accent_bg_color;
          color: @accent_fg_color;
        }
        .prio-high { color: #e01b24; }
        .prio-mid { color: #e5a50a; }
        .prio-low { color: alpha(@window_fg_color, 0.35); }
        .ai-composer {
          padding: 5px 5px 5px 16px;
          border-radius: 9999px;
          background: @view_bg_color;
          box-shadow: 0 0 0 1px alpha(@accent_bg_color, 0.35),
                      0 6px 22px alpha(@accent_bg_color, 0.14);
        }
        .ai-composer text {
          font-size: 1.04em;
          min-height: 34px;
        }
        .ai-spark {
          color: @accent_color;
          font-size: 1.15em;
          margin-right: 6px;
        }
        .ai-send {
          background: @accent_bg_color;
          color: @accent_fg_color;
        }
        .ai-chip {
          border-radius: 9999px;
          padding: 3px 12px;
          min-height: 0;
          font-size: 0.86em;
          font-weight: 500;
          background: alpha(@window_fg_color, 0.06);
        }
        .ai-chip:hover {
          background: alpha(@accent_bg_color, 0.14);
        }
        .ai-panel {
          padding: 12px 14px 14px 16px;
          border-radius: 20px;
          background: @view_bg_color;
          box-shadow: 0 0 0 1px alpha(@borders, 0.6),
                      0 10px 30px alpha(black, 0.08);
        }
        .q-bubble {
          padding: 8px 14px;
          border-radius: 18px;
          background: alpha(@accent_bg_color, 0.14);
        }
        .ai-avatar {
          min-width: 26px;
          min-height: 26px;
          border-radius: 9999px;
          color: white;
          background: linear-gradient(135deg, @accent_bg_color, #9141ac);
          font-size: 0.8em;
        }
        /* Transcript as a conversation: avatar, name, time, text */
        .tr-chat {
          padding: 12px 0 48px 0;
        }
        .tr-turn {
          padding: 12px 14px;
          border-radius: 14px;
          transition: background 200ms ease;
        }
        .tr-turn.playing {
          background: alpha(@accent_bg_color, 0.08);
        }
        .spk-avatar {
          min-width: 36px;
          min-height: 36px;
          border-radius: 9999px;
          font-weight: 700;
          font-size: 0.82em;
          color: white;
        }
        .tr-name {
          font-weight: 700;
          padding: 0 4px;
          min-height: 0;
        }
        .tr-stamp {
          font-size: 0.8em;
          font-weight: 500;
          padding: 0 6px;
          min-height: 0;
          min-width: 0;
          opacity: 0.55;
        }
        .tr-stamp:hover {
          opacity: 1;
        }
        .tr-body {
          font-size: 1.05em;
          line-height: 1.55;
        }
        .mini-avatar.spk-c0 { background: @accent_bg_color; }
        .mini-avatar.spk-c1 { background: #26a269; }
        .mini-avatar.spk-c2 { background: #e66100; }
        .mini-avatar.spk-c3 { background: #9141ac; }
        .mini-avatar.spk-c4 { background: #2190a4; }
        .mini-avatar.spk-c5 { background: #c01c28; }
        .spk-avatar.spk-c0 { background: @accent_bg_color; }
        .spk-avatar.spk-c1 { background: #26a269; }
        .spk-avatar.spk-c2 { background: #e66100; }
        .spk-avatar.spk-c3 { background: #9141ac; }
        .spk-avatar.spk-c4 { background: #2190a4; }
        .spk-avatar.spk-c5 { background: #c01c28; }
        .spk-chip.spk-c1 { color: #26a269; }
        .spk-chip.spk-c2 { color: #e66100; }
        .spk-chip.spk-c3 { color: #9141ac; }
        .spk-chip.spk-c4 { color: #2190a4; }
        .spk-chip.spk-c5 { color: #c01c28; }
        .tr-name.spk-c0 { color: @accent_color; }
        .tr-name.spk-c1 { color: #26a269; }
        .tr-name.spk-c2 { color: #e66100; }
        .tr-name.spk-c3 { color: #9141ac; }
        .tr-name.spk-c4 { color: #2190a4; }
        .tr-name.spk-c5 { color: #c01c28; }
        /* List row actions appear on hover/keyboard focus only (calm rows) */
        row .row-actions {
          opacity: 0;
          transition: opacity 150ms ease;
        }
        row:hover .row-actions,
        row:focus-within .row-actions {
          opacity: 1;
        }

        /* "Paper" design: white canvas, hairlines instead of shadows,
           generous whitespace. Named colors work on every libadwaita. */
        .paper {
          background-color: @view_bg_color;
        }
        .paper headerbar {
          background-color: @view_bg_color;
          box-shadow: none;
        }
        .paper list.boxed-list {
          background-color: @view_bg_color;
          border: 1px solid alpha(@window_fg_color, 0.08);
          border-radius: 16px;
          box-shadow: none;
        }
        .paper list.boxed-list > row {
          min-height: 64px;
        }
        .paper list.boxed-list > row:hover {
          background-color: alpha(@window_fg_color, 0.025);
        }
        .page-title {
          font-size: 1.9em;
          font-weight: 800;
          letter-spacing: -0.02em;
        }
        .page-subtitle {
          font-size: 0.95em;
          opacity: 0.55;
        }
        .paper-card {
          background-color: alpha(@window_fg_color, 0.02);
          border: 1px solid alpha(@window_fg_color, 0.08);
          border-radius: 20px;
        }
        .paper-card.editor-surface:focus-within {
          border-color: alpha(@accent_color, 0.55);
        }
        .record-circle-medium {
          min-width: 56px;
          min-height: 56px;
          -gtk-icon-size: 22px;
        }
        .record-circle-medium.record-idle {
          box-shadow: 0 2px 10px alpha(#e01b24, 0.22);
        }
        .rec-card .hero-timer {
          font-size: 1.7em;
        }
        /* Kind tiles: a soft colored square in front of every recording */
        .kind-tile {
          min-width: 40px;
          min-height: 40px;
          border-radius: 12px;
          background-color: alpha(@window_fg_color, 0.06);
          -gtk-icon-size: 18px;
        }
        .kind-meeting   { color: #3584e4; background-color: alpha(#3584e4, 0.13); }
        .kind-vorlesung { color: #a347ba; background-color: alpha(#a347ba, 0.13); }
        .kind-memo      { color: #e66100; background-color: alpha(#e66100, 0.13); }
        .kind-done      { color: #2ec27e; background-color: alpha(#2ec27e, 0.13); }
        .kind-live      { color: @error_color; background-color: alpha(@error_color, 0.12); }
        .record-pill {
          min-height: 46px;
          border-radius: 14px;
          color: #ffffff;
          font-weight: 700;
          background: #e01b24;
          box-shadow: 0 2px 10px alpha(#e01b24, 0.22);
        }
        .record-pill:hover {
          background: #c01c28;
        }
        .record-pill.record-live {
          background: #a51d2d;
        }
        .folder-expander {
          min-width: 24px;
          min-height: 24px;
          padding: 0;
        }
        .filter-chip {
          border-radius: 9999px;
          padding: 4px 14px;
        }
        .filter-chip:checked {
          background-color: @window_fg_color;
          color: @window_bg_color;
        }
        .step-number {
          min-width: 24px;
          min-height: 24px;
          border-radius: 9999px;
          background-color: @window_fg_color;
          color: @window_bg_color;
          font-size: 0.8em;
          font-weight: 800;
        }
        .history-text {
          font-size: 1.0em;
        }
        .ts-dim {
          opacity: 0.45;
          font-size: 0.85em;
        }
    """)
    Gtk.StyleContext.add_provider_for_display(
        display, provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION
    )
    _APP_CSS_PROVIDER = provider


def recorder_call(*args: str, timeout: float = 25) -> dict:
    """Run the recorder wrapper and parse its last (JSON) stdout line."""
    try:
        out = subprocess.run(
            [str(RECORDER_SCRIPT), *args],
            capture_output=True, text=True, timeout=timeout, check=False,
        )
        lines = [ln for ln in out.stdout.strip().splitlines() if ln.strip()]
        return json.loads(lines[-1]) if lines else {"error": (out.stderr.strip() or "no output")}
    except Exception as exc:  # noqa: BLE001
        return {"error": str(exc)}


def _pcm_level(data: bytes) -> float:
    """Perceptual 0..1 level from raw s16 PCM: peak → dBFS → mapped so normal
    speech fills most of the bar and loud vs quiet differ clearly. A noise gate
    keeps ambient hiss from making the waves shimmer. (A flat linear peak scale
    made everything look low + uniform on a quiet laptop mic.)"""
    data = data[: len(data) // 2 * 2]
    if not data:
        return 0.0
    try:
        peak = max((abs(s) for s in memoryview(data).cast("h")), default=0) / 32768.0
    except (ValueError, TypeError):
        return 0.0
    if peak < 0.025:                      # ~ -32 dBFS noise gate (ignores room hiss)
        return 0.0
    db = 20.0 * math.log10(peak)
    return max(0.0, min(1.0, (db + 32.0) / 28.0))   # -32 dB → 0, -4 dB → 1


def _die_with_parent():
    """preexec_fn: ask the kernel to SIGTERM this child if the GUI dies, so
    pw-record/ffplay never linger as orphans after a crash/kill."""
    try:
        import ctypes
        ctypes.CDLL("libc.so.6", use_errno=True).prctl(1, signal.SIGTERM)  # PR_SET_PDEATHSIG
    except Exception:
        pass


_MD_INLINE_RE = re.compile(r"(\*\*.+?\*\*|\*[^*\n]+?\*|`[^`\n]+?`)")


def _md_ensure_tags(buf: Gtk.TextBuffer) -> None:
    if buf.get_tag_table().lookup("md-h1") is not None:
        return
    r, g, b = accent_rgb()
    rgba = Gdk.RGBA()
    rgba.red, rgba.green, rgba.blue, rgba.alpha = r, g, b, 1.0
    # Headings use weight+size for hierarchy (HIG: don't lean on accent color
    # for structure); only the bullet glyph carries a touch of accent.
    buf.create_tag("md-h1", weight=800, scale=1.4)
    buf.create_tag("md-h2", weight=800, scale=1.22)
    buf.create_tag("md-h3", weight=700, scale=1.08)
    buf.create_tag("md-bold", weight=700)
    buf.create_tag("md-italic", style=Pango.Style.ITALIC)
    buf.create_tag("md-code", family="monospace")
    bullet = buf.create_tag("md-bullet", weight=700)
    bullet.set_property("foreground-rgba", rgba)


def _md_insert(buf: Gtk.TextBuffer, text: str, tags: tuple = ()) -> None:
    if not text:
        return
    if tags:
        buf.insert_with_tags_by_name(buf.get_end_iter(), text, *tags)
    else:
        buf.insert(buf.get_end_iter(), text)


def render_markdown(view: Gtk.TextView, text: str) -> None:
    """Lightweight Markdown rendering into a TextView — headings, bullets,
    bold/italic/code. Enough for LLM summaries, no external dependencies."""
    buf = view.get_buffer()
    buf.set_text("")
    _md_ensure_tags(buf)

    def insert_inline(line: str, extra: tuple = ()) -> None:
        pos = 0
        for m in _MD_INLINE_RE.finditer(line):
            _md_insert(buf, line[pos:m.start()], extra)
            token = m.group(0)
            if token.startswith("**"):
                _md_insert(buf, token[2:-2], extra + ("md-bold",))
            elif token.startswith("`"):
                _md_insert(buf, token[1:-1], extra + ("md-code",))
            else:
                _md_insert(buf, token[1:-1], extra + ("md-italic",))
            pos = m.end()
        _md_insert(buf, line[pos:], extra)

    for raw_line in text.splitlines():
        line = raw_line.rstrip()
        stripped = line.strip()
        if stripped in ("---", "***", "___"):
            continue  # horizontal rules add nothing in a notes card
        if stripped.startswith("#"):
            level = len(stripped) - len(stripped.lstrip("#"))
            tag = "md-h1" if level == 1 else ("md-h2" if level == 2 else "md-h3")
            insert_inline(stripped.lstrip("#").strip(), (tag,))
        elif re.match(r"^[-*+]\s+", stripped):
            indent = (len(line) - len(line.lstrip())) // 2
            _md_insert(buf, "    " * indent)
            _md_insert(buf, "•  ", ("md-bullet",))
            insert_inline(re.sub(r"^[-*+]\s+", "", stripped))
        else:
            insert_inline(line)
        _md_insert(buf, "\n")


_LIVE_MD_TAGS = ("md-h1", "md-h2", "md-h3", "md-bold", "md-italic",
                 "md-code", "md-bullet", "md-hidden")


def apply_live_markdown(view: Gtk.TextView) -> None:
    """Obsidian-style live preview on a raw-Markdown buffer: syntax tokens
    (#, **, `) are styled AND hidden — except on the line the cursor is on,
    where the source shows for editing. The buffer always holds the raw
    Markdown, so saving/copying loses nothing."""
    buf = view.get_buffer()
    _md_ensure_tags(buf)
    if buf.get_tag_table().lookup("md-hidden") is None:
        buf.create_tag("md-hidden", invisible=True)
    start, end = buf.get_bounds()
    table = buf.get_tag_table()
    for name in _LIVE_MD_TAGS:
        buf.remove_tag(table.lookup(name), start, end)
    text = buf.get_text(start, end, True)
    cursor = buf.get_iter_at_mark(buf.get_insert()).get_offset()

    def apply(tag: str, s: int, e: int) -> None:
        buf.apply_tag_by_name(tag, buf.get_iter_at_offset(s), buf.get_iter_at_offset(e))

    offset = 0
    for line in text.split("\n"):
        line_end = offset + len(line)
        on_cursor_line = offset <= cursor <= line_end
        m = re.match(r"^(#{1,6})\s+", line)
        if m:
            level = len(m.group(1))
            tag = "md-h1" if level == 1 else ("md-h2" if level == 2 else "md-h3")
            apply(tag, offset, line_end)
            if not on_cursor_line:
                apply("md-hidden", offset, offset + m.end())
        else:
            mb = re.match(r"^(\s*)[-*+]\s", line)
            if mb:
                apply("md-bullet", offset + len(mb.group(1)), offset + len(mb.group(1)) + 1)
        offset = line_end + 1

    for m in _MD_INLINE_RE.finditer(text):
        s, e = m.span()
        token = m.group(0)
        if token.startswith("**"):
            inner, width, tag = (s + 2, e - 2), 2, "md-bold"
        elif token.startswith("`"):
            inner, width, tag = (s + 1, e - 1), 1, "md-code"
        else:
            inner, width, tag = (s + 1, e - 1), 1, "md-italic"
        apply(tag, *inner)
        if not (s <= cursor <= e):
            apply("md-hidden", s, s + width)
            apply("md-hidden", e - width, e)


def attach_live_markdown(view: Gtk.TextView) -> None:
    """Re-decorate (debounced via idle) on every edit or cursor move."""
    buf = view.get_buffer()
    pending: dict = {"queued": False}

    def run() -> bool:
        pending["queued"] = False
        apply_live_markdown(view)
        return False

    def queue(*_a) -> None:
        if not pending["queued"]:
            pending["queued"] = True
            GLib.idle_add(run)

    buf.connect("changed", queue)
    buf.connect("notify::cursor-position", queue)
    queue()


def pw_record_cmd(device: str) -> list[str]:
    """Build the pw-record command for a capture target.

    pw-record cannot resolve Pulse-style '<sink>.monitor' names — it silently
    falls back to the DEFAULT SOURCE (the mic!), so a 'System' meter would
    show microphone waves. Monitors are captured from the sink node itself
    via stream.capture.sink=true (verified against a test tone).
    """
    cmd = ["pw-record"]
    if device.endswith(".monitor"):
        cmd += ["--target", device[: -len(".monitor")], "-P", "stream.capture.sink=true"]
    else:
        cmd += ["--target", device]
    return cmd + ["--rate", "16000", "--channels", "1", "--format", "s16", "-"]


def default_source_name() -> str:
    """The default PipeWire mic source name (for live meters)."""
    try:
        return subprocess.run(["pactl", "get-default-source"],
                              capture_output=True, text=True, check=False).stdout.strip()
    except Exception:
        return ""


def fmt_duration(seconds: float) -> str:
    seconds = int(seconds or 0)
    h, rem = divmod(seconds, 3600)
    m, s = divmod(rem, 60)
    return f"{h}:{m:02d}:{s:02d}" if h else f"{m}:{s:02d}"


def fmt_size(num_bytes: int) -> str:
    if num_bytes < 1024 * 1024:
        return f"{max(1, round(num_bytes / 1024))} KB"
    mb = num_bytes / (1024 * 1024)
    return f"{mb:.0f} MB" if mb >= 10 else f"{mb:.1f} MB"


GERMAN_MONTHS = ("Januar", "Februar", "März", "April", "Mai", "Juni", "Juli",
                 "August", "September", "Oktober", "November", "Dezember")
GERMAN_MONTHS_SHORT = ("Jan.", "Feb.", "März", "Apr.", "Mai", "Juni", "Juli",
                       "Aug.", "Sep.", "Okt.", "Nov.", "Dez.")
GERMAN_WEEKDAYS = ("Montag", "Dienstag", "Mittwoch", "Donnerstag", "Freitag",
                   "Samstag", "Sonntag")


def date_bucket(created_iso: str) -> str:
    """Group label for the recordings list: Heute, Gestern, the weekday for
    the last week, then one group per month ("November 2026")."""
    import datetime as _dt
    try:
        d = _dt.datetime.fromisoformat(created_iso).date()
    except (ValueError, TypeError):
        return "Ohne Datum"
    today = _dt.date.today()
    if d == today:
        return "Heute"
    if d == today - _dt.timedelta(days=1):
        return "Gestern"
    if today - _dt.timedelta(days=6) <= d < today:
        return GERMAN_WEEKDAYS[d.weekday()]
    return f"{GERMAN_MONTHS[d.month - 1]} {d.year}"


def date_short(created_iso: str) -> str:
    """'13:16 Uhr' for the last week, '18. Nov.' this year, else with year."""
    import datetime as _dt
    try:
        dt = _dt.datetime.fromisoformat(created_iso)
    except (ValueError, TypeError):
        return ""
    today = _dt.date.today()
    if dt.date() >= today - _dt.timedelta(days=6):
        return f"{dt:%H:%M} Uhr"
    label = f"{dt.day}. {GERMAN_MONTHS_SHORT[dt.month - 1]}"
    return label if dt.year == today.year else f"{label} {dt.year}"


def key_options(base: list, current: str) -> list:
    """Return base options, appending the current key if it's a captured one."""
    opts = list(base)
    if current and current not in [v for v, _ in opts]:
        opts.append((current, key_label(current)))
    return opts


def daemon_running() -> bool:
    result = subprocess.run(
        [str(DAEMON_SCRIPT), "--status"],
        capture_output=True, text=True, check=False,
    )
    return result.stdout.strip() == "running"


# One-click instructions for the workbench (the free-text field stays for custom).
WB_PRESETS = [
    ("Strukturieren", "Strukturiere den Text übersichtlich, mit Absätzen oder Stichpunkten wo sinnvoll."),
    ("Formeller", "Schreibe den Text formeller."),
    ("Freundlicher", "Schreibe den Text freundlicher."),
    ("Menschlicher", "Schreibe den Text natürlicher und menschlicher, weniger steif."),
    ("Kürzer", "Fasse den Text kürzer, ohne Wichtiges zu verlieren."),
    ("Zusammenfassen", "Fasse den Text in wenigen Sätzen zusammen."),
    ("Korrigieren", "Korrigiere nur Rechtschreibung, Grammatik und Zeichensetzung."),
    ("Stichpunkte", "Formuliere den Text als Stichpunkt-Liste."),
    ("Englisch", "Übersetze den Text ins Englische."),
]


class AudioVisualizer(Gtk.DrawingArea):
    """Live mic/audio visualization: a scrolling volume waveform ("waves") or a
    single fill bar ("bar"). Feed it 0..1 levels via push(); choose the look via
    set_mode(); reset() clears it."""

    def __init__(self, mode: str = "waves", height: int = 46):
        super().__init__()
        self._mode = mode
        self._level = 0.0
        self._silent_runs = 0
        self._visible_bars = 250
        self._history = collections.deque(maxlen=400)
        self.set_content_height(height)
        self.set_hexpand(True)
        self.add_css_class("card")
        self.set_draw_func(self._draw)

    def set_mode(self, mode: str) -> None:
        self._mode = mode
        self.queue_draw()

    def push(self, level: float) -> None:
        self._level = max(0.0, min(1.0, level))
        self._history.append(self._level)
        # Skip redrawing once the view is fully silent: a flat line scrolling
        # flat looks identical, so this cuts idle CPU/stutter to ~nothing.
        if self._level <= 0.0:
            self._silent_runs += 1
            if self._silent_runs > self._visible_bars + 2:
                return   # visible area has fully scrolled to flat
        else:
            self._silent_runs = 0
        self.queue_draw()

    def reset(self) -> None:
        self._level = 0.0
        self._history.clear()
        self.queue_draw()

    # The visualizer only runs while the mic is hot, so it speaks the same
    # color as the record button: recording red, not the accent blue.
    REC_RGB = (0xE0 / 255, 0x1B / 255, 0x24 / 255)

    def _draw(self, _area, cr, width, height) -> None:
        r, g, b = self.REC_RGB
        if self._mode == "bar":
            cr.set_source_rgba(r, g, b, 0.16)
            cr.rectangle(0, height * 0.30, width, height * 0.40)
            cr.fill()
            cr.set_source_rgba(r, g, b, 0.95)
            cr.rectangle(0, height * 0.30, max(2.0, width * self._level), height * 0.40)
            cr.fill()
            return
        # waves: centered bars, newest on the right, scrolling left
        mid = height / 2.0
        step = 4.0           # px per sample (bar + gap)
        bar_w = 2.0
        n = max(1, int(width / step))
        self._visible_bars = n
        hist = list(self._history)[-n:]
        for i, lvl in enumerate(hist):
            x = width - (len(hist) - i) * step
            bh = max(2.0, lvl * (height - 4))
            # older samples fade out towards the left edge
            age = (width - x) / max(1.0, width)
            cr.set_source_rgba(r, g, b, 0.95 - 0.6 * age)
            cr.rectangle(x, mid - bh / 2.0, bar_w, bh)
            cr.fill()


class LevelMeter:
    """Reads peak levels from a PipeWire device via pw-record and calls
    `callback(level)` on the GTK main thread (~20 Hz). No numpy/audioop needed."""

    def __init__(self, callback):
        self._cb = callback
        self._stop = None
        self._proc = None

    def start(self, device: str) -> None:
        self.stop()
        if not device:
            return
        stop = threading.Event()
        self._stop = stop

        def work():
            try:
                proc = subprocess.Popen(
                    pw_record_cmd(device),
                    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                    preexec_fn=_die_with_parent)
            except FileNotFoundError:
                return
            self._proc = proc
            while not stop.is_set():
                data = proc.stdout.read(1600)   # ~50 ms blocks -> ~20 Hz
                if not data:
                    break
                level = _pcm_level(data)
                if not stop.is_set():
                    GLib.idle_add(self._cb, level)
            try:
                proc.terminate()
            except Exception:
                pass

        threading.Thread(target=work, daemon=True).start()

    def stop(self) -> None:
        if self._stop is not None:
            self._stop.set()
            self._stop = None
        if self._proc is not None:
            try:
                self._proc.terminate()
            except Exception:
                pass
            self._proc = None


class WorkbenchView(Gtk.Box):
    """Dictate into a scratchpad, then give the AI free-form instructions."""

    def __init__(self, toast_cb=None):
        super().__init__(orientation=Gtk.Orientation.VERTICAL, spacing=12,
                         margin_top=24, margin_bottom=24, margin_start=32, margin_end=32)
        self.rec_proc: subprocess.Popen | None = None
        self.rec_wav: str | None = None
        self._toast_cb = toast_cb
        self._dictated_original = ""  # last raw dictation, for auto-learning

        clamp = Adw.Clamp(maximum_size=880, tightening_threshold=720)
        clamp.set_vexpand(True)
        self.append(clamp)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12)
        clamp.set_child(box)
        self._rec_target = "text"   # where the next dictation goes: text | instr

        header, _sub = page_header(
            "Diktieren", "Erst sprechen, dann die KI den Text verbessern lassen.")
        header.set_margin_bottom(14)
        box.append(header)

        # ── Step 1: the text ─────────────────────────────────────────────
        box.append(step_label(1, "Dein Text", "sprechen oder tippen"))
        scroller = Gtk.ScrolledWindow(vexpand=True)
        self.text_view = Gtk.TextView(
            wrap_mode=Gtk.WrapMode.WORD_CHAR,
            top_margin=24, bottom_margin=16, left_margin=28, right_margin=28,
            pixels_above_lines=4, pixels_inside_wrap=6,
        )
        apply_document_style(self.text_view)
        scroller.set_child(self.text_view)
        # Empty stage instead of a tiny placeholder line (vanishes on typing).
        overlay = Gtk.Overlay(vexpand=True)
        overlay.set_child(scroller)
        stage = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6,
                        halign=Gtk.Align.CENTER, valign=Gtk.Align.CENTER)
        stage_title = Gtk.Label(label="Sprich einfach los.")
        stage_title.add_css_class("title-2")
        stage_title.add_css_class("dimmed")
        stage.append(stage_title)
        stage_sub = Gtk.Label(
            label="Roter Knopf unten oder Strg+R. Tippen geht auch.",
            justify=Gtk.Justification.CENTER)
        stage_sub.add_css_class("dimmed")
        stage.append(stage_sub)
        self._placeholder = stage
        self._placeholder.set_can_target(False)  # clicks fall through to the editor
        overlay.add_overlay(self._placeholder)
        self.text_view.get_buffer().connect("changed", self._on_buffer_changed)

        # Bottom bar of the card: record button, live signal, status, tools.
        bar = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=14,
                      margin_start=20, margin_end=16, margin_bottom=16, margin_top=4)
        self.rec_btn = Gtk.Button(icon_name="media-record-symbolic",
                                  valign=Gtk.Align.CENTER)
        self.rec_btn.add_css_class("circular")
        self.rec_btn.add_css_class("record-circle-medium")
        self.rec_btn.add_css_class("record-idle")
        self.rec_btn.set_tooltip_text("Aufnehmen (Strg+R)")
        self.rec_btn.connect("clicked", self._dictate_text)
        bar.append(self.rec_btn)
        # Live signal right next to the button: recording red, scrolling left.
        self._viz = AudioVisualizer(mode=str(load_config().get("audio_visualizer", "waves")), height=44)
        self._viz.remove_css_class("card")
        self._viz.set_visible(False)
        self._viz.set_valign(Gtk.Align.CENTER)
        bar.append(self._viz)
        status_row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6,
                             valign=Gtk.Align.CENTER)
        self.spinner = make_spinner(visible=False)
        status_row.append(self.spinner)
        self.status = Gtk.Label(label="Bereit", visible=False)  # idle says nothing
        self.status.add_css_class("dimmed")
        status_row.append(self.status)
        bar.append(status_row)
        spacer = Gtk.Box(hexpand=True)
        bar.append(spacer)
        self._spacer = spacer
        editor_head = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=4,
                              valign=Gtk.Align.CENTER, visible=False)
        self._editor_head = editor_head
        self._count_lbl = Gtk.Label(label="", margin_end=8)
        self._count_lbl.add_css_class("caption")
        self._count_lbl.add_css_class("dimmed")
        editor_head.append(self._count_lbl)
        self._copy_btn = Gtk.Button(label="Kopieren", valign=Gtk.Align.CENTER)
        self._copy_btn.connect("clicked", self._copy)
        editor_head.append(self._copy_btn)
        self._clear_btn = Gtk.Button(label="Leeren", valign=Gtk.Align.CENTER)
        self._clear_btn.add_css_class("flat")
        self._clear_btn.connect("clicked", lambda *_: self._set_text(""))
        editor_head.append(self._clear_btn)
        bar.append(editor_head)

        card = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, vexpand=True)
        card.add_css_class("paper-card")
        card.add_css_class("editor-surface")
        card.set_overflow(Gtk.Overflow.HIDDEN)
        card.append(overlay)
        card.append(bar)
        box.append(card)
        self._meter = LevelMeter(self._viz.push)

        # ── Step 2: improve with AI ──────────────────────────────────────
        step2 = step_label(2, "Mit KI verbessern", "sag oder schreib, was sich ändern soll")
        step2.set_margin_top(14)
        box.append(step2)
        instr_row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        instr_row.add_css_class("ai-bar")
        # Speak the instruction instead of typing it.
        self.instr_mic = Gtk.Button(icon_name="audio-input-microphone-symbolic",
                                    valign=Gtk.Align.CENTER)
        self.instr_mic.add_css_class("circular")
        self.instr_mic.add_css_class("flat")
        self.instr_mic.add_css_class("ai-send")
        self.instr_mic.set_tooltip_text("Anweisung einsprechen")
        self.instr_mic.connect("clicked", self._dictate_instruction)
        instr_row.append(self.instr_mic)
        self.instr = Gtk.Entry(hexpand=True)
        self.instr.set_placeholder_text("z. B. „mach eine freundliche E-Mail daraus“")
        self.instr.connect("activate", self._run_instruction)
        instr_row.append(self.instr)
        self.send_btn = Gtk.Button(icon_name="go-up-symbolic",
                                   valign=Gtk.Align.CENTER)
        self.send_btn.add_css_class("circular")
        self.send_btn.add_css_class("suggested-action")
        self.send_btn.add_css_class("ai-send")
        self.send_btn.set_tooltip_text("Ausführen")
        self.send_btn.connect("clicked", self._run_instruction)
        instr_row.append(self.send_btn)
        box.append(instr_row)

        # Suggestion chips under the bar (Adw.WrapBox wraps uneven chips).
        if hasattr(Adw, "WrapBox"):
            presets = Adw.WrapBox(child_spacing=6, line_spacing=6,
                                  margin_top=4)
        else:
            presets = Gtk.FlowBox(
                selection_mode=Gtk.SelectionMode.NONE,
                column_spacing=6, row_spacing=6, max_children_per_line=12,
                margin_top=4,
            )
        for label, instruction in WB_PRESETS:
            chip = Gtk.Button(label=label)
            chip.add_css_class("flat")
            chip.add_css_class("chip")
            chip.connect("clicked", lambda _b, i=instruction: self._do_instruct(i))
            presets.append(chip)
        box.append(presets)

    def _on_buffer_changed(self, buf) -> None:
        chars = buf.get_char_count()
        self._placeholder.set_visible(chars == 0)
        self._editor_head.set_visible(chars > 0)
        if chars == 0:
            self._count_lbl.set_label("")
            return
        words = len(buf.get_text(buf.get_start_iter(), buf.get_end_iter(),
                                 False).split())
        self._count_lbl.set_label(f"{words} Wörter · {chars} Zeichen")

    def _start_viz(self) -> None:
        mode = str(load_config().get("audio_visualizer", "waves"))
        self._viz.set_mode(mode)
        if mode == "none":
            self._viz.set_visible(False)
            return
        self._viz.reset()
        self._viz.set_visible(True)
        self._meter.start(default_source_name())

    def _stop_viz(self) -> None:
        self._meter.stop()
        self._viz.reset()
        self._viz.set_visible(False)

    def _text(self) -> str:
        buf = self.text_view.get_buffer()
        return buf.get_text(buf.get_start_iter(), buf.get_end_iter(), False).strip()

    def _set_text(self, text: str) -> None:
        self.text_view.get_buffer().set_text(text)

    def _set_status(self, text: str, error: bool = False, busy: bool = False) -> None:
        """One status line: gray for state, red for errors, spinner while busy.
        The idle 'Bereit' says nothing and stays hidden."""
        self.status.set_text(text)
        self.status.set_visible(bool(text) and (text != "Bereit" or busy or error))
        if error:
            self.status.remove_css_class("dimmed")
            self.status.add_css_class("error")
        else:
            self.status.remove_css_class("error")
            self.status.add_css_class("dimmed")
        self.spinner.set_visible(busy)
        if hasattr(self.spinner, "set_spinning"):  # Gtk.Spinner fallback only
            self.spinner.set_spinning(busy)

    def _dictate_text(self, *_a) -> None:
        if self.rec_proc is None:
            self._rec_target = "text"
        self._toggle_record()

    def _dictate_instruction(self, *_a) -> None:
        """Mic in the AI bar: speak the instruction instead of typing it."""
        if self.rec_proc is None:
            self._rec_target = "instr"
        self._toggle_record()

    def _rec_button(self) -> Gtk.Button:
        return self.instr_mic if self._rec_target == "instr" else self.rec_btn

    def _toggle_record(self, *_a) -> None:
        if self.rec_proc is None:
            handle = tempfile.NamedTemporaryFile(
                prefix="whisper-werkbank-", suffix=".wav", delete=False,
            )
            handle.close()
            self.rec_wav = handle.name
            device = str(load_config().get("record_device", "default"))
            try:
                self.rec_proc = subprocess.Popen([
                    "arecord", "-q", "-D", device, "-f", "S16_LE",
                    "-r", "16000", "-c", "1", "-t", "wav", self.rec_wav,
                ], preexec_fn=_die_with_parent)  # dies with the GUI, never orphans the mic
            except FileNotFoundError:
                self._set_status("arecord fehlt (alsa-utils installieren)", error=True)
                return
            except Exception as exc:
                self._set_status(f"arecord-Fehler: {exc}", error=True)
                return
            btn = self._rec_button()
            btn.set_icon_name("media-playback-stop-symbolic")
            btn.set_tooltip_text("Stopp (Strg+R)")
            btn.remove_css_class("record-idle")
            btn.remove_css_class("flat")
            btn.add_css_class("destructive-action")
            btn.add_css_class("record-live")
            self._set_status("Hört zu …" if self._rec_target == "text"
                             else "Sprich deine Anweisung …")
            if self._rec_target == "text":
                self._start_viz()
            return

        try:
            self.rec_proc.send_signal(signal.SIGINT)
            self.rec_proc.wait(timeout=3)
        except Exception:
            pass
        self.rec_proc = None
        self._stop_viz()
        btn = self._rec_button()
        btn.remove_css_class("destructive-action")
        btn.remove_css_class("record-live")
        if btn is self.rec_btn:
            btn.set_icon_name("media-record-symbolic")
            btn.set_tooltip_text("Aufnehmen (Strg+R)")
            btn.add_css_class("record-idle")
        else:
            btn.set_icon_name("audio-input-microphone-symbolic")
            btn.set_tooltip_text("Anweisung einsprechen")
            btn.add_css_class("flat")
        self._set_status("Transkribiere …", busy=True)
        wav = self.rec_wav

        def work():
            try:
                r = ipc_call({"cmd": "transcribe", "wav": wav})
            except Exception as exc:
                r = {"error": str(exc)}
            finally:
                try:
                    os.unlink(wav)
                except OSError:
                    pass
            GLib.idle_add(self._after_transcribe, r)
        threading.Thread(target=work, daemon=True).start()

    def _after_transcribe(self, r: dict) -> bool:
        if "error" in r:
            self._set_status(f"Fehler: {r['error']}", error=True)
            return False
        text = str(r.get("text", "")).strip()
        if self._rec_target == "instr":
            # Spoken instruction: show it in the bar and run it right away.
            self._rec_target = "text"
            self.instr.set_text(text)
            self._set_status("Bereit" if text else "Nichts erkannt")
            if text and self._text():
                self._do_instruct(text)
            return False
        cur = self._text()
        joined = (cur + " " + text).strip() if cur else text
        self._set_text(joined)
        # Remember this dictation so edits before copying can be learned.
        self._dictated_original = joined
        self._set_status("Bereit" if text else "Nichts erkannt")
        return False

    def _run_instruction(self, *_a) -> None:
        self._do_instruct(self.instr.get_text().strip())

    def _do_instruct(self, instruction: str) -> None:
        text = self._text()
        if not text:
            self._set_status("Erst etwas aufnehmen oder eingeben.")
            return
        if not instruction:
            return
        self.send_btn.set_sensitive(False)
        self._set_status("KI arbeitet …", busy=True)

        def work():
            try:
                r = ipc_call({"cmd": "instruct", "text": text, "instruction": instruction})
            except Exception as exc:
                r = {"error": str(exc)}
            GLib.idle_add(self._after_instruct, r)
        threading.Thread(target=work, daemon=True).start()

    def _after_instruct(self, r: dict) -> bool:
        self.send_btn.set_sensitive(True)
        if "error" in r:
            self._set_status(f"Fehler: {r['error']}", error=True)
            return False
        self._set_text(str(r.get("text", "")).strip())
        self.instr.set_text("")
        self._set_status("Bereit")
        return False

    def _copy(self, *_a) -> None:
        ok = copy_to_clipboard(self._text())
        if self._toast_cb:
            self._toast_cb("In Zwischenablage kopiert ✓" if ok else "Kopieren fehlgeschlagen (wl-copy fehlt?)")
        self._maybe_learn()

    def _maybe_learn(self) -> None:
        """Copy is the 'this is final' signal: diff the edited text against
        the original dictation and offer to remember recurring word fixes."""
        if not load_config().get("learn_corrections", True):
            return
        original, final = self._dictated_original, self._text()
        self._dictated_original = final  # don't re-offer the same diff
        if not original or original == final:
            return
        pairs = learn_corrections(original, final)
        # Skip pairs already in the replacement table.
        existing = {str(k).lower() for k in (load_config().get("replacements") or {})}
        pairs = {w: r for w, r in pairs.items() if w.lower() not in existing}
        if pairs:
            self._offer_corrections(pairs)

    def _offer_corrections(self, pairs: dict) -> None:
        listing = "\n".join(f"•  {w}  →  {r}" for w, r in pairs.items())
        dlg = Adw.AlertDialog(
            heading="Korrekturen ins Wörterbuch übernehmen?",
            body=f"Diese Änderungen könnten wiederkehrende Fehlerkennungen sein:\n\n{listing}")
        dlg.add_response("no", "Nein")
        dlg.add_response("yes", "Übernehmen")
        dlg.set_response_appearance("yes", Adw.ResponseAppearance.SUGGESTED)

        def on_resp(_d, resp):
            if resp != "yes":
                return
            cfg = load_config()
            repl = dict(cfg.get("replacements") or {})
            repl.update(pairs)
            cfg["replacements"] = repl
            save_config(cfg)
            subprocess.run([str(DAEMON_SCRIPT), "--reload"], capture_output=True, check=False)
            if self._toast_cb:
                self._toast_cb(f"{len(pairs)} Korrektur(en) gelernt ✓")

        dlg.connect("response", on_resp)
        root = self.get_root()
        if root is not None:
            dlg.present(root)


class RecorderView(Gtk.Box):
    """Long-form recorder: live meters, visible options, per-recording detail page.

    Built for hour-long lectures/calls where a crash must not lose everything.
    Uses an Adw.NavigationView so the recordings list and a full detail page
    (audio player, editable transcript, notes, actions) share one tab.
    """

    def __init__(self, toast_cb=None, folders_cb=None):
        super().__init__(orientation=Gtk.Orientation.VERTICAL, spacing=0)
        self._toast_cb = toast_cb
        self._folders_cb = folders_cb
        self._folder_filter: str | None = None
        self._kind_filter = "all"
        self._search = ""
        self._items: list = []
        self._all_folders: list = []
        self._busy: set[str] = set()
        self._busy_action: dict = {}          # base -> "transcribe" | "summarize"
        self._busy_started: dict = {}         # base -> monotonic start (for ETA)
        self._prog_cp: dict = {}              # base -> (seconds_done, wall) last checkpoint
        self._rows_by_base: dict = {}
        self._recording_base = None
        self._rec_start = 0.0
        self._paused = False
        self._frozen = 0.0
        self._timer_id = None
        self._poll_id = None
        # live meters
        self._meters_on = False
        self._meter_procs: list = []
        self._meter_stops: list = []
        self._mic_viz = None
        self._sys_viz = None
        self._default_mic = ""
        self._default_monitor = ""
        self._devices_loaded = False
        self._loading_devices = False
        # detail page
        self._detail_base = None
        self._detail: dict = {}
        self._play_proc = None
        self._play_timer = None
        self._play_start = 0.0
        self._media = None              # native detail player (Gtk.MediaFile)
        self._qa_busy = False           # one transcript question at a time
        # inline row preview (one at a time)
        self._preview_media = None
        self._preview_base = None
        self._preview_btn = None

        self.nav = Adw.NavigationView()
        self.append(self.nav)
        self._list_page = Adw.NavigationPage(title="Aufnahmen", child=self._build_list_page())
        self.nav.add(self._list_page)
        self.nav.connect("popped", self._on_popped)

        # Drop any audio/video file onto the tab to import + transcribe it.
        drop = Gtk.DropTarget.new(Gdk.FileList, Gdk.DragAction.COPY)
        drop.connect("drop", self._on_file_drop)
        self.add_controller(drop)

    # ── tab lifecycle (called by the window) ─────────────────────────────────
    def on_shown(self):
        self.refresh()
        if self._detail_base is not None:
            return
        if self._devices_loaded:
            if self._recording_base is not None and not self._paused:
                self._start_meters()
            else:
                self._stop_meters()
        else:
            self._load_devices_async(then_start_meters=self._recording_base is not None and not self._paused)

    def on_hidden(self):
        self._stop_meters()
        self._stop_play()

    # ── small helpers ────────────────────────────────────────────────────────
    _combo = staticmethod(combo_row)
    _cv = staticmethod(combo_value)

    def _rec_button_state(self, recording: bool, saving: bool = False) -> None:
        if saving:
            self.rec_btn.set_icon_name("media-playback-stop-symbolic")
            self.rec_btn.set_tooltip_text("Speichere …")
            return
        if recording:
            self.rec_btn.set_icon_name("media-playback-stop-symbolic")
            self.rec_btn.set_tooltip_text("Aufnahme stoppen")
            self.rec_btn.remove_css_class("record-idle")
            self.rec_btn.add_css_class("destructive-action")
            self.rec_btn.add_css_class("record-live")
            self.title_row.set_visible(True)
        else:
            self.rec_btn.set_icon_name("media-record-symbolic")
            self.rec_btn.set_tooltip_text("Aufnahme starten")
            self.rec_btn.remove_css_class("destructive-action")
            self.rec_btn.remove_css_class("record-live")
            self.rec_btn.add_css_class("record-idle")
            self.title_row.set_visible(False)

    def _pause_button_state(self, paused: bool) -> None:
        self.pause_btn.set_icon_name(
            "media-playback-start-symbolic" if paused else "media-playback-pause-symbolic")
        self.pause_btn.set_tooltip_text("Fortsetzen" if paused else "Pause")

    def _toast(self, t):
        if self._toast_cb:
            self._toast_cb(t)

    def _persist(self, k, v):
        cfg = load_config()
        cfg[k] = v
        save_config(cfg)

    def _copy(self, text):
        ok = copy_to_clipboard(text or "")
        self._toast("In Zwischenablage kopiert ✓" if ok else "Kopieren fehlgeschlagen (wl-copy fehlt?)")

    def _load_devices_async(self, then_start_meters: bool = False):
        """Enumerate capture devices off the main thread (the call is ~180 ms),
        so opening the tab never blocks. Populates the combos when ready."""
        def work():
            d = recorder_call("devices", timeout=8)
            GLib.idle_add(self._apply_devices, d, then_start_meters)
        threading.Thread(target=work, daemon=True).start()

    def _apply_devices(self, d, then_start_meters):
        d = d if isinstance(d, dict) else {}
        self._default_mic = d.get("default_mic", "")
        self._default_monitor = d.get("default_monitor", "")
        mics = [("", "Standard-Mikrofon")]
        mons = [("", "Standard-Ausgang")]
        for m in d.get("mics", []):
            mics.append((m["name"], (m.get("desc") or m["name"])[:46]))
        for m in d.get("monitors", []):
            mons.append((m["name"], (m.get("desc") or m["name"])[:46]))
        cfg = load_config()
        self._loading_devices = True
        for row, opts, key in ((self.mic_row, mics, "recorder_mic_device"),
                               (self.mon_row, mons, "recorder_monitor_device")):
            row.set_model(Gtk.StringList.new([l for _, l in opts]))
            cur = str(cfg.get(key, ""))
            row.set_selected(next((i for i, (v, _) in enumerate(opts) if v == cur), 0))
        self._mic_opts, self._mon_opts = mics, mons
        self._loading_devices = False
        self._devices_loaded = True
        if then_start_meters and self._recording_base is not None and not self._paused:
            self._start_meters()
        return False

    # ── list page ────────────────────────────────────────────────────────────
    def _build_list_page(self):
        scroller = Gtk.ScrolledWindow(vexpand=True)
        clamp = Adw.Clamp(maximum_size=880, tightening_threshold=720,
                          margin_top=24, margin_bottom=32, margin_start=32, margin_end=32)
        scroller.set_child(clamp)
        outer = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=24)
        clamp.set_child(outer)
        cfg = load_config()

        header, self._list_subtitle = page_header("Aufnahmen", "")
        self._list_title = header.get_first_child().get_first_child()
        outer.append(header)

        # Search + kind filter: finds a recording among hundreds.
        self._search_entry = Gtk.SearchEntry(
            placeholder_text="Aufnahmen durchsuchen (Titel)", hexpand=True)
        self._search_entry.connect("search-changed", self._on_search_changed)
        outer.append(self._search_entry)
        chips = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        first = None
        for key, label in (("all", "Alle"), ("meeting", "Meetings"),
                           ("vorlesung", "Vorlesungen"), ("memo", "Sprachmemos"),
                           ("open", "Nicht transkribiert")):
            b = Gtk.ToggleButton(label=label)
            b.add_css_class("flat")
            b.add_css_class("filter-chip")
            if first is None:
                first = b
                b.set_active(True)
            else:
                b.set_group(first)
            b.connect("toggled", lambda btn, k=key: btn.get_active() and self._set_kind(k))
            chips.append(b)
        outer.append(chips)

        # Record card: button (+ pause) on the left, state in the middle,
        # source switch on the right. Timer + title appear while recording.
        hero = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=18)
        hero.add_css_class("paper-card")
        hero.add_css_class("rec-card")
        controls = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=10,
                           valign=Gtk.Align.CENTER, margin_top=18, margin_bottom=18,
                           margin_start=18)
        self.pause_btn = Gtk.Button(icon_name="media-playback-pause-symbolic",
                                    valign=Gtk.Align.CENTER)
        self.pause_btn.add_css_class("circular")
        self.pause_btn.add_css_class("record-circle-small")
        self.pause_btn.set_tooltip_text("Pause")
        self.pause_btn.set_visible(False)
        self.pause_btn.connect("clicked", self._toggle_pause)
        controls.append(self.pause_btn)
        self.rec_btn = Gtk.Button(icon_name="media-record-symbolic",
                                  valign=Gtk.Align.CENTER)
        self.rec_btn.add_css_class("circular")
        self.rec_btn.add_css_class("record-circle-medium")
        self.rec_btn.add_css_class("record-idle")
        self.rec_btn.set_tooltip_text("Aufnahme starten")
        self.rec_btn.connect("clicked", self._toggle_record)
        controls.append(self.rec_btn)
        hero.append(controls)
        info = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2,
                       hexpand=True, valign=Gtk.Align.CENTER)
        self._rec_idle_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2)
        idle_title = Gtk.Label(label="Neue Aufnahme", xalign=0)
        idle_title.add_css_class("heading")
        self._rec_idle_box.append(idle_title)
        idle_sub = Gtk.Label(label="Calls, Vorlesungen, Meetings. Wird laufend gespeichert.",
                             xalign=0, wrap=True)
        idle_sub.add_css_class("dimmed")
        idle_sub.add_css_class("caption")
        self._rec_idle_box.append(idle_sub)
        info.append(self._rec_idle_box)
        hero.append(info)
        # Big timer UNDER the button (Sound-Recorder style) — while recording
        # it is the loudest element on the page.
        # visible=False: even an empty label reserves a full 2.2em line and
        # tears a phantom gap between button and source pill.
        self.timer_label = Gtk.Label(label="", xalign=0, visible=False)
        self.timer_label.add_css_class("hero-timer")
        self.timer_label.add_css_class("numeric")
        info.append(self.timer_label)
        # Idle text and live timer share the spot.
        self.timer_label.connect(
            "notify::visible",
            lambda lbl, _p: self._rec_idle_box.set_visible(not lbl.get_visible()))

        current_source = str(cfg.get("recorder_source", "both"))
        if hasattr(Adw, "ToggleGroup"):
            # One-click switching between call (Mic+System) and lecture (Mic).
            # flat+round = the same quiet look as the app's tab switchers.
            self._source_toggle = Adw.ToggleGroup(valign=Gtk.Align.CENTER,
                                                  margin_end=18)
            self._source_toggle.add_css_class("flat")
            self._source_toggle.add_css_class("round")
            for value, label in (("both", "Mic + System"), ("system", "System"), ("mic", "Mic")):
                toggle = Adw.Toggle(label=label)
                toggle.set_name(value)
                self._source_toggle.add(toggle)
            self._source_toggle.set_active_name(current_source)
            self._source_toggle.connect("notify::active", self._on_source_changed)
            self.source_row = None
        else:
            self._source_toggle = None
        # Title entry only exists while recording — that's the moment naming
        # makes sense. Typing live-renames the running recording.
        self.title_row = Gtk.Entry(halign=Gtk.Align.START, width_chars=30, xalign=0)
        self.title_row.add_css_class("inline-title")
        self.title_row.set_placeholder_text("Titel der Aufnahme …")
        self.title_row.set_visible(False)
        self.title_row.connect("changed", self._on_title_changed)
        self._title_save_id = None
        info.append(self.title_row)
        if self._source_toggle is not None:
            hero.append(self._source_toggle)
        else:
            hero.append(Gtk.Box(margin_end=18))
        # Starting happens from the sidebar; the card only shows while a
        # recording runs (timer, pause, live title).
        hero.set_visible(False)
        self.timer_label.connect(
            "notify::visible", lambda lbl, _p: hero.set_visible(lbl.get_visible()))
        outer.insert_child_after(hero, header)

        # All options live in one compact dialog behind the gear — the page
        # itself stays: record button, source, recordings.
        opts_page = Adw.PreferencesPage()
        aufnahme = Adw.PreferencesGroup(title="Aufnahme",
                                        description="Geräte und Qualität")
        opts_page.add(aufnahme)
        if self._source_toggle is None:
            self.source_row = self._combo("Quelle", REC_SOURCE_OPTIONS, current_source)
            self.source_row.connect("notify::selected", self._on_source_changed)
            aufnahme.add(self.source_row)
        # Device combos start with just the defaults; the real list is filled in
        # asynchronously by _load_devices_async() so construction never blocks.
        self._mic_opts = [("", "Standard-Mikrofon")]
        self._mon_opts = [("", "Standard-Ausgang")]
        self.mic_row = self._combo("Mikrofon", self._mic_opts, "")
        self.mic_row.connect("notify::selected", self._on_device_changed)
        aufnahme.add(self.mic_row)
        self.mon_row = self._combo("System-Ausgang (Monitor)", self._mon_opts, "")
        self.mon_row.connect("notify::selected", self._on_device_changed)
        aufnahme.add(self.mon_row)
        self.quality_row = self._combo("Qualität", REC_QUALITY_OPTIONS, str(cfg.get("recorder_bitrate", "32k")))
        self.quality_row.connect("notify::selected",
                                 lambda *_: self._persist("recorder_bitrate", self._cv(self.quality_row, REC_QUALITY_OPTIONS)))
        aufnahme.add(self.quality_row)

        transkription = Adw.PreferencesGroup(title="Transkription und Notizen")
        opts_page.add(transkription)
        self.model_row = self._combo("Modell", REC_MODEL_OPTIONS, str(cfg.get("recorder_model", "large-v3")))
        self.model_row.connect("notify::selected",
                               lambda *_: self._persist("recorder_model", self._cv(self.model_row, REC_MODEL_OPTIONS)))
        transkription.add(self.model_row)
        self.lang_row = self._combo("Sprache", LANGUAGE_OPTIONS, str(cfg.get("recorder_language", "")).lower())
        self.lang_row.set_subtitle("Auto erkennt die Sprache selbst. Nur bei fester Sprache "
                                   "fließen Kontext-Prompt und Wörterbuch ein.")
        self.lang_row.connect("notify::selected",
                              lambda *_: self._persist("recorder_language", self._cv(self.lang_row, LANGUAGE_OPTIONS)))
        transkription.add(self.lang_row)
        self.chunk_row = Adw.SpinRow.new_with_range(60, 900, 30)
        self.chunk_row.set_title("Chunk-Länge (s)")
        self.chunk_row.set_subtitle("Teil-Speicherung; Grenzen werden an Sprechpausen ausgerichtet")
        self.chunk_row.set_value(float(cfg.get("recorder_chunk_seconds", 300)))
        self.chunk_row.connect("notify::value",
                               lambda *_: self._persist("recorder_chunk_seconds", int(self.chunk_row.get_value())))
        transkription.add(self.chunk_row)
        self.auto_row = Adw.SwitchRow(title="Nach Stopp automatisch transkribieren",
                                      subtitle="Zusammenfassung danach manuell mit Fokus.")
        self.auto_row.set_active(bool(cfg.get("recorder_auto_process", False)))
        self.auto_row.connect("notify::active",
                              lambda *_: self._persist("recorder_auto_process", bool(self.auto_row.get_active())))
        transkription.add(self.auto_row)
        # Auto-analysis pipeline: what runs by itself after each transcription.
        for attr, key, title, sub in (
            ("auto_title_row", "recorder_auto_title", "Titel automatisch vergeben",
             "Die KI schlägt nach der Transkription einen kurzen Titel vor."),
            ("auto_chapters_row", "recorder_auto_chapters", "Kapitel automatisch erkennen",
             "Sprungmarken am Player, ab 2 Minuten Länge."),
            ("auto_speakers_row", "recorder_auto_speakers", "Sprecher automatisch erkennen",
             "Wer sagt was — benötigt aktivierte Sprechererkennung (KI-Seite)."),
            ("auto_note_row", "recorder_auto_note", "Passende Notiz automatisch erstellen",
             "Meeting → Protokoll · Vorlesung → Lernnotizen · Memo → Zusammenfassung."),
        ):
            row = Adw.SwitchRow(title=title, subtitle=sub)
            row.set_active(bool(cfg.get(key, True)))
            row.connect("notify::active",
                        lambda _r, _p, k=key, r=row: self._persist(k, bool(r.get_active())))
            setattr(self, attr, row)
            transkription.add(row)
        vault = str(cfg.get("obsidian_vault", "")).strip()
        self.vault_row = Adw.ActionRow(
            title="Obsidian-Vault",
            subtitle=vault or "Nicht gesetzt — wird beim ersten Export gewählt")
        vault_btn = Gtk.Button(label="Wählen …", valign=Gtk.Align.CENTER)
        vault_btn.add_css_class("flat")
        vault_btn.connect("clicked", self._pick_vault)
        self.vault_row.add_suffix(vault_btn)
        transkription.add(self.vault_row)

        self._opts_dialog = Adw.Dialog(title="Rekorder-Optionen",
                                       content_width=560, content_height=680)
        opts_toolbar = Adw.ToolbarView()
        opts_toolbar.add_top_bar(Adw.HeaderBar())
        opts_toolbar.set_content(opts_page)
        self._opts_dialog.set_child(opts_toolbar)

        viz_mode = str(cfg.get("audio_visualizer", "waves"))
        self._meters_group = Adw.PreferencesGroup(
            title="Live-Pegel", description="Wird während der Aufnahme angezeigt.")
        outer.append(self._meters_group)
        self._mic_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=4)
        self._mic_box.append(Gtk.Label(label="Mikrofon", xalign=0, css_classes=["dimmed"]))
        self._mic_viz = AudioVisualizer(mode=viz_mode)
        self._mic_box.append(self._mic_viz)
        self._meters_group.add(self._mic_box)
        self._sys_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=4, margin_top=8)
        self._sys_box.append(Gtk.Label(label="System-Ton", xalign=0, css_classes=["dimmed"]))
        self._sys_viz = AudioVisualizer(mode=viz_mode)
        self._sys_box.append(self._sys_viz)
        self._meters_group.add(self._sys_box)
        self._meters_group.set_visible(False)

        # Recordings are grouped by date (Heute/Gestern/…) at refresh time.
        # Import/options live in the window header bar (only on this tab).
        self._list_container = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=18)
        outer.append(self._list_container)

        self._empty_status = Adw.StatusPage(
            icon_name="audio-input-microphone-symbolic",
            title="Noch keine Aufnahmen",
            description="Starte links mit „Neue Aufnahme“ — sie wird laufend gespeichert "
                        "und erscheint dann hier.",
        )
        self._empty_status.set_visible(False)
        outer.append(self._empty_status)

        self.refresh()
        return scroller

    def _current_source(self) -> str:
        if self._source_toggle is not None:
            return self._source_toggle.get_active_name() or "both"
        return self._cv(self.source_row, REC_SOURCE_OPTIONS)

    def _on_source_changed(self, *_):
        self._persist("recorder_source", self._current_source())
        if self._meters_on:
            self._start_meters()

    def _pick_vault(self, *_a):
        dialog = Gtk.FileDialog(title="Obsidian-Vault wählen")

        def done(dlg, result):
            try:
                folder = dlg.select_folder_finish(result)
            except Exception:
                return
            path = folder.get_path() if folder else None
            if not path:
                return
            self._persist("obsidian_vault", path)
            self.vault_row.set_subtitle(path)
            self._toast("Obsidian-Vault gesetzt ✓")

        dialog.select_folder(self.get_root(), None, done)

    def _on_device_changed(self, *_):
        if self._loading_devices:        # ignore programmatic repopulation
            return
        self._persist("recorder_mic_device", self._cv(self.mic_row, self._mic_opts))
        self._persist("recorder_monitor_device", self._cv(self.mon_row, self._mon_opts))
        if self._meters_on:
            self._start_meters()

    # ── live level meters (pw-record + memoryview, no numpy/audioop needed) ──
    def _should_run_meters(self) -> bool:
        return (
            str(load_config().get("audio_visualizer", "waves")) != "none"
            and self._recording_base is not None
            and not self._paused
        )

    def _sync_meters_visibility(self) -> None:
        if hasattr(self, "_meters_group"):
            self._meters_group.set_visible(self._should_run_meters())

    def _start_meters(self):
        self._stop_meters()
        if not self._should_run_meters():
            self._sync_meters_visibility()
            return
        self._meters_on = True
        self._sync_meters_visibility()
        src = self._current_source()
        mic = self._cv(self.mic_row, self._mic_opts) or self._default_mic
        mon = self._cv(self.mon_row, self._mon_opts) or self._default_monitor
        # Only the meters of active sources are shown — an always-empty
        # 'Mikrofon' row during a system-only recording just confuses.
        show_mic = src in ("both", "mic")
        show_sys = src in ("both", "system")
        if hasattr(self, "_mic_box"):
            self._mic_box.set_visible(show_mic)
            self._sys_box.set_visible(show_sys)
        if show_mic and mic:
            self._spawn_meter(mic, self._mic_viz)
        if show_sys and mon:
            self._spawn_meter(mon, self._sys_viz)

    def _spawn_meter(self, device, viz):
        stop = threading.Event()
        self._meter_stops.append(stop)

        def work():
            try:
                # pw-record is the reliable PipeWire capture (parec can yield no
                # data on some setups). "-" streams raw s16 to stdout.
                proc = subprocess.Popen(
                    pw_record_cmd(device),
                    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                    preexec_fn=_die_with_parent)
            except FileNotFoundError:
                return
            self._meter_procs.append(proc)
            while not stop.is_set():
                data = proc.stdout.read(1600)   # ~50 ms blocks -> ~20 Hz
                if not data:
                    break
                level = _pcm_level(data)
                if not stop.is_set():
                    GLib.idle_add(viz.push, level)
            try:
                proc.terminate()
            except Exception:
                pass

        threading.Thread(target=work, daemon=True).start()

    def _stop_meters(self):
        self._meters_on = False
        for s in self._meter_stops:
            s.set()
        for p in self._meter_procs:
            try:
                p.terminate()
            except Exception:
                pass
        self._meter_stops = []
        self._meter_procs = []
        if self._mic_viz:
            self._mic_viz.reset()
        if self._sys_viz:
            self._sys_viz.reset()
        self._sync_meters_visibility()

    def set_visualizer_mode(self, mode: str) -> None:
        """Apply a Wellen/Balken/Aus choice live."""
        if self._mic_viz:
            self._mic_viz.set_mode(mode)
        if self._sys_viz:
            self._sys_viz.set_mode(mode)
        self._sync_meters_visibility()
        # Only re-spawn capture if meters are already live (recorder tab shown);
        # otherwise they'll start with the new mode on the next on_shown().
        if self._meters_on:
            self._start_meters()

    def _open_recorder_options(self) -> None:
        self._opts_dialog.present(self.get_root())

    # ── import external audio/video files ───────────────────────────────────

    def _open_import_dialog(self) -> None:
        dlg = Gtk.FileDialog(title="Audio oder Video importieren")
        flt = Gtk.FileFilter()
        flt.set_name("Audio und Video")
        flt.add_mime_type("audio/*")
        flt.add_mime_type("video/*")
        filters = Gio.ListStore.new(Gtk.FileFilter)
        filters.append(flt)
        dlg.set_filters(filters)
        dlg.set_default_filter(flt)

        def done(d, result):
            try:
                files = d.open_multiple_finish(result)
            except GLib.Error:
                return  # cancelled
            paths = [files.get_item(i).get_path()
                     for i in range(files.get_n_items())]
            self._import_paths([p for p in paths if p])

        dlg.open_multiple(self.get_root(), None, done)

    def _on_file_drop(self, _target, value, _x, _y) -> bool:
        try:
            paths = [f.get_path() for f in value.get_files()]
        except Exception:
            return False
        self._import_paths([p for p in paths if p])
        return True

    def _import_paths(self, paths: list) -> None:
        """ffmpeg reads practically every format — transcode to the library's
        Opus, then the normal pipeline (transcribe → auto-analysis) takes over."""
        if not paths:
            return
        self._toast(f"Importiere {len(paths)} Datei(en) …")

        def done(results: list) -> bool:
            ok = [r for r in results if "base" in r]
            errs = [r for r in results if "error" in r]
            if errs:
                self._toast(f"Import fehlgeschlagen: {errs[0]['error']}")
            self.refresh()
            if len(ok) == 1:
                self._transcribe(ok[0]["base"])  # straight into the pipeline
            elif ok:
                # several at once: not in parallel (each load = one Whisper
                # model in RAM) — start per row instead.
                self._toast(f"{len(ok)} importiert — Transkription pro "
                            "Aufnahme starten")
            return False

        def work():
            results = [recorder_call("import", p, timeout=1800) for p in paths]
            GLib.idle_add(done, results)
        threading.Thread(target=work, daemon=True).start()

    def _on_title_changed(self, *_a) -> None:
        """Live-rename the running recording (debounced)."""
        if self._recording_base is None:
            return
        if self._title_save_id is not None:
            GLib.source_remove(self._title_save_id)

        def save() -> bool:
            self._title_save_id = None
            base = self._recording_base
            title = self.title_row.get_text().strip()
            if base and title:
                threading.Thread(
                    target=lambda: recorder_call("rename", base, "--title", title),
                    daemon=True).start()
            return False
        self._title_save_id = GLib.timeout_add(800, save)

    # ── recording control ────────────────────────────────────────────────────
    def _toggle_record(self, *_):
        if self._recording_base is None:
            self._start_record()
        else:
            self._stop_record()

    def _start_record(self):
        src = self._current_source()
        title = self.title_row.get_text().strip()
        mic = self._cv(self.mic_row, self._mic_opts)
        mon = self._cv(self.mon_row, self._mon_opts)
        bitrate = self._cv(self.quality_row, REC_QUALITY_OPTIONS)
        args = ["record-start", "--source", src, "--title", title, "--bitrate", bitrate]
        if mic:
            args += ["--mic-device", mic]
        if mon:
            args += ["--monitor-device", mon]
        self.rec_btn.set_sensitive(False)

        def work():
            r = recorder_call(*args)
            GLib.idle_add(self._after_start_record, r)
        threading.Thread(target=work, daemon=True).start()

    def _after_start_record(self, r: dict) -> bool:
        self.rec_btn.set_sensitive(True)
        if "error" in r:
            self._toast(f"Aufnahme-Fehler: {r['error']}")
            return False
        self._recording_base = r.get("base")
        self._rec_start = GLib.get_monotonic_time() / 1e6
        self._paused = False
        self._rec_button_state(recording=True)
        self._pause_button_state(paused=False)
        self.pause_btn.set_visible(True)
        if self._timer_id is None:
            self._timer_id = GLib.timeout_add(500, self._tick)
        self._start_meters()
        return False

    def _stop_record(self):
        # ffmpeg needs up to a few seconds to finalise the Opus container;
        # run that off the main loop so the window never freezes.
        base = self._recording_base
        self.rec_btn.set_sensitive(False)
        self._rec_button_state(recording=True, saving=True)
        self._stop_meters()

        def work():
            r = recorder_call("record-stop", timeout=20)
            GLib.idle_add(self._after_stop_record, base, r)
        threading.Thread(target=work, daemon=True).start()

    def _after_stop_record(self, base, r: dict) -> bool:
        self.rec_btn.set_sensitive(True)
        self._recording_base = None
        self._paused = False
        if self._timer_id is not None:
            GLib.source_remove(self._timer_id)
            self._timer_id = None
        self.timer_label.set_label("")
        self.timer_label.set_visible(False)
        self._rec_button_state(recording=False)
        self.pause_btn.set_visible(False)
        self.title_row.set_text("")
        self._toast(f"Aufnahme gespeichert ({fmt_duration(r.get('duration_seconds', 0))})")
        self.refresh()
        if base and self.auto_row.get_active():
            self._transcribe(base)
        return False

    def _toggle_pause(self, *_):
        if self._recording_base is None:
            return
        going_paused = not self._paused
        self.pause_btn.set_sensitive(False)

        def work():
            r = recorder_call("record-pause" if going_paused else "record-resume")
            GLib.idle_add(self._after_toggle_pause, going_paused, r)
        threading.Thread(target=work, daemon=True).start()

    def _after_toggle_pause(self, paused: bool, r: dict) -> bool:
        self.pause_btn.set_sensitive(True)
        if "error" in r:
            # Don't fake a paused UI over a recording that kept running.
            self._toast(f"Pause fehlgeschlagen: {r['error']}")
            self.refresh()
            return False
        self._paused = paused
        self._pause_button_state(paused)
        if paused:
            self._frozen = GLib.get_monotonic_time() / 1e6 - self._rec_start
            self._stop_meters()          # no signal is captured while paused → flat
        else:
            self._rec_start = GLib.get_monotonic_time() / 1e6 - self._frozen
            self._start_meters()
        return False

    def _tick(self):
        if self._recording_base is None:
            return False
        if self._paused:
            el = self._frozen
            self.timer_label.remove_css_class("error")
            self.timer_label.add_css_class("warning")
        else:
            el = GLib.get_monotonic_time() / 1e6 - self._rec_start
            self.timer_label.remove_css_class("warning")
            self.timer_label.add_css_class("error")
        text = f"● {int(el) // 60}:{int(el) % 60:02d}"
        # Growing file size = visible proof the recording is really being
        # written (reassuring during hour-long calls).
        if not self._paused and self._recording_base:
            try:
                size = (RECORDINGS_DIR / f"{self._recording_base}.opus").stat().st_size
                if size > 0:
                    text += f" · {fmt_size(size)}"
            except OSError:
                pass
        self.timer_label.set_text(text)
        self.timer_label.set_visible(True)
        return True

    def _apply_record_status(self, r: dict):
        if r.get("recording") and self._recording_base is None:
            self._recording_base = r.get("base")
            self._paused = bool(r.get("paused"))
            el = float(r.get("elapsed", 0))
            self._rec_start = GLib.get_monotonic_time() / 1e6 - el
            self._frozen = el
            self._rec_button_state(recording=True)
            self._pause_button_state(self._paused)
            self.pause_btn.set_visible(True)
            if self._timer_id is None:
                self._timer_id = GLib.timeout_add(500, self._tick)
            if not self._paused and self._detail_base is None:
                if self._devices_loaded:
                    self._start_meters()
                else:
                    self._load_devices_async(then_start_meters=True)
            else:
                self._sync_meters_visibility()

    # ── recordings list ──────────────────────────────────────────────────────
    def refresh(self):
        """Fetch status + list off the main thread so switching to the tab is
        instant (the recorder CLI calls take ~150 ms each)."""
        def work():
            status = recorder_call("record-status", timeout=8)
            data = recorder_call("list", timeout=10)
            GLib.idle_add(self._apply_refresh, status, data)
        threading.Thread(target=work, daemon=True).start()

    def _apply_refresh(self, status: dict, data: dict):
        self._apply_record_status(status)
        self._items = data.get("recordings", []) if isinstance(data, dict) else []
        self._all_folders = data.get("folders", []) if isinstance(data, dict) else []
        if self._folders_cb is not None:
            self._folders_cb(self._all_folders, self._items)
        self._render_list()
        if self._busy and self._poll_id is None:
            self._poll_id = GLib.timeout_add(400, self._poll_progress)
        return False

    # ── filters: folder (sidebar), kind chips, search ────────────────────────
    def set_folder_filter(self, folder: str | None) -> None:
        self._folder_filter = folder or None
        while self.nav.get_visible_page() is not self._list_page:
            if not self.nav.pop():
                break
        if hasattr(self, "_list_container"):
            self._render_list()

    def _set_kind(self, kind: str) -> None:
        self._kind_filter = kind
        self._render_list()

    def _on_search_changed(self, entry) -> None:
        self._search = entry.get_text().strip().lower()
        self._render_list()

    def _visible_items(self) -> list:
        out = []
        f = self._folder_filter
        for item in self._items:
            folder = str(item.get("folder") or "")
            if f and not (folder == f or folder.startswith(f + "/")):
                continue
            k = self._kind_filter
            if k == "open" and item.get("transcribed"):
                continue
            if k not in ("all", "open") and item.get("kind") != k:
                continue
            if self._search and self._search not in str(item.get("title", "")).lower():
                continue
            out.append(item)
        out.sort(key=lambda i: (str(i.get("created", "")), i.get("base", "")), reverse=True)
        return out

    def _render_list(self) -> None:
        child = self._list_container.get_first_child()
        while child is not None:
            nxt = child.get_next_sibling()
            self._list_container.remove(child)
            child = nxt
        self._rows_by_base = {}
        items = self._visible_items()
        f = self._folder_filter
        self._list_title.set_label(f.split("/")[-1] if f else "Aufnahmen")
        total = sum(float(i.get("duration_seconds", 0) or 0) for i in items)
        hours, minutes = int(total // 3600), int(total % 3600 // 60)
        span = f"{hours} Std. {minutes} Min." if hours else f"{minutes} Min."
        where = f"Ordner {f.replace('/', ' › ')} · " if f else ""
        self._list_subtitle.set_label(
            f"{where}{len(items)} Aufnahme{'n' if len(items) != 1 else ''} · {span}"
            if items else (f"{where}keine passenden Aufnahmen" if self._items
                           else "Noch keine Aufnahmen. Starte links mit „Neue Aufnahme“."))
        has_items = bool(items)
        self._list_container.set_visible(has_items)
        if hasattr(self, "_empty_status"):
            self._empty_status.set_visible(not self._items)
        groups: dict[str, Adw.PreferencesGroup] = {}
        for item in items:  # already sorted newest-first
            bucket = date_bucket(str(item.get("created", "")))
            group = groups.get(bucket)
            if group is None:
                group = Adw.PreferencesGroup(title=bucket)
                groups[bucket] = group
                self._list_container.append(group)
            self._add_row(item, group)

    def _move_menu(self, base: str, current: str, anchor: Gtk.Widget) -> None:
        """Popover: put a recording into a folder (or take it out)."""
        pop = Gtk.Popover()
        pop.set_parent(anchor)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2,
                      margin_top=6, margin_bottom=6, margin_start=6, margin_end=6)
        cap = Gtk.Label(label="In Ordner verschieben", xalign=0, margin_start=8,
                        margin_bottom=4)
        cap.add_css_class("caption-heading")
        cap.add_css_class("dimmed")
        box.append(cap)

        def move(target: str) -> None:
            pop.popdown()

            def work():
                r = recorder_call("set-folder", base, "--folder", target, timeout=10)
                GLib.idle_add(done, r, target)
            threading.Thread(target=work, daemon=True).start()

        def done(r, target):
            if "error" in r:
                self._toast(f"Verschieben fehlgeschlagen: {r['error']}")
            else:
                self._toast(f"In „{target.split('/')[-1]}“ verschoben" if target
                            else "Aus dem Ordner genommen")
                self.refresh()
            return False

        for path in sorted(self._all_folders, key=str.casefold):
            depth = path.count("/")
            b = Gtk.Button()
            b.add_css_class("flat")
            lbl = Gtk.Label(label=path.split("/")[-1], xalign=0,
                            margin_start=depth * 16)
            if path == current:
                lbl.add_css_class("accent")
            b.set_child(lbl)
            b.connect("clicked", lambda _b, x=path: move(x))
            box.append(b)
        if current:
            out = Gtk.Button()
            out.add_css_class("flat")
            out.set_child(Gtk.Label(label="Aus dem Ordner nehmen", xalign=0))
            out.connect("clicked", lambda *_: move(""))
            box.append(out)
        if not self._all_folders:
            hint = Gtk.Label(label="Noch keine Ordner. Links bei „Ordner“ mit + anlegen.",
                             wrap=True, max_width_chars=28, xalign=0, margin_start=8)
            hint.add_css_class("dimmed")
            box.append(hint)
        pop.set_child(box)
        pop.connect("closed", lambda p: GLib.idle_add(p.unparent))
        pop.popup()

    def _status_line(self, item):
        # Slim on purpose: transcript/notes state lives in the leading icon,
        # source + more detail on the detail page.
        kinds = {"meeting": "Meeting", "vorlesung": "Vorlesung", "memo": "Sprachmemo"}
        folder = str(item.get("folder") or "")
        shown_folder = folder if folder and folder != self._folder_filter else ""
        parts = [date_short(str(item.get("created", ""))),
                 kinds.get(str(item.get("kind", "")), ""),
                 fmt_duration(item.get("duration_seconds", 0)),
                 shown_folder.replace("/", " › ")]
        if not (RECORDINGS_DIR / f"{item['base']}.opus").exists():
            parts.append("Audio entfernt")
        return " · ".join(p for p in parts if p)

    def _add_row(self, item, group):
        base = item["base"]
        row = Adw.ActionRow()
        row.set_title(GLib.markup_escape_text(item.get("title", base)))
        group.add(row)
        self._rows_by_base[base] = row
        if item.get("recording"):
            row.set_subtitle("nimmt auf …")
            row.add_prefix(self._kind_tile("media-record-symbolic", "kind-live"))
            return
        # status icon: at-a-glance state — once the AI classified the
        # recording, its kind (Meeting/Vorlesung/Memo) is the richer signal.
        kind_icons = {"meeting": ("system-users-symbolic", "Meeting"),
                      "vorlesung": ("accessories-dictionary-symbolic", "Vorlesung"),
                      "memo": ("audio-input-microphone-symbolic", "Sprachmemo")}
        tooltip, tone = None, None
        if base in self._busy:
            ico = "content-loading-symbolic"
        elif item.get("transcribed") and item.get("kind") in kind_icons:
            ico, tooltip = kind_icons[item["kind"]]
            tone = f"kind-{item['kind']}"
        elif item.get("summarized"):
            # not emblem-ok-symbolic: missing from Fedora's Adwaita theme
            ico, tone = "object-select-symbolic", "kind-done"
        elif item.get("transcribed"):
            ico = "audio-x-generic-symbolic"
        else:
            ico, tooltip = "audio-input-microphone-symbolic", "Noch nicht transkribiert"
        tile = self._kind_tile(ico, tone)
        if tooltip:
            tile.set_tooltip_text(tooltip)
        row.add_prefix(tile)
        row.set_activatable(True)
        row.connect("activated", lambda _r, x=base: self._open_detail(x))
        if base in self._busy:
            row.set_subtitle(self._busy_subtitle(base))
            row.add_suffix(make_spinner(valign=Gtk.Align.CENTER))
            return
        row.set_subtitle(self._status_line(item))
        # Play/delete only appear on hover or keyboard focus (calm rows);
        # 'Transkribieren' stays visible — it is the row's pending action.
        play = Gtk.Button(icon_name="media-playback-start-symbolic", valign=Gtk.Align.CENTER)
        play.add_css_class("flat")
        play.add_css_class("row-actions")
        play.set_tooltip_text("Anhören")
        play.connect("clicked", lambda b, x=base: self._toggle_row_preview(x, b))
        row.add_suffix(play)
        if not item.get("transcribed"):
            b = Gtk.Button(label="Transkribieren", valign=Gtk.Align.CENTER)
            b.add_css_class("flat")
            b.connect("clicked", lambda _b, x=base: self._transcribe(x))
            row.add_suffix(b)
        move = Gtk.Button(icon_name="folder-symbolic", valign=Gtk.Align.CENTER)
        move.add_css_class("flat")
        move.add_css_class("row-actions")
        move.set_tooltip_text("In Ordner verschieben")
        move.connect("clicked", lambda b, x=base, cur=str(item.get("folder") or ""):
                     self._move_menu(x, cur, b))
        row.add_suffix(move)
        trash = Gtk.Button(icon_name="user-trash-symbolic", valign=Gtk.Align.CENTER)
        trash.add_css_class("flat")
        trash.add_css_class("row-actions")
        trash.set_tooltip_text("Löschen")
        trash.connect("clicked", lambda _b, x=base: self._delete(x))
        row.add_suffix(trash)

    @staticmethod
    def _kind_tile(icon_name: str, tone: str | None = None) -> Gtk.Widget:
        """Soft rounded square with the recording's kind/state icon."""
        tile = Gtk.Box(valign=Gtk.Align.CENTER, halign=Gtk.Align.CENTER,
                       margin_top=6, margin_bottom=6)
        tile.add_css_class("kind-tile")
        if tone:
            tile.add_css_class(tone)
        tile.set_homogeneous(True)
        icon = Gtk.Image(icon_name=icon_name,
                         halign=Gtk.Align.CENTER, valign=Gtk.Align.CENTER)
        tile.append(icon)
        return tile

    # ── transcribe / summarize (background) ──────────────────────────────────
    def _transcribe(self, base):
        if base in self._busy:
            return
        self._busy.add(base)
        self._busy_action[base] = "transcribe"
        self._busy_started[base] = GLib.get_monotonic_time() / 1e6
        model = self._cv(self.model_row, REC_MODEL_OPTIONS) if hasattr(self, "model_row") \
            else str(load_config().get("recorder_model", "large-v3"))
        self.refresh()
        if self._detail_base == base:
            self._load_detail_content(base)
        self._toast(f"Transkribiere mit {model} …")

        def work():
            try:
                out = subprocess.run([str(RECORDER_SCRIPT), "transcribe", base, "--model", model],
                                     capture_output=True, text=True, check=False)
                ok = out.returncode == 0
            except Exception:
                ok = False
            GLib.idle_add(self._done, base, "Transkription fertig" if ok else "Transkription fehlgeschlagen")

        threading.Thread(target=work, daemon=True).start()
        if self._poll_id is None:
            self._poll_id = GLib.timeout_add(400, self._poll_progress)

    # One-click AI tools: (label, icon, one-line description, focus prompt).
    FOCUS_PRESETS = (
        ("Zusammenfassung", "view-paged-symbolic",
         "Kurz und knapp: die wichtigsten Inhalte",
         "die wichtigsten Inhalte und Kernaussagen — als kompakte Zusammenfassung"),
        ("Protokoll", "text-editor-symbolic",
         "Themen, Entscheidungen und nächste Schritte",
         "besprochene Themen und getroffene Entscheidungen — als Protokoll, mit einem "
         "Abschnitt 'Nächste Schritte' für die daraus resultierenden Aufgaben"),
        ("Vorlesungsnotizen", "accessories-dictionary-symbolic",
         "Lernstoff, Definitionen, Beispiele",
         "prüfungsrelevante Inhalte, Definitionen und Beispiele — als strukturierte Lernnotizen"),
        ("Aufgaben", "checkbox-checked-symbolic",
         "To-do-Liste mit Verantwortlichen und Fristen",
         "Aufgaben, Verantwortliche und Fristen — als kompakte Aufgabenliste"),
    )

    def _open_ai_tools(self, base):
        """One entry point on the transcript: pick a tool (built-in preset or
        saved template) or write a custom instruction — each result becomes
        its own tab named after the chosen category."""
        if not (RECORDINGS_DIR / f"{base}.txt").exists():
            self._toast("Erst transkribieren — die KI arbeitet auf dem Transkript.")
            return
        dlg = Adw.Dialog(title="KI-Tools", content_width=460)
        toolbar = Adw.ToolbarView()
        toolbar.add_top_bar(Adw.HeaderBar())
        outer = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=18,
                        margin_top=6, margin_bottom=18, margin_start=18, margin_end=18)

        def run(focus: str, label: str) -> None:
            dlg.force_close()
            self._summarize(base, focus, label)

        # Ask-the-recording lives here too: ONE AI entry point on the page.
        ask_group = Adw.PreferencesGroup()
        ask_row = Adw.ActionRow(
            title="Frag die Aufnahme",
            subtitle="Inhaltliche Fragen — die KI antwortet nur aus dem Transkript",
            activatable=True)
        ask_row.add_prefix(Gtk.Image(icon_name="dialog-question-symbolic"))
        ask_row.add_suffix(Gtk.Image(icon_name="go-next-symbolic"))
        ask_row.connect("activated",
                        lambda *_: (dlg.force_close(), self._open_qa(base)))
        ask_group.add(ask_row)
        outer.append(ask_group)

        # Built-in tools as a boxed list with icon + description
        tools = Adw.PreferencesGroup(
            description="Was soll aus dem Transkript erstellt werden?")
        for label, icon, desc, focus in self.FOCUS_PRESETS:
            row = Adw.ActionRow(title=label, subtitle=desc, activatable=True)
            row.add_prefix(Gtk.Image(icon_name=icon))
            row.add_suffix(Gtk.Image(icon_name="go-next-symbolic"))
            row.connect("activated", lambda _r, f=focus, l=label: run(f, l))
            tools.add(row)
        outer.append(tools)

        # Saved templates (deletable)
        presets = [p for p in (load_config().get("note_presets") or [])
                   if str(p.get("label", "")).strip() and str(p.get("focus", "")).strip()]
        if presets:
            tpl_group = Adw.PreferencesGroup(title="Eigene Vorlagen")
            for preset in presets:
                p_label = str(preset["label"]).strip()
                p_focus = str(preset["focus"]).strip()
                row = Adw.ActionRow(title=p_label, subtitle=p_focus, activatable=True)
                row.add_prefix(Gtk.Image(icon_name="starred-symbolic"))
                row.connect("activated", lambda _r, f=p_focus, l=p_label: run(f, l))
                remove = Gtk.Button(icon_name="user-trash-symbolic", valign=Gtk.Align.CENTER)
                remove.add_css_class("flat")
                remove.set_tooltip_text("Vorlage löschen")
                remove.connect("clicked",
                               lambda _b, l=p_label, r=row, g=tpl_group:
                               (g.remove(r), self._delete_note_preset(l)))
                row.add_suffix(remove)
                tpl_group.add(row)
            outer.append(tpl_group)

        # Custom instruction
        custom = Adw.PreferencesGroup(title="Eigener Auftrag")
        label_row = Adw.EntryRow(title="Name / Tab (z. B. Fragenliste)")
        custom.add(label_row)
        focus_row = Adw.EntryRow(title="Auftrag an die KI …")
        custom.add(focus_row)
        save_row = Adw.SwitchRow(title="Als Vorlage speichern",
                                 subtitle="Wiederverwendbar im KI-Tools-Menü")
        custom.add(save_row)
        run_row = Adw.ButtonRow(title="Ausführen")
        run_row.add_css_class("suggested-action")
        custom.add(run_row)
        outer.append(custom)

        def run_custom(*_a) -> None:
            focus = focus_row.get_text().strip()
            if not focus:
                self._toast("Bitte einen Auftrag eingeben.")
                return
            label = label_row.get_text().strip() or "Zusammenfassung"
            if save_row.get_active():
                cfg = load_config()
                kept = [p for p in (cfg.get("note_presets") or [])
                        if str(p.get("label", "")) != label]
                kept.append({"label": label[:30], "focus": focus})
                cfg["note_presets"] = kept
                save_config(cfg)
                self._toast(f"Vorlage „{label}“ gespeichert ✓")
            run(focus, label)

        run_row.connect("activated", run_custom)
        focus_row.connect("entry-activated", run_custom)
        toolbar.set_content(outer)
        dlg.set_child(toolbar)
        dlg.present(self.get_root())

    def _delete_note_preset(self, label: str) -> None:
        cfg = load_config()
        cfg["note_presets"] = [p for p in (cfg.get("note_presets") or [])
                               if str(p.get("label", "")) != label]
        save_config(cfg)
        self._toast(f"Vorlage „{label}“ gelöscht")

    def _summarize(self, base, focus, label: str = "Zusammenfassung"):
        if base in self._busy:
            return
        self._busy.add(base)
        self._busy_action[base] = "summarize"
        self._busy_started[base] = GLib.get_monotonic_time() / 1e6
        self.refresh()
        if self._detail_base == base:
            self._load_detail_content(base)
        self._toast("Erstelle Zusammenfassung …")

        def work():
            args = [str(RECORDER_SCRIPT), "summarize", base, "--label", label]
            if focus:
                args += ["--focus", focus]
            try:
                out = subprocess.run(args, capture_output=True, text=True, check=False)
                ok = out.returncode == 0
            except Exception:
                ok = False
            GLib.idle_add(self._done, base, "Zusammenfassung fertig" if ok else "Zusammenfassung fehlgeschlagen")

        threading.Thread(target=work, daemon=True).start()
        if self._poll_id is None:
            self._poll_id = GLib.timeout_add(400, self._poll_progress)

    def _done(self, base, msg):
        self._busy.discard(base)
        self._busy_action.pop(base, None)
        self._busy_started.pop(base, None)
        self._prog_cp.pop(base, None)
        self._toast(msg)
        self.refresh()
        if self._detail_base == base:
            self._load_detail_content(base)
        return False

    def _read_progress(self, base):
        try:
            return json.loads((RECORDINGS_DIR / f"{base}.progress.json").read_text())
        except Exception:
            return {}

    def _eta(self, base, pct):
        started = self._busy_started.get(base)
        if not started or not pct or pct <= 0:
            return ""
        elapsed = GLib.get_monotonic_time() / 1e6 - started
        remain = max(0, elapsed / pct * 100 - elapsed)
        return f" · noch ~{int(remain) // 60}:{int(remain) % 60:02d}"

    def _smoothed_pct(self, base):
        """Real per-chunk progress, interpolated between checkpoints by the
        measured processing speed → a continuously moving percentage (Whisper/
        OpenVINO gives no sub-call progress for long audio, so we estimate)."""
        d = self._read_progress(base)
        if d.get("status") == "loading":
            return None
        if d.get("status") == "done":
            return 100
        dur = float(d.get("duration") or 0)
        if dur <= 0:
            return d.get("percent")
        secs = float(d.get("seconds_done") or 0)
        chunk = float(d.get("chunk_seconds") or 300)
        started = self._busy_started.get(base)
        now = GLib.get_monotonic_time() / 1e6
        cp = self._prog_cp.get(base)
        if cp is None or secs != cp[0]:
            cp = (secs, now)
            self._prog_cp[base] = cp
        cp_secs, cp_wall = cp
        if started and cp_secs > 0 and cp_wall > started:
            rate = cp_secs / (cp_wall - started)      # measured audio-sec per wall-sec
        else:
            rate = chunk / 12.0                        # rough guess during first chunk
        est = min(cp_secs + rate * (now - cp_wall), cp_secs + chunk, dur)
        return max(1, min(99, int(est / dur * 100)))

    # Post-transcription phases (recorder writes them into progress.json) —
    # the auto-pipeline narrates itself instead of hanging at "100 %".
    POST_PHASES = {
        "title": "Ordne ein: Art, Titel, Ordner …",
        "speakers": "Erkenne Sprecher …",
        "chapters": "Erkenne Kapitel …",
        "note": "Erstelle Notiz …",
        "tasks": "Suche Aufgaben …",
    }

    def _busy_subtitle(self, base):
        if self._busy_action.get(base) == "summarize":
            return "Fasse zusammen …"
        d = self._read_progress(base)
        if d.get("status") == "loading":
            return "Lädt Modell …"
        phase = self.POST_PHASES.get(str(d.get("status", "")))
        if phase:
            return phase
        pct = self._smoothed_pct(base)
        if pct is not None:
            return f"Transkribiere … {pct} %{self._eta(base, pct)}"
        return "Transkribiere …"

    def _poll_progress(self):
        for base in list(self._busy):
            row = self._rows_by_base.get(base)
            if row is not None:
                row.set_subtitle(self._busy_subtitle(base))
            if base == self._detail_base:
                self._update_detail_progress(base)
        if not self._busy:
            self._poll_id = None
            return False
        return True

    # ── detail page ──────────────────────────────────────────────────────────
    def _open_detail(self, base):
        """A recording, Apple-style: title, one quiet meta line and two views.
        'Überblick' is what the AI made of it (short summary, your tasks,
        documents, chapters); 'Transkript' is the conversation itself. The
        AI bar at the bottom is the main tool: ask anything or give an order,
        typed or spoken."""
        self._stop_meters()
        self._detail_base = base
        try:
            meta = json.loads((RECORDINGS_DIR / f"{base}.meta.json").read_text())
        except Exception:
            meta = {}
        self._detail = {}
        # Wide windows get the full width: the overview splits into two
        # columns (summary + tasks | documents + chapters) below.
        clamp = Adw.Clamp(maximum_size=1440, tightening_threshold=1100,
                          margin_top=18, margin_bottom=14, margin_start=32, margin_end=32)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=14)
        clamp.set_child(box)

        current_title = meta.get("title", base)
        from datetime import datetime as _dt
        months = ("Jan.", "Feb.", "März", "Apr.", "Mai", "Juni", "Juli", "Aug.",
                  "Sep.", "Okt.", "Nov.", "Dez.")
        try:
            c = _dt.fromisoformat(meta.get("created", ""))
            created = f"{c.day}. {months[c.month - 1]} {c.year}, {c:%H:%M}"
        except Exception:
            created = ""
        kind_names = {"meeting": "Meeting", "vorlesung": "Vorlesung",
                      "memo": "Sprachmemo"}
        meta_line = " · ".join(p for p in [
            kind_names.get(str(meta.get("kind", "")), ""),
            created, fmt_duration(meta.get("duration_seconds", 0)),
        ] if p)
        audio_path = rec_audio_path(base)

        # header: back · title + meta line (with who spoke) · menu
        head = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=10)
        back = Gtk.Button(icon_name="go-previous-symbolic", valign=Gtk.Align.START)
        back.add_css_class("flat")
        back.add_css_class("circular")
        back.set_margin_top(4)
        back.set_tooltip_text("Zurück")
        back.connect("clicked", lambda *_: self.nav.pop())
        head.append(back)
        title_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, hexpand=True,
                            spacing=4)
        title_lbl = Gtk.Label(label=current_title, xalign=0, wrap=True,
                              wrap_mode=Pango.WrapMode.WORD_CHAR, lines=2,
                              ellipsize=Pango.EllipsizeMode.END)
        title_lbl.add_css_class("detail-title")
        title_box.append(title_lbl)
        meta_row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=10)
        meta_lbl = Gtk.Label(label=meta_line, xalign=0,
                             ellipsize=Pango.EllipsizeMode.END)
        meta_lbl.add_css_class("dimmed")
        meta_row.append(meta_lbl)
        # who spoke: small avatars + names; click = rename/assign voices
        people_btn = Gtk.MenuButton(valign=Gtk.Align.CENTER, visible=False)
        people_btn.add_css_class("flat")
        people_btn.add_css_class("people-btn")
        people_btn.set_tooltip_text("Sprecher benennen — Stimmen werden künftig erkannt")
        people_box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        people_btn.set_child(people_box)
        if hasattr(Adw, "WrapBox"):
            spk_bar = Adw.WrapBox(child_spacing=6, line_spacing=6)
        else:
            spk_bar = Gtk.FlowBox(selection_mode=Gtk.SelectionMode.NONE,
                                  column_spacing=6, row_spacing=6)
        spk_pop_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8,
                              margin_top=10, margin_bottom=10,
                              margin_start=10, margin_end=10)
        spk_cap = Gtk.Label(label="Wer spricht — klicken zum Benennen", xalign=0)
        spk_cap.add_css_class("caption")
        spk_cap.add_css_class("dimmed")
        spk_pop_box.append(spk_cap)
        spk_pop_box.append(spk_bar)
        spk_pop = Gtk.Popover()
        spk_pop.set_child(spk_pop_box)
        people_btn.set_popover(spk_pop)
        meta_row.append(people_btn)
        title_box.append(meta_row)
        head.append(title_box)
        self._detail["title_lbl"] = title_lbl
        self._detail["spk_bar"] = spk_bar
        self._detail["people_btn"] = people_btn
        self._detail["people_box"] = people_box
        menu_btn = self._detail_menu_button(base)
        menu_btn.set_valign(Gtk.Align.START)
        menu_btn.set_margin_top(4)
        head.append(menu_btn)
        box.append(head)

        # progress (transcription / AI work)
        prog_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=4)
        self._detail["progress_box"] = prog_box
        prog_lbl = Gtk.Label(label="", xalign=0)
        prog_lbl.add_css_class("dimmed")
        bar = Gtk.ProgressBar(show_text=False)
        self._detail["progress_lbl"] = prog_lbl
        self._detail["progress_bar"] = bar
        prog_box.append(prog_lbl)
        prog_box.append(bar)
        box.append(prog_box)

        # two views only: Überblick | Transkript
        content_stack = Adw.ViewStack(vexpand=True)
        if hasattr(content_stack, "set_enable_transitions"):
            content_stack.set_enable_transitions(True)
        # don't measure the hidden page (a long transcript) on every layout
        for prop in ("hhomogeneous", "vhomogeneous"):
            if content_stack.find_property(prop) is not None:
                content_stack.set_property(prop, False)
        self._detail["content_stack"] = content_stack

        center = Gtk.CenterBox()
        if hasattr(Adw, "InlineViewSwitcher"):
            switcher = Adw.InlineViewSwitcher(stack=content_stack,
                                              halign=Gtk.Align.CENTER)
        else:
            switcher = Adw.ViewSwitcher(stack=content_stack,
                                        policy=Adw.ViewSwitcherPolicy.WIDE,
                                        halign=Gtk.Align.CENTER)
        center.set_center_widget(switcher)
        # transcript tools appear only on the transcript
        tools_r = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=2)
        search_toggle = Gtk.ToggleButton(icon_name="system-search-symbolic",
                                         valign=Gtk.Align.CENTER)
        search_toggle.add_css_class("flat")
        search_toggle.set_tooltip_text("Im Transkript suchen")
        tools_r.append(search_toggle)
        tr_copy = Gtk.Button(icon_name="edit-copy-symbolic", valign=Gtk.Align.CENTER)
        tr_copy.add_css_class("flat")
        tr_copy.set_tooltip_text("Transkript kopieren")
        tr_copy.connect("clicked", lambda *_: self._copy(self._transcript_text()))
        tools_r.append(tr_copy)
        tr_edit = Gtk.ToggleButton(icon_name="document-edit-symbolic",
                                   valign=Gtk.Align.CENTER)
        tr_edit.add_css_class("flat")
        tr_edit.set_tooltip_text("Transkript als Text bearbeiten")
        tr_edit.connect("toggled", lambda b: self._set_transcript_edit(base, b.get_active()))
        tools_r.append(tr_edit)
        center.set_end_widget(tools_r)
        self._detail["edit_toggle"] = tr_edit
        self._detail["search_toggle"] = search_toggle
        self._detail["copy_btn"] = tr_copy
        self._detail["tr_tools"] = tools_r
        box.append(center)

        search_rev = Gtk.Revealer(
            transition_type=Gtk.RevealerTransitionType.SLIDE_DOWN)
        self._tr_search = Gtk.SearchEntry(placeholder_text="Im Transkript suchen …")
        self._tr_search.connect("search-changed", lambda *_: self._tr_do_search(reset=True))
        self._tr_search.connect("activate", lambda *_: self._tr_do_search(reset=False))
        search_rev.set_child(self._tr_search)
        box.append(search_rev)

        def toggle_search(btn):
            search_rev.set_reveal_child(btn.get_active())
            if btn.get_active():
                self._tr_search.grab_focus()
            else:
                self._tr_search.set_text("")
                self._tr_do_search(reset=True)
        search_toggle.connect("toggled", toggle_search)

        def on_page(*_a):
            on_tr = content_stack.get_visible_child_name() == "transkript"
            pending = self._detail.get("chat_pending")
            if on_tr and pending is not None:
                pending()
            tools_r.set_opacity(1.0 if on_tr else 0.0)
            tools_r.set_can_target(on_tr)
            if not on_tr and search_toggle.get_active():
                search_toggle.set_active(False)
        content_stack.connect("notify::visible-child-name", on_page)

        box.append(content_stack)

        # — Überblick: what the AI made of it
        ov_scroll = Gtk.ScrolledWindow(vexpand=True)
        ov_scroll.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        ov = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=36,
                     margin_top=10, margin_bottom=28)
        ov_main = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=30, hexpand=True)
        ov_side = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=30)
        ov_side.set_size_request(380, -1)
        ov.append(ov_main)
        ov.append(ov_side)
        for key, col in (("ov_summary", ov_main), ("tasks_box", ov_main),
                         ("ov_docs", ov_side), ("ov_chapters", ov_side)):
            section = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10)
            self._detail[key] = section
            col.append(section)
        self._detail["ov_side"] = ov_side
        ov_scroll.set_child(ov)
        ov_page: Gtk.Widget = ov_scroll
        if hasattr(Adw, "BreakpointBin"):
            # The bin must sit OUTSIDE the scroller: it reports only its size
            # request as minimum, so inside a viewport the content could
            # neither scroll nor wrap to the visible width.
            ov_bin = Adw.BreakpointBin(width_request=300, height_request=200)
            ov_bin.set_child(ov_scroll)
            bp = Adw.Breakpoint.new(Adw.BreakpointCondition.parse("max-width: 980sp"))
            bp.add_setter(ov, "orientation", Gtk.Orientation.VERTICAL)
            bp.add_setter(ov, "spacing", 30)
            ov_bin.add_breakpoint(bp)
            ov_page = ov_bin
        else:
            ov.set_orientation(Gtk.Orientation.VERTICAL)
        content_stack.add_titled(ov_page, "ueberblick", "Überblick")

        # — Transkript view: full-height document editor
        tr_page = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        tr_scroller = Gtk.ScrolledWindow(vexpand=True)
        tr_view = Gtk.TextView(wrap_mode=Gtk.WrapMode.WORD_CHAR,
                               top_margin=16, bottom_margin=32,
                               left_margin=4, right_margin=4,
                               pixels_above_lines=6, pixels_inside_wrap=6)
        apply_document_style(tr_view)
        click = Gtk.GestureClick()
        click.connect("released", self._on_transcript_click)
        tr_view.add_controller(click)
        # Auto-save: leaving the editor persists changes (no save button).
        tr_focus = Gtk.EventControllerFocus()
        tr_focus.connect("leave", lambda *_: self._autosave_transcript(base))
        tr_view.add_controller(tr_focus)
        tr_scroller.set_child(tr_view)
        self._detail["tr_view"] = tr_view
        self._detail["tr_scroller"] = tr_scroller
        tr_scroller.set_visible(False)  # raw text only while editing
        tr_page.append(tr_scroller)
        chat_scroller = Gtk.ScrolledWindow(vexpand=True)
        chat_scroller.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        chat_box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
        chat_box.add_css_class("tr-chat")
        chat_clamp = Adw.Clamp(maximum_size=1040, tightening_threshold=900)
        chat_clamp.set_child(chat_box)
        chat_scroller.set_child(chat_clamp)
        self._detail["chat_scroller"] = chat_scroller
        self._detail["chat_box"] = chat_box
        tr_page.append(chat_scroller)
        # empty-state
        tr_empty = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12,
                           valign=Gtk.Align.CENTER, vexpand=True)
        tr_empty_lbl = Gtk.Label(label="Noch nicht transkribiert.")
        tr_empty_lbl.add_css_class("dimmed")
        tr_empty.append(tr_empty_lbl)
        tr_btn = Gtk.Button(label="Transkribieren", halign=Gtk.Align.CENTER)
        tr_btn.add_css_class("pill")
        tr_btn.add_css_class("suggested-action")
        tr_btn.connect("clicked", lambda *_: self._transcribe(base))
        tr_empty.append(tr_btn)
        self._detail["tr_empty"] = tr_empty
        tr_page.append(tr_empty)
        content_stack.add_titled(tr_page, "transkript", "Transkript")
        self._detail["note_pages"] = []

        # — KI: conversation drawer + the composer (always at hand)
        box.append(self._build_ai_bar(base))

        # Player: a small pill in the header (play · time) instead of a bar
        # at the bottom. Once playback starts, ±10 s appear and a slim
        # scrubber line slides in under the title. Space = play/pause.
        if audio_path.exists():
            pill = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=2,
                           valign=Gtk.Align.START)
            pill.add_css_class("player-pill")
            pill.set_margin_top(2)
            if hasattr(Gtk, "MediaControls"):
                media = Gtk.MediaFile.new_for_filename(str(audio_path))
                self._media = media
                back10 = Gtk.Button(icon_name="media-seek-backward-symbolic", visible=False)
                back10.add_css_class("flat")
                back10.add_css_class("circular")
                back10.set_tooltip_text("10 Sekunden zurück (←)")
                back10.connect("clicked", lambda *_: self._seek_relative(-10))
                play = Gtk.Button(icon_name="media-playback-start-symbolic")
                play.add_css_class("circular")
                play.add_css_class("play-btn")
                play.set_tooltip_text("Abspielen (Leertaste)")
                play.connect("clicked", lambda *_: self._toggle_media())
                fwd10 = Gtk.Button(icon_name="media-seek-forward-symbolic", visible=False)
                fwd10.add_css_class("flat")
                fwd10.add_css_class("circular")
                fwd10.set_tooltip_text("10 Sekunden vor (→)")
                fwd10.connect("clicked", lambda *_: self._seek_relative(10))
                total = float(meta.get("duration_seconds", 0) or 0)

                def fmt(sec: float) -> str:
                    sec = max(0, int(sec))
                    h, rem = divmod(sec, 3600)
                    m, ss = divmod(rem, 60)
                    return f"{h}:{m:02d}:{ss:02d}" if h else f"{m}:{ss:02d}"
                time_lbl = Gtk.Label(label=f"0:00 / {fmt(total)}")
                time_lbl.add_css_class("numeric")
                time_lbl.add_css_class("player-time")
                pill.append(back10)
                pill.append(play)
                pill.append(fwd10)
                pill.append(time_lbl)

                scrub = Gtk.Scale.new_with_range(Gtk.Orientation.HORIZONTAL, 0,
                                                 max(1.0, total), 1.0)
                scrub.set_draw_value(False)
                scrub.set_hexpand(True)
                scrub.add_css_class("player-scrub")
                scrub.connect("change-value", lambda _s, _sc, val: (
                    media.seek(int(max(0.0, val) * 1_000_000)), False)[1])
                scrub_rev = Gtk.Revealer(
                    transition_type=Gtk.RevealerTransitionType.SLIDE_DOWN,
                    reveal_child=False)
                scrub_rev.set_child(scrub)
                self._detail["scrub_rev"] = scrub_rev

                def on_time(*_a):
                    pos = media.get_timestamp() / 1_000_000
                    dur = media.get_duration() / 1_000_000 or total
                    time_lbl.set_label(f"{fmt(pos)} / {fmt(dur)}")
                    if dur > 0:
                        scrub.get_adjustment().set_upper(dur)
                    scrub.set_value(pos)

                def on_playing(*_a):
                    playing = media.get_playing()
                    play.set_icon_name("media-playback-pause-symbolic" if playing
                                       else "media-playback-start-symbolic")
                    play.set_tooltip_text("Pause (Leertaste)" if playing
                                          else "Abspielen (Leertaste)")
                    if playing:
                        back10.set_visible(True)
                        fwd10.set_visible(True)
                        scrub_rev.set_reveal_child(True)
                media.connect("notify::timestamp", on_time)
                media.connect("notify::duration", on_time)
                media.connect("notify::playing", on_playing)
            else:
                # Fallback without a GStreamer GTK backend: simple ffplay toggle.
                play_btn = Gtk.Button(icon_name="media-playback-start-symbolic")
                play_btn.set_tooltip_text("Abspielen")
                play_btn.add_css_class("circular")
                play_btn.add_css_class("play-btn")
                play_lbl = Gtk.Label(label="")
                play_lbl.add_css_class("numeric")
                play_lbl.add_css_class("player-time")
                play_btn.connect("clicked",
                                 lambda *_: self._toggle_play(base, play_btn, play_lbl))
                pill.append(play_btn)
                pill.append(play_lbl)
                self._detail["play_btn"] = play_btn
                self._detail["play_lbl"] = play_lbl
            head.insert_child_after(pill, title_box)
            rev = self._detail.get("scrub_rev")
            if rev is not None:
                box.insert_child_after(rev, head)

            keys = Gtk.EventControllerKey()
            keys.set_propagation_phase(Gtk.PropagationPhase.CAPTURE)
            keys.connect("key-pressed", self._on_detail_key)
            clamp.add_controller(keys)

        page = Adw.NavigationPage(title=current_title, child=clamp)
        self._detail["page"] = page
        on_page()
        self._load_detail_content(base)
        self.nav.push(page)

    @staticmethod
    def _row_wrap(widget):
        # PreferencesGroup expects rows; wrap arbitrary widgets so they sit in the card.
        return widget

    # ── detail: actions menu ─────────────────────────────────────────────────

    def _detail_menu_button(self, base) -> Gtk.MenuButton:
        actions = Gio.SimpleActionGroup()
        for name, callback in (
            ("rename", lambda: self._rename(base)),
            ("ask", lambda: self._open_qa(base)),
            ("chapters", lambda: self._make_chapters(base)),
            ("speakers", lambda: self._make_speakers(base)),
            ("export-obsidian", lambda: self._export_obsidian(base)),
            ("export-srt", lambda: self._export_subtitles(base, "srt")),
            ("export-vtt", lambda: self._export_subtitles(base, "vtt")),
            ("retranscribe", lambda: self._confirm_retranscribe(base)),
            ("open-folder", self._open_folder),
            ("drop-audio", lambda: self._drop_audio(base)),
            ("delete", lambda: self._delete(base, from_detail=True)),
        ):
            action = Gio.SimpleAction.new(name, None)
            action.connect("activate", lambda _a, _p, cb=callback: cb())
            actions.add_action(action)
        menu = Gio.Menu()
        section = Gio.Menu()
        section.append("Titel ändern", "detail.rename")
        menu.append_section(None, section)
        section = Gio.Menu()
        section.append("Kapitel neu erkennen", "detail.chapters")
        section.append("Sprecher neu erkennen", "detail.speakers")
        menu.append_section("Neu analysieren", section)
        export = Gio.Menu()
        export.append("Nach Obsidian exportieren", "detail.export-obsidian")
        export.append("Untertitel (.srt)", "detail.export-srt")
        export.append("Untertitel (.vtt)", "detail.export-vtt")
        menu.append_section("Export", export)
        section = Gio.Menu()
        section.append("Erneut transkribieren", "detail.retranscribe")
        section.append("Ordner öffnen", "detail.open-folder")
        menu.append_section(None, section)
        section = Gio.Menu()
        section.append("Audio entfernen (Transkript bleibt)", "detail.drop-audio")
        section.append("Aufnahme löschen", "detail.delete")
        menu.append_section(None, section)
        btn = Gtk.MenuButton(icon_name="view-more-symbolic", valign=Gtk.Align.CENTER)
        btn.add_css_class("flat")
        btn.set_tooltip_text("Aktionen")
        btn.set_menu_model(menu)
        btn.insert_action_group("detail", actions)
        return btn

    # ── detail: player seek + clickable transcript markers ──────────────────

    _TS_RE = re.compile(r"\[(\d+):(\d{2})(?::(\d{2}))?\]")

    @classmethod
    def _ts_to_seconds(cls, stamp: str) -> int | None:
        if not stamp.startswith("["):
            stamp = f"[{stamp}]"
        m = cls._TS_RE.fullmatch(stamp)
        if not m:
            return None
        first, mm, ss = m.group(1), m.group(2), m.group(3)
        if ss is not None:
            return int(first) * 3600 + int(mm) * 60 + int(ss)
        return int(first) * 60 + int(mm)

    def _seek_to(self, seconds: float) -> None:
        if self._media is None:
            return
        self._media.seek(max(0, int(seconds * 1_000_000)))
        if not self._media.get_playing():
            self._media.play()

    def _toggle_media(self) -> None:
        if self._media is None:
            return
        if self._media.get_playing():
            self._media.pause()
        else:
            self._media.play()

    def _on_detail_key(self, _ctrl, keyval, _code, state) -> bool:
        """Space = play/pause, ←/→ = ±10 s, unless you are typing."""
        if self._media is None or state & (Gdk.ModifierType.CONTROL_MASK
                                           | Gdk.ModifierType.ALT_MASK):
            return False
        root = self.get_root()
        focus = root.get_focus() if root is not None else None
        if isinstance(focus, (Gtk.Text, Gtk.TextView, Gtk.Editable)):
            return False
        if keyval == Gdk.KEY_space:
            self._toggle_media()
            return True
        if keyval in (Gdk.KEY_Left, Gdk.KEY_Right) and self._media.get_timestamp() > 0:
            self._seek_relative(-10 if keyval == Gdk.KEY_Left else 10)
            return True
        return False

    def _seek_relative(self, delta: float) -> None:
        if self._media is None:
            return
        self._seek_to(max(0.0, self._media.get_timestamp() / 1_000_000 + delta))

    def _on_transcript_click(self, _gesture, _n_press, x, y) -> None:
        """Click a [mm:ss] marker → jump the player there.
        Click a speaker name → assign/rename popover for that paragraph."""
        view = self._detail.get("tr_view")
        if view is None:
            return
        bx, by = view.window_to_buffer_coords(Gtk.TextWindowType.WIDGET, int(x), int(y))
        ok, it = view.get_iter_at_location(bx, by)
        if not ok:
            return
        buf = view.get_buffer()
        line_start = it.copy()
        line_start.set_line_offset(0)
        line_end = it.copy()
        if not line_end.ends_line():
            line_end.forward_to_line_end()
        line = buf.get_text(line_start, line_end, False)
        offset = it.get_line_offset()
        for m in self._TS_RE.finditer(line):
            if m.start() <= offset <= m.end():
                seconds = self._ts_to_seconds(m.group(0))
                if seconds is not None and self._media is not None:
                    self._seek_to(seconds)
                return
        spk = re.match(r"^(\[\d+:\d{2}(?::\d{2})?\])\s+([^:\n]{1,20}):", line)
        if spk and spk.start(2) <= offset <= spk.end(2):
            self._open_speaker_assign(self._detail_base, spk.group(1),
                                      spk.group(2), x, y)

    def _decorate_transcript(self) -> None:
        """Timestamps step back (small, gray); 'Sprecher:' prefixes get bold
        color — the transcript reads as structured paragraphs."""
        view = self._detail.get("tr_view")
        if view is None:
            return
        buf = view.get_buffer()
        tag = buf.get_tag_table().lookup("ts-marker")
        if tag is None:
            fg = view.get_color()
            rgba = Gdk.RGBA()
            rgba.red, rgba.green, rgba.blue, rgba.alpha = fg.red, fg.green, fg.blue, 0.45
            tag = buf.create_tag("ts-marker", weight=500, scale=0.82)
            tag.set_property("foreground-rgba", rgba)
        start, end = buf.get_bounds()
        buf.remove_tag(tag, start, end)
        text = buf.get_text(start, end, False)
        for m in self._TS_RE.finditer(text):
            buf.apply_tag(tag, buf.get_iter_at_offset(m.start()),
                          buf.get_iter_at_offset(m.end()))
        # Speaker prefix "[mm:ss] Name: …": bold + one stable color per
        # person ('Ich' = accent) — dialogs scan like a chat, not a wall.
        palette = ((0.15, 0.63, 0.41), (0.90, 0.38, 0.00),
                   (0.57, 0.25, 0.67), (0.75, 0.11, 0.16))
        spk_order: list[str] = []
        for m in re.finditer(r"\]\s([^:\n]{1,20}):", text):
            name = m.group(1)
            if name not in spk_order:
                spk_order.append(name)
            spk_tag = buf.get_tag_table().lookup(f"spk-{name}")
            if spk_tag is None:
                if name == "Ich":
                    r, g, b = accent_rgb()
                else:
                    others = [n for n in spk_order if n != "Ich"]
                    r, g, b = palette[others.index(name) % len(palette)]
                rgba = Gdk.RGBA()
                rgba.red, rgba.green, rgba.blue, rgba.alpha = r, g, b, 1.0
                spk_tag = buf.create_tag(f"spk-{name}", weight=800)
                spk_tag.set_property("foreground-rgba", rgba)
            buf.apply_tag(spk_tag, buf.get_iter_at_offset(m.start(1)),
                          buf.get_iter_at_offset(m.end(1) + 1))

    # ── detail: transcript as a conversation ────────────────────────────────

    def _render_chat(self, base, text: str) -> None:
        """Read view of the transcript: one block per speaker turn with an
        initials avatar, name and time (click = jump there). Consecutive
        paragraphs of the same person share one block. Without speaker
        labels (lectures, memos) it is a calm list of timed paragraphs."""
        box = self._detail.get("chat_box")
        if box is None:
            return
        child = box.get_first_child()
        while child is not None:
            nxt = child.get_next_sibling()
            box.remove(child)
            child = nxt
        self._chat_colors: dict = {}
        self._chat_bodies: list = []   # (Gtk.Label, plain text)
        self._chat_turns: list = []    # (start seconds, widget)
        self._chat_playing = None
        paras = parse_transcript(text)
        if not paras:
            return
        has_speakers = any(name for _s, name, _b in paras)
        colors = speaker_color_classes([n for _s, n, _b in paras if n])
        self._chat_colors = colors

        groups: list[list] = []
        for stamp, name, body in paras:
            if has_speakers and groups and name and groups[-1][0] == name:
                groups[-1][1].append((stamp, body))
            else:
                groups.append([name, [(stamp, body)]])

        def build(name, items):
            turn = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=14)
            turn.add_css_class("tr-turn")
            if has_speakers:
                avatar = Gtk.Label(label=speaker_initials(name) if name else "·",
                                   valign=Gtk.Align.START, halign=Gtk.Align.CENTER)
                avatar.add_css_class("spk-avatar")
                if name:
                    avatar.add_css_class(colors[name])
                turn.append(avatar)
            col = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6, hexpand=True)
            head = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=2)
            first_stamp = items[0][0]
            if has_speakers and name:
                name_btn = Gtk.Button(label=name)
                name_btn.add_css_class("flat")
                name_btn.add_css_class("tr-name")
                name_btn.add_css_class(colors[name])
                name_btn.set_tooltip_text("Diesen Abschnitt einem anderen Sprecher zuordnen")
                name_btn.connect(
                    "clicked",
                    lambda b, st=f"[{first_stamp}]", n=name:
                        self._open_speaker_assign(base, st, n, 0, 0, anchor=b))
                head.append(name_btn)
            if first_stamp:
                head.append(self._stamp_button(first_stamp))
            if head.get_first_child() is not None:
                col.append(head)
            for idx, (stamp, body) in enumerate(items):
                lbl = Gtk.Label(label=body, xalign=0, wrap=True, selectable=True)
                lbl.set_wrap_mode(Pango.WrapMode.WORD_CHAR)
                lbl.add_css_class("tr-body")
                lbl.set_margin_start(4)
                self._chat_bodies.append((lbl, body))
                col.append(lbl)
                secs = self._ts_to_seconds(f"[{stamp}]") if stamp else None
                if secs is not None:
                    self._chat_turns.append((secs, turn))
            turn.append(col)
            box.append(turn)

        # Built only when the transcript is actually looked at, and in one
        # go: growing a visible box row by row re-measures every wrapped
        # label each frame, which made opening a recording stutter.
        gen = object()
        self._chat_gen = gen

        def fill() -> bool:
            if getattr(self, "_chat_gen", None) is not gen or \
                    self._detail.get("chat_box") is not box:
                return False
            self._detail["chat_pending"] = None
            scroller = self._detail.get("chat_scroller")
            vis = scroller.get_visible() if scroller is not None else True
            if scroller is not None:
                scroller.set_visible(False)  # one layout pass, not hundreds
            for name, items in groups:
                build(name, items)
            if scroller is not None:
                scroller.set_visible(vis)
            return False
        stack = self._detail.get("content_stack")
        if stack is not None and stack.get_visible_child_name() != "transkript":
            self._detail["chat_pending"] = fill
        else:
            fill()

        media = self._media
        if media is not None and not getattr(self, "_chat_media_hooked", None) is media:
            media.connect("notify::timestamp", self._on_chat_media_tick)
            self._chat_media_hooked = media

    def _stamp_button(self, stamp: str) -> Gtk.Button:
        btn = Gtk.Button(label=stamp, valign=Gtk.Align.CENTER)
        btn.add_css_class("flat")
        btn.add_css_class("tr-stamp")
        btn.add_css_class("numeric")
        btn.set_tooltip_text("Ab hier abspielen")

        def jump(_b):
            secs = self._ts_to_seconds(f"[{stamp}]")
            if secs is not None and self._media is not None:
                self._seek_to(secs)
                if not self._media.get_playing():
                    self._media.play()
        btn.connect("clicked", jump)
        return btn

    def _on_chat_media_tick(self, media, _pspec) -> None:
        turns = getattr(self, "_chat_turns", None)
        if not turns or media is not self._media:
            return
        pos = media.get_timestamp() / 1_000_000
        current = None
        for secs, widget in turns:
            if secs <= pos + 0.3:
                current = widget
            else:
                break
        if current is not self._chat_playing:
            if self._chat_playing is not None:
                self._chat_playing.remove_css_class("playing")
            if current is not None and media.get_playing():
                current.add_css_class("playing")
            self._chat_playing = current if media.get_playing() else None

    def _set_transcript_edit(self, base, editing: bool) -> None:
        """Pencil toggle: raw text editor (with [mm:ss] and names) vs. the
        conversation view. Leaving edit mode saves and re-renders."""
        if not self._detail:
            return
        if not editing and self._detail.get("editing"):
            self._autosave_transcript(base)
        self._detail["editing"] = editing
        if self._detail_base == base:
            self._load_detail_content(base)
        if editing:
            self._detail["tr_view"].grab_focus()

    def _chat_search(self, needle: str, reset: bool) -> None:
        bodies = getattr(self, "_chat_bodies", [])
        hits = []
        low = needle.lower()
        for lbl, text in bodies:
            if not low or low not in text.lower():
                lbl.set_text(text)
                continue
            parts, i, tl = [], 0, text.lower()
            while True:
                j = tl.find(low, i)
                if j < 0:
                    parts.append(GLib.markup_escape_text(text[i:]))
                    break
                parts.append(GLib.markup_escape_text(text[i:j]))
                parts.append('<span background="#f6d32d80">'
                             + GLib.markup_escape_text(text[j:j + len(needle)]) + "</span>")
                i = j + len(needle)
            lbl.set_markup("".join(parts))
            hits.append(lbl)
        if not hits:
            self._chat_hit = -1
            return
        self._chat_hit = 0 if reset else (getattr(self, "_chat_hit", -1) + 1) % len(hits)
        target = hits[self._chat_hit]
        scroller = self._detail.get("chat_scroller")
        box = self._detail.get("chat_box")
        if scroller is None or box is None:
            return
        coords = target.translate_coordinates(box, 0, 0)
        if coords:
            y = coords[-1]
            scroller.get_vadjustment().set_value(max(0.0, y - 80))

    def _load_chapters(self, base) -> None:
        """Chapters as a quiet table of contents in the overview (click =
        play from there)."""
        box = self._detail.get("ov_chapters")
        if box is None:
            return
        self._clear(box)
        try:
            chapters = json.loads(
                (RECORDINGS_DIR / f"{base}.chapters.json").read_text(encoding="utf-8"))
        except Exception:
            chapters = []
        rows = []
        for chapter in chapters if isinstance(chapters, list) else []:
            stamp = str(chapter.get("time", ""))
            title = str(chapter.get("title", "")).strip()
            seconds = self._ts_to_seconds(stamp)
            if seconds is not None and title:
                rows.append((stamp.strip("[]"), title, seconds))
        box.set_visible(bool(rows))
        if not rows:
            return
        box.append(self._ov_heading("Kapitel"))
        lst = Gtk.ListBox(selection_mode=Gtk.SelectionMode.NONE)
        lst.add_css_class("boxed-list")
        for stamp, title, seconds in rows:
            row = Adw.ActionRow(title=GLib.markup_escape_text(title), activatable=True)
            t = Gtk.Label(label=stamp, valign=Gtk.Align.CENTER, width_chars=6, xalign=0)
            t.add_css_class("numeric")
            t.add_css_class("dimmed")
            row.add_prefix(t)
            row.set_tooltip_text("Ab hier abspielen")
            row.connect("activated", lambda _r, sec=seconds: self._play_from(sec))
            lst.append(row)
        box.append(lst)

    def _play_from(self, seconds: float) -> None:
        if self._media is None:
            return
        self._seek_to(seconds)
        if not self._media.get_playing():
            self._media.play()

    @staticmethod
    def _clear(box) -> None:
        child = box.get_first_child()
        while child is not None:
            nxt = child.get_next_sibling()
            box.remove(child)
            child = nxt

    @staticmethod
    def _ov_heading(text: str, end: Gtk.Widget | None = None) -> Gtk.Widget:
        row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        lbl = Gtk.Label(label=text, xalign=0, hexpand=True)
        lbl.add_css_class("ov-title")
        row.append(lbl)
        if end is not None:
            end.set_valign(Gtk.Align.CENTER)
            row.append(end)
        return row

    def _make_chapters(self, base) -> None:
        if not (RECORDINGS_DIR / f"{base}.txt").exists():
            self._toast("Erst transkribieren — Kapitel entstehen aus dem Transkript.")
            return
        self._toast("Erkenne Kapitel …")

        def done(r: dict) -> bool:
            if "error" in r:
                self._toast(f"Kapitel fehlgeschlagen: {r['error']}")
            else:
                self._toast(f"{len(r.get('chapters', []))} Kapitel erkannt ✓")
                if self._detail_base == base:
                    self._load_chapters(base)
            return False

        def work():
            r = recorder_call("chapters", base, timeout=300)
            GLib.idle_add(done, r)
        threading.Thread(target=work, daemon=True).start()

    def _make_speakers(self, base) -> None:
        if not load_config().get("speaker_enabled"):
            self._toast("Aktiviere erst „Sprechererkennung“ in den Einstellungen.")
            return
        if not (RECORDINGS_DIR / f"{base}.txt").exists():
            self._toast("Erst transkribieren.")
            return
        # Optional exact speaker count: fixes the hard cases (two similar
        # voices merged, or one voice split) when the user knows who was there.
        dlg = Adw.AlertDialog(
            heading="Sprecher neu erkennen",
            body="Wie viele Personen sprechen in der Aufnahme? Bei 0 wird die "
                 "Anzahl automatisch bestimmt.")
        spin = Gtk.SpinButton.new_with_range(0, 12, 1)
        spin.set_value(0)
        spin.set_halign(Gtk.Align.CENTER)
        dlg.set_extra_child(spin)
        dlg.add_response("cancel", "Abbrechen")
        dlg.add_response("ok", "Erkennen")
        dlg.set_response_appearance("ok", Adw.ResponseAppearance.SUGGESTED)
        dlg.set_default_response("ok")

        def on_resp(_d, resp):
            if resp == "ok":
                self._run_speakers(base, int(spin.get_value()))

        dlg.connect("response", on_resp)
        dlg.present(self.get_root())

    def _run_speakers(self, base, num_speakers: int = 0) -> None:
        self._toast("Erkenne Sprecher … (kann etwas dauern)")

        def done(r: dict) -> bool:
            if "error" in r:
                hint = {"speaker_models_missing": "Sprecher-Modelle fehlen (Einstellungen → aktivieren).",
                        "no_speakers": "Keine Sprecher erkannt."}.get(r["error"], r["error"])
                self._toast(f"Sprecher: {hint}")
            else:
                n = r.get("speakers", 0)
                me = " (inkl. dir)" if r.get("has_me") else ""
                self._toast(f"{n} Sprecher erkannt{me} ✓")
                if self._detail_base == base:
                    self._load_detail_content(base)  # reload transcript with prefixes
            return False

        def work():
            extra = ["--speakers", str(num_speakers)] if num_speakers > 0 else []
            r = recorder_call("diarize", base, *extra, timeout=3600)
            GLib.idle_add(done, r)
        threading.Thread(target=work, daemon=True).start()

    # ── detail: speaker chips + naming (feeds the global voice registry) ────

    def _read_speakers(self, base) -> list:
        """speakers.json segments — supports the old bare-list format too."""
        try:
            data = json.loads(
                (RECORDINGS_DIR / f"{base}.speakers.json").read_text(encoding="utf-8"))
        except Exception:
            return []
        segs = data.get("segments") if isinstance(data, dict) else data
        return segs if isinstance(segs, list) else []

    def _load_speakers(self, base) -> None:
        bar = self._detail.get("spk_bar")
        if bar is None:
            return
        child = bar.get_first_child()
        while child is not None:
            nxt = child.get_next_sibling()
            bar.remove(child)
            child = nxt
        talk: dict[str, float] = {}
        for seg in self._read_speakers(base):
            label = str(seg.get("label", "")).strip()
            if not label:
                continue
            talk[label] = talk.get(label, 0.0) + max(
                0.0, float(seg.get("end", 0)) - float(seg.get("start", 0)))
        bar.set_visible(bool(talk))
        people_btn = self._detail.get("people_btn")
        people_box = self._detail.get("people_box")
        if people_btn is not None and people_box is not None:
            self._clear(people_box)
            people_btn.set_visible(bool(talk))
            order = sorted(talk.items(), key=lambda kv: -kv[1])
            colors = getattr(self, "_chat_colors", {}) or speaker_color_classes(
                [n for n, _s in order])
            for name, _secs in order[:4]:
                av = Gtk.Label(label=speaker_initials(name), valign=Gtk.Align.CENTER)
                av.add_css_class("mini-avatar")
                av.add_css_class(colors.get(name, "spk-c1"))
                people_box.append(av)
            names = ", ".join(n for n, _s in order[:3])
            if len(order) > 3:
                names += f" +{len(order) - 3}"
            lbl = Gtk.Label(label=names, valign=Gtk.Align.CENTER)
            lbl.add_css_class("dimmed")
            people_box.append(lbl)
        if not talk:
            return
        for label, secs in sorted(talk.items(), key=lambda kv: -kv[1]):
            mins = secs / 60
            t = f"{mins:.0f} min" if mins >= 1 else f"{secs:.0f} s"
            btn = Gtk.Button(label=f"{label} · {t}")
            btn.add_css_class("flat")
            btn.add_css_class("spk-chip")
            color = getattr(self, "_chat_colors", {}).get(label)
            if color and label != "Ich":
                btn.add_css_class(color)
            if label == "Ich":
                btn.add_css_class("spk-chip-me")
                btn.set_tooltip_text("Deine Stimme — über dein Stimmprofil erkannt")
            elif label.startswith("Sprecher "):
                btn.set_tooltip_text("Klicken zum Benennen — die Stimme wird "
                                     "künftig automatisch erkannt")
            else:
                btn.set_tooltip_text("Aus dem Stimm-Register erkannt — klicken "
                                     "zum Umbenennen")
            btn.connect("clicked",
                        lambda _b, l=label: self._rename_speaker_dialog(base, l))
            bar.append(btn)

    def _known_speakers(self, base) -> list[str]:
        """All speaker labels of a recording (segments + transcript prefixes)."""
        names: list[str] = []
        for seg in self._read_speakers(base):
            label = str(seg.get("label", "")).strip()
            if label and label not in names:
                names.append(label)
        for m in re.finditer(r"^\[\d+:\d{2}(?::\d{2})?\]\s+([^:\n]{1,20}):",
                             self._transcript_text(), re.MULTILINE):
            if m.group(1) not in names:
                names.append(m.group(1))
        return names

    def _open_speaker_assign(self, base, stamp: str, current: str,
                             x: float, y: float, anchor=None) -> None:
        """Popover on a transcript speaker name: reassign THIS paragraph to a
        known/new speaker, or rename the speaker everywhere."""
        view = anchor if anchor is not None else self._detail.get("tr_view")
        if view is None or base is None:
            return
        pop = Gtk.Popover()
        pop.set_parent(view)
        if anchor is None:
            rect = Gdk.Rectangle()
            rect.x, rect.y, rect.width, rect.height = int(x), int(y), 1, 1
            pop.set_pointing_to(rect)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2,
                      margin_top=8, margin_bottom=8,
                      margin_start=8, margin_end=8)
        cap = Gtk.Label(label=f"Absatz {stamp} gehört zu …", xalign=0)
        cap.add_css_class("dimmed")
        cap.add_css_class("caption")
        box.append(cap)

        def done(r: dict, name: str) -> bool:
            if "error" in r:
                self._toast(f"Zuordnen fehlgeschlagen: {r['error']}")
            else:
                self._toast(f"Absatz {stamp} → „{name}“ ✓")
                if self._detail_base == base:
                    self._load_detail_content(base)
            return False

        def assign(name: str) -> None:
            pop.popdown()

            def work():
                r = recorder_call("reassign-speaker", base, "--stamp", stamp,
                                  "--new", name, timeout=30)
                GLib.idle_add(done, r, name)
            threading.Thread(target=work, daemon=True).start()

        known = self._known_speakers(base)
        for name in known:
            if name == current:
                continue
            btn = Gtk.Button()
            btn.add_css_class("flat")
            btn.set_child(Gtk.Label(label=name, xalign=0))
            btn.connect("clicked", lambda _b, n=name: assign(n))
            box.append(btn)
        nums = [int(m.group(1)) for n in known
                for m in [re.fullmatch(r"Sprecher (\d+)", n)] if m]
        nxt = f"Sprecher {max(nums, default=1) + 1}"
        new_btn = Gtk.Button()
        new_btn.add_css_class("flat")
        new_btn.set_child(Gtk.Label(label=f"Neuer Sprecher ({nxt})", xalign=0))
        new_btn.connect("clicked", lambda *_: assign(nxt))
        box.append(new_btn)
        box.append(Gtk.Separator(margin_top=4, margin_bottom=4))
        ren = Gtk.Button()
        ren.add_css_class("flat")
        ren.set_child(Gtk.Label(label=f"„{current}“ überall ändern …", xalign=0))
        ren.connect("clicked",
                    lambda *_: (pop.popdown(),
                                self._rename_speaker_dialog(base, current)))
        box.append(ren)
        pop.set_child(box)
        pop.connect("closed", lambda p: GLib.idle_add(p.unparent))
        pop.popup()

    def _rename_speaker_dialog(self, base, old: str) -> None:
        if old == "Ich":
            self._toast("Das bist du — erkannt über dein Stimmprofil.")
            return
        dlg = Adw.AlertDialog(
            heading=f"Wer ist „{old}“?",
            body="Ein Name ersetzt das Label im Transkript; die Stimme wird "
                 "gemerkt und künftig automatisch erkannt. „Das bin ich“ "
                 "lernt die Stimme stattdessen in dein eigenes Stimmprofil.")
        entry = Gtk.Entry(placeholder_text="z. B. Anna", max_length=20,
                          activates_default=True)
        if not old.startswith("Sprecher "):
            entry.set_text(old)
        dlg.set_extra_child(entry)
        dlg.add_response("cancel", "Abbrechen")
        dlg.add_response("me", "Das bin ich")
        dlg.add_response("ok", "Benennen")
        dlg.set_response_appearance("ok", Adw.ResponseAppearance.SUGGESTED)
        dlg.set_default_response("ok")

        def done(r: dict, new: str) -> bool:
            if "error" in r:
                hint = {"bad_name": "Name bitte ohne Doppelpunkt, max. 20 Zeichen.",
                        "speaker_not_found": "Sprecher nicht gefunden."}.get(
                    r["error"], r["error"])
                self._toast(f"Benennen fehlgeschlagen: {hint}")
            else:
                extra = " — wird künftig automatisch erkannt" if r.get("voice_saved") else ""
                n_also = len(r.get("also_renamed") or [])
                if n_also:
                    extra += (f", auch in {n_also} weiteren Aufnahme"
                              f"{'n' if n_also > 1 else ''} benannt")
                self._toast(f"„{new}“ gespeichert{extra} ✓")
                if self._detail_base == base:
                    self._load_detail_content(base)
            return False

        def done_me(r: dict) -> bool:
            if "error" in r:
                hint = {"no_voice_data": "Keine Stimmdaten — einmal „Sprecher "
                                         "neu erkennen“ ausführen.",
                        "model_mismatch": "Mit anderem Stimm-Modell erkannt — "
                                          "einmal „Sprecher neu erkennen“."}.get(
                    r["error"], r["error"])
                self._toast(f"Fehlgeschlagen: {hint}")
            else:
                self._toast(f"Deine Stimme gelernt ✓ (Profil: "
                            f"{r.get('profile_count', '?')} Probe(n))")
                if self._detail_base == base:
                    self._load_detail_content(base)
            return False

        def on_resp(_d, resp):
            if resp == "me":
                def work_me():
                    r = recorder_call("mark-me", base, "--label", old, timeout=60)
                    GLib.idle_add(done_me, r)
                threading.Thread(target=work_me, daemon=True).start()
                return
            if resp != "ok":
                return
            new = entry.get_text().strip()
            if not new or ":" in new:
                self._toast("Bitte einen Namen ohne Doppelpunkt eingeben.")
                return

            def work():
                r = recorder_call("rename-speaker", base,
                                  "--old", old, "--new", new, timeout=60)
                GLib.idle_add(done, r, new)
            threading.Thread(target=work, daemon=True).start()

        dlg.connect("response", on_resp)
        dlg.present(self.get_root())

    # ── detail: transcript search with highlight ────────────────────────────

    def _tr_do_search(self, reset: bool) -> None:
        view = self._detail.get("tr_view")
        if view is None or not hasattr(self, "_tr_search"):
            return
        if not self._detail.get("editing"):
            self._chat_search(self._tr_search.get_text().strip(), reset)
            return
        buf = view.get_buffer()
        tag = buf.get_tag_table().lookup("search-hit")
        if tag is None:
            r, g, b = accent_rgb()
            rgba = Gdk.RGBA()
            rgba.red, rgba.green, rgba.blue, rgba.alpha = r, g, b, 0.35
            tag = buf.create_tag("search-hit")
            tag.set_property("background-rgba", rgba)
        start, end = buf.get_bounds()
        buf.remove_tag(tag, start, end)
        needle = self._tr_search.get_text().strip()
        if not needle:
            return
        flags = Gtk.TextSearchFlags.CASE_INSENSITIVE | Gtk.TextSearchFlags.TEXT_ONLY
        it = buf.get_start_iter()
        first_match = None
        while True:
            result = it.forward_search(needle, flags, None)
            if not result:
                break
            m_start, m_end = result
            buf.apply_tag(tag, m_start, m_end)
            if first_match is None:
                first_match = m_start.copy()
            it = m_end
        if reset:
            target = first_match
        else:  # Enter: jump to the next match after the cursor
            cursor = buf.get_iter_at_mark(buf.get_insert())
            cursor.forward_char()
            result = cursor.forward_search(needle, flags, None)
            target = result[0] if result else first_match
        if target is not None:
            buf.place_cursor(target)
            view.scroll_to_iter(target, 0.1, False, 0.0, 0.0)

    # ── detail: destructive/maintenance actions ─────────────────────────────

    def _confirm_retranscribe(self, base) -> None:
        dlg = Adw.AlertDialog(heading="Erneut transkribieren?",
                              body="Das aktuelle Transkript wird verworfen und neu erstellt.")
        dlg.add_response("cancel", "Abbrechen")
        dlg.add_response("go", "Neu transkribieren")
        dlg.set_response_appearance("go", Adw.ResponseAppearance.DESTRUCTIVE)
        dlg.connect("response",
                    lambda _d, resp: self._retranscribe(base) if resp == "go" else None)
        dlg.present(self.get_root())

    def _drop_audio(self, base) -> None:
        dlg = Adw.AlertDialog(
            heading="Audio entfernen?",
            body="Die Audiodatei wird gelöscht, Transkript und Notizen bleiben "
                 "erhalten. Spart Speicherplatz — Anhören ist danach nicht mehr möglich.")
        dlg.add_response("cancel", "Abbrechen")
        dlg.add_response("drop", "Audio entfernen")
        dlg.set_response_appearance("drop", Adw.ResponseAppearance.DESTRUCTIVE)

        def on_resp(_d, resp):
            if resp != "drop":
                return
            self._stop_play()
            rec_audio_path(base).unlink(missing_ok=True)
            self._toast("Audio entfernt — Transkript bleibt")
            if self._detail_base == base:
                self.nav.pop()
                self._open_detail(base)
            self.refresh()

        dlg.connect("response", on_resp)
        dlg.present(self.get_root())

    # ── detail: Q&A (Frag die Aufnahme) — dezenter On-Demand-Dialog ──────────

    AI_SUGGESTIONS = (
        ("Was muss ich tun?", "Was muss ich nach diesem Gespräch konkret tun? "
         "Nenne die Punkte kurz, jeweils mit Frist und von wem, falls genannt."),
        ("E-Mail mit Ergebnissen", "Entwirf eine kurze, freundliche E-Mail an die "
         "Beteiligten mit den Ergebnissen und den nächsten Schritten."),
        ("Offene Fragen", "Welche Fragen sind offen geblieben oder müssen noch "
         "geklärt werden?"),
        ("Protokoll", None),
    )

    def _build_ai_bar(self, base) -> Gtk.Widget:
        """The AI is the main tool of a recording: one composer at the bottom
        (type or speak), answers slide up above it as a short conversation
        that is kept with the recording."""
        wrap = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)

        drawer = Gtk.Revealer(transition_type=Gtk.RevealerTransitionType.SLIDE_UP,
                              reveal_child=False)
        panel = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        panel.add_css_class("ai-panel")
        phead = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=4)
        ptitle = Gtk.Label(label="✦  KI", xalign=0, hexpand=True)
        ptitle.add_css_class("ai-eyebrow")
        phead.append(ptitle)
        clear = Gtk.Button(icon_name="user-trash-symbolic")
        clear.add_css_class("flat")
        clear.add_css_class("circular")
        clear.set_tooltip_text("Gespräch löschen")
        clear.connect("clicked", lambda *_: self._clear_ai_chat(base))
        phead.append(clear)
        hide = Gtk.Button(icon_name="go-down-symbolic")
        hide.add_css_class("flat")
        hide.add_css_class("circular")
        hide.set_tooltip_text("Einklappen")
        hide.connect("clicked", lambda *_: self._show_ai_drawer(False))
        phead.append(hide)
        panel.append(phead)
        scroller = Gtk.ScrolledWindow(propagate_natural_height=True,
                                      max_content_height=340)
        scroller.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        thread = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=18,
                         margin_bottom=4)
        scroller.set_child(thread)
        panel.append(scroller)
        drawer.set_child(panel)
        wrap.append(drawer)

        comp = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=4)
        comp.add_css_class("ai-composer")
        spark = Gtk.Label(label="✦", valign=Gtk.Align.CENTER)
        spark.add_css_class("ai-spark")
        comp.append(spark)
        entry = Gtk.Text(hexpand=True, valign=Gtk.Align.CENTER)
        entry.set_placeholder_text("Frag die Aufnahme oder gib der KI einen Auftrag …")
        entry.connect("activate", lambda *_: self._ask_question(base))
        comp.append(entry)
        history = Gtk.Button(icon_name="go-up-symbolic", valign=Gtk.Align.CENTER,
                             visible=False)
        history.add_css_class("flat")
        history.add_css_class("circular")
        history.set_tooltip_text("Bisheriges Gespräch anzeigen")
        history.connect("clicked", lambda *_: self._show_ai_drawer(
            not drawer.get_reveal_child()))
        comp.append(history)
        mic = Gtk.Button(icon_name="audio-input-microphone-symbolic",
                         valign=Gtk.Align.CENTER)
        mic.add_css_class("flat")
        mic.add_css_class("circular")
        mic.set_tooltip_text("Frage oder Auftrag einsprechen")
        mic.connect("clicked", lambda *_: self._ai_dictate(base))
        comp.append(mic)
        send = Gtk.Button(icon_name="go-up-symbolic", valign=Gtk.Align.CENTER)
        send.add_css_class("circular")
        send.add_css_class("ai-send")
        send.set_tooltip_text("Senden")
        send.connect("clicked", lambda *_: self._ask_question(base))
        comp.append(send)
        wrap.append(comp)

        chips = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6,
                        halign=Gtk.Align.CENTER)
        for label, prompt in self.AI_SUGGESTIONS:
            chip = Gtk.Button(label=label)
            chip.add_css_class("ai-chip")
            if prompt is None:
                focus = next(f for l, _i, _d, f in self.FOCUS_PRESETS if l == "Protokoll")
                chip.set_tooltip_text("Als Dokument erstellen")
                chip.connect("clicked", lambda *_a, f=focus: self._summarize(base, f, "Protokoll"))
            else:
                chip.connect("clicked", lambda *_a, q=prompt, l=label:
                             self._ask_question(base, q, title=l))
            chips.append(chip)
        more = Gtk.Button(label="Mehr …")
        more.add_css_class("ai-chip")
        more.set_tooltip_text("Lernnotizen, eigene Vorlagen, eigene Aufträge")
        more.connect("clicked", lambda *_: self._open_ai_tools(base))
        chips.append(more)
        wrap.append(chips)

        self._detail.update({
            "qa_entry": entry, "qa_answers": thread, "qa_send": send,
            "ai_drawer": drawer, "ai_scroller": scroller, "ai_history": history,
            "ai_mic": mic, "ai_chips": chips, "ai_composer": comp,
        })
        for item in self._read_ai_chat(base):
            q, a = str(item.get("q", "")), str(item.get("a", ""))
            if q and a:
                _item, a_lbl, a_col = self._ai_item(q, item.get("title", ""))
                thread.append(_item)
                self._ai_fill(base, a_col, a_lbl, q, a, item.get("title", ""))
        history.set_visible(thread.get_first_child() is not None)
        return wrap

    def _show_ai_drawer(self, show: bool) -> None:
        drawer = self._detail.get("ai_drawer")
        if drawer is None:
            return
        drawer.set_reveal_child(show)

        def settle() -> bool:
            # Some compositors/renderers never tick the slide animation; then
            # just show (or hide) it without one.
            if drawer.get_reveal_child() != drawer.get_child_revealed():
                kind = drawer.get_transition_type()
                drawer.set_transition_type(Gtk.RevealerTransitionType.NONE)
                want = drawer.get_reveal_child()
                drawer.set_reveal_child(not want)
                drawer.set_reveal_child(want)
                drawer.set_transition_type(kind)
                if want:
                    GLib.idle_add(self._ai_scroll_end)
            return False
        GLib.timeout_add(600, settle)
        hist = self._detail.get("ai_history")
        if hist is not None:
            hist.set_icon_name("go-down-symbolic" if show else "go-up-symbolic")
        if show:
            GLib.timeout_add(260, self._ai_scroll_end)

    def _ai_scroll_end(self) -> bool:
        sc = self._detail.get("ai_scroller")
        if sc is not None:
            adj = sc.get_vadjustment()
            adj.set_value(adj.get_upper())
        return False

    def _ai_item(self, question: str, title: str = ""):
        item = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10)
        q = Gtk.Label(label=title or question, xalign=0, wrap=True, selectable=True,
                      halign=Gtk.Align.END, max_width_chars=60)
        q.add_css_class("q-bubble")
        if title:
            q.set_tooltip_text(question)
        item.append(q)
        row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=10)
        av = Gtk.Label(label="✦", valign=Gtk.Align.START)
        av.add_css_class("ai-avatar")
        row.append(av)
        col = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6, hexpand=True)
        a_lbl = Gtk.Label(label="Liest das Transkript …", xalign=0, wrap=True,
                          wrap_mode=Pango.WrapMode.WORD_CHAR, selectable=True)
        a_lbl.add_css_class("dimmed")
        a_lbl.add_css_class("ai-text")
        col.append(a_lbl)
        row.append(col)
        item.append(row)
        return item, a_lbl, col

    def _ai_fill(self, base, col, a_lbl, question: str, answer: str,
                 title: str = "", error: bool = False) -> None:
        a_lbl.remove_css_class("dimmed")
        if error:
            a_lbl.set_text(answer)
            a_lbl.add_css_class("error")
            return
        a_lbl.set_text(self._md_light(answer))
        actions = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=4)
        stamps: list[str] = []
        for match in self._TS_RE.finditer(answer):
            if match.group(0) not in stamps:
                stamps.append(match.group(0))
        for stamp in stamps[:5]:
            seconds = self._ts_to_seconds(stamp)
            if seconds is None or self._media is None:
                continue
            jump = Gtk.Button(label=f"▶ {stamp.strip('[]')}")
            jump.add_css_class("ai-chip")
            jump.set_tooltip_text("Im Audio dorthin springen")
            jump.connect("clicked", lambda _b, sec=seconds: self._play_from(sec))
            actions.append(jump)
        copy = Gtk.Button(icon_name="edit-copy-symbolic")
        copy.add_css_class("flat")
        copy.add_css_class("circular")
        copy.set_tooltip_text("Antwort kopieren")
        copy.connect("clicked", lambda *_: self._copy(answer))
        actions.append(copy)
        save = Gtk.Button(icon_name="document-save-symbolic")
        save.add_css_class("flat")
        save.add_css_class("circular")
        save.set_tooltip_text("Als Dokument speichern")
        save.connect("clicked", lambda b: self._save_answer_as_doc(
            base, question, answer, title, b))
        actions.append(save)
        col.append(actions)

    def _ask_question(self, base, text: str | None = None, title: str = "") -> None:
        entry = self._detail.get("qa_entry")
        if entry is None or self._qa_busy:
            return
        question = (text if text is not None else entry.get_text()).strip()
        if not question:
            return
        if not (RECORDINGS_DIR / f"{base}.txt").exists():
            self._toast("Erst transkribieren, dann kann die KI damit arbeiten.")
            return
        self._qa_busy = True
        if text is None:
            entry.set_text("")
        send = self._detail.get("qa_send")
        if send is not None:
            send.set_sensitive(False)
        item, a_lbl, a_col = self._ai_item(question, title)
        self._detail["qa_answers"].append(item)
        hist = self._detail.get("ai_history")
        if hist is not None:
            hist.set_visible(True)
        self._show_ai_drawer(True)

        def done(r: dict) -> bool:
            self._qa_busy = False
            try:
                if send is not None:
                    send.set_sensitive(True)
                if "error" in r:
                    self._ai_fill(base, a_col, a_lbl, question,
                                  f"Das hat nicht geklappt: {r['error']}", error=True)
                else:
                    answer = str(r.get("answer", "")).strip() or "(keine Antwort)"
                    self._ai_fill(base, a_col, a_lbl, question, answer, title)
                    self._append_ai_chat(base, question, answer, title)
                    GLib.timeout_add(120, self._ai_scroll_end)
            except Exception:
                pass  # detail page was closed meanwhile
            return False

        def work():
            r = recorder_call("ask", base, "--question", question, timeout=600)
            GLib.idle_add(done, r)
        threading.Thread(target=work, daemon=True).start()

    # conversation is kept per recording in <base>.chat.json
    def _read_ai_chat(self, base) -> list:
        try:
            data = json.loads((RECORDINGS_DIR / f"{base}.chat.json").read_text(encoding="utf-8"))
            return data if isinstance(data, list) else []
        except Exception:
            return []

    def _append_ai_chat(self, base, question: str, answer: str, title: str = "") -> None:
        data = self._read_ai_chat(base)
        data.append({"q": question, "a": answer, "title": title,
                     "at": datetime.now().isoformat(timespec="seconds")})
        try:
            atomic_write(RECORDINGS_DIR / f"{base}.chat.json",
                         json.dumps(data[-50:], ensure_ascii=False, indent=2))
        except Exception:
            pass

    def _clear_ai_chat(self, base) -> None:
        (RECORDINGS_DIR / f"{base}.chat.json").unlink(missing_ok=True)
        thread = self._detail.get("qa_answers")
        if thread is not None:
            self._clear(thread)
        self._show_ai_drawer(False)
        hist = self._detail.get("ai_history")
        if hist is not None:
            hist.set_visible(False)

    def _save_answer_as_doc(self, base, question: str, answer: str, title: str,
                            btn=None) -> None:
        path = RECORDINGS_DIR / f"{base}.notes.json"
        try:
            data = json.loads(path.read_text(encoding="utf-8")) if path.exists() else []
        except Exception:
            self._toast("Dokumente-Datei nicht lesbar, nichts gespeichert")
            return
        if not isinstance(data, list):
            data = []
        label = title or " ".join(question.rstrip("?.!").split()[:4])
        data.append({"label": label[:30], "focus": question,
                     "created": datetime.now().isoformat(timespec="seconds"),
                     "text": answer})
        atomic_write(path, json.dumps(data, indent=2, ensure_ascii=False))
        if btn is not None:
            btn.set_icon_name("object-select-symbolic")
            btn.set_sensitive(False)
        self._toast(f"Als Dokument „{label[:30]}“ gespeichert ✓")
        self._load_notes(base)

    def _ai_dictate(self, base) -> None:
        """Mic in the AI bar: speak the question/order, it is sent right away."""
        mic = self._detail.get("ai_mic")
        proc = getattr(self, "_ai_rec", None)
        if proc is None:
            handle = tempfile.NamedTemporaryFile(prefix="whisper-ki-", suffix=".wav",
                                                 delete=False)
            handle.close()
            self._ai_wav = handle.name
            device = str(load_config().get("record_device", "default"))
            try:
                self._ai_rec = subprocess.Popen(
                    ["arecord", "-q", "-D", device, "-f", "S16_LE", "-r", "16000",
                     "-c", "1", "-t", "wav", self._ai_wav], preexec_fn=_die_with_parent)
            except Exception as exc:
                self._toast(f"Mikrofon nicht verfügbar: {exc}")
                return
            if mic is not None:
                mic.set_icon_name("media-playback-stop-symbolic")
                mic.add_css_class("record-live")
                mic.set_tooltip_text("Fertig gesprochen")
            entry = self._detail.get("qa_entry")
            if entry is not None:
                entry.set_placeholder_text("Hört zu … (nochmal tippen zum Senden)")
            return
        try:
            proc.send_signal(signal.SIGINT)
            proc.wait(timeout=3)
        except Exception:
            pass
        self._ai_rec = None
        wav = self._ai_wav
        if mic is not None:
            mic.set_icon_name("audio-input-microphone-symbolic")
            mic.remove_css_class("record-live")
            mic.set_tooltip_text("Frage oder Auftrag einsprechen")
        entry = self._detail.get("qa_entry")
        if entry is not None:
            entry.set_placeholder_text("Wird verstanden …")

        def work():
            try:
                r = ipc_call({"cmd": "transcribe", "wav": wav})
            except Exception as exc:
                r = {"error": str(exc)}
            finally:
                try:
                    os.unlink(wav)
                except OSError:
                    pass
            GLib.idle_add(after, r)

        def after(r):
            e = self._detail.get("qa_entry")
            if e is not None:
                e.set_placeholder_text("Frag die Aufnahme oder gib der KI einen Auftrag …")
            if "error" in r:
                self._toast(f"Nicht verstanden: {r['error']}")
                return False
            text = str(r.get("text", "")).strip()
            if text and self._detail_base == base:
                self._ask_question(base, text)
            return False
        threading.Thread(target=work, daemon=True).start()

    def _open_qa(self, base) -> None:
        """Old entry point (menu): focus the AI bar."""
        entry = self._detail.get("qa_entry")
        if entry is not None:
            entry.grab_focus()
        self._show_ai_drawer(bool(self._read_ai_chat(base)))

    # ── detail: subtitle export (SRT / VTT) ──────────────────────────────────

    def _export_subtitles(self, base, fmt: str) -> None:
        try:
            transcript = (RECORDINGS_DIR / f"{base}.txt").read_text(encoding="utf-8")
        except OSError:
            self._toast("Kein Transkript zum Exportieren.")
            return
        try:
            meta = json.loads((RECORDINGS_DIR / f"{base}.meta.json").read_text())
            dur = float(meta.get("duration_seconds", 0)) or None
        except Exception:
            dur = None
        content = build_subtitles(transcript, fmt, dur)
        if not content.strip():
            self._toast("Keine Zeitmarken im Transkript — bitte neu transkribieren.")
            return
        dialog = Gtk.FileDialog(title=f"Untertitel speichern (.{fmt})")
        dialog.set_initial_name(f"{base}.{fmt}")

        def done(dlg, result):
            try:
                gfile = dlg.save_finish(result)
            except Exception:
                return
            path = gfile.get_path() if gfile else None
            if not path:
                return
            try:
                atomic_write(Path(path), content)
                self._toast(f"Exportiert: {Path(path).name}")
            except OSError as exc:
                self._toast(f"Export fehlgeschlagen: {exc}")

        dialog.save(self.get_root(), None, done)

    # ── detail: Obsidian export ──────────────────────────────────────────────

    def _export_obsidian(self, base) -> None:
        vault = str(load_config().get("obsidian_vault", "")).strip()
        if vault and Path(vault).is_dir():
            self._write_obsidian_note(base, Path(vault))
            return

        dialog = Gtk.FileDialog(title="Obsidian-Vault wählen")

        def done(dlg, result):
            try:
                folder = dlg.select_folder_finish(result)
            except Exception:
                return  # abgebrochen
            path = folder.get_path() if folder else None
            if not path:
                return
            cfg = load_config()
            cfg["obsidian_vault"] = path
            save_config(cfg)
            self._write_obsidian_note(base, Path(path))

        dialog.select_folder(self.get_root(), None, done)

    def _write_obsidian_note(self, base, vault: Path) -> None:
        try:
            meta = json.loads((RECORDINGS_DIR / f"{base}.meta.json").read_text())
        except Exception:
            meta = {}
        title = str(meta.get("title", base)).strip() or base
        try:
            transcript = (RECORDINGS_DIR / f"{base}.txt").read_text(encoding="utf-8").strip()
        except OSError:
            transcript = ""
        notes_list = self._read_notes(base)
        created = str(meta.get("created", ""))[:10]
        safe_title = "".join(c for c in title if c not in '\\/:*?"<>|').strip() or base
        target_dir = vault / "Aufnahmen"
        try:
            target_dir.mkdir(parents=True, exist_ok=True)
            target = target_dir / f"{created + ' ' if created else ''}{safe_title}.md"
            n = 2
            while target.exists():
                target = target_dir / f"{created + ' ' if created else ''}{safe_title} ({n}).md"
                n += 1
            parts = [f"# {title}", ""]
            facts = [p for p in (
                f"Datum: {created}" if created else "",
                f"Dauer: {fmt_duration(meta.get('duration_seconds', 0))}",
            ) if p]
            parts += [" · ".join(facts), ""]
            if notes_list:
                parts += ["## Notizen", ""]
                for note in notes_list:
                    if note.get("focus"):
                        parts += [f"### {note['focus']}", ""]
                    parts += [str(note.get("text", "")).strip(), ""]
            if transcript:
                parts += ["## Transkript", "", transcript, ""]
            atomic_write(target, "\n".join(parts))
            self._toast(f"Exportiert: {target.name}")
        except OSError as exc:
            self._toast(f"Export fehlgeschlagen: {exc}")

    def _on_popped(self, _nav, _page):
        proc = getattr(self, "_ai_rec", None)
        if proc is not None:
            try:
                proc.kill()
            except Exception:
                pass
            self._ai_rec = None
        qa_dialog = self._detail.get("qa_dialog")
        if qa_dialog is not None:
            try:
                qa_dialog.force_close()
            except Exception:
                pass
        self._detail_base = None
        self._detail = {}
        self._stop_play()
        if self._media is not None:  # don't keep playing behind the list
            try:
                self._media.pause()
            except Exception:
                pass
            self._media = None
        # back on the list: resume live meters
        self._start_meters()

    def _transcript_text(self):
        try:
            return (RECORDINGS_DIR / f"{self._detail_base}.txt").read_text(encoding="utf-8")
        except Exception:
            return ""

    def _read_notes(self, base) -> list:
        """All notes of a recording: notes.json entries + the legacy
        summary.md (from before multiple notes existed)."""
        notes = []
        legacy = RECORDINGS_DIR / f"{base}.summary.md"
        if legacy.exists():
            try:
                text = legacy.read_text(encoding="utf-8").strip()
                if text:
                    notes.append({"focus": "", "created": "", "text": text,
                                  "_legacy": True})
            except OSError:
                pass
        try:
            data = json.loads(
                (RECORDINGS_DIR / f"{base}.notes.json").read_text(encoding="utf-8"))
        except Exception:
            data = []
        if isinstance(data, list):
            for i, note in enumerate(data):
                if isinstance(note, dict) and str(note.get("text", "")).strip():
                    note = dict(note)
                    note["_index"] = i
                    notes.append(note)
        return notes

    def _notes_text(self):
        if self._detail_base is None:
            return ""
        parts = []
        for note in self._read_notes(self._detail_base):
            if note.get("focus"):
                parts.append(f"### {note['focus']}")
            parts.append(str(note.get("text", "")).strip())
        return "\n\n".join(parts)

    def _note_label(self, note) -> str:
        label = str(note.get("label", "")).strip()
        if label == "Action-Items":
            return "Aufgaben"
        if label and label != "Notiz":
            return label
        # Older notes have no stored label — derive a meaningful one from
        # the focus (or the note text for pre-label summaries).
        focus = str(note.get("focus", "")).strip()
        for preset_label, _icon, _desc, preset_focus in self.FOCUS_PRESETS:
            if focus == preset_focus:
                return preset_label
        hint = (focus + " " + str(note.get("text", ""))[:200]).lower()
        if "protokoll" in hint:
            return "Protokoll"
        if "action-item" in hint or "aufgaben" in hint:
            return "Aufgaben"
        if "lernnotizen" in hint or "prüfungsrelevant" in hint:
            return "Vorlesungsnotizen"
        return "Zusammenfassung"

    def _load_notes(self, base) -> None:
        """Overview: the 'Kurz gesagt' card (latest summary) and the list of
        AI documents (Protokoll, Lernnotizen, saved answers …)."""
        self._load_summary_card(base)
        box = self._detail.get("ov_docs")
        if box is None:
            return
        self._clear(box)
        has_txt = (RECORDINGS_DIR / f"{base}.txt").exists()
        box.set_visible(has_txt)
        if not has_txt:
            return
        notes = self._read_notes(base)
        summary = self._summary_note(notes)
        docs = [n for n in notes if n is not summary]
        new_btn = Gtk.Button()
        new_btn.set_child(Adw.ButtonContent(icon_name="list-add-symbolic",
                                            label="Neues Dokument"))
        new_btn.add_css_class("flat")
        new_btn.set_tooltip_text("Protokoll, Lernnotizen, eigene Vorlage … von der KI erstellen")
        new_btn.connect("clicked", lambda *_: self._open_ai_tools(base))
        box.append(self._ov_heading("Dokumente", new_btn))
        if not docs:
            hint = Gtk.Label(
                label="Lass dir ein Protokoll oder Lernnotizen schreiben, oder "
                      "speichere eine Antwort der KI als Dokument.",
                xalign=0, wrap=True)
            hint.add_css_class("dimmed")
            box.append(hint)
            return
        icons = {"Protokoll": "text-editor-symbolic",
                 "Vorlesungsnotizen": "accessories-dictionary-symbolic",
                 "Aufgaben": "checkbox-checked-symbolic",
                 "Zusammenfassung": "view-paged-symbolic"}
        lst = Gtk.ListBox(selection_mode=Gtk.SelectionMode.NONE)
        lst.add_css_class("boxed-list")
        for note in docs:
            label = self._note_label(note)
            row = Adw.ActionRow(title=GLib.markup_escape_text(label), activatable=True)
            row.set_subtitle(GLib.markup_escape_text(self._note_snippet(note)))
            row.set_subtitle_lines(1)
            row.add_prefix(Gtk.Image(icon_name=icons.get(label, "starred-symbolic")))
            row.add_suffix(Gtk.Image(icon_name="go-next-symbolic"))
            row.connect("activated", lambda _r, n=note: self._open_note(base, n))
            lst.append(row)
        box.append(lst)

    def _summary_note(self, notes: list):
        for note in reversed(notes):
            if self._note_label(note) == "Zusammenfassung":
                return note
        return None

    @staticmethod
    def _md_plain(text: str) -> list[str]:
        """Markdown -> plain sentences/lines (no headings, bullets, bold)."""
        out = []
        for line in str(text).splitlines():
            t = line.strip()
            if not t or t.startswith("#") or set(t) <= set("-*_=| "):
                continue
            t = re.sub(r"^([-*+]|\d+[.)])\s+", "", t)
            t = re.sub(r"[*_`]{1,3}", "", t)
            out.append(t)
        return out

    @staticmethod
    def _md_light(text: str) -> str:
        """Readable chat text: drop Markdown emphasis/heading marks, keep
        numbering, bullets become '•'."""
        out = []
        for line in str(text).splitlines():
            t = line.rstrip()
            t = re.sub(r"^\s*#{1,6}\s*", "", t)
            t = re.sub(r"^(\s*)[-*+]\s+", r"\1• ", t)
            t = re.sub(r"(\*\*|__|`)", "", t)
            out.append(t)
        return re.sub(r"\n{3,}", "\n\n", "\n".join(out)).strip()

    def _note_snippet(self, note) -> str:
        lines = self._md_plain(note.get("text", ""))
        return lines[0][:140] if lines else ""

    def _load_summary_card(self, base) -> None:
        box = self._detail.get("ov_summary")
        if box is None:
            return
        self._clear(box)
        has_txt = (RECORDINGS_DIR / f"{base}.txt").exists()
        card = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10)
        card.add_css_class("ai-card")
        eyebrow = Gtk.Label(label="✦  KURZ GESAGT", xalign=0)
        eyebrow.add_css_class("ai-eyebrow")
        card.append(eyebrow)
        busy = base in self._busy and self._busy_action.get(base) == "summarize"
        note = self._summary_note(self._read_notes(base)) if has_txt else None
        if not has_txt:
            busy_tr = base in self._busy
            lbl = Gtk.Label(
                label="Wird gerade transkribiert, danach fasst die KI hier das Wichtigste zusammen."
                if busy_tr else "Noch nicht transkribiert.",
                xalign=0, wrap=True)
            lbl.add_css_class("ai-text")
            card.append(lbl)
            if not busy_tr:
                btn = Gtk.Button(label="Jetzt transkribieren", halign=Gtk.Align.START)
                btn.add_css_class("pill")
                btn.add_css_class("suggested-action")
                btn.connect("clicked", lambda *_: self._transcribe(base))
                card.append(btn)
        elif busy:
            row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=10)
            row.append(make_spinner())
            lbl = Gtk.Label(label="Die KI liest das Transkript …", xalign=0)
            lbl.add_css_class("ai-text")
            row.append(lbl)
            card.append(row)
        elif note is None:
            lbl = Gtk.Label(label="Lass dir in wenigen Sätzen sagen, worum es ging "
                                  "und was dabei herauskam.", xalign=0, wrap=True)
            lbl.add_css_class("ai-text")
            card.append(lbl)
            btn = Gtk.Button(label="Zusammenfassen", halign=Gtk.Align.START)
            btn.add_css_class("pill")
            btn.add_css_class("ai-action")
            focus = next(f for l, _i, _d, f in self.FOCUS_PRESETS if l == "Zusammenfassung")
            btn.connect("clicked", lambda *_: self._summarize(base, focus, "Zusammenfassung"))
            card.append(btn)
        else:
            lines = self._md_plain(note.get("text", ""))
            short, total = [], 0
            for line in lines:
                if total and total + len(line) > 420:
                    break
                short.append(line)
                total += len(line)
            lbl = Gtk.Label(label="\n".join(short), xalign=0, wrap=True,
                            wrap_mode=Pango.WrapMode.WORD_CHAR, selectable=True)
            lbl.add_css_class("ai-text")
            card.append(lbl)
            if len(short) < len(lines):
                more = Gtk.Button(label="Ganze Zusammenfassung", halign=Gtk.Align.START)
                more.add_css_class("flat")
                more.add_css_class("ai-link")
                more.connect("clicked", lambda *_: self._open_note(base, note))
                card.append(more)
        box.append(card)

    def _open_note(self, base, note) -> None:
        """A document opens as a sheet: read, edit (Markdown), copy, delete."""
        dlg = Adw.Dialog(title=self._note_label(note), content_width=680,
                         content_height=720)
        toolbar = Adw.ToolbarView()
        toolbar.add_top_bar(Adw.HeaderBar())
        page = self._build_note_page(base, note)
        page.set_margin_start(18)
        page.set_margin_end(18)
        page.set_margin_bottom(12)
        toolbar.set_content(page)
        dlg.set_child(toolbar)
        dlg.connect("closed", lambda *_: self._detail_base == base and self._load_notes(base))
        dlg.present(self.get_root())

    def _build_note_page(self, base, note) -> Gtk.Box:
        page = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        bar = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        chip = Gtk.Label(label=self._note_label(note), valign=Gtk.Align.CENTER)
        chip.add_css_class("note-chip")
        bar.append(chip)
        created = str(note.get("created", ""))[:16].replace("T", " ")
        caption = Gtk.Label(
            label=" · ".join(p for p in (str(note.get("focus", "")), created) if p),
            xalign=0, hexpand=True, ellipsize=Pango.EllipsizeMode.END)
        caption.add_css_class("dimmed")
        caption.add_css_class("caption")
        bar.append(caption)
        copy = Gtk.Button(icon_name="edit-copy-symbolic", valign=Gtk.Align.CENTER)
        copy.add_css_class("flat")
        copy.set_tooltip_text("Diese Notiz kopieren (Markdown)")
        copy.connect("clicked",
                     lambda _b, n=note: self._copy(str(n.get("text", ""))))
        bar.append(copy)
        trash = Gtk.Button(icon_name="user-trash-symbolic", valign=Gtk.Align.CENTER)
        trash.add_css_class("flat")
        trash.set_tooltip_text("Diese Notiz löschen")
        trash.connect("clicked", lambda _b, n=note: self._delete_note(base, n))
        bar.append(trash)
        page.append(bar)

        scroll = Gtk.ScrolledWindow(vexpand=True)
        view = Gtk.TextView(wrap_mode=Gtk.WrapMode.WORD_CHAR, editable=True,
                            top_margin=8, bottom_margin=24,
                            left_margin=4, right_margin=4,
                            pixels_above_lines=3, pixels_inside_wrap=5)
        apply_document_style(view)
        # Obsidian-style live preview: the buffer holds raw Markdown, the
        # syntax tokens hide themselves except on the cursor line. Typing
        # '# Welt' turns into a heading the moment you leave the line.
        view.get_buffer().set_text(str(note.get("text", "")))
        attach_live_markdown(view)
        focus_ctrl = Gtk.EventControllerFocus()
        focus_ctrl.connect("leave", lambda *_: self._note_autosave(base, view, note))
        view.add_controller(focus_ctrl)
        scroll.set_child(view)
        page.append(scroll)
        return page

    def _note_autosave(self, base, view, note) -> None:
        buf = view.get_buffer()
        # include_hidden_chars=True: concealed Markdown tokens must be saved!
        new = buf.get_text(buf.get_start_iter(), buf.get_end_iter(), True).strip()
        if new and new != str(note.get("text", "")).strip():
            note["text"] = new
            self._save_note_text(base, note)
            self._toast("Notiz gespeichert ✓")

    def _save_note_text(self, base, note) -> None:
        if note.get("_legacy"):
            atomic_write(RECORDINGS_DIR / f"{base}.summary.md",
                         str(note.get("text", "")) + "\n")
            return
        path = RECORDINGS_DIR / f"{base}.notes.json"
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except Exception:
            # Never clobber a transiently unreadable notes file with partial data.
            return
        idx = note.get("_index")
        if isinstance(data, list) and isinstance(idx, int) and 0 <= idx < len(data):
            data[idx]["text"] = str(note.get("text", ""))
            atomic_write(path, json.dumps(data, indent=2, ensure_ascii=False))

    def _delete_note(self, base, note) -> None:
        dlg = Adw.AlertDialog(heading="Notiz löschen?",
                              body="Nur diese Zusammenfassung wird entfernt.")
        dlg.add_response("cancel", "Abbrechen")
        dlg.add_response("del", "Löschen")
        dlg.set_response_appearance("del", Adw.ResponseAppearance.DESTRUCTIVE)

        def on_resp(_d, resp):
            if resp != "del":
                return
            if note.get("_legacy"):
                (RECORDINGS_DIR / f"{base}.summary.md").unlink(missing_ok=True)
            else:
                path = RECORDINGS_DIR / f"{base}.notes.json"
                try:
                    data = json.loads(path.read_text(encoding="utf-8"))
                except Exception:
                    # Corrupt/unreadable: skip rather than overwrite with [].
                    self._toast("Notizen-Datei nicht lesbar — nichts gelöscht")
                    return
                idx = note.get("_index")
                if isinstance(data, list) and isinstance(idx, int) and 0 <= idx < len(data):
                    del data[idx]
                    atomic_write(path, json.dumps(data, indent=2, ensure_ascii=False))
            self._load_notes(base)
            self.refresh()
            self._toast("Notiz gelöscht")

        dlg.connect("response", on_resp)
        dlg.present(self.get_root())

    # ── Aufgaben tab ────────────────────────────────────────────────────────
    PRIORITIES = (("hoch", "Sehr wichtig", "error"),
                  ("mittel", "Wichtig", "warning"),
                  ("niedrig", "Nice to have", "dimmed"))

    def _load_tasks(self, base) -> None:
        """Overview: your open tasks, most important first. Shows five, the
        rest (and what others took on) behind 'Alle anzeigen'."""
        box = self._detail.get("tasks_box")
        if box is None or self._detail_base != base:
            return
        self._clear(box)
        has_txt = (RECORDINGS_DIR / f"{base}.txt").exists()
        box.set_visible(has_txt)
        if not has_txt:
            return
        try:
            data = json.loads((RECORDINGS_DIR / f"{base}.tasks.json").read_text(encoding="utf-8"))
        except Exception:
            data = None
        busy = self._detail.get("tasks_busy", False)
        tasks = (data or {}).get("tasks", []) if isinstance(data, dict) else []
        mine = [x for x in tasks if x.get("mine", True)]
        others = [x for x in tasks if not x.get("mine", True)]
        rank = {"hoch": 0, "mittel": 1, "niedrig": 2}
        mine.sort(key=lambda x: (bool(x.get("done")), rank.get(x.get("priority"), 1)))
        open_n = sum(1 for x in mine if not x.get("done"))

        if busy:
            end = make_spinner()
        else:
            end = Gtk.Button(icon_name="view-refresh-symbolic")
            end.add_css_class("flat")
            end.set_tooltip_text("Aufgaben neu erkennen")
            end.connect("clicked", lambda *_: self._run_tasks(base))
            end.set_visible(data is not None)
        title = "Deine Aufgaben" + (f"  ·  {open_n} offen" if open_n else "")
        box.append(self._ov_heading(title, end))
        if data is None:
            row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=12)
            hint = Gtk.Label(label="Die KI sucht heraus, was du erledigen sollst, "
                                   "sortiert nach Wichtigkeit.", xalign=0, wrap=True,
                             hexpand=True)
            hint.add_css_class("dimmed")
            row.append(hint)
            btn = Gtk.Button(label="Aufgaben finden", valign=Gtk.Align.CENTER,
                             sensitive=not busy)
            btn.add_css_class("pill")
            btn.add_css_class("ai-action")
            btn.connect("clicked", lambda *_: self._run_tasks(base))
            row.append(btn)
            box.append(row)
            return
        if not mine:
            none = Gtk.Label(label="Nichts für dich zu tun. 🎉", xalign=0)
            none.add_css_class("dimmed")
            box.append(none)
        show_all = self._detail.get("tasks_all", False)
        visible = mine if show_all else mine[:5]
        if visible:
            lst = Gtk.ListBox(selection_mode=Gtk.SelectionMode.NONE)
            lst.add_css_class("boxed-list")
            tones = {"hoch": "prio-high", "mittel": "prio-mid", "niedrig": "prio-low"}
            for task in visible:
                lst.append(self._task_row(base, data, task,
                                          tones.get(task.get("priority"), "prio-mid")))
            box.append(lst)
        hidden = len(mine) - len(visible) + (len(others) if not show_all else 0)
        if show_all and others:
            cap = Gtk.Label(label="Das machen andere", xalign=0)
            cap.add_css_class("dimmed")
            cap.add_css_class("caption-heading")
            cap.set_margin_top(6)
            box.append(cap)
            lst = Gtk.ListBox(selection_mode=Gtk.SelectionMode.NONE)
            lst.add_css_class("boxed-list")
            for task in others:
                lst.append(self._task_row(base, data, task, "prio-none"))
            box.append(lst)
        if hidden > 0 or show_all and (len(mine) > 5 or others):
            toggle = Gtk.Button(label="Weniger anzeigen" if show_all else f"Alle anzeigen ({hidden} mehr)",
                                halign=Gtk.Align.START)
            toggle.add_css_class("flat")
            toggle.add_css_class("ai-link")

            def flip(*_a):
                self._detail["tasks_all"] = not show_all
                self._load_tasks(base)
            toggle.connect("clicked", flip)
            box.append(toggle)

    def _task_row(self, base, data, task, tone) -> Gtk.Widget:
        row = Adw.ActionRow(title=GLib.markup_escape_text(str(task.get("task", ""))),
                            activatable=True)
        row.set_tooltip_text("Details und KI zu dieser Aufgabe")

        def details(*_a):
            title = ""
            try:
                title = json.loads((RECORDINGS_DIR / f"{base}.meta.json").read_text()).get("title", "")
            except Exception:
                pass
            item = {"source": "recording", "ref": base, "title": title or base,
                    "path": RECORDINGS_DIR / f"{base}.tasks.json", "data": data, "task": task}
            open_task_dialog(self, item,
                             on_changed=lambda: GLib.idle_add(
                                 lambda: (self._load_tasks(base), False)[1]),
                             open_cb=lambda ref, secs: self._play_from(secs) if secs is not None
                             else None,
                             toast=self._toast, undo=getattr(self, "_undo_cb", None))
        row.connect("activated", details)
        bits = []
        if task.get("from"):
            bits.append(f"von {task['from']}")
        if not task.get("mine", True) and task.get("owner"):
            bits.append(f"macht {task['owner']}")
        if task.get("due") or task.get("due_date"):
            bits.append(due_info(task)[0])
        if task.get("time"):
            bits.append(str(task["time"]).strip("[]"))
        if bits:
            row.set_subtitle(GLib.markup_escape_text(" · ".join(bits)))
        check = Gtk.CheckButton(active=bool(task.get("done")), valign=Gtk.Align.CENTER)
        check.set_tooltip_text("Erledigt")
        check.connect("toggled", lambda c: self._toggle_task(base, data, task, c.get_active()))
        row.add_prefix(check)
        if tone != "prio-none":
            dot = Gtk.Label(label="●", valign=Gtk.Align.CENTER)
            dot.add_css_class(tone)
            dot.set_tooltip_text({"prio-high": "Sehr wichtig", "prio-mid": "Wichtig",
                                  "prio-low": "Nice to have"}.get(tone, ""))
            row.add_suffix(dot)
        if task.get("done"):
            row.add_css_class("dimmed")
        return row

    def _toggle_task(self, base, data, task, done: bool) -> None:
        def write(value: bool) -> None:
            task["done"] = value
            try:
                atomic_write(RECORDINGS_DIR / f"{base}.tasks.json",
                             json.dumps(data, ensure_ascii=False, indent=2))
            except Exception as exc:
                self._toast(f"Speichern fehlgeschlagen: {exc}")
            if self._detail_base == base:
                GLib.idle_add(lambda: (self._load_tasks(base), False)[1])
        write(bool(done))
        undo = getattr(self, "_undo_cb", None)
        if undo is not None:
            undo("Erledigt ✓" if done else "Wieder offen", lambda: write(not done))

    def _run_tasks(self, base) -> None:
        self._detail["tasks_busy"] = True
        self._load_tasks(base)
        self._toast("Suche Aufgaben …")

        def work():
            r = recorder_call("tasks", base, timeout=900)
            GLib.idle_add(done, r)

        def done(r):
            if self._detail_base == base:
                self._detail["tasks_busy"] = False
                self._load_tasks(base)
            if "error" in r:
                self._toast(f"Aufgaben: {r['error']}")
            else:
                self._toast(f"{r.get('mine', 0)} Aufgaben für dich gefunden ✓")
            return False
        threading.Thread(target=work, daemon=True).start()

    def organize_all(self) -> None:
        """Let the AI file every recording: kind, title, folder."""
        self._toast("Ordne alle Aufnahmen ein … (läuft im Hintergrund)")

        def work():
            r = recorder_call("organize", "--all", timeout=3600)
            GLib.idle_add(done, r)

        def done(r):
            if "error" in r and not r.get("organized"):
                self._toast(f"Einordnen fehlgeschlagen: {r['error']}")
            else:
                self._toast(f"{r.get('organized', 0)} von {r.get('total', 0)} Aufnahmen eingeordnet ✓")
            self.refresh()
            return False
        threading.Thread(target=work, daemon=True).start()

    def rediarize_all(self) -> None:
        """Re-run speaker recognition on every recording (e.g. after the
        algorithm improved). Slow: about a minute per 10 minutes of audio."""
        self._toast("Erkenne Sprecher in allen Aufnahmen neu … (läuft im Hintergrund, "
                    "dauert etwa 1 Minute pro 10 Minuten Audio)")

        def work():
            r = recorder_call("diarize", "--all", timeout=6 * 3600)
            GLib.idle_add(done, r)

        def done(r):
            if "error" in r and not r.get("diarized"):
                self._toast(f"Sprechererkennung fehlgeschlagen: {r['error']}")
            else:
                self._toast(f"Sprecher in {r.get('diarized', 0)} von {r.get('total', 0)} "
                            "Aufnahmen neu erkannt ✓")
            self.refresh()
            if self._detail_base:
                self._load_detail_content(self._detail_base)
            return False
        threading.Thread(target=work, daemon=True).start()

    def _load_detail_content(self, base):
        if self._detail_base != base or not self._detail:
            return
        txt_path = RECORDINGS_DIR / f"{base}.txt"
        prog = self._read_progress(base)
        has_txt = txt_path.exists() and prog.get("status") == "done"
        busy = base in self._busy
        try:
            txt = txt_path.read_text(encoding="utf-8")
        except Exception:
            txt = ""
        editing = bool(self._detail.get("editing"))
        # the raw editor is only filled while editing (it is never shown
        # otherwise, and tagging a long transcript is not free)
        self._detail["tr_view"].get_buffer().set_text(txt if editing else "")
        self._detail["tr_scroller"].set_visible(has_txt and editing)
        self._detail["chat_scroller"].set_visible(has_txt and not editing)
        self._detail["tr_empty"].set_visible(not has_txt and not busy)

        if editing:
            self._decorate_transcript()
        self._render_chat(base, txt if has_txt else "")
        self._load_chapters(base)
        self._load_speakers(base)

        self._load_notes(base)
        self._load_tasks(base)
        # search/copy/KI only make sense once a transcript exists
        for key in ("search_toggle", "copy_btn", "edit_toggle", "ai_composer", "ai_chips"):
            widget = self._detail.get(key)
            if widget is not None:
                widget.set_sensitive(has_txt)
        stack = self._detail.get("content_stack")
        if stack is not None and not self._detail.get("page_chosen"):
            self._detail["page_chosen"] = True
            stack.set_visible_child_name("ueberblick")
        self._update_detail_progress(base)

    def _update_detail_progress(self, base):
        if self._detail_base != base or not self._detail:
            return
        box = self._detail.get("progress_box")
        if box is None:
            return
        if base not in self._busy:
            box.set_visible(False)
            return
        box.set_visible(True)
        bar = self._detail["progress_bar"]
        lbl = self._detail["progress_lbl"]
        if self._busy_action.get(base) == "summarize":
            lbl.set_label("Erstelle Zusammenfassung …")
            bar.pulse()
            return
        d = self._read_progress(base)
        if d.get("status") == "loading":
            lbl.set_label("Lädt Modell …")
            bar.pulse()
            return
        phase = self.POST_PHASES.get(str(d.get("status", "")))
        if phase:
            lbl.set_label(phase)
            bar.pulse()
            return
        pct = self._smoothed_pct(base)
        if pct is not None:
            bar.set_fraction(min(1.0, pct / 100.0))
            lbl.set_label(f"Transkribiere … {pct} %{self._eta(base, pct)}")
        else:
            lbl.set_label("Transkribiere …")
            bar.pulse()

    # ── detail actions ───────────────────────────────────────────────────────
    def _autosave_transcript(self, base):
        view = self._detail.get("tr_view")
        if view is None:
            return
        buf = view.get_buffer()
        text = buf.get_text(buf.get_start_iter(), buf.get_end_iter(), True)
        path = RECORDINGS_DIR / f"{base}.txt"
        try:
            old = path.read_text(encoding="utf-8")
        except OSError:
            old = ""
        if text.strip() and text != old:
            atomic_write(path, text)
            self._toast("Transkript gespeichert ✓")

    def _retranscribe(self, base):
        if base in self._busy:
            return
        self._busy.add(base)
        self._busy_action[base] = "transcribe"
        self._busy_started[base] = GLib.get_monotonic_time() / 1e6
        model = self._cv(self.model_row, REC_MODEL_OPTIONS)
        self.refresh()
        if self._detail_base == base:
            self._load_detail_content(base)
        self._toast(f"Transkribiere neu mit {model} …")

        def work():
            try:
                out = subprocess.run([str(RECORDER_SCRIPT), "transcribe", base, "--restart", "--model", model],
                                     capture_output=True, text=True, check=False)
                ok = out.returncode == 0
            except Exception:
                ok = False
            GLib.idle_add(self._done, base, "Transkription fertig" if ok else "Transkription fehlgeschlagen")

        threading.Thread(target=work, daemon=True).start()
        if self._poll_id is None:
            self._poll_id = GLib.timeout_add(400, self._poll_progress)

    def _rename(self, base):
        try:
            meta = json.loads((RECORDINGS_DIR / f"{base}.meta.json").read_text())
        except Exception:
            meta = {}
        dlg = Adw.AlertDialog(heading="Umbenennen", body="Neuer Titel der Aufnahme:")
        entry = Gtk.Entry(hexpand=True)
        entry.set_text(meta.get("title", base))
        dlg.set_extra_child(entry)
        dlg.add_response("cancel", "Abbrechen")
        dlg.add_response("ok", "Speichern")
        dlg.set_response_appearance("ok", Adw.ResponseAppearance.SUGGESTED)
        dlg.set_default_response("ok")
        # Enter in the entry = confirm
        entry.connect("activate", lambda *_: (dlg.force_close(), on_resp(dlg, "ok")))

        def apply_ui(new: str) -> bool:
            shown = new or base
            if self._detail.get("title_lbl"):
                self._detail["title_lbl"].set_label(shown)
            if self._detail.get("title_row"):
                self._detail["title_row"].set_subtitle(shown)
            if self._detail.get("page"):
                self._detail["page"].set_title(shown)
            self.refresh()
            self._toast("Umbenannt ✓")
            return False

        def on_resp(_d, resp):
            if resp != "ok":
                return
            new = entry.get_text().strip()

            def work():
                recorder_call("rename", base, "--title", new)
                GLib.idle_add(apply_ui, new)
            threading.Thread(target=work, daemon=True).start()

        dlg.connect("response", on_resp)
        dlg.present(self.get_root())

    def _open_folder(self):
        Gio.AppInfo.launch_default_for_uri(GLib.filename_to_uri(str(RECORDINGS_DIR), None), None)

    def _delete(self, base, from_detail=False):
        dlg = Adw.AlertDialog(heading="Aufnahme löschen?",
                              body="Audio, Transkript und Notizen werden entfernt.")
        dlg.add_response("cancel", "Abbrechen")
        dlg.add_response("del", "Löschen")
        dlg.set_response_appearance("del", Adw.ResponseAppearance.DESTRUCTIVE)

        def apply_ui() -> bool:
            if from_detail and self._detail_base == base:
                self.nav.pop()
            self.refresh()
            self._toast("Gelöscht")
            return False

        def on_resp(_d, resp):
            if resp != "del":
                return

            def work():
                recorder_call("delete", base)
                GLib.idle_add(apply_ui)
            threading.Thread(target=work, daemon=True).start()

        dlg.connect("response", on_resp)
        dlg.present(self.get_root())

    # ── audio playback (ffplay, no window) ───────────────────────────────────
    def _toggle_play(self, base, btn, lbl):
        if self._play_proc and self._play_proc.poll() is None:
            self._stop_play()
            return
        path = rec_audio_path(base)
        if not path.exists():
            self._toast("Keine Audiodatei.")
            return
        try:
            self._play_proc = subprocess.Popen(
                ["ffplay", "-nodisp", "-autoexit", "-loglevel", "quiet", str(path)],
                preexec_fn=_die_with_parent)
        except FileNotFoundError:
            self._toast("ffplay nicht gefunden (ffmpeg installieren).")
            return
        self._play_start = GLib.get_monotonic_time() / 1e6
        btn.set_icon_name("media-playback-stop-symbolic")
        btn.set_tooltip_text("Stopp")
        self._play_timer = GLib.timeout_add(500, self._play_tick, btn, lbl)

    def _play_tick(self, btn, lbl):
        if not self._play_proc or self._play_proc.poll() is not None:
            self._reset_play_button(btn, lbl)
            self._play_proc = None
            self._play_timer = None
            return False
        el = GLib.get_monotonic_time() / 1e6 - self._play_start
        lbl.set_label(f"{int(el) // 60}:{int(el) % 60:02d}")
        return True

    def _reset_play_button(self, btn, lbl):
        try:
            btn.set_icon_name("media-playback-start-symbolic")
            btn.set_tooltip_text("Abspielen")
            lbl.set_label("")
        except Exception:
            pass

    def _stop_play(self):
        # native detail player
        if self._media is not None:
            try:
                self._media.pause()
            except Exception:
                pass
            self._media = None
        self._stop_row_preview()
        # ffplay fallback
        if self._play_timer is not None:
            GLib.source_remove(self._play_timer)
            self._play_timer = None
        if self._play_proc is not None:
            try:
                self._play_proc.terminate()
            except Exception:
                pass
            self._play_proc = None
        if self._detail.get("play_btn"):
            self._reset_play_button(self._detail["play_btn"], self._detail.get("play_lbl"))

    # ── inline row preview (listen without opening the detail page) ──────────
    def _toggle_row_preview(self, base, btn):
        if self._preview_base == base:
            self._stop_row_preview()
            return
        self._stop_row_preview()
        path = rec_audio_path(base)
        if not path.exists() or not hasattr(Gtk, "MediaControls"):
            self._open_detail(base)   # fallback: detail page has a player
            return
        try:
            media = Gtk.MediaFile.new_for_filename(str(path))
        except Exception:
            self._toast("Wiedergabe nicht möglich.")
            return
        self._preview_media = media
        self._preview_base = base
        self._preview_btn = btn
        btn.set_icon_name("media-playback-stop-symbolic")
        btn.set_tooltip_text("Stopp")
        # Keep the button visible while playing (it is hover-only otherwise).
        btn.remove_css_class("row-actions")
        media.connect("notify::ended",
                      lambda m, _p: self._stop_row_preview() if m is self._preview_media else None)
        media.play()

    def _stop_row_preview(self):
        if self._preview_media is not None:
            try:
                self._preview_media.pause()
            except Exception:
                pass
        if self._preview_btn is not None:
            try:
                self._preview_btn.set_icon_name("media-playback-start-symbolic")
                self._preview_btn.set_tooltip_text("Anhören")
                self._preview_btn.add_css_class("row-actions")
            except Exception:
                pass
        self._preview_media = None
        self._preview_base = None
        self._preview_btn = None


# Changing these keys re-grabs the evdev listener, which only happens at
# daemon startup — the dialog shows a restart banner instead of restarting
# silently mid-session.
RESTART_KEYS = ("double_tap_key", "llm_toggle_key", "command_key")


DATA_DIR = RECORDINGS_DIR.parent
INBOX_DIR = DATA_DIR / "inbox"
MANUAL_TASKS = DATA_DIR / "tasks.json"
ASSISTANT_CHAT = DATA_DIR / "assistant.json"
PRIO_LABELS = (("hoch", "Sehr wichtig"), ("mittel", "Wichtig"), ("niedrig", "Nice to have"))


def _read_json_file(path: Path, default):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return default


def collect_tasks() -> list[dict]:
    """All tasks: from recordings, pasted messages and your own list.
    Each entry: {source, ref, title, created, path, data, task}."""
    out = []
    for meta_path in RECORDINGS_DIR.glob("*.meta.json"):
        base = meta_path.name[:-len(".meta.json")]
        tpath = RECORDINGS_DIR / f"{base}.tasks.json"
        if not tpath.exists():
            continue
        data = _read_json_file(tpath, None)
        meta = _read_json_file(meta_path, {})
        if not isinstance(data, dict):
            continue
        for task in data.get("tasks", []):
            if isinstance(task, dict) and str(task.get("task", "")).strip():
                out.append({"source": "recording", "ref": base,
                            "title": str(meta.get("title", base)),
                            "created": str(meta.get("created", "")),
                            "path": tpath, "data": data, "task": task})
    if INBOX_DIR.exists():
        for path in INBOX_DIR.glob("*.json"):
            data = _read_json_file(path, None)
            if not isinstance(data, dict):
                continue
            for task in data.get("tasks", []):
                if isinstance(task, dict) and str(task.get("task", "")).strip():
                    out.append({"source": "inbox", "ref": path.stem,
                                "title": str(data.get("title") or "Nachricht"),
                                "created": str(data.get("created", "")),
                                "path": path, "data": data, "task": task})
    data = _read_json_file(MANUAL_TASKS, None)
    if isinstance(data, dict):
        for task in data.get("tasks", []):
            if isinstance(task, dict) and str(task.get("task", "")).strip():
                out.append({"source": "manual", "ref": "", "title": "Eigene Aufgabe",
                            "created": str(task.get("created", "")),
                            "path": MANUAL_TASKS, "data": data, "task": task})
    return out


def open_task_count() -> int:
    return sum(1 for t in collect_tasks()
               if t["task"].get("mine", True) and not t["task"].get("done"))


class VoiceInput:
    """Mic button helper: record with arecord, transcribe via the daemon,
    hand the text to `on_text`. Same path the dictation uses."""

    def __init__(self, button: Gtk.Button, on_text, toast) -> None:
        self.button = button
        self.on_text = on_text
        self.toast = toast
        self.proc = None
        self.wav = ""
        button.connect("clicked", lambda *_: self.toggle())

    def stop(self) -> None:
        if self.proc is not None:
            try:
                self.proc.kill()
            except Exception:
                pass
            self.proc = None

    def toggle(self) -> None:
        if self.proc is None:
            handle = tempfile.NamedTemporaryFile(prefix="whisper-ki-", suffix=".wav",
                                                 delete=False)
            handle.close()
            self.wav = handle.name
            device = str(load_config().get("record_device", "default"))
            try:
                self.proc = subprocess.Popen(
                    ["arecord", "-q", "-D", device, "-f", "S16_LE", "-r", "16000",
                     "-c", "1", "-t", "wav", self.wav], preexec_fn=_die_with_parent)
            except Exception as exc:
                self.toast(f"Mikrofon nicht verfügbar: {exc}")
                return
            self.button.set_icon_name("media-playback-stop-symbolic")
            self.button.add_css_class("record-live")
            self.button.set_tooltip_text("Fertig gesprochen")
            return
        try:
            self.proc.send_signal(signal.SIGINT)
            self.proc.wait(timeout=3)
        except Exception:
            pass
        self.proc = None
        self.button.set_icon_name("audio-input-microphone-symbolic")
        self.button.remove_css_class("record-live")
        self.button.set_tooltip_text("Einsprechen")
        wav = self.wav

        def work():
            try:
                r = ipc_call({"cmd": "transcribe", "wav": wav})
            except Exception as exc:
                r = {"error": str(exc)}
            finally:
                try:
                    os.unlink(wav)
                except OSError:
                    pass
            GLib.idle_add(after, r)

        def after(r):
            if "error" in r:
                self.toast(f"Nicht verstanden: {r['error']}")
            elif str(r.get("text", "")).strip():
                self.on_text(str(r["text"]).strip())
            return False
        threading.Thread(target=work, daemon=True).start()


def open_inbox_item(parent: Gtk.Widget, ref: str) -> None:
    """Show a pasted message: title, text/screenshot and its tasks."""
    data = _read_json_file(INBOX_DIR / f"{ref}.json", {})
    dlg = Adw.Dialog(title=str(data.get("title") or "Nachricht"),
                     content_width=680, content_height=680)
    tb = Adw.ToolbarView()
    tb.add_top_bar(Adw.HeaderBar())
    sc = Gtk.ScrolledWindow(vexpand=True)
    box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=14, margin_top=8,
                  margin_bottom=18, margin_start=20, margin_end=20)
    cap = Gtk.Label(label=date_short(str(data.get("created", ""))) or "", xalign=0)
    cap.add_css_class("dimmed")
    box.append(cap)
    img = str(data.get("image") or "")
    if img and (INBOX_DIR / img).exists():
        pic = Gtk.Picture.new_for_filename(str(INBOX_DIR / img))
        pic.set_can_shrink(True)
        pic.set_content_fit(Gtk.ContentFit.CONTAIN)
        pic.set_size_request(-1, 320)
        pic.add_css_class("card")
        box.append(pic)
    for key in ("text", "image_text"):
        if str(data.get(key, "")).strip():
            lbl = Gtk.Label(label=str(data[key]).strip(), xalign=0, wrap=True,
                            selectable=True)
            lbl.add_css_class("ai-text")
            box.append(lbl)
            break
    if str(data.get("summary", "")).strip():
        summ = Gtk.Label(label=str(data["summary"]).strip(), xalign=0, wrap=True)
        summ.add_css_class("ai-card")
        box.append(summ)
    listing = data.get("list") or []
    if listing:
        h = Gtk.Label(label="Reihenfolge", xalign=0)
        h.add_css_class("ov-title")
        box.append(h)
        for n, entry in enumerate(listing, 1):
            due = due_info(entry)[0]
            line = Gtk.Label(label=f"{entry.get('order') or n}. {entry.get('task', '')}"
                             + (f"  ·  {due}" if due else "")
                             + ("  ·  war schon bekannt" if entry.get("status") == "bekannt"
                                else "  ·  neu"), xalign=0, wrap=True)
            box.append(line)
    tasks = [] if listing else data.get("tasks", [])
    if tasks:
        h = Gtk.Label(label="Erkannte Aufgaben", xalign=0)
        h.add_css_class("ov-title")
        box.append(h)
        for t in tasks:
            line = Gtk.Label(label=("✓ " if t.get("done") else "• ") + str(t.get("task", "")),
                             xalign=0, wrap=True)
            box.append(line)
    sc.set_child(box)
    tb.set_content(sc)
    dlg.set_child(tb)
    dlg.present(parent.get_root())


def _transcript_excerpt(base: str, secs, before: float = 20, after: float = 70,
                        max_chars: int = 700) -> str:
    """What was said around a moment: '[08:04] Björn: …' paragraphs."""
    if secs is None:
        return ""
    try:
        text = (RECORDINGS_DIR / f"{base}.txt").read_text(encoding="utf-8")
    except OSError:
        return ""
    out, size = [], 0
    for stamp, name, body in parse_transcript(text):
        t = RecorderView._ts_to_seconds(f"[{stamp}]") if stamp else None
        if t is None or not (secs - before <= t <= secs + after):
            continue
        line = f"[{stamp}] {name + ': ' if name else ''}{body}"
        if size and size + len(line) > max_chars:
            break
        out.append(line[:max_chars])
        size += len(line)
    return "\n\n".join(out)


def _task_player(audio: Path, secs: float, stamp: str, media_ref: dict) -> Gtk.Widget:
    """Listen to the moment a task came up without leaving the task:
    play/pause, ±10 s and a slim scrubber, starting at the task's time."""
    media = Gtk.MediaFile.new_for_filename(str(audio))
    media_ref["m"] = media
    box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
    row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
    play = Gtk.Button(label=f"▶  Stelle anhören · {stamp}", halign=Gtk.Align.START)
    play.add_css_class("pill")
    play.add_css_class("ai-action")
    row.append(play)
    back = Gtk.Button(icon_name="media-seek-backward-symbolic", visible=False,
                      valign=Gtk.Align.CENTER)
    back.add_css_class("flat")
    back.add_css_class("circular")
    back.set_tooltip_text("10 Sekunden zurück")
    fwd = Gtk.Button(icon_name="media-seek-forward-symbolic", visible=False,
                     valign=Gtk.Align.CENTER)
    fwd.add_css_class("flat")
    fwd.add_css_class("circular")
    fwd.set_tooltip_text("10 Sekunden vor")
    row.append(back)
    row.append(fwd)
    time_lbl = Gtk.Label(label="", valign=Gtk.Align.CENTER)
    time_lbl.add_css_class("numeric")
    time_lbl.add_css_class("dimmed")
    row.append(time_lbl)
    box.append(row)
    scrub = Gtk.Scale.new_with_range(Gtk.Orientation.HORIZONTAL, 0, 1, 1)
    scrub.set_draw_value(False)
    scrub.add_css_class("player-scrub")
    scrub.set_visible(False)
    box.append(scrub)
    state = {"started": False, "pending": None}

    def fmt(x: float) -> str:
        x = max(0, int(x))
        return f"{x // 3600}:{x % 3600 // 60:02d}:{x % 60:02d}" if x >= 3600 \
            else f"{x // 60:02d}:{x % 60:02d}"

    def seek(to: float) -> None:
        if media.is_prepared():
            media.seek(int(max(0.0, to) * 1_000_000))
        else:
            state["pending"] = to

    def on_prepared(*_a):
        if media.is_prepared() and state["pending"] is not None:
            media.seek(int(state["pending"] * 1_000_000))
            state["pending"] = None

    def toggle(*_a):
        if not state["started"]:
            state["started"] = True
            seek(max(0.0, secs - 3))  # a breath before the moment
            back.set_visible(True)
            fwd.set_visible(True)
            scrub.set_visible(True)
        if media.get_playing():
            media.pause()
        else:
            media.play()

    def on_playing(*_a):
        playing = media.get_playing()
        play.set_label(("⏸  Pause" if playing else "▶  Weiter") if state["started"]
                       else f"▶  Stelle anhören · {stamp}")

    def on_time(*_a):
        pos = media.get_timestamp() / 1_000_000
        dur = media.get_duration() / 1_000_000
        if dur > 0:
            scrub.get_adjustment().set_upper(dur)
            time_lbl.set_label(f"{fmt(pos)} / {fmt(dur)}")
        scrub.set_value(pos)

    play.connect("clicked", toggle)
    back.connect("clicked", lambda *_: seek(media.get_timestamp() / 1_000_000 - 10))
    fwd.connect("clicked", lambda *_: seek(media.get_timestamp() / 1_000_000 + 10))
    scrub.connect("change-value", lambda _s, _sc, val: (seek(val), False)[1])
    media.connect("notify::prepared", on_prepared)
    media.connect("notify::playing", on_playing)
    media.connect("notify::timestamp", on_time)
    return box


def open_task_dialog(parent: Gtk.Widget, item: dict, *, on_changed, open_cb,
                     toast, undo=None) -> None:
    """A task in detail: edit text, priority and deadline, see where it came
    from (jump into the recording), and work on it with the AI, which reads
    the source and the long-term memory. The conversation stays with the task."""
    task = item["task"]
    # Wide two-pane sheet: the task on the left, the AI working on it on the
    # right (stacked on narrow windows).
    dlg = Adw.Dialog(title="", content_width=1120, content_height=840)
    tb = Adw.ToolbarView()
    hb = Adw.HeaderBar()
    hb.add_css_class("flat")
    tb.add_top_bar(hb)
    scroller = Gtk.ScrolledWindow(vexpand=True)
    scroller.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
    box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=22, margin_top=4,
                  margin_bottom=24, margin_start=32, margin_end=28)
    scroller.set_child(box)

    def save() -> None:
        try:
            atomic_write(item["path"], json.dumps(item["data"], ensure_ascii=False, indent=2))
        except Exception as exc:
            toast(f"Speichern fehlgeschlagen: {exc}")
        on_changed()

    # head: done + task text
    head = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=12)
    done = Gtk.CheckButton(active=bool(task.get("done")), valign=Gtk.Align.START)
    done.set_margin_top(6)
    done.set_tooltip_text("Erledigt")
    head.append(done)
    title = Gtk.Label(label=str(task.get("task", "")), xalign=0, wrap=True, hexpand=True,
                      selectable=True)
    title.add_css_class("detail-title")
    head.append(title)
    box.append(head)

    def on_done(c):
        task["done"] = c.get_active()
        save()
        if task["done"] and undo is not None:
            undo("Erledigt ✓", lambda: c.set_active(False))
    done.connect("toggled", on_done)

    # where it came from
    src_bits = []
    if item["source"] == "recording":
        src_bits.append(f"Aus der Aufnahme „{item['title']}“")
    elif item["source"] == "inbox":
        src_bits.append(f"Aus der Nachricht „{item['title']}“")
    else:
        src_bits.append("Eigene Aufgabe")
    if task.get("from"):
        src_bits.append(f"von {task['from']}")
    if not task.get("mine", True) and task.get("owner"):
        src_bits.append(f"macht {task['owner']}")
    if task.get("due_date") or task.get("due"):
        src_bits.append(due_info(task)[0])
    if task.get("order"):
        src_bits.append(f"Reihenfolge #{task['order']}")
    meta_row = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12)
    meta_row.add_css_class("task-source")
    meta = Gtk.Label(label=" · ".join(src_bits), xalign=0, wrap=True, hexpand=True)
    meta_row.append(meta)
    stamp = str(task.get("time") or "").strip("[]")
    media_ref = {"m": None}
    if item["source"] == "recording":
        secs = RecorderView._ts_to_seconds(f"[{stamp}]") if stamp else None
        audio = RECORDINGS_DIR / f"{item['ref']}.opus"
        if secs is not None and audio.exists() and hasattr(Gtk, "MediaFile"):
            meta_row.append(_task_player(audio, float(secs), stamp, media_ref))
        excerpt = _transcript_excerpt(item["ref"], secs)
        if excerpt:
            ex = Gtk.Label(label=excerpt, xalign=0, wrap=True, selectable=True,
                           wrap_mode=Pango.WrapMode.WORD_CHAR)
            ex.add_css_class("task-excerpt")
            meta_row.append(ex)
        open_btn = Gtk.Button(label="In der Aufnahme öffnen", halign=Gtk.Align.START)
        open_btn.add_css_class("flat")
        open_btn.add_css_class("ai-link")
        open_btn.connect("clicked", lambda *_: (dlg.force_close(), open_cb(item["ref"], None)))
        meta_row.append(open_btn)

    elif item["source"] == "inbox":
        show = Gtk.Button(label="✉  Nachricht ansehen", halign=Gtk.Align.START)
        show.add_css_class("pill")
        show.connect("clicked", lambda *_: open_inbox_item(parent, item["ref"]))
        meta_row.append(show)
    box.append(meta_row)

    def stop_media(*_a):
        m = media_ref.get("m")
        if m is not None:
            try:
                m.pause()
            except Exception:
                pass
            media_ref["m"] = None
    dlg.connect("closed", stop_media)

    # editable fields
    group = Adw.PreferencesGroup()
    text_row = Adw.EntryRow(title="Aufgabe")
    text_row.set_text(str(task.get("task", "")))
    group.add(text_row)
    prio_row = Adw.ComboRow(title="Wichtigkeit",
                            model=Gtk.StringList.new([lab for _k, lab in PRIO_LABELS]))
    keys = [k for k, _l in PRIO_LABELS]
    prio_row.set_selected(keys.index(task.get("priority")) if task.get("priority") in keys else 1)
    group.add(prio_row)
    due_row = Adw.EntryRow(title="Frist (z. B. 05.12.2026)")
    due_text = str(task.get("due", ""))
    if task.get("due_date"):
        iso = str(task["due_date"])
        nice = f"{iso[8:10]}.{iso[5:7]}.{iso[0:4]}"
        due_text = nice if not due_text else (due_text if nice in due_text
                                              else f"{due_text} ({nice})")
    due_row.set_text(due_text)
    group.add(due_row)
    note_row = Adw.EntryRow(title="Notiz")
    note_row.set_text(str(task.get("note", "")))
    group.add(note_row)
    box.append(group)

    def apply_edits(*_a) -> None:
        new_text = text_row.get_text().strip()
        changed = False
        if new_text and new_text != task.get("task"):
            task["task"] = new_text
            title.set_label(new_text)
            changed = True
        for key, val in (("priority", keys[prio_row.get_selected()]),
                         ("due", due_row.get_text().strip()),
                         ("note", note_row.get_text().strip())):
            if str(task.get(key, "")) != val:
                task[key] = val
                changed = True
                if key in ("priority", "due"):
                    task["edited"] = True  # a re-run of the AI keeps this
                if key == "due":
                    task["due_date"] = parse_due(val)
        if changed:
            save()
    for row in (text_row, due_row, note_row):
        row.connect("entry-activated", apply_edits)
    prio_row.connect("notify::selected", apply_edits)
    dlg.connect("closed", apply_edits)

    # AI on this task (right pane)
    ai_pane = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, hexpand=True)
    ai_pane.add_css_class("task-ai-pane")
    ai_head = Gtk.Label(label="✦  MIT DER KI ERLEDIGEN", xalign=0, margin_top=18,
                        margin_start=28, margin_bottom=6)
    ai_head.add_css_class("ai-eyebrow")
    ai_pane.append(ai_head)
    ai_scroller = Gtk.ScrolledWindow(vexpand=True)
    ai_scroller.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
    thread = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=18, margin_start=28,
                     margin_end=28, margin_top=8, margin_bottom=12)
    ai_scroller.set_child(thread)
    ai_pane.append(ai_scroller)
    intro = Gtk.Label(
        label="Die KI kennt die Stelle, an der die Aufgabe entstanden ist, "
              "und alles, was sie sich über deine Arbeit gemerkt hat.",
        xalign=0, wrap=True, margin_start=28, margin_end=28)
    intro.add_css_class("dimmed")
    chips = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6, margin_start=28,
                    margin_end=28, margin_bottom=6)
    for label, prompt in (("Wie gehe ich das an?",
                           "Wie gehe ich diese Aufgabe konkret an? Gib mir die Schritte."),
                          ("Was wurde dazu gesagt?",
                           "Was wurde genau zu dieser Aufgabe gesagt oder geschrieben? "
                           "Mit Zeitmarken."),
                          ("Antwort entwerfen",
                           "Entwirf eine kurze Rückmeldung an den Auftraggeber zu dieser "
                           "Aufgabe.")):
        b = Gtk.Button(label=label)
        b.add_css_class("ai-chip")
        b.connect("clicked", lambda _b, q=prompt, t=label: ask(q, t))
        chips.append(b)

    def add_item(question: str, label: str = ""):
        it = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        q = Gtk.Label(label=label or question, xalign=0, wrap=True, halign=Gtk.Align.END,
                      max_width_chars=60)
        q.add_css_class("q-bubble")
        it.append(q)
        row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=10)
        av = Gtk.Label(label="✦", valign=Gtk.Align.START)
        av.add_css_class("ai-avatar")
        row.append(av)
        col = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6, hexpand=True)
        a = Gtk.Label(label="Liest Quelle und Gedächtnis …", xalign=0, wrap=True,
                      wrap_mode=Pango.WrapMode.WORD_CHAR, selectable=True)
        a.add_css_class("ai-text")
        a.add_css_class("dimmed")
        col.append(a)
        row.append(col)
        it.append(row)
        thread.append(it)
        intro.set_visible(False)
        return a, col

    def fill(a, col, answer: str, error=False):
        a.remove_css_class("dimmed")
        if error:
            a.add_css_class("error")
            a.set_text(answer)
            return
        a.set_text(re.sub(r"\[Q(\d+)\]", r"[\1]", RecorderView._md_light(answer)))
        copy = Gtk.Button(icon_name="edit-copy-symbolic", halign=Gtk.Align.START)
        copy.add_css_class("flat")
        copy.add_css_class("circular")
        copy.set_tooltip_text("Antwort kopieren")
        copy.connect("clicked", lambda *_: copy_to_clipboard(answer))
        col.append(copy)

    for qa in task.get("chat", []) or []:
        a, col = add_item(str(qa.get("q", "")), str(qa.get("title", "")))
        fill(a, col, str(qa.get("a", "")))

    comp = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=4)
    comp.add_css_class("ai-composer")
    sp = Gtk.Label(label="✦", valign=Gtk.Align.CENTER)
    sp.add_css_class("ai-spark")
    comp.append(sp)
    entry = Gtk.Text(hexpand=True, valign=Gtk.Align.CENTER)
    entry.set_placeholder_text("Frag die KI zu dieser Aufgabe …")
    comp.append(entry)
    mic = Gtk.Button(icon_name="audio-input-microphone-symbolic", valign=Gtk.Align.CENTER)
    mic.add_css_class("flat")
    mic.add_css_class("circular")
    comp.append(mic)
    send = Gtk.Button(icon_name="go-up-symbolic", valign=Gtk.Align.CENTER)
    send.add_css_class("circular")
    send.add_css_class("ai-send")
    comp.append(send)
    bottom = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, margin_start=24, margin_end=24,
                     margin_bottom=20, margin_top=6)
    bottom.append(comp)
    busy = {"on": False}

    def ask(question: str | None = None, label: str = ""):
        q = (question if question is not None else entry.get_text()).strip()
        if not q or busy["on"]:
            return
        busy["on"] = True
        if question is None:
            entry.set_text("")
        send.set_sensitive(False)
        a, col = add_item(q, label)
        GLib.timeout_add(150, lambda: (ai_scroller.get_vadjustment().set_value(
            ai_scroller.get_vadjustment().get_upper()), False)[1])
        payload = json.dumps({"task": task, "source": item["source"], "ref": item["ref"],
                              "title": item["title"], "question": q,
                              "history": (task.get("chat") or [])[-4:]}, ensure_ascii=False)
        tmp = tempfile.NamedTemporaryFile("w", suffix=".json", delete=False, encoding="utf-8")
        tmp.write(payload)
        tmp.close()

        def work():
            r = recorder_call("task-ask", "--input", tmp.name, timeout=900)
            try:
                os.unlink(tmp.name)
            except OSError:
                pass
            GLib.idle_add(done_cb, r)

        def done_cb(r):
            busy["on"] = False
            send.set_sensitive(True)
            if "error" in r:
                fill(a, col, f"Das hat nicht geklappt: {r['error']}", error=True)
            else:
                answer = str(r.get("answer", "")).strip()
                fill(a, col, answer)
                task.setdefault("chat", []).append(
                    {"q": q, "title": label, "a": answer,
                     "at": datetime.now().isoformat(timespec="seconds")})
                save()
            GLib.timeout_add(150, lambda: (ai_scroller.get_vadjustment().set_value(
                ai_scroller.get_vadjustment().get_upper()), False)[1])
            return False
        threading.Thread(target=work, daemon=True).start()

    entry.connect("activate", lambda *_: ask())
    send.connect("clicked", lambda *_: ask())
    voice = VoiceInput(mic, lambda text: ask(text), toast)
    dlg.connect("closed", lambda *_: voice.stop())

    ai_pane.append(intro)
    ai_pane.append(chips)
    ai_pane.append(bottom)
    if task.get("chat"):
        intro.set_visible(False)
    scroller.set_size_request(400, -1)
    outer = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL)
    outer.append(scroller)
    outer.append(ai_pane)
    tb.set_content(outer)
    dlg.set_child(tb)
    try:  # stack the panes on narrow windows
        bp = Adw.Breakpoint.new(Adw.BreakpointCondition.parse("max-width: 820sp"))
        bp.add_setter(outer, "orientation", Gtk.Orientation.VERTICAL)
        dlg.add_breakpoint(bp)
    except Exception:
        pass
    dlg.present(parent.get_root())
    GLib.timeout_add(200, lambda: (ai_scroller.get_vadjustment().set_value(
        ai_scroller.get_vadjustment().get_upper()), False)[1])


def paste_result_text(r: dict) -> str:
    new, upd = int(r.get("mine", 0)), int(r.get("updated", 0))
    bits = []
    if new:
        bits.append(f"{new} neue Aufgabe{'n' if new != 1 else ''}")
    if upd:
        bits.append(f"{upd} bekannte aktualisiert")
    return (", ".join(bits) or "Keine Aufgaben gefunden") + f" · „{r.get('title', '')}“ ✓"


def due_info(task: dict) -> tuple[str, str]:
    """('fällig Fr. 05.12.', tone) from due_date; tone: over|today|soon|''."""
    import datetime as _dt
    d = str(task.get("due_date") or "")
    if not d:
        return (str(task.get("due") or ""), "")
    try:
        day = _dt.date.fromisoformat(d[:10])
    except ValueError:
        return (str(task.get("due") or ""), "")
    delta = (day - _dt.date.today()).days
    short = f"{GERMAN_WEEKDAYS[day.weekday()][:2]}. {day.day:02d}.{day.month:02d}."
    if delta < 0:
        return (f"überfällig seit {short}", "over")
    if delta == 0:
        return ("heute fällig", "today")
    if delta == 1:
        return ("morgen fällig", "soon")
    if delta < 7:
        return (f"fällig {GERMAN_WEEKDAYS[day.weekday()]}", "soon")
    return (f"fällig {short}", "")


def due_markup(task: dict) -> str:
    label, tone = due_info(task)
    if not label:
        return ""
    color = {"over": "#e01b24", "today": "#c64600"}.get(tone)
    esc = GLib.markup_escape_text(label)
    return f'<span foreground="{color}" weight="bold">{esc}</span>' if color else esc


def parse_due(text: str) -> str:
    """'05.12.2026', '5.12.', '2026-12-05' → ISO date, else ''."""
    import datetime as _dt
    t = text.strip()
    m = re.match(r"^(\d{4})-(\d{1,2})-(\d{1,2})", t)
    if m:
        y, mo, d = map(int, m.groups())
    else:
        m = re.search(r"(\d{1,2})\.(\d{1,2})\.(\d{2,4})?", t)
        if not m:
            return ""
        d, mo = int(m.group(1)), int(m.group(2))
        y = int(m.group(3)) if m.group(3) else _dt.date.today().year
        if y < 100:
            y += 2000
    try:
        return _dt.date(y, mo, d).isoformat()
    except ValueError:
        return ""


def open_paste_dialog(parent: Gtk.Widget, on_done, paste_now: bool = False) -> None:
    """Paste a mail, chat message or to-do list (text or screenshot). The AI
    matches it against the known tasks, adds new ones, updates deadlines and
    the order of the known ones, and calls on_done(result)."""
    cfg = load_config()
    claude = str(cfg.get("llm_provider", "ollama")) == "claude"
    dlg = Adw.Dialog(title="Mail oder To-do-Liste einfügen", content_width=640,
                     content_height=600)
    tb = Adw.ToolbarView()
    tb.add_top_bar(Adw.HeaderBar())
    box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12, margin_top=6,
                  margin_bottom=18, margin_start=20, margin_end=20)
    hint = Gtk.Label(
        label=("Füge eine E-Mail oder Nachricht ein: Text oder Screenshot (Strg+V). "
               "Die KI gleicht sie mit deinen Aufgaben ab: Neues kommt dazu, Bekanntes "
                   "bekommt Frist und Reihenfolge.")
        if claude else
        ("Füge den Text einer E-Mail oder Nachricht ein (Strg+V). Die KI sortiert "
         "heraus, was du tun sollst. Screenshots kann nur Claude lesen "
         "(Einstellungen → KI-Anbieter)."),
        xalign=0, wrap=True)
    hint.add_css_class("dimmed")
    box.append(hint)
    state = {"image": ""}
    pic_box = Gtk.Overlay(visible=False)
    pic = Gtk.Picture()
    pic.set_can_shrink(True)
    pic.set_content_fit(Gtk.ContentFit.CONTAIN)
    pic.set_size_request(-1, 220)
    pic.add_css_class("card")
    pic_box.set_child(pic)
    drop_img = Gtk.Button(icon_name="window-close-symbolic", halign=Gtk.Align.END,
                          valign=Gtk.Align.START, margin_top=6, margin_end=6)
    drop_img.add_css_class("circular")
    drop_img.add_css_class("osd")
    drop_img.set_tooltip_text("Bild entfernen")
    pic_box.add_overlay(drop_img)
    box.append(pic_box)
    sc = Gtk.ScrolledWindow(vexpand=True, min_content_height=180)
    tv = Gtk.TextView(wrap_mode=Gtk.WrapMode.WORD_CHAR, top_margin=10, bottom_margin=10,
                      left_margin=12, right_margin=12)
    tv.add_css_class("card")
    sc.set_child(tv)
    box.append(sc)
    run = Gtk.Button(label="Aufgaben herausholen", halign=Gtk.Align.END)
    run.add_css_class("pill")
    run.add_css_class("suggested-action")
    row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=10)
    status = Gtk.Label(label="", xalign=0, hexpand=True)
    status.add_css_class("dimmed")
    row.append(status)
    row.append(run)
    box.append(row)
    tb.set_content(box)
    dlg.set_child(tb)

    def set_image(path: str) -> None:
        state["image"] = path
        pic_box.set_visible(bool(path))
        if path:
            pic.set_filename(path)

    def clear_image(*_a):
        set_image("")
    drop_img.connect("clicked", clear_image)

    def paste_image() -> bool:
        clip = parent.get_clipboard()
        formats = clip.get_formats()
        if not formats.contain_gtype(Gdk.Texture):
            return False
        if not claude:
            status.set_label("Screenshots liest nur Claude. Bitte den Text einfügen.")
            return True

        def got(cb, res):
            try:
                tex = cb.read_texture_finish(res)
            except Exception as exc:
                status.set_label(f"Bild nicht lesbar: {exc}")
                return
            path = os.path.join(tempfile.gettempdir(),
                                f"whisper-paste-{int(time.time())}.png")
            tex.save_to_png(path)
            set_image(path)
            status.set_label("Screenshot übernommen.")
        clip.read_texture_async(None, got)
        return True

    def on_key(_c, keyval, _code, st) -> bool:
        if keyval in (Gdk.KEY_v, Gdk.KEY_V) and st & Gdk.ModifierType.CONTROL_MASK:
            return paste_image()  # text falls through to the TextView
        return False
    keys = Gtk.EventControllerKey()
    keys.set_propagation_phase(Gtk.PropagationPhase.CAPTURE)
    keys.connect("key-pressed", on_key)
    dlg.add_controller(keys)

    def go(*_a):
        buf = tv.get_buffer()
        text = buf.get_text(buf.get_start_iter(), buf.get_end_iter(), False).strip()
        if not text and not state["image"]:
            status.set_label("Erst Text oder Screenshot einfügen.")
            return
        run.set_sensitive(False)
        status.set_label("Die KI liest die Nachricht …")
        tmp = tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False,
                                          encoding="utf-8")
        tmp.write(text)
        tmp.close()
        args = ["inbox-add", "--text-file", tmp.name]
        if state["image"]:
            args += ["--image", state["image"]]

        def work():
            r = recorder_call(*args, timeout=900)
            try:
                os.unlink(tmp.name)
            except OSError:
                pass
            GLib.idle_add(done, r)

        def done(r):
            if "error" in r:
                status.set_label(f"Fehler: {r['error']}")
                run.set_sensitive(True)
                return False
            dlg.force_close()
            on_done(r)
            return False
        threading.Thread(target=work, daemon=True).start()
    run.connect("clicked", go)
    dlg.present(parent.get_root())
    if paste_now:
        if not paste_image():
            tv.get_buffer().paste_clipboard(parent.get_clipboard(), None, True)
    tv.grab_focus()



class TasksView(Gtk.Box):
    """Everything you have to do, from recordings, pasted mails and your own
    list, most important first. Ctrl+V on this page pastes a mail or a
    screenshot; the AI sorts the tasks out of it."""

    PRIOS = (("hoch", "Sehr wichtig", "prio-high"),
             ("mittel", "Wichtig", "prio-mid"),
             ("niedrig", "Nice to have", "prio-low"))

    def __init__(self, open_cb, changed_cb, toast_cb=None, undo_cb=None) -> None:
        super().__init__(orientation=Gtk.Orientation.VERTICAL)
        self._open_cb = open_cb
        self._changed_cb = changed_cb
        self._toast = toast_cb or (lambda *_a: None)
        self._undo = undo_cb
        scroller = Gtk.ScrolledWindow(vexpand=True)
        scroller.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        clamp = Adw.Clamp(maximum_size=1100, tightening_threshold=820,
                          margin_top=24, margin_bottom=32, margin_start=32, margin_end=32)
        outer = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        head_end = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        paste = Gtk.Button()
        paste.set_child(Adw.ButtonContent(icon_name="mail-unread-symbolic",
                                          label="Mail einfügen"))
        paste.add_css_class("pill")
        paste.add_css_class("ai-action")
        paste.set_tooltip_text("E-Mail, Nachricht oder Screenshot einfügen: die KI "
                               "sortiert die Aufgaben heraus (auch Strg+V auf dieser Seite)")
        paste.connect("clicked", lambda *_: self.open_paste_dialog())
        head_end.append(paste)
        self._show_done = Gtk.ToggleButton(label="Erledigte")
        self._show_done.add_css_class("flat")
        self._show_done.set_tooltip_text("Erledigte Aufgaben zeigen")
        self._show_done.connect("toggled", lambda *_: self.refresh())
        head_end.append(self._show_done)
        head, self._sub = page_header("Aufgaben", "", head_end)
        outer.append(head)

        # quick add: your own task
        add_list = Gtk.ListBox(selection_mode=Gtk.SelectionMode.NONE)
        add_list.add_css_class("boxed-list")
        add_list.set_margin_top(8)
        self._new = Adw.EntryRow(title="Neue Aufgabe …")
        self._new.set_show_apply_button(False)
        self._new.connect("entry-activated", lambda *_: self._add_manual())
        self._prio = Gtk.DropDown.new_from_strings([label for _k, label in PRIO_LABELS])
        self._prio.set_selected(1)
        self._prio.set_valign(Gtk.Align.CENTER)
        self._prio.add_css_class("flat")
        self._new.add_suffix(self._prio)
        add_btn = Gtk.Button(icon_name="list-add-symbolic", valign=Gtk.Align.CENTER)
        add_btn.add_css_class("flat")
        add_btn.add_css_class("circular")
        add_btn.set_tooltip_text("Hinzufügen (Enter)")
        add_btn.connect("clicked", lambda *_: self._add_manual())
        self._new.add_suffix(add_btn)
        add_list.append(self._new)
        outer.append(add_list)

        self._body = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=28,
                             margin_top=20)
        outer.append(self._body)
        clamp.set_child(outer)
        scroller.set_child(clamp)
        self.append(scroller)

        keys = Gtk.EventControllerKey()
        keys.connect("key-pressed", self._on_key)
        self.add_controller(keys)

    # ── own tasks / pasted mails ────────────────────────────────────────────
    def _add_manual(self) -> None:
        text = self._new.get_text().strip()
        if not text:
            return
        prio = PRIO_LABELS[self._prio.get_selected()][0]
        data = _read_json_file(MANUAL_TASKS, {})
        if not isinstance(data, dict):
            data = {}
        data.setdefault("tasks", []).append({
            "task": text, "priority": prio, "mine": True, "owner": "Ich", "from": "",
            "due": "", "time": "", "done": False,
            "created": datetime.now().isoformat(timespec="seconds")})
        atomic_write(MANUAL_TASKS, json.dumps(data, ensure_ascii=False, indent=2))
        self._new.set_text("")
        self.refresh()
        self._changed_cb()

    def _on_key(self, _c, keyval, _code, state) -> bool:
        if keyval in (Gdk.KEY_v, Gdk.KEY_V) and state & Gdk.ModifierType.CONTROL_MASK:
            focus = self.get_root().get_focus() if self.get_root() else None
            if isinstance(focus, (Gtk.Text, Gtk.TextView)):
                return False
            self.open_paste_dialog(paste_now=True)
            return True
        return False

    def open_paste_dialog(self, paste_now: bool = False) -> None:
        def done(r: dict) -> None:
            self._toast(paste_result_text(r))
            self.refresh()
            self._changed_cb()
        open_paste_dialog(self, done, paste_now=paste_now)

    # ── list ────────────────────────────────────────────────────────────────
    def refresh(self) -> None:
        child = self._body.get_first_child()
        while child is not None:
            nxt = child.get_next_sibling()
            self._body.remove(child)
            child = nxt
        items = [t for t in collect_tasks() if t["task"].get("mine", True)]
        items.sort(key=lambda t: t["created"], reverse=True)  # newest first
        open_items = [t for t in items if not t["task"].get("done")]
        done_items = [t for t in items if t["task"].get("done")]
        n_src = len({(t["source"], t["ref"]) for t in open_items})
        self._sub.set_label(
            f"{len(open_items)} offen · aus {n_src} Quelle{'n' if n_src != 1 else ''}"
            if open_items else ("Alles erledigt" if items else
                                "Eigene Aufgaben eintippen oder eine Mail einfügen"))
        import datetime as _dt
        soon = (_dt.date.today() + _dt.timedelta(days=7)).isoformat()
        due_soon = [t for t in open_items if t["task"].get("due_date")
                    and str(t["task"]["due_date"]) <= soon]
        due_soon.sort(key=lambda t: (str(t["task"]["due_date"]), t["task"].get("order") or 999))
        if due_soon:
            self._body.append(self._section("Bald fällig", "prio-due", due_soon))
        rest = [t for t in open_items if t not in due_soon]

        def order_key(t):
            task = t["task"]
            return (task.get("order") or 999, str(task.get("due_date") or "9999"),
                    "" if not t["created"] else "".join(chr(255 - ord(c)) for c in t["created"]))
        for prio, label, tone in self.PRIOS:
            group = [t for t in rest if (t["task"].get("priority") or "mittel") == prio]
            group.sort(key=order_key)
            if group:
                self._body.append(self._section(label, tone, group))
        if self._show_done.get_active() and done_items:
            self._body.append(self._section("Erledigt", "prio-none", done_items))

    def _section(self, label: str, tone: str, items: list) -> Gtk.Widget:
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10)
        head = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        if tone == "prio-due":
            head.append(Gtk.Image(icon_name="alarm-symbolic"))
        elif tone != "prio-none":
            dot = Gtk.Label(label="●")
            dot.add_css_class(tone)
            head.append(dot)
        title = Gtk.Label(label=f"{label}  ·  {len(items)}", xalign=0)
        title.add_css_class("ov-title")
        head.append(title)
        box.append(head)
        lst = Gtk.ListBox(selection_mode=Gtk.SelectionMode.NONE)
        lst.add_css_class("boxed-list")
        for item in items:
            lst.append(self._row(item))
        box.append(lst)
        return box

    def _row(self, item: dict) -> Gtk.Widget:
        task = item["task"]
        # A click on the row opens the task; only the checkbox ticks it off
        # (and every tick can be undone from the toast).
        row = Adw.ActionRow(title=GLib.markup_escape_text(str(task.get("task", ""))),
                            activatable=True)
        row.set_tooltip_text("Details und KI zu dieser Aufgabe")
        row.connect("activated", lambda *_: self._details(item))
        icon = {"inbox": "✉ ", "manual": ""}.get(item["source"], "")
        bits = [GLib.markup_escape_text(icon + item["title"]) if item["source"] != "manual"
                else "Eigene Aufgabe"]
        if task.get("from"):
            bits.append(GLib.markup_escape_text(f"von {task['from']}"))
        due = due_markup(task)
        if due:
            bits.append(due)
        row.set_subtitle(" · ".join(bits))
        if task.get("order") and not task.get("done"):
            badge = Gtk.Label(label=f"#{task['order']}", valign=Gtk.Align.CENTER)
            badge.add_css_class("order-badge")
            badge.set_tooltip_text("Reihenfolge laut Auftraggeber")
            row.add_suffix(badge)
        check = Gtk.CheckButton(active=bool(task.get("done")), valign=Gtk.Align.CENTER)
        check.set_tooltip_text("Erledigt")
        check.connect("toggled", lambda c: self._toggle(item, c.get_active()))
        row.add_prefix(check)
        if item["source"] == "manual":
            rm = Gtk.Button(icon_name="user-trash-symbolic", valign=Gtk.Align.CENTER)
            rm.add_css_class("flat")
            rm.add_css_class("circular")
            rm.set_tooltip_text("Aufgabe löschen")
            rm.connect("clicked", lambda *_: self._delete_manual(item))
            row.add_suffix(rm)
        else:
            go = Gtk.Button(icon_name="go-next-symbolic", valign=Gtk.Align.CENTER)
            go.add_css_class("flat")
            go.add_css_class("circular")
            go.set_tooltip_text("Aufnahme öffnen" if item["source"] == "recording"
                                else "Nachricht ansehen")
            go.connect("clicked", lambda *_: self._open(item))
            row.add_suffix(go)
        if task.get("done"):
            row.add_css_class("dimmed")
        return row

    def _open(self, item: dict) -> None:
        if item["source"] == "recording":
            self._open_cb(item["ref"])
        else:
            open_inbox_item(self, item["ref"])

    def _save(self, item: dict) -> None:
        try:
            atomic_write(item["path"], json.dumps(item["data"], ensure_ascii=False, indent=2))
        except Exception as exc:
            self._toast(f"Speichern fehlgeschlagen: {exc}")

    def _details(self, item: dict) -> None:
        open_task_dialog(self, item, on_changed=lambda: (self.refresh(), self._changed_cb()),
                         open_cb=self._open_cb, toast=self._toast, undo=self._undo)

    def _toggle(self, item: dict, done: bool) -> None:
        item["task"]["done"] = bool(done)
        self._save(item)

        def undo() -> None:
            item["task"]["done"] = not done
            self._save(item)
            self.refresh()
            self._changed_cb()
        if self._undo is not None:
            self._undo("Erledigt ✓" if done else "Wieder offen", undo)
        GLib.timeout_add(250, lambda: (self.refresh(), self._changed_cb(), False)[2])

    def _delete_manual(self, item: dict) -> None:
        tasks = item["data"].get("tasks", [])
        if item["task"] not in tasks:
            return
        pos = tasks.index(item["task"])
        tasks.remove(item["task"])
        self._save(item)
        self.refresh()
        self._changed_cb()

        def undo() -> None:
            tasks.insert(pos, item["task"])
            self._save(item)
            self.refresh()
            self._changed_cb()
        if self._undo is not None:
            self._undo("Aufgabe gelöscht", undo)


class AssistantView(Gtk.Box):
    """One AI that knows everything: recordings, pasted mails, tasks and
    earlier conversations (see dictation/memory.py). Answers cite their
    sources; a click on a source opens the recording at that point."""

    SUGGESTIONS = ("Was steht diese Woche an?",
                   "Was wollte Björn zuletzt von mir?",
                   "Welche Fristen laufen bald ab?",
                   "Fasse die letzten Meetings zusammen")

    def __init__(self, open_cb, toast_cb, changed_cb=None) -> None:
        super().__init__(orientation=Gtk.Orientation.VERTICAL)
        self._open_cb = open_cb
        self._toast = toast_cb
        self._changed_cb = changed_cb
        self._busy = False
        self._loaded = False
        self._scroller = Gtk.ScrolledWindow(vexpand=True)
        self._scroller.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        clamp = Adw.Clamp(maximum_size=920, tightening_threshold=760,
                          margin_top=24, margin_bottom=16, margin_start=32, margin_end=32)
        outer = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10)
        mem_btn = Gtk.Button()
        mem_btn.set_child(Adw.ButtonContent(icon_name="view-list-symbolic",
                                            label="Gedächtnis"))
        mem_btn.add_css_class("flat")
        mem_btn.set_tooltip_text("Was die KI sich gemerkt hat")
        mem_btn.connect("clicked", lambda *_: self._open_memory())
        head, self._sub = page_header(
            "Assistent", "Kennt deine Aufnahmen, Nachrichten und Aufgaben", mem_btn)
        outer.append(head)
        self._thread = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=22,
                               margin_top=10, margin_bottom=10)
        outer.append(self._thread)
        self._empty = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=14,
                              margin_top=40, halign=Gtk.Align.CENTER)
        spark = Gtk.Label(label="✦")
        spark.add_css_class("assistant-spark")
        self._empty.append(spark)
        t = Gtk.Label(label="Frag mich alles über deine Arbeit")
        t.add_css_class("title-3")
        self._empty.append(t)
        sugg = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8,
                       halign=Gtk.Align.CENTER, margin_top=6)
        for q in self.SUGGESTIONS:
            b = Gtk.Button(label=q)
            b.add_css_class("ai-chip")
            b.connect("clicked", lambda _b, x=q: self.ask(x))
            sugg.append(b)
        self._empty.append(sugg)
        outer.append(self._empty)
        clamp.set_child(outer)
        self._scroller.set_child(clamp)
        self.append(self._scroller)

        bar = Adw.Clamp(maximum_size=920, tightening_threshold=760,
                        margin_bottom=18, margin_start=32, margin_end=32)
        comp = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=4)
        comp.add_css_class("ai-composer")
        sp = Gtk.Label(label="✦", valign=Gtk.Align.CENTER)
        sp.add_css_class("ai-spark")
        comp.append(sp)
        self._entry = Gtk.Text(hexpand=True, valign=Gtk.Align.CENTER)
        self._entry.set_placeholder_text("Frag etwas über alle Aufnahmen, Mails und Aufgaben …")
        self._entry.connect("activate", lambda *_: self.ask())
        comp.append(self._entry)
        keys = Gtk.EventControllerKey()
        keys.set_propagation_phase(Gtk.PropagationPhase.CAPTURE)

        def on_key(_c, keyval, _code, st) -> bool:
            if keyval in (Gdk.KEY_v, Gdk.KEY_V) and st & Gdk.ModifierType.CONTROL_MASK \
                    and self.get_clipboard().get_formats().contain_gtype(Gdk.Texture):
                self._paste(paste_now=True)
                return True
            return False
        keys.connect("key-pressed", on_key)
        self.add_controller(keys)
        paste = Gtk.Button(icon_name="edit-paste-symbolic", valign=Gtk.Align.CENTER)
        paste.add_css_class("flat")
        paste.add_css_class("circular")
        paste.set_tooltip_text("Mail oder To-do-Liste einfügen (Text oder Screenshot)")
        paste.connect("clicked", lambda *_: self._paste())
        comp.append(paste)
        mic = Gtk.Button(icon_name="audio-input-microphone-symbolic", valign=Gtk.Align.CENTER)
        mic.add_css_class("flat")
        mic.add_css_class("circular")
        mic.set_tooltip_text("Einsprechen")
        self._voice = VoiceInput(mic, lambda text: self.ask(text), toast_cb)
        comp.append(mic)
        self._send = Gtk.Button(icon_name="go-up-symbolic", valign=Gtk.Align.CENTER)
        self._send.add_css_class("circular")
        self._send.add_css_class("ai-send")
        self._send.set_tooltip_text("Senden")
        self._send.connect("clicked", lambda *_: self.ask())
        comp.append(self._send)
        bar.set_child(comp)
        self.append(bar)

    def on_shown(self) -> None:
        if not self._loaded:
            self._loaded = True
            for entry in (_read_json_file(ASSISTANT_CHAT, []) or [])[-30:]:
                if isinstance(entry, dict) and entry.get("a"):
                    lbl, col = self._item(str(entry.get("q", "")))
                    self._fill(col, lbl, entry)
            self._empty.set_visible(self._thread.get_first_child() is None)
            GLib.timeout_add(200, self._scroll_end)
        self._entry.grab_focus()

    def _scroll_end(self) -> bool:
        adj = self._scroller.get_vadjustment()
        adj.set_value(adj.get_upper())
        return False

    def _item(self, question: str):
        item = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10)
        q = Gtk.Label(label=question, xalign=0, wrap=True, selectable=True,
                      halign=Gtk.Align.END, max_width_chars=70)
        q.add_css_class("q-bubble")
        item.append(q)
        row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=12)
        av = Gtk.Label(label="✦", valign=Gtk.Align.START)
        av.add_css_class("ai-avatar")
        row.append(av)
        col = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8, hexpand=True)
        lbl = Gtk.Label(label="Durchsucht dein Gedächtnis …", xalign=0, wrap=True,
                        wrap_mode=Pango.WrapMode.WORD_CHAR, selectable=True)
        lbl.add_css_class("ai-text")
        lbl.add_css_class("dimmed")
        col.append(lbl)
        row.append(col)
        item.append(row)
        self._thread.append(item)
        self._empty.set_visible(False)
        return lbl, col

    def _fill(self, col, lbl, entry: dict, error: bool = False) -> None:
        lbl.remove_css_class("dimmed")
        answer = str(entry.get("a", ""))
        if error:
            lbl.set_text(answer)
            lbl.add_css_class("error")
            return
        lbl.set_text(re.sub(r"\[Q(\d+)\]", r"[\1]", RecorderView._md_light(answer)))
        chips = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        wrap = Adw.WrapBox(child_spacing=6, line_spacing=6) if hasattr(Adw, "WrapBox") else chips
        for src in entry.get("sources", [])[:8]:
            label = src.get("title", "")
            start = src.get("start")
            if src.get("kind") == "recording" and start is not None:
                s = int(start)
                label = f"▶ {s // 60:02d}:{s % 60:02d} · {label}"
            elif src.get("kind") == "inbox":
                label = f"✉ {label}"
            b = Gtk.Button(label=f"{src.get('n', '')}  {label}".strip())
            b.add_css_class("ai-chip")
            b.set_tooltip_text("Quelle öffnen")
            b.connect("clicked", lambda _b, x=src: self._open_source(x))
            wrap.append(b)
        copy = Gtk.Button(icon_name="edit-copy-symbolic")
        copy.add_css_class("flat")
        copy.add_css_class("circular")
        copy.set_tooltip_text("Antwort kopieren")
        copy.connect("clicked", lambda *_: self.get_clipboard().set(answer))
        wrap.append(copy)
        col.append(wrap)

    def _paste(self, paste_now: bool = False) -> None:
        def done(r: dict) -> None:
            lines = [str(r.get("summary") or paste_result_text(r))]
            for n, entry in enumerate(r.get("list") or [], 1):
                due = due_info(entry)[0]
                lines.append(f"{entry.get('order') or n}. {entry.get('task', '')}"
                             + (f" ({due})" if due else "")
                             + (" · war schon da" if entry.get("status") == "bekannt" else " · neu"))
            lbl, col = self._item(f"✉ {r.get('title', 'Nachricht')}")
            self._fill(col, lbl, {"a": "\n".join(lines),
                                  "sources": [{"n": "", "kind": "inbox", "ref": r.get("id"),
                                               "title": r.get("title", "")}]})
            entry = {"q": f"✉ {r.get('title', '')}", "a": "\n".join(lines),
                     "sources": [{"n": "", "kind": "inbox", "ref": r.get("id"),
                                  "title": r.get("title", "")}],
                     "at": datetime.now().isoformat(timespec="seconds")}
            hist = _read_json_file(ASSISTANT_CHAT, [])
            hist = hist if isinstance(hist, list) else []
            hist.append(entry)
            try:
                atomic_write(ASSISTANT_CHAT, json.dumps(hist[-500:], ensure_ascii=False, indent=2))
            except Exception:
                pass
            if self._changed_cb:
                self._changed_cb()
            GLib.timeout_add(150, self._scroll_end)
        open_paste_dialog(self, done, paste_now=paste_now)

    def _open_source(self, src: dict) -> None:
        if src.get("kind") == "recording" and src.get("ref"):
            self._open_cb(src["ref"], src.get("start"))
        elif src.get("kind") == "inbox" and src.get("ref"):
            open_inbox_item(self, src["ref"])

    def ask(self, text: str | None = None) -> None:
        question = (text if text is not None else self._entry.get_text()).strip()
        if not question or self._busy:
            return
        self._busy = True
        self._entry.set_text("")
        self._send.set_sensitive(False)
        lbl, col = self._item(question)
        GLib.timeout_add(120, self._scroll_end)

        def work():
            r = recorder_call("assistant", "--question", question, timeout=900)
            GLib.idle_add(done, r)

        def done(r):
            self._busy = False
            self._send.set_sensitive(True)
            if "error" in r:
                self._fill(col, lbl, {"a": f"Das hat nicht geklappt: {r['error']}"}, error=True)
            else:
                self._fill(col, lbl, r)
            GLib.timeout_add(120, self._scroll_end)
            return False
        threading.Thread(target=work, daemon=True).start()

    def _open_memory(self) -> None:
        """What the AI remembers: facts it distilled, deletable one by one."""
        dlg = Adw.Dialog(title="Gedächtnis", content_width=640, content_height=640)
        tb = Adw.ToolbarView()
        hb = Adw.HeaderBar()
        refresh = Gtk.Button(icon_name="view-refresh-symbolic")
        refresh.set_tooltip_text("Neue Aufnahmen und Nachrichten jetzt einlernen")
        hb.pack_start(refresh)
        tb.add_top_bar(hb)
        sc = Gtk.ScrolledWindow(vexpand=True)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12, margin_top=6,
                      margin_bottom=18, margin_start=18, margin_end=18)
        sc.set_child(box)
        tb.set_content(sc)
        dlg.set_child(tb)

        def load():
            child = box.get_first_child()
            while child is not None:
                nxt = child.get_next_sibling()
                box.remove(child)
                child = nxt
            facts = []
            try:
                import sqlite3
                con = sqlite3.connect(DATA_DIR / "memory.db")
                con.row_factory = sqlite3.Row
                cols = {r[1] for r in con.execute("PRAGMA table_info(facts)")}
                facts = [dict(r) for r in con.execute(
                    "SELECT id, subject, text, "
                    + ("origin" if "origin" in cols else "NULL AS origin")
                    + " FROM facts ORDER BY subject, id")]
                con.close()
            except Exception:
                pass
            cap = Gtk.Label(
                label=(f"{len(facts)} gemerkte Fakten. Die KI lernt sie aus jeder neuen "
                       "Aufnahme und Nachricht und nutzt nur die passenden pro Frage. "
                       "Mit dem Heimserver teilen alle Rechner ein Gedächtnis. "
                       "Falsches einfach löschen.") if facts else
                "Noch nichts gemerkt. Mit ⟳ lernt die KI aus deinen bisherigen "
                "Aufnahmen und Nachrichten.", xalign=0, wrap=True)
            cap.add_css_class("dimmed")
            box.append(cap)
            groups: dict[str, Adw.PreferencesGroup] = {}
            for f in facts:
                subj = f["subject"] or "Allgemein"
                g = groups.get(subj)
                if g is None:
                    g = Adw.PreferencesGroup(title=GLib.markup_escape_text(subj))
                    groups[subj] = g
                    box.append(g)
                row = Adw.ActionRow(title=GLib.markup_escape_text(f["text"]))
                row.set_title_lines(0)
                if f.get("origin"):
                    row.set_subtitle("von einem anderen Rechner (über den Heimserver)")
                rm = Gtk.Button(icon_name="user-trash-symbolic", valign=Gtk.Align.CENTER)
                rm.add_css_class("flat")
                rm.set_tooltip_text("Vergessen")
                rm.connect("clicked", lambda _b, fid=f["id"]: forget(fid))
                row.add_suffix(rm)
                g.add(row)

        def forget(fid: int):
            try:
                import memory
                memory.delete_fact(int(fid))   # also keeps shared facts forgotten
            except Exception as exc:
                self._toast(f"Löschen fehlgeschlagen: {exc}")
            load()

        def relearn(*_a):
            refresh.set_sensitive(False)
            self._toast("Die KI lernt aus deinen Aufnahmen und Nachrichten … (läuft im Hintergrund)")

            def work():
                r = recorder_call("memory-sync", "--learn", timeout=3600)
                GLib.idle_add(after, r)

            def after(r):
                refresh.set_sensitive(True)
                if "error" in r:
                    self._toast(f"Gedächtnis: {r['error']}")
                else:
                    self._toast(f"Gedächtnis aktualisiert: {r.get('facts', 0)} Fakten ✓")
                load()
                return False
            threading.Thread(target=work, daemon=True).start()
        refresh.connect("clicked", relearn)
        load()
        dlg.present(self.get_root())


class PrefsDialog(Adw.PreferencesDialog):
    """GNOME-style instant-apply settings: every change is saved immediately
    and live-reloaded into the daemon (debounced). No save button."""

    def __init__(self, win: SettingsWindow):
        super().__init__(title="Einstellungen")
        self.win = win
        self.config = load_config()
        self._reload_id = None
        self._pending: dict = {}
        self._debounce_id = None
        self._updating = False          # guard: programmatic combo rebuilds
        self._capturing = None
        self._capture_ctrl = None
        self._banners: list[Adw.Banner] = []
        # Filled asynchronously — arecord probing can stall on some hardware
        # and must never block opening the dialog.
        current_dev = str(self.config.get("record_device", "default"))
        self.device_options = [(
            current_dev,
            "default (Systemstandard)" if current_dev == "default" else current_dev,
        )]
        # Debounced free-text edits must not be lost when the dialog closes.
        self.connect("closed", lambda *_: self.flush_now())

        # ── Seite 1: Diktat ──────────────────────────────────────────────
        page = Adw.PreferencesPage(title="Diktat", icon_name="audio-input-microphone-symbolic")
        self.add(page)
        self._attach_banner(page)

        status_group = Adw.PreferencesGroup()
        page.add(status_group)
        self.status_row = Adw.ActionRow(title="Daemon")
        self.status_row.add_prefix(Gtk.Image(icon_name="audio-input-microphone-symbolic"))
        restart_btn = Gtk.Button(label="Neu starten", valign=Gtk.Align.CENTER)
        restart_btn.add_css_class("flat")
        restart_btn.connect("clicked", lambda *_: self.win._on_restart())
        self.status_row.add_suffix(restart_btn)
        status_group.add(self.status_row)

        rec = Adw.PreferencesGroup(title="Erkennung")
        page.add(rec)
        # Model choice opens a full subpage (cards with star ratings as real
        # icons + device + size) instead of a truncating dropdown.
        self.model_row = Adw.ActionRow(title="Modell", activatable=True)
        self.model_row.add_prefix(Gtk.Image(icon_name="emblem-music-symbolic"))
        self.model_row.add_suffix(Gtk.Image(icon_name="go-next-symbolic"))
        self.model_row.connect("activated", lambda *_: self._open_model_picker())
        self._update_model_row_subtitle()
        rec.add(self.model_row)
        self.language_row = self._combo(
            "Sprache", LANGUAGE_OPTIONS, str(self.config.get("language", "de")).lower())
        self._bind_combo(self.language_row, LANGUAGE_OPTIONS, "language")
        rec.add(self.language_row)
        self.hotwords_row = Adw.EntryRow(title="Hotwords (Komma-getrennt)")
        self.hotwords_row.set_text(str(self.config.get("hotwords", "")))
        self._bind_entry(self.hotwords_row, "hotwords")
        rec.add(self.hotwords_row)
        self.vad_row = Adw.SwitchRow(title="VAD", subtitle="Stille filtern (weniger Halluzinationen)")
        self.vad_row.set_active(bool(self.config.get("vad_filter", True)))
        self._bind_switch(self.vad_row, "vad_filter")
        rec.add(self.vad_row)
        self.voice_row = Adw.SwitchRow(
            title="Sprachbefehle",
            subtitle="neue Zeile, neuer Absatz, Doppelpunkt, Fragezeichen …",
        )
        self.voice_row.set_active(bool(self.config.get("voice_commands", False)))
        self._bind_switch(self.voice_row, "voice_commands")
        rec.add(self.voice_row)

        inp = Adw.PreferencesGroup(title="Eingabe")
        page.add(inp)
        self.mode_row = self._combo(
            "Modus", HOTKEY_MODE_OPTIONS, str(self.config.get("hotkey_mode", "double_tap")))
        self._bind_combo(self.mode_row, HOTKEY_MODE_OPTIONS, "hotkey_mode")
        inp.add(self.mode_row)
        hotkey_cur = str(self.config["double_tap_key"])
        self._hotkey_opts = key_options(HOTKEY_OPTIONS, hotkey_cur)
        self.hotkey_row = self._combo("Aufnahme-Taste", self._hotkey_opts, hotkey_cur)
        self._bind_combo(self.hotkey_row, self._hotkey_opts, "double_tap_key")
        inp.add(self.hotkey_row)
        inp.add(self._make_capture_row("hotkey_row", "_hotkey_opts"))
        self.double_tap_row = Adw.SpinRow.new_with_range(150, 1200, 10)
        self.double_tap_row.set_title("Double-Tap-Fenster (ms)")
        self.double_tap_row.set_value(float(self.config["double_tap_window_ms"]))
        self._bind_spin(self.double_tap_row, "double_tap_window_ms")
        inp.add(self.double_tap_row)
        self.paste_row = self._combo("Paste-Modus", PASTE_OPTIONS, str(self.config["paste_mode"]))
        self._bind_combo(self.paste_row, PASTE_OPTIONS, "paste_mode")
        inp.add(self.paste_row)
        self.max_record_row = Adw.SpinRow.new_with_range(15, 900, 5)
        self.max_record_row.set_title("Max. Aufnahme (s)")
        self.max_record_row.set_value(float(self.config["max_record_seconds"]))
        self._bind_spin(self.max_record_row, "max_record_seconds")
        inp.add(self.max_record_row)
        self.sound_row = Adw.SwitchRow(title="Sound-Feedback", subtitle="Ton bei Start/Fertig")
        self.sound_row.set_active(bool(self.config.get("sound_cue", True)))
        self._bind_switch(self.sound_row, "sound_cue")
        inp.add(self.sound_row)
        self.clipboard_row = Adw.SwitchRow(
            title="Zwischenablage schonen",
            subtitle="Inhalt nach dem Einfügen wiederherstellen. Pausiert automatisch, "
                     "wenn ein Clipboard-Manager (z. B. Vicinae) läuft — so bleibt das "
                     "Diktat dort an erster Stelle.",
        )
        self.clipboard_row.set_active(bool(self.config.get("restore_clipboard", True)))
        self._bind_switch(self.clipboard_row, "restore_clipboard")
        inp.add(self.clipboard_row)
        self.history_row = Adw.SwitchRow(
            title="Verlauf speichern",
            subtitle="Diktate im Verlauf-Tab merken",
        )
        self.history_row.set_active(bool(self.config.get("save_history", True)))
        self._bind_switch(self.history_row, "save_history")
        inp.add(self.history_row)

        audio = Adw.PreferencesGroup(title="Audio")
        page.add(audio)
        self.device_row = self._combo("Mikrofon", self.device_options, str(self.config["record_device"]))
        self._bind_combo(self.device_row, self.device_options, "record_device")
        audio.add(self.device_row)
        self.viz_row = self._combo("Live-Visualisierung", VISUALIZER_OPTIONS,
                                   str(self.config.get("audio_visualizer", "waves")))
        self.viz_row.set_subtitle("Während der Aufnahme in Werkbank und Rekorder: "
                                  "Wellen (Lautstärke-Verlauf), Balken oder aus.")
        self._bind_combo(self.viz_row, VISUALIZER_OPTIONS, "audio_visualizer")
        audio.add(self.viz_row)
        self._load_devices_async()

        # ── Seite 2: KI & Kontext ────────────────────────────────────────
        page2 = Adw.PreferencesPage(title="KI & Kontext", icon_name="text-editor-symbolic")
        self.add(page2)
        self._attach_banner(page2)

        # Which AI does the text work: local Ollama or Claude via the
        # subscription-logged-in Claude CLI (as in aktenpilot, no API key).
        prov = Adw.PreferencesGroup(
            title="KI-Anbieter",
            description="Verbessert Diktate und schreibt Titel, Notizen und Aufgaben. "
                        "Lokal bleibt alles auf deinem Rechner. Claude nutzt dein "
                        "Claude-Abo über die Claude-CLI, ohne API-Key.")
        page2.add(prov)
        self._prov_opts = [("ollama", "Lokal (Ollama)"), ("claude", "Claude (Abo)")]
        self.provider_row = self._combo(
            "Anbieter", self._prov_opts, str(self.config.get("llm_provider", "ollama")))
        self._bind_combo(self.provider_row, self._prov_opts, "llm_provider")
        prov.add(self.provider_row)
        self._claude_opts = list(CLAUDE_MODELS.items())
        self.claude_model_row = self._combo(
            "Claude-Modell", self._claude_opts, str(self.config.get("claude_model", "sonnet")))
        self.claude_model_row.set_subtitle("Gilt für alle KI-Funktionen. Haiku ist am schnellsten.")
        self._bind_combo(self.claude_model_row, self._claude_opts, "claude_model")
        prov.add(self.claude_model_row)
        self.claude_status_row = Adw.ActionRow(title="Claude-CLI", subtitle="wird geprüft …")
        check = Gtk.Button(label="Prüfen", valign=Gtk.Align.CENTER)
        check.add_css_class("flat")
        check.connect("clicked", lambda *_: self._check_claude())
        self.claude_status_row.add_suffix(check)
        prov.add(self.claude_status_row)
        self.provider_row.connect("notify::selected", lambda *_: self._sync_provider_rows())

        # Who the AI works for (name in every prompt; empty = system account)
        who = Adw.PreferencesGroup(
            title="Über dich",
            description="Damit die KI weiß, für wen sie arbeitet: In Transkripten bist "
                        "du „Ich“, in Prompts steht dein Name.")
        page2.add(who)
        self.user_name_row = Adw.EntryRow(title="Dein Name (leer = Vorname aus dem Konto)")
        self.user_name_row.set_text(str(self.config.get("user_name", "")))
        self._bind_entry(self.user_name_row, "user_name")
        who.add(self.user_name_row)
        self.user_about_row = Adw.EntryRow(title="Kurz über dich (optional)")
        self.user_about_row.set_text(str(self.config.get("user_about", "")))
        self.user_about_row.set_tooltip_text(
            "Z. B. „Ich bin Werkstudent und mache KI-Workflows und Automatisierungen.“")
        self._bind_entry(self.user_about_row, "user_about")
        who.add(self.user_about_row)
        mode_group = Adw.PreferencesGroup(
            title="Diktier-Modus",
            description="Bestimmt, wie diktierter Text formuliert wird. "
                        "E-Mail und Chat nutzen immer die KI, Roh nie.",
        )
        page2.add(mode_group)
        self.dict_mode_row = self._combo(
            "Modus", DICT_MODE_OPTIONS, str(self.config.get("dictation_mode", "standard")))
        self._bind_combo(self.dict_mode_row, DICT_MODE_OPTIONS, "dictation_mode")
        mode_group.add(self.dict_mode_row)
        # Per-app mode: auto-pick the mode by focused app.
        self.per_app_row = Adw.SwitchRow(
            title="Modus je nach App wählen",
            subtitle="Terminal → Roh, Mail → formell usw. Braucht die GNOME-"
                     "Erweiterung „Focused Window D-Bus“.")
        self.per_app_row.set_active(bool(self.config.get("per_app_enabled", False)))
        self.per_app_row.connect("notify::active", self._on_per_app_toggled)
        mode_group.add(self.per_app_row)
        self.per_app_edit = Adw.ActionRow(
            title="App-Zuordnung bearbeiten", activatable=True)
        self.per_app_edit.add_prefix(Gtk.Image(icon_name="view-list-symbolic"))
        self.per_app_edit.add_suffix(Gtk.Image(icon_name="go-next-symbolic"))
        self.per_app_edit.connect("activated", lambda *_: self._open_per_app_editor())
        mode_group.add(self.per_app_edit)
        self.learn_row = Adw.SwitchRow(
            title="Aus Korrekturen lernen",
            subtitle="Nach dem Kopieren in der Werkbank Wörterbuch-Vorschläge anbieten.")
        self.learn_row.set_active(bool(self.config.get("learn_corrections", True)))
        self._bind_switch(self.learn_row, "learn_corrections")
        mode_group.add(self.learn_row)

        # Speaker recognition (learns your voice from dictations).
        spk_group = Adw.PreferencesGroup(
            title="Sprechererkennung",
            description="Lernt deine Stimme aus jedem Diktat. In Aufnahmen wird dann "
                        "„Ich“ von anderen Sprechern unterschieden. Alles lokal.")
        page2.add(spk_group)
        self.speaker_row = Adw.SwitchRow(
            title="Sprechererkennung aktivieren",
            subtitle="Einmaliger Modell-Download (~34 MB).")
        self.speaker_row.set_active(bool(self.config.get("speaker_enabled", False)))
        self.speaker_row.connect("notify::active", self._on_speaker_toggled)
        spk_group.add(self.speaker_row)
        self.spk_model_row = combo_row(
            "Stimm-Modell", SPK_MODEL_OPTIONS,
            str(self.config.get("speaker_embed_model", "campplus")))
        self.spk_model_row.set_subtitle(
            "Schnell 27 MB · Genauer 68 MB (~3× Zeit) · Maximal 109 MB (~5×). "
            "Profil und Stimmen werden pro Modell getrennt gespeichert.")
        self.spk_model_row.connect("notify::selected", self._on_spk_model_changed)
        spk_group.add(self.spk_model_row)
        self.speaker_profile_row = Adw.ActionRow(title="Stimmprofil")
        reset_btn = Gtk.Button(label="Zurücksetzen", valign=Gtk.Align.CENTER)
        reset_btn.add_css_class("flat")
        reset_btn.connect("clicked", lambda *_: self._reset_voice_profile())
        self.speaker_profile_row.add_suffix(reset_btn)
        spk_group.add(self.speaker_profile_row)
        self._refresh_profile_row()
        # Named voices: people renamed once in a recording, auto-recognized
        # in all future recordings. Managed straight from here.
        self.voices_row = Adw.ActionRow(
            title="Bekannte Stimmen", activatable=True,
            subtitle="Benenne Sprecher in einer Aufnahme — hier verwalten.")
        self.voices_row.add_suffix(Gtk.Image(icon_name="go-next-symbolic"))
        self.voices_row.connect("activated", lambda *_: self._open_named_voices())
        spk_group.add(self.voices_row)
        self._refresh_voices_row()
        llm = Adw.PreferencesGroup(
            title="Textverbesserung beim Diktieren",
            description="Optionaler KI-Schritt: entfernt Füllwörter, korrigiert "
                        "Grammatik. Kostet ein paar Sekunden extra. Standard: aus.",
        )
        page2.add(llm)
        self.ollama_row = Adw.SwitchRow(
            title="KI-Nachbearbeitung",
            subtitle="Nutzt den oben gewählten Anbieter",
        )
        self.ollama_row.set_active(bool(self.config.get("ollama_postprocess", False)))
        self.ollama_row.connect("notify::active", self._on_ollama_toggled)
        llm.add(self.ollama_row)
        # Ollama model as an expander with radio rows: full width for stars
        # (real icons) + note + an installed badge, no dropdown truncation.
        self.ollama_expander = Adw.ExpanderRow(title="Lokales Modell (Ollama)")
        llm.add(self.ollama_expander)
        self._build_ollama_model_rows()
        self._sync_provider_rows()
        toggle_cur = str(self.config.get("llm_toggle_key", ""))
        self._llm_toggle_opts = key_options(LLM_TOGGLE_OPTIONS, toggle_cur)
        self.llm_toggle_row = self._combo(
            "Umschalt-Taste (Doppel-Tap)", self._llm_toggle_opts, toggle_cur)
        self.llm_toggle_row.set_subtitle(
            "Schaltet Cleanup an/aus. Muss sich von der Aufnahme-Taste unterscheiden.")
        self._bind_combo(self.llm_toggle_row, self._llm_toggle_opts, "llm_toggle_key")
        llm.add(self.llm_toggle_row)
        llm.add(self._make_capture_row("llm_toggle_row", "_llm_toggle_opts"))
        command_cur = str(self.config.get("command_key", ""))
        self._command_opts = key_options(LLM_TOGGLE_OPTIONS, command_cur)
        self.command_row = self._combo(
            "Befehl-Taste (markierten Text bearbeiten)", self._command_opts, command_cur)
        self.command_row.set_subtitle(
            "Doppel-Tap, dann Anweisung sprechen → ersetzt die Markierung. "
            "Funktioniert in Textfeldern, nicht im Terminal.")
        self._bind_combo(self.command_row, self._command_opts, "command_key")
        llm.add(self.command_row)
        llm.add(self._make_capture_row("command_row", "_command_opts"))

        adv = Adw.PreferencesGroup(
            title="Kontext (Initial Prompt)",
            description="Lenkt die Erkennung Richtung deiner Begriffe — wird nicht "
                        "mitgeschrieben. Leer lassen = aus.",
        )
        page2.add(adv)
        prompt_scroller = Gtk.ScrolledWindow(min_content_height=110)
        prompt_scroller.add_css_class("card")
        prompt_scroller.add_css_class("editor-card")
        self.prompt_view = Gtk.TextView(
            wrap_mode=Gtk.WrapMode.WORD_CHAR,
            top_margin=8, bottom_margin=8, left_margin=8, right_margin=8,
        )
        self.prompt_view.get_buffer().set_text(str(self.config.get("initial_prompt", "")))
        self.prompt_view.get_buffer().connect("changed", self._on_prompt_changed)
        prompt_scroller.set_child(self.prompt_view)
        adv.add(prompt_scroller)

        # ── Seite 3: Wörterbuch ──────────────────────────────────────────
        page3 = Adw.PreferencesPage(title="Wörterbuch", icon_name="accessories-dictionary-symbolic")
        self.add(page3)

        dict_group = Adw.PreferencesGroup(
            title="Eigene Begriffe",
            description="Namen, Fachbegriffe, Abkürzungen — ein Begriff pro Zeile. "
                        "Sie fließen in die Erkennung ein und werden richtig geschrieben.",
        )
        page3.add(dict_group)
        dict_group.add(self._editor_card(
            "\n".join(dictionary_terms(self.config)), self._on_dictionary_changed))

        repl_group = Adw.PreferencesGroup(
            title="Ersetzungen",
            description="Hartnäckige Fehlerkennungen automatisch korrigieren. "
                        "Eine pro Zeile im Format: falsch = richtig",
        )
        page3.add(repl_group)
        repl = self.config.get("replacements") or {}
        repl_group.add(self._editor_card(
            "\n".join(f"{k} = {v}" for k, v in repl.items()),
            self._on_replacements_changed))

        snip_group = Adw.PreferencesGroup(
            title="Sprach-Schnipsel",
            description="Sprich exakt den Auslöser, und der hinterlegte Text wird "
                        "eingefügt — z. B. für Grußformeln oder Adressen. "
                        "Eine pro Zeile: auslöser = Text (\\n = Zeilenumbruch). "
                        "Variablen: {{date}}, {{time}}, {{datetime}}, {{name}}, {{clipboard}}.",
        )
        page3.add(snip_group)
        snippets = self.config.get("snippets") or {}
        snip_group.add(self._editor_card(
            "\n".join(f"{k} = {self._escape_value(str(v))}" for k, v in snippets.items()),
            self._on_snippets_changed))

        # ── Seite 4: Heimserver (Whisper Hub auf dem NAS) ────────────────
        page4 = Adw.PreferencesPage(title="Heimserver", icon_name="network-server-symbolic")
        self.add(page4)
        self._build_hub_page(page4)

        self.refresh_status()

    # ── Instant apply ─────────────────────────────────────────────────────

    def _apply(self, key: str, value) -> None:
        self._apply_many({key: value})

    def _apply_many(self, changes: dict) -> None:
        # Re-read from disk so keys the Rekorder tab persists are never lost;
        # one read+write per batch, not per key.
        cfg = load_config()
        changed = {k: v for k, v in changes.items() if cfg.get(k) != v}
        if not changed:
            return
        cfg.update(changed)
        save_config(cfg)
        self.config = cfg
        self.win.config = cfg
        if "audio_visualizer" in changed:
            mode = str(changed["audio_visualizer"])
            self.win.recorder.set_visualizer_mode(mode)
            self.win.workbench._viz.set_mode(mode)
        if any(k in RESTART_KEYS for k in changed):
            self._show_restart_banner()
        if any(k not in RESTART_KEYS for k in changed):
            # Model/backend switches make the daemon unload+reload a multi-GB
            # model — debounce those longer so browsing the combo doesn't
            # trigger a reload per entry.
            heavy = any(k in ("model", "backend", "ov_device") for k in changed)
            self._schedule_reload(2000 if heavy else 600)

    def _sync_provider_rows(self) -> None:
        claude = self._cv(self.provider_row, self._prov_opts) == "claude"
        self.claude_model_row.set_visible(claude)
        self.claude_status_row.set_visible(claude)
        if hasattr(self, "ollama_expander"):
            self.ollama_expander.set_visible(not claude)
        if claude:
            self._check_claude()

    def _check_claude(self) -> None:
        self.claude_status_row.set_subtitle("wird geprüft …")

        def work():
            ok, msg = claude_status()
            GLib.idle_add(self._show_claude_status, ok, msg)
        threading.Thread(target=work, daemon=True).start()

    def _show_claude_status(self, ok: bool, msg: str) -> bool:
        self.claude_status_row.set_subtitle(
            f"✓ {msg} · angemeldet über dein Abo" if ok else msg)
        return False

    def _bind_combo(self, row: Adw.ComboRow, options: list, key: str) -> None:
        row.connect(
            "notify::selected",
            lambda *_: None if self._updating else self._apply(key, self._cv(row, options)),
        )

    def _bind_switch(self, row: Adw.SwitchRow, key: str) -> None:
        row.connect("notify::active", lambda *_: self._apply(key, bool(row.get_active())))

    def _bind_spin(self, row: Adw.SpinRow, key: str) -> None:
        row.connect("notify::value", lambda *_: self._apply(key, int(row.get_value())))

    def _bind_entry(self, row: Adw.EntryRow, key: str) -> None:
        row.connect("notify::text",
                    lambda *_: self._apply_debounced(key, row.get_text().strip()))

    def _on_prompt_changed(self, buf) -> None:
        self._apply_debounced("initial_prompt", self._buffer_text(buf).strip())

    # ── Wörterbuch / Ersetzungen / Schnipsel ──────────────────────────────

    def _editor_card(self, initial: str, on_changed) -> Gtk.ScrolledWindow:
        scroller = Gtk.ScrolledWindow(min_content_height=96)
        scroller.add_css_class("card")
        scroller.add_css_class("editor-card")
        view = Gtk.TextView(
            wrap_mode=Gtk.WrapMode.WORD_CHAR,
            top_margin=8, bottom_margin=8, left_margin=8, right_margin=8,
        )
        view.get_buffer().set_text(initial)
        view.get_buffer().connect("changed", on_changed)
        scroller.set_child(view)
        return scroller

    @staticmethod
    def _buffer_text(buf) -> str:
        return buf.get_text(buf.get_start_iter(), buf.get_end_iter(), False)

    def _on_dictionary_changed(self, buf) -> None:
        words = [ln.strip() for ln in self._buffer_text(buf).splitlines() if ln.strip()]
        self._apply_debounced("dictionary", words)

    def _on_replacements_changed(self, buf) -> None:
        self._apply_debounced(
            "replacements", self._parse_pairs(self._buffer_text(buf), unescape=False))

    def _on_snippets_changed(self, buf) -> None:
        self._apply_debounced(
            "snippets", self._parse_pairs(self._buffer_text(buf), unescape=True))

    @staticmethod
    def _escape_value(value: str) -> str:
        # Escape backslashes FIRST, then newlines — otherwise a literal "\n"
        # in a snippet round-trips into a real newline and corrupts the text.
        return value.replace("\\", "\\\\").replace("\n", "\\n")

    @staticmethod
    def _unescape_value(value: str) -> str:
        return value.replace("\\\\", "\x00").replace("\\n", "\n").replace("\x00", "\\")

    @classmethod
    def _parse_pairs(cls, text: str, unescape: bool) -> dict:
        pairs: dict[str, str] = {}
        for line in text.splitlines():
            if "=" not in line:
                continue
            key, _, value = line.partition("=")
            key, value = key.strip(), value.strip()
            if key and value:
                pairs[key] = cls._unescape_value(value) if unescape else value
        return pairs

    def _apply_debounced(self, key: str, value) -> None:
        """Free-text fields save 800 ms after the last keystroke, not on each."""
        self._pending[key] = value
        if self._debounce_id is not None:
            GLib.source_remove(self._debounce_id)
        self._debounce_id = GLib.timeout_add(800, self._flush_pending)

    def _flush_pending(self) -> bool:
        self._debounce_id = None
        pending, self._pending = self._pending, {}
        if pending:
            self._apply_many(pending)
        return False

    def flush_now(self) -> None:
        """Write out pending debounced edits + fire a scheduled reload
        immediately (dialog/window is closing; the timeouts would be lost)."""
        if self._debounce_id is not None:
            GLib.source_remove(self._debounce_id)
            self._debounce_id = None
        pending, self._pending = self._pending, {}
        if pending:
            self._apply_many(pending)
        if self._reload_id is not None:
            GLib.source_remove(self._reload_id)
            self._do_reload()

    def _schedule_reload(self, delay_ms: int = 600) -> None:
        if self._reload_id is not None:
            GLib.source_remove(self._reload_id)
        self._reload_id = GLib.timeout_add(delay_ms, self._do_reload)

    def _do_reload(self) -> bool:
        self._reload_id = None

        def work():
            subprocess.run([str(DAEMON_SCRIPT), "--reload"], capture_output=True, check=False)
        threading.Thread(target=work, daemon=True).start()
        return False

    # ── Restart banner (one per page: two of the three hotkey rows live on
    # page 2, and a banner widget can only have one parent) ────────────────

    def _attach_banner(self, page: Adw.PreferencesPage) -> None:
        if not hasattr(page, "set_banner"):
            return  # libadwaita < 1.7
        banner = Adw.Banner(title="Tasten-Änderung — Daemon-Neustart nötig")
        banner.set_button_label("Neu starten")
        banner.connect("button-clicked", self._restart_for_keys)
        page.set_banner(banner)
        self._banners.append(banner)

    def _show_restart_banner(self) -> None:
        if not self._banners:
            # No banner support: restart right away (old behavior) instead
            # of leaving the new key silently inactive.
            self._restart_for_keys()
            return
        for banner in self._banners:
            banner.set_revealed(True)

    def _restart_for_keys(self, *_a) -> None:
        for banner in self._banners:
            banner.set_revealed(False)
        self.win._daemon_action(
            "--restart", "Daemon neu gestartet — neue Taste aktiv.", "Neustart fehlgeschlagen")

    def _refresh_profile_row(self) -> None:
        def work():
            import sys as _sys
            _sys.path.insert(0, str(PROJECT_ROOT / "dictation"))
            try:
                import speaker
                prof = speaker.load_profile()
                count = int(prof.get("count", 0))
            except Exception:
                count = 0
            sub = (f"Aus {count} Diktat(en) gelernt" if count
                   else "Noch nichts gelernt — diktiere ein paar Sätze.")
            GLib.idle_add(self.speaker_profile_row.set_subtitle, sub)
        threading.Thread(target=work, daemon=True).start()

    def _reset_voice_profile(self) -> None:
        def work():
            import sys as _sys
            _sys.path.insert(0, str(PROJECT_ROOT / "dictation"))
            try:
                import speaker
                speaker.reset_profile()
            except Exception:
                pass
            GLib.idle_add(self._refresh_profile_row)
            GLib.idle_add(self._toast, "Stimmprofil zurückgesetzt")
        threading.Thread(target=work, daemon=True).start()

    # Named-voice registry (plain JSON next to the voice profile — the GUI
    # can list/delete it without the venv, only diarization needs sherpa).
    # The path depends on the selected embedding model.
    @staticmethod
    def _named_voices_file():
        import sys as _sys
        _sys.path.insert(0, str(PROJECT_ROOT / "dictation"))
        import speaker
        return speaker.named_path()

    def _named_voices(self) -> dict:
        try:
            data = json.loads(self._named_voices_file().read_text(encoding="utf-8"))
            return data if isinstance(data, dict) else {}
        except Exception:
            return {}

    def _on_spk_model_changed(self, *_a) -> None:
        if self._updating:
            return
        key = self._cv(self.spk_model_row, SPK_MODEL_OPTIONS)
        if key == str(self.config.get("speaker_embed_model", "campplus")):
            return
        self._apply("speaker_embed_model", key)
        # profile + registry are per model — the rows now show that model's state
        self._refresh_profile_row()
        self._refresh_voices_row()
        if not bool(self.config.get("speaker_enabled")):
            return
        import sys as _sys
        _sys.path.insert(0, str(PROJECT_ROOT / "dictation"))
        import speaker
        if speaker.models_present():
            self._toast("Stimm-Modell gewechselt ✓")
            return
        self.spk_model_row.set_sensitive(False)
        self._toast("Lade Stimm-Modell …")

        def work():
            ok = speaker.download_models()
            GLib.idle_add(done, ok)

        def done(ok: bool) -> bool:
            self.spk_model_row.set_sensitive(True)
            self._toast("Stimm-Modell bereit ✓" if ok
                        else "Download fehlgeschlagen (Internet?).")
            return False
        threading.Thread(target=work, daemon=True).start()

    def _refresh_voices_row(self) -> None:
        names = sorted(self._named_voices())
        self.voices_row.set_subtitle(
            ", ".join(names) if names
            else "Noch keine — benenne Sprecher in einer Aufnahme.")

    def _open_named_voices(self) -> None:
        voices = self._named_voices()
        if not voices:
            self._toast("Noch keine bekannten Stimmen — benenne einen Sprecher "
                        "in einer Aufnahme.")
            return
        dlg = Adw.Dialog(title="Bekannte Stimmen", content_width=420)
        toolbar = Adw.ToolbarView()
        toolbar.add_top_bar(Adw.HeaderBar())
        group = Adw.PreferencesGroup(
            description="Diese Stimmen werden in neuen Aufnahmen automatisch "
                        "erkannt und mit Namen beschriftet.",
            margin_top=6, margin_bottom=18, margin_start=18, margin_end=18)
        for name in sorted(voices):
            count = int((voices.get(name) or {}).get("count", 1))
            row = Adw.ActionRow(title=name,
                                subtitle=f"aus {count} Aufnahme(n) gelernt")
            row.add_prefix(Gtk.Image(icon_name="avatar-default-symbolic"))
            remove = Gtk.Button(icon_name="user-trash-symbolic",
                                valign=Gtk.Align.CENTER)
            remove.add_css_class("flat")
            remove.set_tooltip_text("Stimme vergessen")
            remove.connect("clicked",
                           lambda _b, n=name, r=row, g=group:
                           (g.remove(r), self._delete_named_voice(n)))
            row.add_suffix(remove)
            group.add(row)
        toolbar.set_content(group)
        dlg.set_child(toolbar)
        dlg.present(self.win)

    def _delete_named_voice(self, name: str) -> None:
        data = self._named_voices()
        if data.pop(name, None) is not None:
            atomic_write(self._named_voices_file(), json.dumps(data))
        self._refresh_voices_row()
        self._toast(f"Stimme „{name}“ vergessen")

    def _on_speaker_toggled(self, *_a) -> None:
        active = bool(self.speaker_row.get_active())
        if not active:
            self._apply("speaker_enabled", False)
            return
        # Ensure the models exist before enabling; download once if needed.
        import sys as _sys
        _sys.path.insert(0, str(PROJECT_ROOT / "dictation"))
        try:
            import speaker
        except Exception:
            self._toast("sherpa-onnx fehlt — bitte im venv installieren.")
            self.speaker_row.set_active(False)
            return
        if speaker.models_present():
            self._apply("speaker_enabled", True)
            return
        self.speaker_row.set_sensitive(False)
        self._toast("Lade Sprecher-Modelle …")

        def work():
            ok = speaker.download_models()
            GLib.idle_add(done, ok)

        def done(ok: bool) -> bool:
            self.speaker_row.set_sensitive(True)
            if ok:
                self._apply("speaker_enabled", True)
                self._toast("Sprechererkennung aktiv ✓")
            else:
                self.speaker_row.set_active(False)
                self._toast("Modell-Download fehlgeschlagen (Internet?).")
            return False
        threading.Thread(target=work, daemon=True).start()

    def _on_per_app_toggled(self, *_a) -> None:
        active = bool(self.per_app_row.get_active())
        # Seed a sensible default table on first enable.
        cfg = load_config()
        if active and not (cfg.get("per_app_modes") or {}):
            cfg["per_app_modes"] = dict(DEFAULT_PER_APP_MODES)
            save_config(cfg)
        self._apply("per_app_enabled", active)
        if active:
            def check():
                from common import focused_window_class
                if focused_window_class() is None:
                    GLib.idle_add(self._toast,
                                  "Hinweis: GNOME-Erweiterung „Focused Window D-Bus“ nicht gefunden.")
            threading.Thread(target=check, daemon=True).start()

    def _open_per_app_editor(self) -> None:
        page = Adw.PreferencesPage()
        group = Adw.PreferencesGroup(
            title="App → Modus",
            description="Ein Eintrag pro Zeile: teil-des-App-Namens = modus "
                        "(standard, email, chat, raw). Groß/klein egal.")
        page.add(group)
        mapping = load_config().get("per_app_modes") or {}
        text = "\n".join(f"{k} = {v}" for k, v in mapping.items())
        scroller = Gtk.ScrolledWindow(min_content_height=220, margin_top=8,
                                      margin_bottom=8, margin_start=8, margin_end=8)
        scroller.add_css_class("card")
        view = Gtk.TextView(wrap_mode=Gtk.WrapMode.WORD_CHAR, top_margin=8,
                            bottom_margin=8, left_margin=8, right_margin=8)
        view.get_buffer().set_text(text)
        scroller.set_child(view)
        group.add(scroller)

        def save_and_pop(*_a):
            buf = view.get_buffer()
            raw = buf.get_text(buf.get_start_iter(), buf.get_end_iter(), False)
            result = {}
            for line in raw.splitlines():
                if "=" not in line:
                    continue
                k, _, v = line.partition("=")
                k, v = k.strip(), v.strip().lower()
                if k and v in DICTATION_MODES:
                    result[k] = v
            cfg = load_config()
            cfg["per_app_modes"] = result
            save_config(cfg)
            self._schedule_reload()
            self.pop_subpage()

        save_btn = Adw.ButtonRow(title="Speichern")
        save_btn.add_css_class("suggested-action")
        save_btn.connect("activated", save_and_pop)
        group.add(save_btn)
        self.push_subpage(Adw.NavigationPage(title="App-Zuordnung", child=page))

    def _on_ollama_toggled(self, *_a) -> None:
        active = bool(self.ollama_row.get_active())
        self._apply("ollama_postprocess", active)
        if active:
            self._warn_if_model_missing_id(str(self.config.get("ollama_model", "")))

    def _warn_if_model_missing_id(self, model: str) -> None:
        def work():
            if model and self.win._ollama_model_installed(model) is False:
                GLib.idle_add(self._toast, f"Modell fehlt: ollama pull {model}")
        threading.Thread(target=work, daemon=True).start()

    def _toast(self, text: str) -> bool:
        self.add_toast(Adw.Toast.new(text))
        return False

    # ── Heimserver (Whisper Hub, dictation/hub.py) ────────────────────────

    def _build_hub_page(self, page: Adw.PreferencesPage) -> None:
        group = Adw.PreferencesGroup(
            title="Heimserver",
            description="Gemeinsame Bibliothek und Auftragswarteschlange auf deinem NAS. "
                        "Verbindungen bleiben im Heimnetz (WLAN oder eigenes VPN) und sind "
                        "über den Zertifikats-Fingerabdruck abgesichert.")
        page.add(group)

        self.hub_status_row = Adw.ActionRow(title="Status", subtitle="wird geprüft …")
        self.hub_status_row.add_prefix(Gtk.Image(icon_name="network-server-symbolic"))
        self.hub_sync_btn = Gtk.Button(icon_name="emblem-synchronizing-symbolic",
                                       valign=Gtk.Align.CENTER)
        self.hub_sync_btn.add_css_class("flat")
        self.hub_sync_btn.set_tooltip_text("Jetzt abgleichen")
        self.hub_sync_btn.connect("clicked", lambda *_: self._hub_sync_now())
        self.hub_status_row.add_suffix(self.hub_sync_btn)
        refresh = Gtk.Button(icon_name="view-refresh-symbolic", valign=Gtk.Align.CENTER)
        refresh.add_css_class("flat")
        refresh.set_tooltip_text("Status erneut prüfen")
        refresh.connect("clicked", lambda *_: self._refresh_hub_status())
        self.hub_status_row.add_suffix(refresh)
        group.add(self.hub_status_row)

        self.hub_pair_row = Adw.ButtonRow(title="Koppeln …")
        self.hub_pair_row.connect("activated", lambda *_: self._open_hub_pair())
        group.add(self.hub_pair_row)

        self.hub_sync_row = Adw.SwitchRow(
            title="Bibliothek mit dem Heimserver abgleichen",
            subtitle="Aufnahmen, Nachrichten, Aufgaben und Assistent auf allen Geräten gleich")
        self.hub_sync_row.set_active(bool(self.config.get("hub_sync", True)))
        self.hub_sync_row.connect(
            "notify::active",
            lambda *_: self._apply_hub({"hub_sync": bool(self.hub_sync_row.get_active())}))
        group.add(self.hub_sync_row)

        self.hub_worker_row = Adw.SwitchRow(
            title="Als Rechner für Transkriptionen helfen",
            subtitle="Übernimmt Aufträge vom Heimserver, solange dieser Laptop läuft – "
                     "der schnellste Rechner bekommt sie zuerst")
        self.hub_worker_row.set_active(bool(self.config.get("hub_worker", True)))
        self.hub_worker_row.connect(
            "notify::active",
            lambda *_: self._apply_hub({"hub_worker": bool(self.hub_worker_row.get_active())}))
        group.add(self.hub_worker_row)

        self.hub_unpair_row = Adw.ButtonRow(title="Entkoppeln")
        self.hub_unpair_row.add_css_class("destructive-action")
        self.hub_unpair_row.connect("activated", lambda *_: self._confirm_hub_unpair())
        group.add(self.hub_unpair_row)

        self._sync_hub_rows()
        self._refresh_hub_status()

    @staticmethod
    def _hub():
        import hub  # dictation/hub.py (stdlib only, import is cheap)
        return hub

    def _hub_paired(self) -> bool:
        return bool(self.config.get("hub_host") and self.config.get("hub_fingerprint"))

    def _sync_hub_rows(self) -> None:
        paired = self._hub_paired()
        self.hub_pair_row.set_title("Neu koppeln …" if paired else "Koppeln …")
        for row in (self.hub_sync_row, self.hub_worker_row, self.hub_unpair_row):
            row.set_visible(paired)
        self.hub_sync_btn.set_visible(paired and bool(self.config.get("hub_sync", True)))

    def _apply_hub(self, changes: dict) -> None:
        """Hub keys never touch the dictation daemon: save directly (no daemon
        reload) and let the background service pick them up."""
        cfg = load_config()
        if all(cfg.get(k) == v for k, v in changes.items()):
            return
        cfg.update(changes)
        save_config(cfg)
        self.config = cfg
        self.win.config = cfg
        self._sync_hub_rows()

        def work():
            try:
                self._hub().ensure_background(cfg)
            except Exception as exc:  # noqa: BLE001
                GLib.idle_add(self._toast, f"Heimserver-Dienst: {exc}")
        threading.Thread(target=work, daemon=True).start()
        if changes.get("hub_sync"):
            self._hub_sync_now(quiet=True)

    def _refresh_hub_status(self) -> None:
        cfg = dict(self.config)
        if not self._hub_paired():
            self.hub_status_row.set_subtitle("Nicht gekoppelt")
            return
        self.hub_status_row.set_subtitle("wird geprüft …")

        def work():
            st = self._hub().status(cfg)
            GLib.idle_add(self._show_hub_status, st)
        threading.Thread(target=work, daemon=True).start()

    def _show_hub_status(self, st: dict) -> bool:
        where = f"{st.get('host')}:{st.get('port')}"
        if st.get("ok"):
            workers = st.get("workers") or []
            names = ", ".join(str(w.get("name")) for w in workers)
            parts = [f"✓ Verbunden · {where}", f"Version {st.get('version', '?')}",
                     f"{len(workers)} Rechner online" + (f" ({names})" if names else "")]
            if st.get("last_sync"):
                parts.append("zuletzt abgeglichen " + str(st["last_sync"]).replace("T", " ")[:16])
            text = " · ".join(parts)
        elif st.get("pin_error"):
            text = "⚠ Zertifikat passt nicht zum gekoppelten Heimserver – Verbindung verweigert"
        else:
            text = f"Nicht erreichbar ({where}): {st.get('error', '')}"
        if not st.get("enabled", True):
            text = "Ausgeschaltet · " + text
        self.hub_status_row.set_subtitle(GLib.markup_escape_text(text))
        return False

    def _hub_sync_now(self, quiet: bool = False) -> None:
        cfg = dict(self.config)
        if not quiet:
            self._toast("Gleiche mit dem Heimserver ab …")

        def work():
            try:
                res = self._hub().sync_once(cfg, wait=30)
                err = ""
            except Exception as exc:  # noqa: BLE001
                res, err = {}, str(exc)
            GLib.idle_add(done, res, err)

        def done(res: dict, err: str) -> bool:
            if err:
                self._toast(f"Abgleich fehlgeschlagen: {err}")
            elif not quiet:
                moved = (res.get("downloaded", 0) + res.get("uploaded", 0)
                         + res.get("deleted_local", 0) + res.get("deleted_remote", 0))
                msg = "Abgleich läuft bereits" if res.get("skipped") == "busy" else \
                    f"Abgeglichen ✓ ({moved} Änderung{'en' if moved != 1 else ''})"
                if res.get("conflicts"):
                    msg += f" · {res['conflicts']} Konflikt(e) als .conflict-Kopie gesichert"
                self._toast(msg)
            try:
                self.win.recorder.refresh()   # show pulled recordings right away
            except Exception:  # noqa: BLE001
                pass
            self._refresh_hub_status()
            return False
        threading.Thread(target=work, daemon=True).start()

    def _open_hub_pair(self) -> None:
        cfg = self.config
        page = Adw.PreferencesPage()
        link_group = Adw.PreferencesGroup(
            title="Kopplungslink",
            description="Auf dem NAS ausführen: docker exec whisper-hub hub pair "
                        "\"Name des Laptops\" – den ausgegebenen whisperhub://-Link "
                        "hier einfügen (10 Minuten gültig).")
        page.add(link_group)
        link_row = Adw.EntryRow(title="whisperhub://pair?…")
        link_group.add(link_row)

        manual = Adw.PreferencesGroup(
            title="Oder von Hand",
            description="Adresse, Kopplungscode und Fingerabdruck aus derselben Ausgabe. "
                        "Nur Adressen im Heimnetz (192.168.x.x, 10.x.x.x, 172.16–31.x.x).")
        page.add(manual)
        host_row = Adw.EntryRow(title="Adresse (z. B. 192.168.178.22)")
        host_row.set_text(str(cfg.get("hub_host") or ""))
        port_row = Adw.EntryRow(title="Port")
        port_row.set_text(str(cfg.get("hub_port") or 8765))
        code_row = Adw.EntryRow(title="Kopplungscode (6 Ziffern)")
        fp_row = Adw.EntryRow(title="Fingerabdruck (SHA-256)")
        for row in (host_row, port_row, code_row, fp_row):
            manual.add(row)

        dev_group = Adw.PreferencesGroup()
        page.add(dev_group)
        name_row = Adw.EntryRow(title="Name dieses Geräts")
        name_row.set_text(str(cfg.get("hub_device_name") or socket.gethostname()))
        dev_group.add(name_row)
        btn = Adw.ButtonRow(title="Koppeln")
        btn.add_css_class("suggested-action")
        dev_group.add(btn)

        def on_pair(*_a):
            link = link_row.get_text().strip()
            host, code = host_row.get_text().strip(), code_row.get_text().strip()
            fp, name = fp_row.get_text().strip(), name_row.get_text().strip()
            try:
                port = int(port_row.get_text().strip() or 8765)
            except ValueError:
                self._toast("Port muss eine Zahl sein.")
                return
            if not link and not (host and code and fp):
                self._toast("Link einfügen oder Adresse, Code und Fingerabdruck angeben.")
                return
            btn.set_sensitive(False)
            btn.set_title("Kopple …")

            def work():
                hub = self._hub()
                try:
                    if link:
                        info = hub.parse_link(link)
                        res = hub.pair(info["host"], info["code"], info["fingerprint"],
                                       info["port"], name or info["name"])
                    else:
                        res = hub.pair(host, code, fp, port, name)
                    hub.ensure_background()
                    GLib.idle_add(done, res, "")
                except Exception as exc:  # noqa: BLE001
                    GLib.idle_add(done, {}, str(exc))

            def done(res: dict, err: str) -> bool:
                btn.set_sensitive(True)
                btn.set_title("Koppeln")
                if err:
                    self._toast(f"Koppeln fehlgeschlagen: {err}")
                    return False
                self.config = load_config()
                self.win.config = self.config
                self.hub_sync_row.set_active(bool(self.config.get("hub_sync", True)))
                self.hub_worker_row.set_active(bool(self.config.get("hub_worker", True)))
                self._sync_hub_rows()
                self.pop_subpage()
                where = "Schlüsselbund" if res.get("token_store") == "libsecret" else "Konfig-Ordner"
                self._toast(f"Mit dem Heimserver gekoppelt ✓ (Zugang im {where} gespeichert)")
                if self.config.get("hub_sync", True):
                    self._hub_sync_now(quiet=True)
                else:
                    self._refresh_hub_status()
                return False
            threading.Thread(target=work, daemon=True).start()

        btn.connect("activated", on_pair)
        self.push_subpage(Adw.NavigationPage(title="Mit dem Heimserver koppeln", child=page))

    def _confirm_hub_unpair(self) -> None:
        dlg = Adw.AlertDialog(
            heading="Vom Heimserver entkoppeln?",
            body="Dieser Laptop gleicht danach nicht mehr ab und übernimmt keine Aufträge. "
                 "Deine lokalen Aufnahmen bleiben erhalten. Den Zugang auf dem NAS "
                 "sperrst du mit: docker exec whisper-hub hub revoke \"Gerätename\"")
        dlg.add_response("cancel", "Abbrechen")
        dlg.add_response("unpair", "Entkoppeln")
        dlg.set_response_appearance("unpair", Adw.ResponseAppearance.DESTRUCTIVE)

        def on_resp(_d, resp):
            if resp != "unpair":
                return

            def work():
                hub = self._hub()
                hub.unpair()
                hub.ensure_background()
                GLib.idle_add(done)

            def done() -> bool:
                self.config = load_config()
                self.win.config = self.config
                self._sync_hub_rows()
                self._refresh_hub_status()
                self._toast("Vom Heimserver entkoppelt")
                return False
            threading.Thread(target=work, daemon=True).start()
        dlg.connect("response", on_resp)
        dlg.present(self.win)

    # ── UI helpers ────────────────────────────────────────────────────────

    _combo = staticmethod(combo_row)
    _cv = staticmethod(combo_value)

    def _load_devices_async(self) -> None:
        def apply(devices: list) -> bool:
            cur = str(load_config().get("record_device", "default"))
            if cur not in [v for v, _ in devices]:
                devices = devices + [(cur, cur)]
            self._updating = True
            try:
                self.device_options[:] = devices  # in place: the bind closure holds this list
                self.device_row.set_model(Gtk.StringList.new([lbl for _, lbl in devices]))
                self.device_row.set_selected(
                    next((i for i, (v, _) in enumerate(devices) if v == cur), 0))
            finally:
                self._updating = False
            return False

        def work():
            GLib.idle_add(apply, detect_alsa_capture_devices())
        threading.Thread(target=work, daemon=True).start()

    def _update_model_row_subtitle(self) -> None:
        model = str(self.config.get("model", "turbo"))
        meta = WHISPER_MODEL_META.get(model, {})
        dev = meta.get("device", "")
        size = meta.get("size", "")
        extra = " · ".join(p for p in (dev, size) if p)
        self.model_row.set_subtitle(
            f"{model_display_name(model)}{('  ·  ' + extra) if extra else ''}")

    def _open_model_picker(self) -> None:
        """Subpage with a card per Whisper model: name + quality/speed stars
        (real icons) + device + size + note + a checkmark on the current one."""
        page = Adw.PreferencesPage()
        current = str(self.config.get("model", "turbo"))
        gpu_group = Adw.PreferencesGroup(
            title="GPU-Modelle (OpenVINO)",
            description="Schnell auf der Intel-GPU — empfohlen.")
        cpu_group = Adw.PreferencesGroup(
            title="CPU-Modelle",
            description="Laufen ohne GPU über faster-whisper.")
        page.add(gpu_group)
        page.add(cpu_group)
        for model_id, _lbl in MODEL_OPTIONS:
            meta = WHISPER_MODEL_META.get(model_id, {})
            row = Adw.ActionRow(title=model_display_name(model_id),
                                subtitle=meta.get("note", ""), activatable=True)
            metrics = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=2,
                              valign=Gtk.Align.CENTER, margin_end=6)
            q = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
            ql = Gtk.Label(label="Qualität", xalign=1)
            ql.add_css_class("dimmed")
            ql.add_css_class("metric-caption")
            ql.set_size_request(58, -1)
            q.append(ql)
            q.append(star_box(int(meta.get("quality", 0))))
            metrics.append(q)
            s = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
            sl = Gtk.Label(label="Tempo", xalign=1)
            sl.add_css_class("dimmed")
            sl.add_css_class("metric-caption")
            sl.set_size_request(58, -1)
            s.append(sl)
            s.append(star_box(int(meta.get("speed", 0))))
            metrics.append(s)
            row.add_suffix(metrics)
            size_lbl = Gtk.Label(label=meta.get("size", ""), valign=Gtk.Align.CENTER)
            size_lbl.add_css_class("dimmed")
            size_lbl.add_css_class("numeric")
            row.add_suffix(size_lbl)
            check = Gtk.Image(icon_name="object-select-symbolic", valign=Gtk.Align.CENTER)
            check.set_visible(model_id == current)
            row.add_suffix(check)
            row.connect("activated", lambda _r, m=model_id: self._pick_model(m))
            (gpu_group if meta.get("device") == "GPU" else cpu_group).add(row)
        subpage = Adw.NavigationPage(title="Modell wählen", child=page)
        self.push_subpage(subpage)

    def _pick_model(self, model_id: str) -> None:
        self._apply("model", model_id)
        self._update_model_row_subtitle()
        try:
            self.pop_subpage()
        except Exception:
            pass

    def refresh_status(self) -> None:
        def work():
            running = daemon_running()
            GLib.idle_add(self.status_row.set_subtitle, "läuft" if running else "gestoppt")
        threading.Thread(target=work, daemon=True).start()

    def _build_ollama_model_rows(self, installed: set | None = None) -> None:
        """Populate the Ollama expander with one radio row per model."""
        current = str(self.config.get("ollama_model", "qwen2.5:7b"))
        for row in getattr(self, "_ollama_rows", []):
            self.ollama_expander.remove(row)
        self._ollama_rows = []
        self._ollama_radio_group = None
        options = list(LLM_MODEL_META.items())
        if current not in dict(options):
            options.append((current, {"quality": 0, "note": "eigenes"}))
        for model_id, meta in options:
            row = Adw.ActionRow(title=model_id, subtitle=str(meta.get("note", "")),
                                activatable=True)
            radio = Gtk.CheckButton(valign=Gtk.Align.CENTER)
            if self._ollama_radio_group is None:
                self._ollama_radio_group = radio
            else:
                radio.set_group(self._ollama_radio_group)
            radio.set_active(model_id == current)
            radio.connect("toggled", lambda b, m=model_id:
                          self._on_ollama_pick(m) if b.get_active() else None)
            row.add_prefix(radio)
            row.set_activatable_widget(radio)
            if int(meta.get("quality", 0)):
                row.add_suffix(star_box(int(meta["quality"])))
            if installed is not None:
                badge = Gtk.Label(label="installiert" if model_id in installed else "nicht installiert",
                                  valign=Gtk.Align.CENTER)
                badge.add_css_class("dimmed")
                badge.add_css_class("metric-caption")
                if model_id in installed:
                    badge.add_css_class("success")
                row.add_suffix(badge)
            self.ollama_expander.add_row(row)
            self._ollama_rows.append(row)
        self.ollama_expander.set_subtitle(current)
        if installed is None:
            self._mark_installed_ollama_models()

    def _on_ollama_pick(self, model_id: str) -> None:
        self.ollama_expander.set_subtitle(model_id)
        self._apply("ollama_model", model_id)
        if bool(self.config.get("ollama_postprocess")):
            self._warn_if_model_missing_id(model_id)

    def _mark_installed_ollama_models(self) -> None:
        """Add installed/not-installed badges once `ollama list` answered."""
        def work():
            installed = self.win._installed_ollama_models()
            if installed:
                GLib.idle_add(self._build_ollama_model_rows, installed)
        threading.Thread(target=work, daemon=True).start()

    # ── Key capture (press a key to set it) ───────────────────────────────

    def _make_capture_row(self, combo_attr: str, opts_attr: str) -> Adw.ActionRow:
        row = Adw.ActionRow(title="… oder Taste drücken zum Festlegen")
        btn = Gtk.Button(valign=Gtk.Align.CENTER)
        btn.set_child(Adw.ButtonContent(icon_name="input-keyboard-symbolic",
                                        label="Taste erfassen"))
        btn.add_css_class("flat")
        btn.connect("clicked", lambda *_: self._start_capture(combo_attr, opts_attr, btn))
        row.add_suffix(btn)
        row.set_activatable_widget(btn)
        return row

    def _start_capture(self, combo_attr: str, opts_attr: str, btn: Gtk.Button) -> None:
        if self._capturing is not None:
            return
        self._capturing = (combo_attr, opts_attr, btn)
        btn.set_child(Adw.ButtonContent(icon_name="input-keyboard-symbolic",
                                        label="Taste drücken … (Esc bricht ab)"))
        ctrl = Gtk.EventControllerKey()
        ctrl.set_propagation_phase(Gtk.PropagationPhase.CAPTURE)
        ctrl.connect("key-pressed", self._on_capture_key)
        self.add_controller(ctrl)
        self._capture_ctrl = ctrl

    def _on_capture_key(self, _ctrl, keyval, keycode, _state) -> bool:
        if self._capturing is None:
            return False
        combo_attr, opts_attr, btn = self._capturing
        if keyval == Gdk.KEY_Escape:
            self._end_capture(btn)
            return True
        evdev = keycode - 8  # GTK/X hardware keycode -> evdev code
        name = Gdk.keyval_name(keyval) or f"Taste{evdev}"
        value = f"code:{evdev}:{name}"
        combo = getattr(self, combo_attr)
        opts = getattr(self, opts_attr)
        vals = [v for v, _ in opts]
        if value not in vals:
            opts.append((value, key_label(value)))
            combo.get_model().append(key_label(value))
            vals.append(value)
        # set_selected fires the bound handler -> the key is applied instantly
        # and the restart banner appears.
        combo.set_selected(vals.index(value))
        self._end_capture(btn)
        self._toast(f"Taste erfasst: {key_label(value)}")
        return True

    def _end_capture(self, btn: Gtk.Button) -> None:
        btn.set_child(Adw.ButtonContent(icon_name="input-keyboard-symbolic",
                                        label="Taste erfassen"))
        if self._capture_ctrl is not None:
            self.remove_controller(self._capture_ctrl)
            self._capture_ctrl = None
        self._capturing = None


class SettingsWindow(Adw.ApplicationWindow):
    def __init__(self, app: Adw.Application):
        super().__init__(application=app, title="Whisper Dictation")
        install_app_css()
        self.config = load_config()
        # Restore the last window geometry (stored in the config on close).
        self.set_default_size(int(self.config.get("window_width", 940)),
                              int(self.config.get("window_height", 720)))
        if self.config.get("window_maximized"):
            self.maximize()
        self.set_size_request(360, 480)
        self._prefs_dialog: PrefsDialog | None = None

        self.toasts = Adw.ToastOverlay()
        self.set_content(self.toasts)

        # Layout: a sidebar (areas, folders, record button) next to the
        # content. Narrow windows collapse it into one column (HIG pattern).
        # OverlaySplitView: the sidebar can be folded away (button or F9);
        # narrow windows show it as an overlay.
        self._overlay_split = hasattr(Adw, "OverlaySplitView")
        self.split = Adw.OverlaySplitView() if self._overlay_split else Adw.NavigationSplitView()
        self.split.set_min_sidebar_width(230)
        self.split.set_max_sidebar_width(280)
        self.toasts.set_child(self.split)

        # ── content ───────────────────────────────────────────────────────
        toolbar = Adw.ToolbarView()
        toolbar.add_css_class("paper")
        header = Adw.HeaderBar()
        header.add_css_class("flat")
        header.set_title_widget(Gtk.Box())  # the page itself carries the title
        toolbar.add_top_bar(header)
        # shown only while the sidebar is folded away: unfold + record
        self._show_side_btn = Gtk.Button(icon_name="sidebar-show-symbolic")
        self._show_side_btn.add_css_class("flat")
        self._show_side_btn.set_tooltip_text("Seitenleiste einblenden (F9)")
        self._show_side_btn.connect("clicked", lambda *_: self._set_sidebar(True))
        header.pack_start(self._show_side_btn)
        self._head_rec_btn = Gtk.Button(icon_name="media-record-symbolic")
        self._head_rec_btn.add_css_class("flat")
        self._head_rec_btn.add_css_class("head-record")
        self._head_rec_btn.set_tooltip_text("Neue Aufnahme")
        self._head_rec_btn.connect("clicked", lambda *_: self._on_side_record())
        header.pack_start(self._head_rec_btn)
        self.stack = Adw.ViewStack()
        if hasattr(self.stack, "set_enable_transitions"):
            self.stack.set_enable_transitions(True)  # subtle crossfade between views
        toolbar.set_content(self.stack)
        if self._overlay_split:
            # (title holder only: the OverlaySplitView takes the toolbar itself)
            self._content_page = Adw.NavigationPage(title="Diktieren")
            self.split.set_content(toolbar)
        else:
            self._content_page = Adw.NavigationPage(title="Diktieren", child=toolbar)
            self.split.set_content(self._content_page)

        # ── sidebar ───────────────────────────────────────────────────────
        side_tb = Adw.ToolbarView()
        side_head = Adw.HeaderBar()
        side_head.add_css_class("flat")
        side_head.set_title_widget(Adw.WindowTitle(title="Whisper Dictation"))
        if self._overlay_split:
            hide_side = Gtk.Button(icon_name="sidebar-show-symbolic")
            hide_side.add_css_class("flat")
            hide_side.set_tooltip_text("Seitenleiste ausblenden (F9)")
            hide_side.connect("clicked", lambda *_: self._set_sidebar(False))
            side_head.pack_start(hide_side)
        side_tb.add_top_bar(side_head)
        side_scroll = Gtk.ScrolledWindow(vexpand=True)
        side_scroll.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        self._nav = Gtk.ListBox(selection_mode=Gtk.SelectionMode.SINGLE)
        self._nav.add_css_class("navigation-sidebar")
        self._nav.connect("row-activated", self._on_nav_activated)
        side_scroll.set_child(self._nav)
        side_tb.set_content(side_scroll)
        self._folders: list[str] = []
        self._folder_items: list = []
        self._expanded: set[str] = set(self.config.get("sidebar_expanded", []))
        self._nav_syncing = False

        bottom = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6,
                         margin_top=8, margin_bottom=12, margin_start=12, margin_end=12)
        self._side_rec_btn = Gtk.Button()
        self._side_rec_btn.add_css_class("record-pill")
        self._side_rec_content = Adw.ButtonContent(icon_name="media-record-symbolic",
                                                   label="Neue Aufnahme")
        self._side_rec_btn.set_child(self._side_rec_content)
        self._side_rec_btn.set_tooltip_text("Lange Aufnahme starten: Call, Vorlesung, Meeting")
        self._side_rec_btn.connect("clicked", self._on_side_record)
        bottom.append(self._side_rec_btn)
        self._source_values = ["both", "system", "mic"]
        self._source_drop = Gtk.DropDown.new_from_strings(
            ["Mikrofon + Systemton", "Nur Systemton", "Nur Mikrofon"])
        self._source_drop.add_css_class("flat")
        self._source_drop.set_halign(Gtk.Align.CENTER)
        cur_src = str(self.config.get("recorder_source", "both"))
        self._source_drop.set_selected(
            self._source_values.index(cur_src) if cur_src in self._source_values else 0)
        self._source_drop.connect("notify::selected", self._on_side_source)
        bottom.append(self._source_drop)
        side_tb.add_bottom_bar(bottom)
        if self._overlay_split:
            self.split.set_sidebar(side_tb)
            self.split.set_show_sidebar(bool(self.config.get("sidebar_visible", True)))
            self.split.connect("notify::show-sidebar", lambda *_: self._sync_sidebar_buttons())
            self.split.connect("notify::collapsed", lambda *_: self._sync_sidebar_buttons())
        else:
            self.split.set_sidebar(Adw.NavigationPage(title="Whisper Dictation", child=side_tb))

        try:
            bp = Adw.Breakpoint.new(Adw.BreakpointCondition.parse("max-width: 640sp"))
            bp.add_setter(self.split, "collapsed", True)
            self.add_breakpoint(bp)
        except Exception:
            pass
        self._sync_sidebar_buttons()

        menu = Gio.Menu()
        section = Gio.Menu()
        section.append("Einstellungen", "win.prefs")
        section.append("Tastenkürzel", "win.shortcuts")
        menu.append_section(None, section)
        section = Gio.Menu()
        section.append("Daemon neu starten", "win.restart")
        section.append("Daemon stoppen", "win.stop")
        section.append("Diagnose", "win.diagnose")
        section.append("Log öffnen", "win.log")
        menu.append_section(None, section)
        section = Gio.Menu()
        section.append("Über Whisper Dictation", "win.about")
        menu.append_section(None, section)
        menu_button = Gtk.MenuButton(icon_name="open-menu-symbolic", menu_model=menu)
        menu_button.set_tooltip_text("Hauptmenü")
        side_head.pack_end(menu_button)

        # Recording actions live in the content header; they appear only
        # while the Aufnahmen view is active (_on_view_changed).
        self._rec_actions = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL,
                                    spacing=0, visible=False)
        rec_import = Gtk.Button(icon_name="document-open-symbolic")
        rec_import.add_css_class("flat")
        rec_import.set_tooltip_text("Audio/Video importieren und transkribieren "
                                    "— oder Datei einfach aufs Fenster ziehen")
        rec_import.connect("clicked", lambda *_: self.recorder._open_import_dialog())
        self._rec_actions.append(rec_import)
        bulk = Gio.Menu()
        bulk.append("Alle einordnen (Art, Titel, Ordner)", "win.organize-all")
        bulk.append("Sprecher in allen Aufnahmen neu erkennen", "win.rediarize-all")
        rec_sort = Gtk.MenuButton(icon_name="starred-symbolic", menu_model=bulk)
        rec_sort.add_css_class("flat")
        rec_sort.set_tooltip_text("Für alle Aufnahmen: einordnen oder Sprecher neu erkennen")
        self._rec_actions.append(rec_sort)
        rec_opts = Gtk.Button(icon_name="emblem-system-symbolic")
        rec_opts.add_css_class("flat")
        rec_opts.set_tooltip_text("Aufnahme-Optionen — Geräte, Modell, Automatik")
        rec_opts.connect("clicked", lambda *_: self.recorder._open_recorder_options())
        self._rec_actions.append(rec_opts)
        header.pack_end(self._rec_actions)
        for name, handler in (
            ("prefs", self._on_prefs), ("shortcuts", self._on_shortcuts),
            ("restart", self._on_restart), ("stop", self._on_stop),
            ("log", self._on_log), ("diagnose", self._on_diagnose),
            ("about", self._on_about), ("search", self._on_search),
            ("record", self._on_record_accel),
            ("toggle-sidebar", self._toggle_sidebar),
            ("organize-all", lambda *_: self.recorder.organize_all()),
            ("rediarize-all", lambda *_: self.recorder.rediarize_all()),
            ("view1", lambda *_: self._show_view("werkbank")),
            ("view2", lambda *_: self._show_view("rekorder")),
            ("view3", lambda *_: self._show_view("aufgaben")),
            ("view4", lambda *_: self._show_view("assistent")),
            ("view5", lambda *_: self._show_view("verlauf")),
        ):
            action = Gio.SimpleAction.new(name, None)
            action.connect("activate", handler)
            self.add_action(action)

        # ── Diktieren (Hauptansicht) ─────────────────────────────────────────
        self.workbench = WorkbenchView(toast_cb=self._toast)
        self.stack.add_titled_with_icon(
            self.workbench, "werkbank", "Diktieren", "audio-input-microphone-symbolic")

        # ── Aufnahmen (Langaufnahme: Vorlesungen / Calls) ────────────────────
        self.recorder = RecorderView(toast_cb=self._toast, folders_cb=self._on_folders)
        self.stack.add_titled_with_icon(
            self.recorder, "rekorder", "Aufnahmen", "media-record-symbolic")
        self.recorder.timer_label.connect(
            "notify::visible", lambda *_: self._sync_side_record())

        # ── Aufgaben (über alle Aufnahmen) ───────────────────────────────────
        self.tasks_view = TasksView(open_cb=self._open_recording,
                                    changed_cb=self._update_tasks_count,
                                    toast_cb=self._toast, undo_cb=self._toast_undo)
        self.recorder._undo_cb = self._toast_undo
        self.recorder._open_recording_cb = self._open_recording
        self.stack.add_titled_with_icon(
            self.tasks_view, "aufgaben", "Aufgaben", "checkbox-checked-symbolic")

        # ── Assistent (Gedächtnis über alles) ────────────────────────────────
        self.assistant_view = AssistantView(open_cb=self._open_recording,
                                            toast_cb=self._toast,
                                            changed_cb=self._update_tasks_count)
        self.stack.add_titled_with_icon(
            self.assistant_view, "assistent", "Assistent", "starred-symbolic")

        # ── Verlauf ──────────────────────────────────────────────────────────
        self._history_rows = []
        self.stack.add_titled_with_icon(
            self._build_history_page(), "verlauf", "Verlauf", "document-open-recent-symbolic")

        self._rebuild_sidebar()

        # Open on Diktieren.
        self.stack.set_visible_child_name("werkbank")
        self.stack.connect("notify::visible-child-name", self._on_view_changed)
        self._on_view_changed()
        # Stop meter/playback processes and persist the geometry on close.
        self.connect("close-request", self._on_close)
        # Keep the memory current: index new/changed material and let the AI
        # learn from sources it has not seen yet (background, low priority).
        if self.config.get("memory_enabled", True):
            def mem_sync():
                r = recorder_call("memory-sync", "--learn", timeout=3600)
                if "error" in r:
                    print(f"[gui] memory sync: {r['error']}", flush=True)
            GLib.timeout_add_seconds(
                8, lambda: (threading.Thread(target=mem_sync, daemon=True).start(), False)[1])
        # Whisper Hub: keep the background sync/worker service running while
        # paired (systemd user unit, or a detached process without one).
        if self.config.get("hub_enabled"):
            def hub_bg():
                try:
                    import hub
                    hub.ensure_background(load_config())
                except Exception as exc:  # noqa: BLE001
                    print(f"[gui] hub: {exc}", flush=True)
            threading.Thread(target=hub_bg, daemon=True).start()

    # ── Sidebar ─────────────────────────────────────────────────────────────

    VIEWS = (("werkbank", "Diktieren", "audio-input-microphone-symbolic"),
             ("rekorder", "Aufnahmen", "media-record-symbolic"),
             ("aufgaben", "Aufgaben", "checkbox-checked-symbolic"),
             ("assistent", "Assistent", "starred-symbolic"),
             ("verlauf", "Verlauf", "document-open-recent-symbolic"))

    def _side_row(self, icon: str, label: str, count: str = "", depth: int = 0,
                  expander: Gtk.Widget | None = None) -> Gtk.ListBoxRow:
        row = Gtk.ListBoxRow()
        box = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=10,
                      margin_start=depth * 18)
        if expander is not None:
            box.append(expander)
        box.append(Gtk.Image(icon_name=icon))
        lbl = Gtk.Label(label=label, xalign=0, hexpand=True,
                        ellipsize=Pango.EllipsizeMode.END)
        box.append(lbl)
        if count:
            c = Gtk.Label(label=count)
            c.add_css_class("dimmed")
            c.add_css_class("numeric")
            box.append(c)
        row.set_child(box)
        return row

    def _rebuild_sidebar(self) -> None:
        keep = getattr(self._nav.get_selected_row(), "_target", None)
        self._nav_syncing = True
        child = self._nav.get_first_child()
        while child is not None:
            nxt = child.get_next_sibling()
            self._nav.remove(child)
            child = nxt
        total = len(self._folder_items)
        n_tasks = open_task_count()
        for name, label, icon in self.VIEWS:
            count = str(total) if name == "rekorder" and total else ""
            if name == "aufgaben" and n_tasks:
                count = str(n_tasks)
            row = self._side_row(icon, label, count)
            row._target = ("view", name)
            if name == "aufgaben":
                self._tasks_row = row
            self._nav.append(row)

        head = Gtk.ListBoxRow(selectable=False, activatable=False)
        hbox = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, margin_top=14)
        hl = Gtk.Label(label="Ordner", xalign=0, hexpand=True)
        hl.add_css_class("caption-heading")
        hl.add_css_class("dimmed")
        hbox.append(hl)
        add = Gtk.Button(icon_name="list-add-symbolic", valign=Gtk.Align.CENTER)
        add.add_css_class("flat")
        add.add_css_class("circular")
        add.set_tooltip_text("Neuer Ordner")
        add.connect("clicked", lambda *_: self._new_folder_dialog())
        hbox.append(add)
        head.set_child(hbox)
        self._nav.append(head)

        folders = sorted(self._folders, key=str.casefold)
        if not folders:
            hint = Gtk.ListBoxRow(selectable=False, activatable=False)
            hl = Gtk.Label(label="Noch keine Ordner. Mit + anlegen.", xalign=0, wrap=True)
            hl.add_css_class("dimmed")
            hl.add_css_class("caption")
            hint.set_child(hl)
            self._nav.append(hint)
        for path in folders:
            parts = path.split("/")
            parents = ["/".join(parts[:i]) for i in range(1, len(parts))]
            if any(p not in self._expanded for p in parents):
                continue  # inside a collapsed folder
            has_kids = any(f.startswith(path + "/") for f in folders)
            if has_kids:
                exp = Gtk.Button(icon_name="pan-down-symbolic" if path in self._expanded
                                 else "pan-end-symbolic", valign=Gtk.Align.CENTER)
                exp.add_css_class("flat")
                exp.add_css_class("circular")
                exp.add_css_class("folder-expander")
                exp.connect("clicked", lambda _b, pth=path: self._toggle_expand(pth))
            else:
                exp = Gtk.Box()
                exp.set_size_request(24, -1)
            n = sum(1 for i in self._folder_items
                    if (i.get("folder") or "") == path
                    or (i.get("folder") or "").startswith(path + "/"))
            row = self._side_row("folder-symbolic", parts[-1], str(n) if n else "",
                                 depth=len(parts) - 1, expander=exp)
            row._target = ("folder", path)
            self._nav.append(row)
        self._select_target(keep or ("view", self.stack.get_visible_child_name()
                                     if hasattr(self, "workbench") else "werkbank"))
        self._nav_syncing = False

    def _select_target(self, target) -> None:
        row = self._nav.get_first_child()
        while row is not None:
            if getattr(row, "_target", None) == target:
                self._nav.select_row(row)
                return
            row = row.get_next_sibling()

    def _toggle_expand(self, path: str) -> None:
        if path in self._expanded:
            self._expanded.discard(path)
        else:
            self._expanded.add(path)
        try:
            cfg = load_config()
            cfg["sidebar_expanded"] = sorted(self._expanded)
            save_config(cfg)
        except Exception:
            pass
        self._rebuild_sidebar()

    def _update_tasks_count(self) -> None:
        """Refresh only the open-task number next to 'Aufgaben'."""
        row = getattr(self, "_tasks_row", None)
        if row is None:
            return
        box = row.get_child()
        last = box.get_last_child() if box is not None else None
        n = open_task_count()
        if isinstance(last, Gtk.Label) and "numeric" in last.get_css_classes():
            last.set_label(str(n) if n else "")
        elif n and box is not None:
            c = Gtk.Label(label=str(n))
            c.add_css_class("dimmed")
            c.add_css_class("numeric")
            box.append(c)

    def _open_recording(self, base: str, seconds=None) -> None:
        """Open a recording (from Aufgaben/Assistent), optionally playing
        from a point in time."""
        self._show_view("rekorder")

        def go():
            rec = self.recorder
            if rec._detail_base is not None and rec._detail_base != base:
                rec.nav.pop()
            if rec._detail_base != base:
                rec._open_detail(base)
            if seconds is not None:
                GLib.timeout_add(500, lambda: (rec._play_from(float(seconds)), False)[1])
            return False
        GLib.idle_add(go)

    def _on_folders(self, folders: list, items: list) -> None:
        self._folders = list(folders)
        self._folder_items = list(items)
        self._rebuild_sidebar()

    def _show_view(self, name: str) -> None:
        if name == "rekorder":
            self.recorder.set_folder_filter(None)
        self.stack.set_visible_child_name(name)
        self._select_target(("view", name))

    def _on_nav_activated(self, _box, row) -> None:
        if self._nav_syncing:
            return
        kind, value = getattr(row, "_target", (None, None))
        if kind == "view":
            if value == "rekorder":
                self.recorder.set_folder_filter(None)
            self.stack.set_visible_child_name(value)
        elif kind == "folder":
            self.recorder.set_folder_filter(value)
            self.stack.set_visible_child_name("rekorder")
        if not self._overlay_split:
            self.split.set_show_content(True)
        elif self.split.get_collapsed():
            self.split.set_show_sidebar(False)

    def _set_sidebar(self, show: bool) -> None:
        if not self._overlay_split:
            return
        self.split.set_show_sidebar(show)
        if not self.split.get_collapsed():  # remember the user's choice
            cfg = load_config()
            cfg["sidebar_visible"] = bool(show)
            save_config(cfg)

    def _toggle_sidebar(self, *_a) -> None:
        if self._overlay_split:
            self._set_sidebar(not self.split.get_show_sidebar())

    def _sync_sidebar_buttons(self) -> None:
        hidden = self._overlay_split and not self.split.get_show_sidebar()
        if not self._overlay_split:
            hidden = False
        self._show_side_btn.set_visible(bool(hidden))
        self._head_rec_btn.set_visible(bool(hidden))

    def _new_folder_dialog(self, parent: str | None = None) -> None:
        sel = getattr(self._nav.get_selected_row(), "_target", None)
        if parent is None and sel and sel[0] == "folder":
            parent = sel[1]
        dlg = Adw.AlertDialog(heading="Neuer Ordner",
                              body="Ordner können ineinander liegen, z. B. Uni › Verteilte Systeme.")
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10)
        entry = Gtk.Entry(placeholder_text="Name, z. B. Fuhrmann", activates_default=True)
        box.append(entry)
        choices = ["Ganz oben"] + sorted(self._folders, key=str.casefold)
        drop = Gtk.DropDown.new_from_strings(
            [c if i == 0 else "In: " + c.replace("/", " › ") for i, c in enumerate(choices)])
        if parent in choices:
            drop.set_selected(choices.index(parent))
        box.append(drop)
        dlg.set_extra_child(box)
        dlg.add_response("cancel", "Abbrechen")
        dlg.add_response("ok", "Anlegen")
        dlg.set_response_appearance("ok", Adw.ResponseAppearance.SUGGESTED)
        dlg.set_default_response("ok")

        def on_resp(_d, resp):
            if resp != "ok":
                return
            name = entry.get_text().replace("/", " ").strip()
            if not name:
                return
            base = choices[drop.get_selected()] if drop.get_selected() > 0 else ""
            path = f"{base}/{name}" if base else name
            cfg = load_config()
            folders = [str(f) for f in cfg.get("recorder_folders", [])]
            if path not in folders:
                folders.append(path)
            cfg["recorder_folders"] = folders
            save_config(cfg)
            if base:
                self._expanded.add(base)
            self._folders = sorted(set(self._folders) | {path})
            self._rebuild_sidebar()
            self._select_target(("folder", path))
            self.recorder.set_folder_filter(path)
            self.stack.set_visible_child_name("rekorder")
            self._toast(f"Ordner „{name}“ angelegt")
        dlg.connect("response", on_resp)
        dlg.present(self)

    def _on_side_record(self, *_a) -> None:
        self._show_view("rekorder")
        self.recorder._toggle_record()

    def _sync_side_record(self) -> None:
        live = self.recorder.timer_label.get_visible()
        self._side_rec_content.set_label("Aufnahme beenden" if live else "Neue Aufnahme")
        self._side_rec_content.set_icon_name(
            "media-playback-stop-symbolic" if live else "media-record-symbolic")
        if live:
            self._side_rec_btn.add_css_class("record-live")
        else:
            self._side_rec_btn.remove_css_class("record-live")
        self._source_drop.set_sensitive(not live)
        self._head_rec_btn.set_icon_name(
            "media-playback-stop-symbolic" if live else "media-record-symbolic")
        self._head_rec_btn.set_tooltip_text("Aufnahme beenden" if live else "Neue Aufnahme")

    def _on_side_source(self, drop, _p) -> None:
        value = self._source_values[drop.get_selected()]
        try:
            cfg = load_config()
            cfg["recorder_source"] = value
            save_config(cfg)
        except Exception:
            pass
        rec = getattr(self, "recorder", None)
        if rec is not None and getattr(rec, "_source_toggle", None) is not None:
            rec._source_toggle.set_active_name(value)

    def _on_close(self, *_a) -> bool:
        self.recorder.on_hidden()
        if self._prefs_dialog is not None:
            # Debounced edits + scheduled reloads would die with the main loop.
            self._prefs_dialog.flush_now()
        try:
            cfg = load_config()
            cfg["window_width"] = self.get_width()
            cfg["window_height"] = self.get_height()
            cfg["window_maximized"] = bool(self.is_maximized())
            save_config(cfg)
        except Exception:
            pass
        return False

    def _on_prefs(self, *_a) -> None:
        if self._prefs_dialog is None:
            self._prefs_dialog = PrefsDialog(self)
            self._prefs_dialog.connect("closed", self._on_prefs_closed)
        self._prefs_dialog.present(self)

    def _on_prefs_closed(self, *_a) -> None:
        self._prefs_dialog = None

    def _on_shortcuts(self, *_a) -> None:
        entries = (
            ("<primary>comma", "Einstellungen öffnen"),
            ("<primary>r", "Aufnahme starten/stoppen (Werkbank)"),
            ("<primary>f", "Verlauf durchsuchen"),
            ("<primary>1", "Werkbank"),
            ("<primary>2", "Rekorder"),
            ("<primary>3", "Verlauf"),
            ("<primary>w", "Fenster schließen"),
            ("<primary>q", "Beenden"),
        )
        try:
            dlg = Adw.ShortcutsDialog()
            sec = Adw.ShortcutsSection(title="Allgemein")
            for accel, title in entries:
                sec.add(Adw.ShortcutsItem.new(title, accel))
            dlg.add(sec)
            dlg.present(self)
        except (AttributeError, TypeError):
            # libadwaita < 1.8: plain list fallback
            body = "\n".join(
                f"{Gtk.accelerator_get_label(*Gtk.accelerator_parse(a)[1:])} — {t}"
                for a, t in entries
            )
            dlg = Adw.AlertDialog(heading="Tastenkürzel", body=body)
            dlg.add_response("ok", "OK")
            dlg.present(self)

    def _on_search(self, *_a) -> None:
        self._show_view("verlauf")
        self._history_search.grab_focus()

    def _on_record_accel(self, *_a) -> None:
        self.stack.set_visible_child_name("werkbank")
        self.workbench._toggle_record()

    def _on_view_changed(self, *_a) -> None:
        name = self.stack.get_visible_child_name()
        self._rec_actions.set_visible(name == "rekorder")
        titles = {v: label for v, label, _i in self.VIEWS}
        self._content_page.set_title(titles.get(name, "Whisper Dictation"))
        sel = getattr(self._nav.get_selected_row(), "_target", None)
        if not (name == "rekorder" and sel and sel[0] == "folder"):
            self._select_target(("view", name))
        if name == "verlauf":
            self._refresh_history()
        if name == "aufgaben":
            self.tasks_view.refresh()
        if name == "assistent":
            self.assistant_view.on_shown()
        self._update_tasks_count()
        if name == "rekorder":
            self.recorder.on_shown()
        else:
            self.recorder.on_hidden()  # stop live meters / playback when leaving

    # ── Verlauf (history) ───────────────────────────────────────────────────────

    def _build_history_page(self) -> Gtk.Box:
        # Same grid as the other views: one clamp holds header, search and
        # the day groups, so everything lines up on the same edges.
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        scroller = Gtk.ScrolledWindow(vexpand=True)
        clamp = Adw.Clamp(maximum_size=880, tightening_threshold=720,
                          margin_top=24, margin_bottom=32, margin_start=32, margin_end=32)
        scroller.set_child(clamp)
        inner = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=24)
        clamp.set_child(inner)

        clear = Gtk.Button(icon_name="user-trash-symbolic", valign=Gtk.Align.CENTER)
        clear.add_css_class("flat")
        clear.add_css_class("circular")
        clear.set_tooltip_text("Ganzen Verlauf löschen")
        clear.connect("clicked", self._clear_history)
        header, self._history_subtitle = page_header("Verlauf", "", end=clear)
        inner.append(header)
        self._history_search = Gtk.SearchEntry(
            placeholder_text="Verlauf durchsuchen …", hexpand=True)
        self._history_search.connect("search-changed", lambda *_: self._filter_history())
        inner.append(self._history_search)

        # Entries grouped by day (Heute/Gestern/…), rebuilt on refresh.
        self._history_page = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=24)
        self._history_groups: list = []
        inner.append(self._history_page)
        box.append(scroller)

        self._history_empty = Adw.StatusPage(
            icon_name="document-open-recent-symbolic",
            title="Noch keine Diktate",
            description="Diktiere irgendwo Text per Hotkey — er erscheint dann hier "
                        "zum Nachschlagen und Weiterbearbeiten.",
            vexpand=True,
        )
        self._history_empty.set_visible(False)
        inner.append(self._history_empty)
        return box

    def _refresh_history(self) -> None:
        for group in self._history_groups:
            self._history_page.remove(group)
        self._history_groups = []
        self._history_rows = []
        entries = read_history(100)
        has_entries = bool(entries)
        n = len(entries)
        self._history_subtitle.set_label(
            f"{n} Diktat{'e' if n != 1 else ''}, zum Nachschlagen und Weiterbearbeiten"
            if has_entries else "Alles, was du diktierst, landet hier.")
        self._history_page.set_visible(has_entries)
        self._history_search.set_visible(has_entries)
        self._history_empty.set_visible(not has_entries)
        if not has_entries:
            return
        import datetime as _dt
        # Merge runs of identical dictations into one row with an 'n ×' badge
        # — 'Vielen Dank.' three times in a row doesn't need three rows.
        merged: list[tuple[str, list]] = []
        for entry in reversed(entries):
            text = str(entry.get("text", "")).strip()
            if merged and merged[-1][0] == text:
                merged[-1][1].append(entry)
            else:
                merged.append((text, [entry]))
        current_bucket = None
        group = None
        for text, run in merged:
            entry = run[0]  # newest of the run carries time + raw text
            ts = entry.get("ts")
            try:
                when = _dt.datetime.fromtimestamp(float(ts))
                bucket = date_bucket(when.isoformat())
                stamp = (when.strftime("%H:%M") if bucket in ("Heute", "Gestern")
                         else when.strftime("%d.%m. %H:%M"))
            except (TypeError, ValueError, OSError):
                bucket, stamp = "Älter", ""
            if bucket != current_bucket:
                group = Adw.PreferencesGroup(title=bucket)
                self._history_page.append(group)
                self._history_groups.append(group)
                current_bucket = bucket
            # One calm line per dictation: ellipsized preview, time on the
            # right (messaging-app style); details live in the expansion.
            preview = " ".join(text.split())[:120] or "(leer)"
            row = Adw.ExpanderRow()
            row.set_title(GLib.markup_escape_text(preview))
            if hasattr(row, "set_title_lines"):
                row.set_title_lines(2)
            row._search_text = text.lower()
            row._group = group

            # Actions appear on hover/focus only — rows stay calm.
            copy = Gtk.Button(icon_name="edit-copy-symbolic", valign=Gtk.Align.CENTER)
            copy.add_css_class("flat")
            copy.add_css_class("row-actions")
            copy.set_tooltip_text("Kopieren")
            copy.connect("clicked", lambda _b, t=text: self._copy_text(t))
            row.add_suffix(copy)
            raw = str(entry.get("raw", "")).strip()
            if raw and raw != text:
                raw_btn = Gtk.Button(icon_name="edit-undo-symbolic", valign=Gtk.Align.CENTER)
                raw_btn.add_css_class("flat")
                raw_btn.add_css_class("row-actions")
                raw_btn.set_tooltip_text("Rohtext kopieren (vor KI-Bearbeitung)")
                raw_btn.connect("clicked", lambda _b, t=raw: self._copy_text(t))
                row.add_suffix(raw_btn)
            load = Gtk.Button(icon_name="document-edit-symbolic", valign=Gtk.Align.CENTER)
            load.add_css_class("flat")
            load.add_css_class("row-actions")
            load.set_tooltip_text("In der Werkbank weiterbearbeiten")
            load.connect("clicked", lambda _b, t=text: self._load_to_workbench(t))
            row.add_suffix(load)
            trash = Gtk.Button(icon_name="user-trash-symbolic", valign=Gtk.Align.CENTER)
            trash.add_css_class("flat")
            trash.add_css_class("row-actions")
            trash.set_tooltip_text("Eintrag löschen" if len(run) == 1
                                   else f"Alle {len(run)} Einträge löschen")
            trash.connect("clicked",
                          lambda _b, t=[e.get("ts") for e in run]:
                          self._delete_history_entry(t))
            row.add_suffix(trash)
            if len(run) > 1:
                badge = Gtk.Label(label=f"{len(run)} ×", valign=Gtk.Align.CENTER)
                badge.add_css_class("note-chip")
                badge.set_tooltip_text(f"{len(run)} identische Diktate zusammengefasst")
                row.add_suffix(badge)
            time_lbl = Gtk.Label(label=stamp, valign=Gtk.Align.CENTER)
            time_lbl.add_css_class("caption")
            time_lbl.add_css_class("numeric")
            time_lbl.add_css_class("dimmed")
            row.add_suffix(time_lbl)

            body = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=4,
                           margin_top=8, margin_bottom=10,
                           margin_start=14, margin_end=14)
            words = len(text.split())
            meta = Gtk.Label(label=f"{words} {'Wort' if words == 1 else 'Wörter'}",
                             xalign=0)
            meta.add_css_class("caption")
            meta.add_css_class("dimmed")
            body.append(meta)
            body.append(Gtk.Label(label=text, wrap=True, xalign=0,
                                  selectable=True))
            row.add_row(body)

            group.add(row)
            self._history_rows.append(row)
        self._filter_history()

    def _filter_history(self) -> None:
        needle = self._history_search.get_text().strip().lower()
        visible_groups = set()
        for row in self._history_rows:
            show = not needle or needle in getattr(row, "_search_text", "")
            row.set_visible(show)
            if show:
                visible_groups.add(getattr(row, "_group", None))
        for group in self._history_groups:  # day headers without hits vanish
            group.set_visible(group in visible_groups)

    def _delete_history_entry(self, ts) -> None:
        doomed = set(ts) if isinstance(ts, (list, tuple, set)) else {ts}
        try:
            lines = HISTORY_FILE.read_text(encoding="utf-8").splitlines()
            kept = []
            for line in lines:
                try:
                    if json.loads(line).get("ts") in doomed:
                        continue
                except Exception:
                    pass
                kept.append(line)
            rewrite_history(kept)  # flock + atomic, shared with the daemon
        except Exception:
            pass
        self._refresh_history()
        self._toast("Eintrag gelöscht")

    def _copy_text(self, text: str) -> None:
        ok = copy_to_clipboard(text)
        self._toast("In Zwischenablage kopiert ✓" if ok else "Kopieren fehlgeschlagen (wl-copy fehlt?)")

    def _load_to_workbench(self, text: str) -> None:
        self.workbench._set_text(text)
        self.stack.set_visible_child_name("werkbank")

    def _clear_history(self, *_a) -> None:
        dlg = Adw.AlertDialog(
            heading="Ganzen Verlauf löschen?",
            body="Alle gespeicherten Diktate werden entfernt. Das lässt sich "
                 "nicht rückgängig machen.")
        dlg.add_response("cancel", "Abbrechen")
        dlg.add_response("clear", "Alle löschen")
        dlg.set_response_appearance("clear", Adw.ResponseAppearance.DESTRUCTIVE)

        def on_resp(_d, resp):
            if resp != "clear":
                return
            try:
                rewrite_history([])
            except Exception:
                pass
            self._refresh_history()
            self._toast("Verlauf gelöscht")

        dlg.connect("response", on_resp)
        dlg.present(self)

    # ── Helpers ───────────────────────────────────────────────────────────────

    def _refresh_status(self) -> None:
        if self._prefs_dialog is not None:
            self._prefs_dialog.refresh_status()

    def _toast(self, text: str) -> None:
        self.toasts.add_toast(Adw.Toast.new(text))

    def _toast_undo(self, text: str, undo) -> None:
        """Toast with 'Rückgängig' (accidental ticks and deletes)."""
        toast = Adw.Toast.new(text)
        toast.set_button_label("Rückgängig")
        toast.set_timeout(6)
        toast.connect("button-clicked", lambda *_: undo())
        self.toasts.add_toast(toast)

    def _run_daemon(self, arg: str) -> tuple[int, str]:
        result = subprocess.run(
            [str(DAEMON_SCRIPT), arg], capture_output=True, text=True, check=False,
        )
        return result.returncode, (result.stdout + result.stderr).strip()

    def _daemon_action(self, arg: str, ok_msg: str, err_prefix: str) -> None:
        """Run a daemon control command off the main loop (restart = model
        reload = seconds); toast the outcome when done."""
        def work():
            code, output = self._run_daemon(arg)
            GLib.idle_add(done, code, output)

        def done(code: int, output: str) -> bool:
            self._toast(ok_msg if code == 0 else f"{err_prefix}: {output}")
            self._refresh_status()
            return False

        threading.Thread(target=work, daemon=True).start()

    @staticmethod
    def _ollama_list() -> tuple[bool, set]:
        """Return (server_up, set_of_installed_model_names)."""
        try:
            out = subprocess.run(["ollama", "list"], capture_output=True,
                                 text=True, timeout=3, check=False)
            if out.returncode != 0:
                return False, set()
            return True, {ln.split()[0] for ln in out.stdout.splitlines()[1:] if ln.split()}
        except Exception:
            return False, set()

    def _installed_ollama_models(self) -> set:
        return self._ollama_list()[1]

    def _ollama_model_installed(self, model: str) -> bool | None:
        up, installed = self._ollama_list()
        return (model in installed) if up else None

    # ── Actions ────────────────────────────────────────────────────────────────

    def _on_restart(self, *_a) -> None:
        self._daemon_action("--restart", "Daemon neu gestartet.", "Neustart fehlgeschlagen")

    def _on_stop(self, *_a) -> None:
        self._daemon_action("--stop", "Daemon gestoppt.", "Stop-Fehler")

    def _on_log(self, *_a) -> None:
        if LOG_FILE.exists():
            Gio.AppInfo.launch_default_for_uri(GLib.filename_to_uri(str(LOG_FILE), None), None)
        else:
            self._toast("Noch keine Logdatei vorhanden.")

    def _on_diagnose(self, *_a) -> None:
        model = str(load_config().get("ollama_model", ""))

        def show(running: bool, backend: str, device: str, up: bool, installed: set) -> bool:
            body = (
                f"Daemon: {'läuft' if running else 'gestoppt'}\n"
                f"Backend: {backend}\n"
                f"Gerät: {device}\n"
                f"Ollama-Server: {'läuft' if up else 'aus'}\n"
                f"Cleanup-Modell ({model}): "
                f"{'installiert' if model in installed else ('nicht installiert' if up else '?')}"
            )
            dlg = Adw.AlertDialog(heading="Diagnose", body=body)
            dlg.add_response("ok", "OK")
            dlg.present(self)
            return False

        def work():
            device = backend = "?"
            try:
                log = LOG_FILE.read_text(errors="ignore")
                dev = re.findall(r"using device=(\w+)", log)
                be = re.findall(r"backend=(\w+)", log)
                device = dev[-1] if dev else "?"
                backend = be[-1] if be else "?"
            except Exception:
                pass
            GLib.idle_add(show, daemon_running(), backend, device, *self._ollama_list())

        threading.Thread(target=work, daemon=True).start()

    def _on_about(self, *_a) -> None:
        about = Adw.AboutDialog(
            application_name="Whisper Dictation",
            application_icon="io.voelzke.WhisperDictation",
            version="1.0",
            developer_name="Sam Völzke",
            comments="Lokales Sprache-zu-Text-Diktat für GNOME/Wayland — "
                     "Whisper auf der Intel-GPU via OpenVINO.",
            license_type=Gtk.License.MIT_X11,
        )
        about.present(self)


class WhisperDictationApp(Adw.Application):
    def __init__(self):
        super().__init__(application_id="io.voelzke.WhisperDictation")
        quit_action = Gio.SimpleAction.new("quit", None)
        quit_action.connect("activate", lambda *_: self.quit())
        self.add_action(quit_action)
        for action, accels in {
            "app.quit": ["<primary>q"],
            "window.close": ["<primary>w"],
            "win.prefs": ["<primary>comma"],
            "win.search": ["<primary>f"],
            "win.record": ["<primary>r"],
            "win.toggle-sidebar": ["F9"],
            "win.view1": ["<primary>1"],
            "win.view2": ["<primary>2"],
            "win.view3": ["<primary>3"],
            "win.view4": ["<primary>4"],
            "win.view5": ["<primary>5"],
        }.items():
            self.set_accels_for_action(action, accels)

    def do_activate(self) -> None:
        window = self.props.active_window
        if window is None:
            window = SettingsWindow(self)
        window.present()


def main() -> int:
    app = WhisperDictationApp()
    return app.run([])


if __name__ == "__main__":
    raise SystemExit(main())
