"""Speaker recognition: learn the user's voice from dictations, then label
"Ich" vs other speakers in recordings — fully local via sherpa-onnx (no torch).

Everything degrades gracefully: if sherpa-onnx or the models are missing,
`available()` is False and all features simply don't activate.
"""
from __future__ import annotations

import json
import sys
from pathlib import Path
from typing import Any

from common import CACHE_DIR, atomic_write, load_config

MODELS_DIR = CACHE_DIR / "speaker-models"
SEG_MODEL = MODELS_DIR / "sherpa-onnx-pyannote-segmentation-3-0" / "model.onnx"
PROFILE_FILE = CACHE_DIR / "voice-profile.json"
NAMED_FILE = CACHE_DIR / "named-voices.json"

# Download sources (sherpa-onnx release assets; offline after the one-time pull).
_EMBED_BASE = ("https://github.com/k2-fsa/sherpa-onnx/releases/download/"
               "speaker-recongition-models/")
SEG_URL = ("https://github.com/k2-fsa/sherpa-onnx/releases/download/"
           "speaker-segmentation-models/sherpa-onnx-pyannote-segmentation-3-0.tar.bz2")

# Selectable embedding models (config key 'speaker_embed_model'). Each lives
# in its own vector space, so voice profile + named registry are stored PER
# model — switching back and forth never corrupts either.
EMBED_MODELS = {
    "campplus": ("campplus.onnx",
                 _EMBED_BASE + "3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx",
                 "27 MB"),
    "eres2netv2": ("eres2netv2.onnx",
                   _EMBED_BASE + "3dspeaker_speech_eres2netv2_sv_zh-cn_16k-common.onnx",
                   "68 MB"),
    "resnet293": ("resnet293.onnx",
                  _EMBED_BASE + "wespeaker_en_voxceleb_resnet293_LM.onnx",
                  "109 MB"),
}

SAMPLE_RATE = 16000
_extractor = None
_extractor_key = None
_diarizer = None
_diarizer_key = None


def model_key() -> str:
    try:
        key = str(load_config().get("speaker_embed_model", "campplus"))
    except Exception:  # noqa: BLE001
        key = "campplus"
    return key if key in EMBED_MODELS else "campplus"


def embed_model_path() -> Path:
    return MODELS_DIR / EMBED_MODELS[model_key()][0]


def profile_path() -> Path:
    key = model_key()
    return PROFILE_FILE if key == "campplus" \
        else CACHE_DIR / f"voice-profile-{key}.json"


def named_path() -> Path:
    key = model_key()
    return NAMED_FILE if key == "campplus" \
        else CACHE_DIR / f"named-voices-{key}.json"


def models_present() -> bool:
    return embed_model_path().exists() and SEG_MODEL.exists()


def available() -> bool:
    """True if sherpa-onnx is importable and the models are downloaded."""
    if not models_present():
        return False
    try:
        import sherpa_onnx  # noqa: F401
        return True
    except ImportError:
        return False


def download_models(progress=None) -> bool:
    """One-time model download (~34 MB). Returns True on success. `progress`
    is an optional callback(str)."""
    import tarfile
    import urllib.request
    MODELS_DIR.mkdir(parents=True, exist_ok=True)

    def say(msg: str) -> None:
        print(f"[speaker] {msg}", flush=True)
        if progress:
            progress(msg)

    embed_file = embed_model_path()
    _name, url, size = EMBED_MODELS[model_key()]
    try:
        if not embed_file.exists():
            say(f"Lade Stimm-Modell ({size}) …")
            tmp = embed_file.with_suffix(".part")
            urllib.request.urlretrieve(url, tmp)
            tmp.replace(embed_file)
        if not SEG_MODEL.exists():
            say("Lade Segmentierungs-Modell (6 MB) …")
            tar_path = MODELS_DIR / "seg.tar.bz2"
            urllib.request.urlretrieve(SEG_URL, tar_path)
            with tarfile.open(tar_path, "r:bz2") as tf:
                tf.extractall(MODELS_DIR)
            tar_path.unlink(missing_ok=True)
        say("Modelle bereit.")
        return models_present()
    except Exception as exc:  # noqa: BLE001
        say(f"Download fehlgeschlagen: {exc}")
        return False


