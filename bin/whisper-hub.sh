#!/usr/bin/env bash
# Whisper Hub (Heimserver) client: pair, sync, worker, background service.
#   whisper-hub.sh pair --link 'whisperhub://pair?...'
#   whisper-hub.sh pair --host 192.168.178.22 --code 123456 --fingerprint <hex>
#   whisper-hub.sh status | sync | worker | run | unpair
# Uses the project venv python so the worker can run Whisper via the recorder;
# hub.py itself is stdlib only and also works with the system python.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")"/.. && pwd)"
PY="${ROOT}/.venv/bin/python"
[[ -x "${PY}" ]] || PY="python3"

exec "${PY}" -u "${ROOT}/dictation/hub.py" "$@"
