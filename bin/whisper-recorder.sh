#!/usr/bin/env bash
# Thin wrapper so the GUI can drive the long-form recorder with the project venv
# python (faster-whisper / openvino-genai live there, not in the system python).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")"/.. && pwd)"
PY="${ROOT}/.venv/bin/python"
if [[ ! -x "${PY}" ]]; then
  # A second checkout (e.g. a test branch) has no venv of its own: borrow the
  # interpreter of the running dictation daemon, which has all the models'
  # dependencies. The system python lacks numpy/sherpa-onnx, so speaker
  # recognition and voice naming would silently do nothing.
  PY="$(pgrep -af 'dictation/daemon\.py' | awk '{print $2}' | head -n1 || true)"
  [[ -n "${PY}" && -x "${PY}" ]] || PY="python3"
fi

exec "${PY}" "${ROOT}/dictation/recorder.py" "$@"
