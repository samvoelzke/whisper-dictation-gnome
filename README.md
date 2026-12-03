# Whisper Dictation

Local speech-to-text for the Linux desktop. Double-tap a key, speak, double-tap again: the transcribed text is pasted wherever your cursor is. No cloud, no subscription, everything runs locally via Whisper.

**Platform:** Linux, GNOME on Wayland (tested on Fedora). Full documentation in German: **[README-GNOME.md](README-GNOME.md)**.

> The macOS version is developed separately as a native Swift app and is no longer part of this repository.

---

## Quick start

```bash
sudo dnf install alsa-utils wl-clipboard ydotool libnotify python3 \
  python3-gobject gtk4 libadwaita libcanberra-gtk3 sound-theme-freedesktop
git clone https://github.com/samvoelzke/whisper-dictation-gnome
cd whisper-dictation-gnome
bash bin/install-whisper-dictation.sh
```

The installer creates a virtual environment (OpenVINO GenAI + faster-whisper), sets up `ydotool` (needs `sudo` once for a udev rule) and installs a `systemctl --user` service. Your user must be in the `input` group so the global hotkey can be read via evdev.

## How it works

1. Double-tap the configured key (default: **Right Ctrl**): recording starts
2. Speak
3. Double-tap again: Whisper transcribes locally and the text is pasted at the cursor

Alternatively use **push-to-talk** (`hotkey_mode`): hold the key to record, release to paste. `Esc` cancels a running recording.

| Task | Tool |
|---|---|
| Global hotkey | `evdev` |
| Transcription | `openvino-genai` (Intel GPU/NPU), `faster-whisper` (CPU) as fallback |
| Recording | `arecord` (ALSA/PipeWire) |
| Clipboard | `wl-copy` / `wl-paste` |
| Paste | `ydotool` |

## Daemon control

```bash
bin/whisper-dictation.sh --status
bin/whisper-dictation.sh --restart
bin/whisper-dictation.sh --stop
```

## Settings app (GTK4 / libadwaita)

```bash
bin/open-whisper-dictation-settings.sh
```

## Assistant and memory

The app keeps a local long-term memory (`~/.local/share/whisper-dictation/memory.db`)
over recordings, notes, tasks, pasted mails and earlier AI conversations:

- **Hybrid search**: SQLite FTS5 (BM25) plus semantic vectors (Ollama `bge-m3`
  if pulled, otherwise fastembed multilingual MiniLM, otherwise full text only),
  fused with RRF, at most three passages per source, mild recency bonus.
- **Facts**: after every new recording or mail the AI distils a few durable facts
  (people and roles, projects, decisions, deadlines) and updates existing ones
  instead of piling up. Visible and deletable under Assistent → Gedächtnis.
- **Small context per question**: ~15 relevant facts, ~10 passages and the open
  task list, never "everything", so answers stay sharp as the archive grows.
- **Aufgaben → Mail einfügen** (or Ctrl+V on that page): paste a mail as text or
  a screenshot; the AI extracts your tasks. Screenshots need the Claude provider.

CLI: `recorder.py memory-sync [--learn]`, `memory-search "query"`,
`assistant --question "…"`, `inbox-add --text-file mail.txt [--image shot.png]`.

## Configuration

Config file: `~/.config/whisper-dictation/config.json` (see `dictation/config.example.json`). The most important keys:

| Key | Default | Description |
|-----|---------|-------------|
| `double_tap_key` | `ctrl_r` | Hotkey: `ctrl_r`, `ctrl_l`, `alt_r`, `alt_l`, `f8`–`f10`, `pause` or a captured key |
| `hotkey_mode` | `double_tap` | `double_tap` or `push_to_talk` |
| `double_tap_window_ms` | `400` | Max time between two key presses (ms) |
| `language` | `de` | Whisper language code (`de`, `en`, … or empty for auto) |
| `model` | `turbo` | Whisper model |
| `backend` | `auto` | `auto`, `openvino`, `faster`, `openai` |
| `ov_device` | `AUTO` | OpenVINO device: `AUTO`, `GPU`, `NPU`, `CPU` |
| `paste_mode` | `auto` | `auto`, `ctrl_v`, `ctrl_shift_v`, `shift_insert` |
| `record_device` | `default` | ALSA capture device |
| `max_record_seconds` | `180` | Max recording length |
| `ollama_postprocess` | `false` | Clean up the text with a local Ollama model |
| `ollama_model` | `qwen2.5:7b` | Ollama model to use |
| `ollama_host` | `http://localhost:11434` | Ollama API URL |

Dictionary, dictation modes, snippets, the long-form recorder and speaker recognition are documented in [README-GNOME.md](README-GNOME.md).

## Troubleshooting

- **Logs:** `~/.cache/whisper-dictation/daemon.log`
- **Hotkey does nothing:** check that your user is in the `input` group (`groups`), then log out and back in.
- **Text is copied but not pasted:** check that `ydotoold` is running (`systemctl --user status ydotoold`). In terminals set `paste_mode` to `ctrl_shift_v`.
- **First run is slow:** the model is downloaded once on first use.

## License

MIT