def _get_extractor():
    global _extractor, _extractor_key
    key = model_key()
    if _extractor is None or _extractor_key != key:
        import sherpa_onnx
        _extractor = sherpa_onnx.SpeakerEmbeddingExtractor(
            sherpa_onnx.SpeakerEmbeddingExtractorConfig(
                model=str(embed_model_path()), num_threads=4, provider="cpu"))
        _extractor_key = key
    return _extractor


def embed(samples, sr: int = SAMPLE_RATE):
    """L2-normalized 192-dim speaker embedding for mono float32 audio, or None.

    Needs at least ~1 s of audio to be meaningful.
    """
    import numpy as np
    if samples is None or len(samples) < sr:  # < 1 s: not enough signal
        return None
    try:
        ex = _get_extractor()
        st = ex.create_stream()
        st.accept_waveform(sample_rate=sr, waveform=samples)
        st.input_finished()
        if not ex.is_ready(st):
            return None
        vec = np.asarray(ex.compute(st), dtype=np.float32)
        n = float(np.linalg.norm(vec))
        return vec / n if n > 1e-9 else None
    except Exception as exc:  # noqa: BLE001
        print(f"[speaker] embed failed: {exc}", file=sys.stderr, flush=True)
        return None


# ── Voice profile (running mean of the user's dictation embeddings) ──────────

def load_profile() -> dict[str, Any]:
    try:
        return json.loads(profile_path().read_text(encoding="utf-8"))
    except Exception:
        return {}


def profile_vector():
    import numpy as np
    data = load_profile()
    vec = data.get("vector")
    if not vec:
        return None
    return np.asarray(vec, dtype=np.float32)


def enroll_vector(vector) -> bool:
    """Fold an existing embedding into the voice profile (running mean of
    unit vectors, re-normalized). Used by dictation clips and by
    'Das bin ich' on a diarized recording's stored speaker embedding."""
    import numpy as np
    vec = np.asarray(vector, dtype=np.float32)
    n = float(np.linalg.norm(vec))
    if vec.size == 0 or n <= 1e-9:
        return False
    vec = vec / n
    data = load_profile()
    count = int(data.get("count", 0))
    if count and data.get("vector"):
        prev = np.asarray(data["vector"], dtype=np.float32)
        merged = (prev * count + vec) / (count + 1)
    else:
        merged = vec
    n = float(np.linalg.norm(merged))
    merged = merged / n if n > 1e-9 else merged
    data.update({"vector": merged.tolist(), "count": count + 1})
    atomic_write(profile_path(), json.dumps(data))
    return True


def enroll_samples(samples, sr: int = SAMPLE_RATE) -> bool:
    """Fold one dictation clip into the running voice profile.
    Best effort — returns True if it updated."""
    vec = embed(samples, sr)
    return False if vec is None else enroll_vector(vec)


MAX_PROTOTYPES = 12


def add_me_prototype(vector) -> bool:
    """Remember one extra 'this is me' voice sample next to the running mean.

    Dictation (laptop mic) and recordings (phone, meeting room) sound very
    different; a single averaged profile of hundreds of dictations barely
    moves when you click 'Das bin ich' once. Prototypes keep those confirmed
    recording voices as separate references (newest MAX_PROTOTYPES kept).
    """
    vec = _unit(vector)
    if vec.size == 0:
        return False
    data = load_profile()
    protos = [p for p in data.get("prototypes") or [] if p]
    protos.append(vec.tolist())
    data["prototypes"] = protos[-MAX_PROTOTYPES:]
    atomic_write(profile_path(), json.dumps(data))
    return True


def profile_vectors() -> list:
    """All voice references of the user: running mean + prototypes."""
    import numpy as np
    data = load_profile()
    out = []
    if data.get("vector"):
        out.append(np.asarray(data["vector"], dtype=np.float32))
    for p in data.get("prototypes") or []:
        if p:
            out.append(np.asarray(p, dtype=np.float32))
    return out


def reset_profile() -> None:
    profile_path().unlink(missing_ok=True)


# ── Named voices: a global registry of people you renamed once ───────────────
# {"Anna": {"vector": [...], "count": 3}, ...} — future diarizations match
# clusters against these, so Anna is recognized automatically next time.

def named_voices() -> dict[str, Any]:
    try:
        data = json.loads(named_path().read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def save_named_voice(name: str, vector) -> bool:
    """Store or merge (running mean) one voice embedding under a real name."""
    import numpy as np
    vec = np.asarray(vector, dtype=np.float32)
    if vec.size == 0:
        return False
    data = named_voices()
    entry = data.get(name) or {}
    count = int(entry.get("count", 0))
    if count and entry.get("vector"):
        prev = np.asarray(entry["vector"], dtype=np.float32)
        merged = (prev * count + vec) / (count + 1)
    else:
        merged = vec
    n = float(np.linalg.norm(merged))
    merged = merged / n if n > 1e-9 else merged
    # Every naming also keeps the raw voice as its own reference: the same
    # person sounds different in a meeting room, on a call or on a phone
    # recording, and a single average would match none of them well.
    protos = [p for p in entry.get("prototypes") or [] if p]
    protos.append(_unit(vec).tolist())
    data[name] = {"vector": merged.tolist(), "count": count + 1,
                  "prototypes": protos[-MAX_PROTOTYPES:]}
    atomic_write(named_path(), json.dumps(data))
    return True


def named_vectors() -> dict[str, list]:
    """{name: [unit vectors]} — running mean plus all stored references."""
    import numpy as np
    out: dict[str, list] = {}
    for name, entry in named_voices().items():
        if not isinstance(entry, dict):
            continue
        vecs = [entry.get("vector")] + list(entry.get("prototypes") or [])
        vecs = [np.asarray(v, dtype=np.float32) for v in vecs if v]
        if vecs:
            out[name] = vecs
    return out


def match_names(centroids, registry=None, exclude=None) -> dict:
    """Map cluster id -> known name, one-to-one, best matches first.

    A name is only given when the voice clears NAMED_THRESHOLD against one
    of that person's references AND is clearly closer to that person than to
    any other known person (NAMED_MARGIN). A wrong real name is worse than a
    neutral 'Sprecher 2'.
    """
    import numpy as np
    registry = named_vectors() if registry is None else registry
    exclude = set(exclude or ())
    if not registry or not centroids:
        return {}
    scores: dict = {}
    for spk, m in centroids.items():
        if spk in exclude:
            continue
        m = _unit(m)
        per = {name: max(float(np.dot(_unit(v), m)) for v in vecs)
               for name, vecs in registry.items()}
        ranked = sorted(per.values(), reverse=True)
        runner_up = ranked[1] if len(ranked) > 1 else -1.0
        for name, s in per.items():
            if s >= NAMED_THRESHOLD and (s == ranked[0] and s - runner_up >= NAMED_MARGIN):
                scores[(spk, name)] = s
    assigned: dict = {}
    for (spk, name), _s in sorted(scores.items(), key=lambda kv: kv[1], reverse=True):
        if spk in assigned or name in assigned.values():
            continue
        assigned[spk] = name
    return assigned


def delete_named_voice(name: str) -> None:
    data = named_voices()
    if data.pop(name, None) is not None:
        atomic_write(named_path(), json.dumps(data))


# ── Diarization + labeling ───────────────────────────────────────────────────
#
# sherpa-onnx's built-in clustering works on short, noisy per-window
# embeddings and badly over-splits real recordings (a 90 min meeting came out
# with 222 "speakers", most of them a few tenths of a second long). We only
# use it for segmentation (where speech is and where the voice changes) and
# then re-cluster ourselves:
#   1. embed every segment >= 1 s as ~3 s pieces, average per segment
#   2. average-linkage agglomerative clustering (cosine) with a threshold
#      tuned on real recordings (same voice ~0.65, different voices ~0.35)
#   3. tiny clusters (a cough, crosstalk, a noisy second) are folded into the
#      most similar real speaker instead of becoming "Sprecher 57"
#   4. segments too short to embed inherit the label of their neighbour

CLUSTER_THRESHOLD = 0.5       # cosine similarity; merge while >= this
# Rooms differ: in a reverberant room every voice sounds alike (different
# people at ~0.6) while a clean call separates at ~0.35. So the threshold is
# picked per recording: every cut below is tried and the one whose speakers
# are separated most cleanly wins (weighted silhouette), unless two of its
# "speakers" are so alike that they are really the same voice.
ADAPTIVE_THRESHOLDS = (0.5, 0.55, 0.6, 0.65, 0.7, 0.75, 0.8)
SAME_VOICE_SIM = 0.8          # centroids this similar = one person split up
MAX_CLUSTER_SEGMENTS = 1500   # longer recordings: cluster the longest, assign rest
# sherpa-onnx clusters internally over the whole input, which needs >6 GB RAM
# for a 90 min meeting. We only use its segmentation, so feed it in blocks;
# the global clustering above then links the speakers across blocks.
SEGMENT_BLOCK_SECONDS = 600
PIECE_SECONDS = 3.0           # embedding window inside a segment
MIN_EMBED_SECONDS = 1.0       # shorter segments get a neighbour's label
MIN_SPEAKER_SECONDS = 8.0     # a speaker needs at least this much talk time …
MIN_SPEAKER_FRACTION = 0.03   # … or this share of all speech
DISTINCT_SPEAKER_SECONDS = 15.0  # small but clearly different voices survive
DISTINCT_MAX_SIM = 0.3        # "clearly different": below this to every speaker
# Calibrated on real recordings: the same person across rooms/devices
# scores 0.77-0.94, two different people in a reverberant room up to 0.67.
ME_THRESHOLD = 0.7            # profile vs. speaker centroid
ME_MARGIN = 0.05              # and clearly closer than the runner-up
NAMED_THRESHOLD = 0.7
NAMED_MARGIN = 0.05
MERGE_GAP_SECONDS = 1.0       # join same-speaker segments across short pauses


def _unit(v):
    import numpy as np
    v = np.asarray(v, dtype=np.float32)
    n = float(np.linalg.norm(v))
    return v / n if n > 1e-9 else v


def _merge_history(X, weights):
    """Full average-linkage agglomeration of unit vectors (cosine).

    Returns the merges as [(a, b, similarity)] in order. Average linkage is
    monotone, so cutting at any threshold (or speaker count) is a prefix of
    this list — one O(n^2)-per-merge pass serves every cut.
    """
    import numpy as np
    n = len(X)
    sim = X @ X.T
    np.fill_diagonal(sim, -np.inf)
    size = np.asarray(weights, dtype=np.float64).copy()
    size[size <= 0] = 1e-3
    merges = []
    for _ in range(n - 1):
        i, j = np.unravel_index(int(np.argmax(sim)), sim.shape)
        merges.append((int(i), int(j), float(sim[i, j])))
        a, b = size[i], size[j]
        row = (a * sim[i] + b * sim[j]) / (a + b)  # Lance-Williams, average
        sim[i], sim[:, i] = row, row
        sim[i, i] = -np.inf
        sim[j], sim[:, j] = -np.inf, -np.inf
        size[i] = a + b
    return merges


def _cut(n: int, merges, threshold: float | None = None,
         num_speakers: int | None = None) -> list[int]:
    """Apply the merge prefix for a threshold or a target cluster count."""
    if num_speakers:
        steps = max(0, n - max(1, int(num_speakers)))
    else:
        steps = 0
        while steps < len(merges) and merges[steps][2] >= threshold:
            steps += 1
    owner = list(range(n))

    def find(x):
        while owner[x] != x:
            owner[x] = owner[owner[x]]
            x = owner[x]
        return x
    for a, b, _s in merges[:steps]:
        owner[find(b)] = find(a)
    ids: dict[int, int] = {}
    return [ids.setdefault(find(k), len(ids)) for k in range(n)]


def agglomerate(vectors, weights, threshold: float = CLUSTER_THRESHOLD,
                num_speakers: int | None = None) -> list[int]:
    """Average-linkage agglomerative clustering of unit vectors (cosine).

    Merges while the best pair is at least `threshold` similar, or — when
    `num_speakers` is given — until exactly that many clusters remain.
    Returns one cluster id (0..k-1, in order of first appearance) per vector.
    """
    import numpy as np
    X = np.asarray(vectors, dtype=np.float64)
    if len(X) == 0:
        return []
    return _cut(len(X), _merge_history(X, weights), threshold, num_speakers)


def _separation(X, W, lab, cents) -> float:
    """Duration-weighted silhouette (centroid form): how much closer each
    segment is to its own speaker than to the nearest other speaker."""
    import numpy as np
    ids = sorted(cents)
    C = np.stack([cents[c] for c in ids])
    S = X @ C.T
    own = S[np.arange(len(X)), [ids.index(int(c)) for c in lab]]
    S[np.arange(len(X)), [ids.index(int(c)) for c in lab]] = -np.inf
    other = S.max(axis=1)
    sil = (own - other) / np.maximum(np.maximum(np.abs(own), np.abs(other)), 1e-6)
    return float((sil * W).sum() / W.sum())


def _fold_small(X, W, raw):
    """Fold tiny clusters into the closest real speaker; returns labels."""
    import numpy as np

    def centroids_of(lab):
        return {int(c): _unit((X[lab == c] * W[lab == c, None]).sum(0))
                for c in np.unique(lab)}
    cents = centroids_of(raw)
    talk = {c: float(W[raw == c].sum()) for c in cents}
    total = float(W.sum())
    floor = max(MIN_SPEAKER_SECONDS, MIN_SPEAKER_FRACTION * total)
    big = [c for c in cents if talk[c] >= floor]
    if not big:
        big = [max(talk, key=talk.get)]
    for c in sorted(cents, key=lambda c: -talk[c]):
        if c in big or talk[c] < DISTINCT_SPEAKER_SECONDS:
            continue
        if max(float(cents[c] @ cents[b]) for b in big) < DISTINCT_MAX_SIM:
            big.append(c)
    B = np.stack([cents[c] for c in big])
    lab = np.asarray([r if r in big else big[int(np.argmax(B @ X[k]))]
                      for k, r in enumerate(raw)])
    return lab, centroids_of(lab)


def cluster_segments(segments, vectors, threshold: float | None = None,
                     num_speakers: int | None = None):
    """Assign a speaker id to every (start, end) segment.

    `vectors[i]` is the segment's unit embedding or None (too short). With
    neither `threshold` nor `num_speakers` the cut is chosen per recording
    (see ADAPTIVE_THRESHOLDS). Returns (labels, centroids): labels[i] is an
    int id in order of first appearance, centroids maps id -> unit vector.
    Pure numpy, no models — unit-tested.
    """
    import numpy as np
    n = len(segments)
    dur = [max(0.0, float(e) - float(s)) for s, e in segments]
    idx = [i for i in range(n) if vectors[i] is not None]
    if not idx:
        return [0] * n, {}
    X_all = np.stack([_unit(vectors[i]) for i in idx]).astype(np.float64)
    W_all = np.asarray([dur[i] for i in idx], dtype=np.float64)
    # Agglomeration is O(n^2) memory and ~O(n^3) time: for very long
    # recordings cluster the longest segments (the reliable embeddings) and
    # attach the rest to the nearest resulting speaker afterwards.
    if len(X_all) > MAX_CLUSTER_SEGMENTS:
        anchor = np.sort(np.argsort(-W_all, kind="stable")[:MAX_CLUSTER_SEGMENTS])
    else:
        anchor = np.arange(len(X_all))
    X, W = X_all[anchor], W_all[anchor]
    merges = _merge_history(X, W) if len(X) > 1 else []

    if num_speakers:
        lab = np.asarray(_cut(len(X), merges, num_speakers=num_speakers))
        cents = {int(c): _unit((X[lab == c] * W[lab == c, None]).sum(0))
                 for c in np.unique(lab)}
    else:
        options = []
        for thr in ([threshold] if threshold is not None else ADAPTIVE_THRESHOLDS):
            lab, cents = _fold_small(X, W, np.asarray(_cut(len(X), merges, thr)))
            options.append((thr, lab, cents))
        lab, cents = options[0][1], options[0][2]
        best = None
        for thr, cand, cc in options:
            if len(cc) < 2:
                continue
            keys = sorted(cc)
            closest = max(float(cc[a] @ cc[b]) for a in keys for b in keys if a < b)
            if closest >= SAME_VOICE_SIM:
                continue
            score = _separation(X, W, cand, cc)
            if best is None or score > best + 1e-6:
                best, lab, cents = score, cand, cc

    if len(anchor) < len(X_all):
        keys = sorted(cents)
        C = np.stack([cents[c] for c in keys])
        full = np.asarray([keys[int(j)] for j in np.argmax(X_all @ C.T, axis=1)])
        full[anchor] = lab
        lab = full
    labels: list[int | None] = [None] * n
    for k, i in enumerate(idx):
        labels[i] = int(lab[k])
    # Too short to embed: take the label of the nearest labelled neighbour.
    for i in range(n):
        if labels[i] is not None:
            continue
        s, e = segments[i]
        best_lbl, best_d = None, float("inf")
        for k in idx:
            ks, ke = segments[k]
            d = max(0.0, ks - e, s - ke)
            if d < best_d:
                best_lbl, best_d = labels[k], d
        labels[i] = best_lbl
    # Renumber by first appearance so ids read naturally.
    order: dict[int, int] = {}
    for lbl in labels:
        order.setdefault(lbl, len(order))
    return ([order[lbl] for lbl in labels],
            {order[c]: v for c, v in cents.items() if c in order})


def merge_turns(turns, gap: float = MERGE_GAP_SECONDS):
    """Join consecutive (start, end, label) pieces of the same speaker."""
    out: list[list] = []
    for s, e, lbl in sorted(turns, key=lambda t: t[0]):
        if out and out[-1][2] == lbl and s - out[-1][1] <= gap:
            out[-1][1] = max(out[-1][1], e)
        else:
            out.append([s, e, lbl])
    return [tuple(t) for t in out]


def _segment_vectors(samples, sr: int, segments):
    """One averaged embedding per segment (None if shorter than 1 s)."""
    import numpy as np
    out = []
    for s, e in segments:
        length = e - s
        if length < MIN_EMBED_SECONDS:
            out.append(None)
            continue
        n = max(1, int(round(length / PIECE_SECONDS)))
        step = length / n
        vs = [embed(samples[int((s + k * step) * sr):int((s + (k + 1) * step) * sr)], sr)
              for k in range(n)]
        vs = [v for v in vs if v is not None]
        out.append(_unit(np.mean(vs, axis=0)) if vs else None)
    return out


def pick_me(prototypes, centroids, threshold: float = ME_THRESHOLD,
            margin: float = ME_MARGIN):
    """Cluster id that is the enrolled user, or None.

    A cluster is 'Ich' when its best match against any of the user's voice
    prototypes clears the threshold AND beats the runner-up cluster by a
    margin — otherwise two similar voices would flip-flop between recordings.
    """
    import numpy as np
    if not prototypes or not centroids:
        return None
    P = np.stack([_unit(p) for p in prototypes])
    scores = {c: float(np.max(P @ v)) for c, v in centroids.items()}
    ranked = sorted(scores, key=scores.get, reverse=True)
    best = ranked[0]
    if scores[best] < threshold:
        return None
    if len(ranked) > 1 and scores[best] - scores[ranked[1]] < margin:
        return None
    return best


def _get_diarizer():
    """sherpa-onnx diarizer — used for segmentation only (see above)."""
    global _diarizer, _diarizer_key
    key = model_key()
    if _diarizer is None or _diarizer_key != key:
        import sherpa_onnx
        _diarizer = sherpa_onnx.OfflineSpeakerDiarization(
            sherpa_onnx.OfflineSpeakerDiarizationConfig(
                segmentation=sherpa_onnx.OfflineSpeakerSegmentationModelConfig(
                    pyannote=sherpa_onnx.OfflineSpeakerSegmentationPyannoteModelConfig(
                        model=str(SEG_MODEL))),
                embedding=sherpa_onnx.SpeakerEmbeddingExtractorConfig(
                    model=str(embed_model_path()), num_threads=4, provider="cpu"),
                clustering=sherpa_onnx.FastClusteringConfig(num_clusters=-1, threshold=0.5),
                min_duration_on=0.3, min_duration_off=0.5))
        _diarizer_key = key
    return _diarizer


def diarize_and_label(samples, sr: int = SAMPLE_RATE,
                      num_speakers: int | None = None):
    """Return ([(start, end, label)], {label: embedding-list}).

    The enrolled user becomes 'Ich', voices from the named registry get
    their real name, everyone else 'Sprecher N'. `num_speakers` forces an
    exact speaker count when the user knows it. The per-label embeddings
    let the GUI enroll a voice into the registry when the user renames it.
    Returns ([], {}) on failure/unavailable.
    """
    if not available():
        return [], {}
    try:
        sd = _get_diarizer()
        if sr != sd.sample_rate:  # sherpa expects 16 kHz
            return [], {}
        block = int(SEGMENT_BLOCK_SECONDS * sr)
        segments = []
        for off in range(0, len(samples), block):
            chunk = samples[off:off + block]
            if len(chunk) < sr:  # < 1 s tail: nothing to segment
                continue
            base_t = off / sr
            segments.extend((base_t + float(r.start), base_t + float(r.end))
                            for r in sd.process(chunk).sort_by_start_time())
    except Exception as exc:  # noqa: BLE001
        print(f"[speaker] diarize failed: {exc}", file=sys.stderr, flush=True)
        return [], {}
    if not segments:
        return [], {}

    vectors = _segment_vectors(samples, sr, segments)
    ids, means = cluster_segments(segments, vectors, num_speakers=num_speakers)
    if not means:
        return [], {}

    me_cluster = pick_me(profile_vectors(), means)

    # Known people (named once in any recording) get their real name.
    assigned = match_names(means, exclude={me_cluster})

    # Labels: 'Ich' > real name > 'Sprecher N' (numbered from 2 when the
    # user is present, from 1 otherwise — matching how people count).
    labels: dict[int, str] = {}
    counter = 1 if me_cluster is not None else 0
    for spk in sorted(set(ids)):  # ids are in order of first appearance
        if spk == me_cluster:
            labels[spk] = "Ich"
        elif spk in assigned:
            labels[spk] = assigned[spk]
        else:
            counter += 1
            labels[spk] = f"Sprecher {counter}"
    voices = {labels[spk]: m.tolist() for spk, m in means.items() if spk in labels}
    turns = merge_turns([(s, e, labels[i]) for (s, e), i in zip(segments, ids)])
    return turns, voices
