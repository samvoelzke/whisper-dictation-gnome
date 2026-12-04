#!/usr/bin/env python3
"""Unit tests for the pure logic in the app's own code.

Run with the project venv:  .venv/bin/python -m unittest discover -s tests
No third-party deps — stdlib unittest only. numpy is used by a couple of
recorder helpers; those tests skip if numpy is missing.
"""
import json
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "dictation"))

import common  # noqa: E402


class TestReplacements(unittest.TestCase):
    def test_word_boundaries_and_case(self):
        cfg = {"replacements": {"gitlab": "GitLab"}}
        self.assertEqual(common.apply_replacements(cfg, "mein Gitlab und GITLAB"),
                         "mein GitLab und GitLab")
        # substring must NOT match
        self.assertEqual(common.apply_replacements(cfg, "Gitlabber"), "Gitlabber")

    def test_backslash_value_does_not_crash(self):
        cfg = {"replacements": {"pfad": r"C:\neu\1"}}
        self.assertEqual(common.apply_replacements(cfg, "der pfad hier"),
                         r"der C:\neu\1 hier")

    def test_dotted_term(self):
        cfg = {"replacements": {"z.B.": "zum Beispiel"}}
        self.assertEqual(common.apply_replacements(cfg, "wie z.B. dieses"),
                         "wie zum Beispiel dieses")

    def test_empty_and_bad_config(self):
        self.assertEqual(common.apply_replacements({}, "x"), "x")
        self.assertEqual(common.apply_replacements({"replacements": "nope"}, "x"), "x")


class TestPromptHotwords(unittest.TestCase):
    def test_merge_dictionary(self):
        cfg = {"initial_prompt": "Diktat.", "hotwords": "GNOME",
               "dictionary": ["Vicinae", "Völzke"]}
        prompt, hot = common.effective_prompt_and_hotwords(cfg)
        self.assertIn("Vicinae", prompt)
        self.assertIn("Begriffe:", prompt)
        self.assertEqual(hot, "GNOME, Vicinae, Völzke")

    def test_no_dictionary(self):
        cfg = {"initial_prompt": "P", "hotwords": ""}
        prompt, hot = common.effective_prompt_and_hotwords(cfg)
        self.assertEqual(prompt, "P")
        self.assertIsNone(hot)

    def test_comma_string_dictionary(self):
        cfg = {"dictionary": "A, B , ,C"}
        self.assertEqual(common.dictionary_terms(cfg), ["A", "B", "C"])


class TestSnippets(unittest.TestCase):
    def test_exact_trigger_only(self):
        cfg = {"snippets": {"Grußformel": "Viele Grüße"}}
        self.assertEqual(common.match_snippet(cfg, " grußformel. "), "Viele Grüße")
        self.assertIsNone(common.match_snippet(cfg, "die grußformel ist"))

    def test_normalize(self):
        self.assertEqual(common.normalize_utterance("  Hallo, Welt!  "), "hallo, welt")


class TestHotkeyParsing(unittest.TestCase):
    def test_key_label(self):
        self.assertEqual(common.key_label("ctrl_r"), "Right Ctrl")
        self.assertEqual(common.key_label("KEY_F8"), "F8")
        self.assertEqual(common.key_label("code:193:AI-Taste"), "AI-Taste")
        self.assertEqual(common.key_label(""), "")

    def test_evdev_code_for(self):
        class Ecodes:
            KEY_RIGHTCTRL = 97
            KEY_F8 = 66
        self.assertEqual(common.evdev_code_for("ctrl_r", Ecodes), 97)
        self.assertEqual(common.evdev_code_for("KEY_F8", Ecodes), 66)
        self.assertEqual(common.evdev_code_for("code:42:x", Ecodes), 42)
        self.assertIsNone(common.evdev_code_for("", Ecodes))
        self.assertIsNone(common.evdev_code_for("code:bad", Ecodes))


class TestDictationModes(unittest.TestCase):
    def test_modes_present(self):
        self.assertEqual(set(common.DICTATION_MODES), {"standard", "email", "chat", "raw"})


class TestSnippetVars(unittest.TestCase):
    def test_known_and_unknown(self):
        import datetime
        out = common.expand_snippet_vars("am {{date}} um {{time}}, und {{unknown}}")
        self.assertIn(datetime.datetime.now().strftime("%d.%m.%Y"), out)
        self.assertIn("{{unknown}}", out)


class TestLearnCorrections(unittest.TestCase):
    def test_word_swaps_only(self):
        pairs = common.learn_corrections("das fita modell hier", "das Vita modell hier")
        self.assertEqual(pairs, {"fita": "Vita"})

    def test_ignores_insertions_and_short(self):
        self.assertEqual(common.learn_corrections("a b", "a b c"), {})
        self.assertEqual(common.learn_corrections("hi du", "ho du"), {})  # <3 chars


class TestPerApp(unittest.TestCase):
    def test_disabled_returns_none(self):
        self.assertIsNone(common.per_app_mode({"per_app_enabled": False,
                                               "per_app_modes": {"x": "raw"}}))


class TestSpeakerModule(unittest.TestCase):
    """The speaker module must import and degrade gracefully with no models."""
    def setUp(self):
        import importlib
        try:
            self.speaker = importlib.import_module("speaker")
        except Exception as exc:
            self.skipTest(f"speaker import: {exc}")

    def test_graceful_without_models(self):
        # available() must never raise; embed of tiny audio returns None.
        self.assertIn(self.speaker.available(), (True, False))
        try:
            import numpy as np
        except ImportError:
            self.skipTest("numpy")
        self.assertIsNone(self.speaker.embed(np.zeros(100, dtype=np.float32), 16000))


class TestSubtitles(unittest.TestCase):
    def setUp(self):
        import importlib.util
        try:
            import gi
            gi.require_version("Gtk", "4.0")
        except Exception:
            self.skipTest("GTK not available")
        spec = importlib.util.spec_from_file_location(
            "settings", str(ROOT / "gui" / "settings.py"))
        self.settings = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.settings)

    def test_srt_and_vtt(self):
        t = "[00:00] Eins.\n\n[00:05] Zwei."
        srt = self.settings.build_subtitles(t, "srt")
        self.assertTrue(srt.startswith("1\n00:00:00,000 --> 00:00:04,950\nEins."))
        vtt = self.settings.build_subtitles(t, "vtt")
        self.assertTrue(vtt.startswith("WEBVTT"))
        self.assertEqual(self.settings.build_subtitles("", "srt"), "")


class TestParagraphs(unittest.TestCase):
    def setUp(self):
        try:
            import numpy  # noqa: F401
        except ImportError:
            self.skipTest("numpy not available")
        import importlib
        self.recorder = importlib.import_module("recorder")

    def test_grouping_on_gap_and_span(self):
        segs = [(0.0, 3.0, " Hallo."), (3.2, 6.0, " Weiter."),
                (9.5, 12.0, " Nach Pause."), (12.5, 50.0, " Lang."),
                (50.2, 55.0, " Neuer.")]
        paras = self.recorder._segments_to_paragraphs(segs, offset=300.0)
        self.assertEqual(paras[0], (300.0, "Hallo. Weiter."))
        self.assertEqual(paras[1][0], 309.5)
        self.assertEqual(len(paras), 3)

    def test_fmt_and_strip(self):
        self.assertEqual(self.recorder._fmt_ts(65), "01:05")
        self.assertEqual(self.recorder._fmt_ts(3725), "1:02:05")
        self.assertEqual(self.recorder._strip_markers("[05:12] A [1:02:05] B"), "A B")


class TestSpeakerAwareAI(unittest.TestCase):
    """Diarized transcripts must feed speaker context into the LLM prompts."""
    T = ("[00:00] Ich: Hallo zusammen.\n\n"
         "[00:12] Sprecher 2: Hi!\n\n"
         "[01:05] Anna: Ich übernehme das Protokoll.\n\n")

    def setUp(self):
        try:
            import numpy  # noqa: F401
        except ImportError:
            self.skipTest("numpy not available")
        import importlib
        self.recorder = importlib.import_module("recorder")

    def test_speaker_names_and_hint(self):
        self.assertEqual(self.recorder._speaker_names(self.T),
                         ["Ich", "Sprecher 2", "Anna"])
        hint = self.recorder._speaker_hint(self.T)
        self.assertIn("Anna", hint)
        self.assertIn("'Ich' ist", hint)
        self.assertEqual(self.recorder._speaker_hint("[00:00] Nur Text."), "")

    def test_names_survive_marker_stripping(self):
        # cmd_summarize strips [mm:ss] but must keep the 'Name:' prefixes
        stripped = self.recorder._strip_markers(self.T)
        self.assertIn("Ich: Hallo", stripped)
        self.assertIn("Anna: Ich übernehme", stripped)

    def test_rename_speaker_in_transcript(self):
        out = self.recorder._rename_speaker_in_transcript(
            self.T, "Sprecher 2", "Max")
        self.assertIn("[00:12] Max: Hi!", out)
        self.assertIn("Ich: Hallo", out)          # others untouched
        # idempotent + no substring accidents ('Sprecher 2' inside text stays)
        body = "[00:00] Ich: Sprecher 2 sagte etwas.\n"
        self.assertEqual(self.recorder._rename_speaker_in_transcript(
            body, "Sprecher 2", "Max"), body)

    def test_kind_notes_complete(self):
        self.assertEqual(set(self.recorder.KIND_NOTES),
                         {"meeting", "vorlesung", "memo"})
        for label, focus in self.recorder.KIND_NOTES.values():
            self.assertTrue(label and focus)


class TestSpeakerClustering(unittest.TestCase):
    """Re-clustering logic of the diarization (pure numpy, no models)."""
    def setUp(self):
        import importlib
        try:
            import numpy as np
            self.np = np
            self.speaker = importlib.import_module("speaker")
        except Exception as exc:
            self.skipTest(f"speaker/numpy: {exc}")
        rng = np.random.default_rng(0)
        # Three well-separated "voices" in 64-d, plus per-segment noise.
        self.voices = [self._unit(rng.normal(size=64)) for _ in range(3)]
        self.rng = rng

    def _unit(self, v):
        return v / self.np.linalg.norm(v)

    def _sample(self, voice, noise=0.35):
        return self._unit(self.voices[voice] + noise * self._unit(self.rng.normal(size=64)))

    def _meeting(self, order, seconds=4.0):
        segs, vecs, t = [], [], 0.0
        for v in order:
            segs.append((t, t + seconds))
            vecs.append(self._sample(v))
            t += seconds + 0.2
        return segs, vecs

    def test_finds_true_speaker_count(self):
        order = [0, 1, 0, 2, 1, 0, 2, 2, 1, 0, 1, 2]
        segs, vecs = self._meeting(order)
        ids, cents = self.speaker.cluster_segments(segs, vecs)
        self.assertEqual(len(cents), 3)
        # same voice -> same id, different voice -> different id
        mapping = {}
        for v, i in zip(order, ids):
            self.assertEqual(mapping.setdefault(v, i), i)
        self.assertEqual(len(set(mapping.values())), 3)
        self.assertEqual(ids[0], 0)  # numbered by first appearance

    def test_tiny_cluster_is_folded_into_a_real_speaker(self):
        order = [0, 1] * 8
        segs, vecs = self._meeting(order)
        # one 1.2 s blip of an unknown voice must not become its own speaker
        segs.append((200.0, 201.2))
        vecs.append(self._sample(2, noise=0.0))
        ids, cents = self.speaker.cluster_segments(segs, vecs)
        self.assertEqual(len(cents), 2)
        self.assertIn(ids[-1], set(ids[:-1]))

    def test_short_segments_inherit_neighbour(self):
        segs, vecs = self._meeting([0, 1, 0, 1, 0, 1])
        # an un-embeddable "ja" in the pause right after speaker 1's turn
        s1_end = segs[1][1]
        segs.insert(2, (s1_end + 0.02, s1_end + 0.12))
        vecs.insert(2, None)
        ids, _ = self.speaker.cluster_segments(segs, vecs)
        self.assertEqual(ids[2], ids[1])

    def test_forced_speaker_count(self):
        order = [0, 1, 2, 0, 1, 2, 0, 1, 2]
        segs, vecs = self._meeting(order)
        ids, cents = self.speaker.cluster_segments(segs, vecs, num_speakers=2)
        self.assertEqual(len(cents), 2)
        ids, cents = self.speaker.cluster_segments(segs, vecs, num_speakers=3)
        self.assertEqual(len(cents), 3)

    def test_pick_me_threshold_and_margin(self):
        np = self.np
        cents = {0: self.voices[0], 1: self.voices[1]}
        self.assertEqual(self.speaker.pick_me([self._sample(1, 0.2)], cents), 1)
        self.assertIsNone(self.speaker.pick_me([self.voices[2]], cents))  # nobody
        mid = self._unit(self.voices[0] + self.voices[1])  # ambiguous
        self.assertIsNone(self.speaker.pick_me([mid], cents))
        self.assertIsNone(self.speaker.pick_me([], cents))
        # any prototype may match (recording voice != dictation voice)
        self.assertEqual(self.speaker.pick_me(
            [self.voices[2], np.asarray(self.voices[0])], cents), 0)

    def test_match_names_is_strict_and_one_to_one(self):
        reg = {"Björn": [self.voices[0]], "Anna": [self.voices[1]]}
        cents = {0: self._sample(0, 0.2), 1: self._sample(1, 0.2), 2: self.voices[2]}
        self.assertEqual(self.speaker.match_names(cents, reg), {0: "Björn", 1: "Anna"})
        # a stranger never gets a name; 'Ich' cluster is excluded
        self.assertEqual(self.speaker.match_names({2: self.voices[2]}, reg), {})
        self.assertEqual(self.speaker.match_names(cents, reg, exclude={0}), {1: "Anna"})
        # any stored reference of a person counts (other room, other mic)
        reg2 = {"Björn": [self.voices[2], self.voices[0]]}
        self.assertEqual(self.speaker.match_names({5: self.voices[0]}, reg2), {5: "Björn"})

    def test_merge_turns(self):
        turns = [(0, 2, "A"), (2.5, 4, "A"), (4.2, 5, "B"), (7, 8, "B")]
        self.assertEqual(self.speaker.merge_turns(turns),
                         [(0, 4, "A"), (4.2, 5, "B"), (7, 8, "B")])


class TestSpeakerTranscript(unittest.TestCase):
    """Speaker labels in the transcript follow the audio, not paragraph starts."""
    TURNS = [(0.0, 6.0, "Ich"), (6.2, 12.0, "Sprecher 2"), (12.5, 20.0, "Ich")]
    SEGS = [(0.0, 3.0, "Hast du es geschickt?"), (3.0, 5.8, "In Teams?"),
            (6.3, 11.5, "Ja, in der Besprechung."), (12.6, 19.0, "Okay, danke.")]

    def setUp(self):
        import importlib
        try:
            self.recorder = importlib.import_module("recorder")
        except Exception as exc:
            self.skipTest(f"recorder import: {exc}")

    def _plain(self):
        paras = self.recorder._segments_to_paragraphs(self.SEGS, offset=0.0)
        return "".join(f"[{self.recorder._fmt_ts(s)}] {t}\n\n" for s, t in paras)

    def test_splits_paragraph_at_speaker_change(self):
        out = self.recorder._relabel_transcript(self._plain(), self.TURNS, self.SEGS)
        self.assertEqual(out,
                         "[00:00] Ich: Hast du es geschickt? In Teams?\n\n"
                         "[00:06] Sprecher 2: Ja, in der Besprechung.\n\n"
                         "[00:12] Ich: Okay, danke.\n")

    def test_align_paragraph_keeps_text_and_fills_gaps(self):
        words = "Hast du es geschickt? Ja, gestern.".split()
        asr = [(0.0, 0.3, " Hast"), (0.3, 0.5, " du"), (0.5, 0.7, " es"),
               (0.7, 1.2, " geschickt?"), (2.0, 2.3, " ja"), (2.4, 3.0, " gestern")]
        out = self.recorder._align_paragraph(words, asr, 0.0, 3.0)
        self.assertEqual([w for _s, _e, w in out], [" " + w for w in words])
        self.assertEqual(out[4][:2], [2.0, 2.3])  # punctuation/case ignored
        starts = [s for s, _e, _w in out]
        self.assertEqual(starts, sorted(starts))

    def test_align_paragraph_interpolates_unmatched_words(self):
        out = self.recorder._align_paragraph(["eins", "zwei", "drei"],
                                             [(0.0, 0.5, "eins"), (2.0, 2.5, "drei")], 0.0, 3.0)
        self.assertTrue(0.5 <= out[1][0] < out[1][1] <= 2.0)

    def test_stray_single_word_joins_nearest_neighbour(self):
        labeled = [(0.0, 2.0, "Ja genau so", "Ich"), (2.05, 2.2, "Das", "Ich"),
                   (2.25, 4.0, "ist gut so", "Sprecher 2"), (5.0, 6.0, "und dann", "Ich")]
        labeled[1] = (2.15, 2.2, "Das", "Sprecher 3")
        out = self.recorder._absorb_stray_words(labeled)
        self.assertEqual(out[1][3], "Sprecher 2")
        self.assertEqual(out[0][3], "Ich")

    def test_ensure_word_timings_preserves_transcript_words(self):
        import tempfile
        from pathlib import Path
        from unittest import mock
        text = "[00:00] Sprecher 1: Hast du es geschickt?\n\n[00:03] Ja, gestern.\n"
        asr = [(0.1, 0.3, " Hast"), (0.3, 0.5, " du"), (0.5, 0.7, " es"),
               (0.7, 1.2, " geschickt"), (3.1, 3.3, " Ja"), (3.4, 3.9, " gestern")]
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            (d / "x.txt").write_text(text, encoding="utf-8")
            (d / "x.opus").write_bytes(b"")
            with mock.patch.object(self.recorder, "RECORDINGS_DIR", d), \
                    mock.patch.object(self.recorder, "_timing_words", return_value=asr):
                self.assertTrue(self.recorder.ensure_word_timings("x", {}))
                segs = self.recorder._load_asr_segments("x")
                self.assertEqual(self.recorder._plain_words(text),
                                 " ".join(sg[2] for sg in segs).split())
                self.assertTrue(all(sg[3] for sg in segs))
                turns = [(0.0, 2.0, "Ich"), (3.0, 4.0, "Sprecher 2")]
                out = self.recorder._relabel_transcript(text, turns, segs)
                self.assertIn("Ich: Hast du es geschickt?", out)
                self.assertIn("Sprecher 2: Ja, gestern.", out)

    def test_word_timings_split_a_mixed_segment(self):
        # Whisper put question and answer into ONE segment; words tell apart.
        seg = (0.0, 11.5, "Hast du es geschickt? Ja, in Teams.",
               [[0.0, 1.0, " Hast"], [1.0, 1.5, " du"], [1.5, 2.0, " es"],
                [2.0, 3.0, " geschickt?"], [6.5, 7.0, " Ja,"], [7.0, 7.5, " in"],
                [7.5, 8.5, " Teams."]])
        labeled = self.recorder._label_segments([seg], self.TURNS)
        self.assertEqual([(t, lbl) for _s, _e, t, lbl in labeled],
                         [("Hast du es geschickt?", "Ich"),
                          ("Ja, in Teams.", "Sprecher 2")])

    def test_rerun_is_idempotent(self):
        once = self.recorder._relabel_transcript(self._plain(), self.TURNS, self.SEGS)
        twice = self.recorder._relabel_transcript(once, self.TURNS, self.SEGS)
        self.assertEqual(once, twice)

    def test_edited_transcript_keeps_text(self):
        edited = "[00:00] Hast du es geschickt? In Teams? Ja, in der Besprechung.\n\n" \
                 "[00:12] Okay, danke (korrigiert).\n"
        out = self.recorder._relabel_transcript(edited, self.TURNS, self.SEGS)
        # text is never rewritten; each paragraph gets its dominant speaker
        self.assertEqual(out,
                         "[00:00] Ich: Hast du es geschickt? In Teams? Ja, in der Besprechung.\n\n"
                         "[00:12] Ich: Okay, danke (korrigiert).\n")

    def test_no_segments_uses_overlap_not_start(self):
        text = "[00:05] Kurz noch und dann die Antwort.\n"
        out = self.recorder._relabel_transcript(text, self.TURNS, [])
        # 5-20 s: Ich talks 8.5 s, Sprecher 2 5.8 s -> Ich
        self.assertTrue(out.startswith("[00:05] Ich: "))
        text = "[00:00] Frage.\n\n[00:05] Lange Antwort.\n\n[00:12] Danke.\n"
        out = self.recorder._relabel_transcript(text, self.TURNS, [])
        # paragraph 5-12 s: 1 s Ich vs 5.8 s Sprecher 2 (old code: start -> Ich)
        self.assertIn("[00:05] Sprecher 2: Lange Antwort.", out)


class TestFolders(unittest.TestCase):
    def test_normalize_folder(self):
        import importlib
        recorder = importlib.import_module("recorder")
        self.assertEqual(recorder.normalize_folder(" Uni / Verteilte Systeme/ "),
                         "Uni/Verteilte Systeme")
        self.assertEqual(recorder.normalize_folder("//"), "")
        self.assertEqual(recorder.normalize_folder("Fuhrmann"), "Fuhrmann")


class TestOrganizeAndTasks(unittest.TestCase):
    """Auto-filing and task extraction with a fake AI (no network)."""
    def setUp(self):
        import importlib
        import json as _json
        import tempfile
        self.recorder = importlib.import_module("recorder")
        self.tmp = Path(tempfile.mkdtemp())
        self._orig_dir = self.recorder.RECORDINGS_DIR
        self._orig_llm = self.recorder.llm_chat
        self.recorder.RECORDINGS_DIR = self.tmp
        self.json = _json
        (self.tmp / "r1.meta.json").write_text(_json.dumps({"title": "WhatsApp Audio 2026-09-23"}))
        (self.tmp / "r1.txt").write_text(
            "[00:00] Ich: Wo stehen wir beim Release vom ERP?\n\n"
            "[00:06] Björn: Bitte schick mir bis Freitag die Kalkulation, das ist dringend. "
            "Und wenn du Zeit hast, schau dir noch das Dashboard an.\n")

    def tearDown(self):
        self.recorder.RECORDINGS_DIR = self._orig_dir
        self.recorder.llm_chat = self._orig_llm

    def test_organize_sets_kind_title_folder(self):
        self.recorder.llm_chat = lambda *a, **k: {
            "kind": "meeting", "title": "ERP-Release und Kalkulation", "folder": "Fuhrmann"}
        r = self.recorder.organize_recording("r1", {})
        meta = self.json.loads((self.tmp / "r1.meta.json").read_text())
        self.assertEqual(meta["kind"], "meeting")
        self.assertEqual(meta["title"], "ERP-Release und Kalkulation")
        self.assertEqual(meta["folder"], "Fuhrmann")
        self.assertEqual(set(r["changes"]), {"kind", "title", "folder"})

    def test_organize_keeps_user_title_and_folder(self):
        (self.tmp / "r1.meta.json").write_text(self.json.dumps({
            "title": "Mein Titel", "title_source": "user",
            "folder": "Privat", "folder_source": "user"}))
        self.recorder.llm_chat = lambda *a, **k: {
            "kind": "meeting", "title": "Anderer Titel", "folder": "Fuhrmann"}
        self.recorder.organize_recording("r1", {}, force=True)
        meta = self.json.loads((self.tmp / "r1.meta.json").read_text())
        self.assertEqual(meta["title"], "Mein Titel")
        self.assertEqual(meta["folder"], "Privat")
        self.assertEqual(meta["kind"], "meeting")

    def test_tasks_dedupe_and_keep_done(self):
        answer = {"tasks": [
            {"task": "Kalkulation an Björn schicken", "priority": "hoch", "mine": True,
             "owner": "Ich", "from": "Björn", "due": "bis Freitag", "time": "[00:06]"},
            {"task": "Kalkulation an Björn schicken", "priority": "hoch", "mine": True,
             "owner": "Ich", "from": "Björn", "due": "", "time": ""},
            {"task": "Dashboard ansehen", "priority": "niedrig", "mine": True,
             "owner": "Ich", "from": "Björn", "due": "", "time": ""}]}
        self.recorder.llm_chat = lambda *a, **k: answer
        r = self.recorder.extract_tasks("r1", {})
        self.assertEqual(r["tasks"], 2)
        path = self.tmp / "r1.tasks.json"
        data = self.json.loads(path.read_text())
        data["tasks"][0]["done"] = True
        path.write_text(self.json.dumps(data))
        self.recorder.extract_tasks("r1", {})  # re-run keeps the tick
        again = self.json.loads(path.read_text())
        self.assertTrue(again["tasks"][0]["done"])
        self.assertEqual(again["tasks"][1]["priority"], "niedrig")


class TestLlmPrompt(unittest.TestCase):
    def test_messages_to_prompt_keeps_examples(self):
        sysmsg, user = common._messages_to_prompt([
            {"role": "system", "content": "S"},
            {"role": "user", "content": "a"}, {"role": "assistant", "content": "b"},
            {"role": "user", "content": "echt"}])
        self.assertEqual(sysmsg, "S")
        self.assertIn("<Beispiel-Eingabe>", user)
        self.assertTrue(user.endswith("<Eingabe>\necht\n</Eingabe>"))

    def test_parse_json_answer(self):
        self.assertEqual(common.parse_json_answer('Klar:\n```json\n{"a": 1}\n```'), {"a": 1})


class TestMacParity(unittest.TestCase):
    """Improvements ported from the macOS app."""

    def setUp(self):
        import importlib
        try:
            self.recorder = importlib.import_module("recorder")
        except Exception as exc:
            self.skipTest(f"recorder import: {exc}")

    def test_speaker_change_only_at_sentence_boundary(self):
        r = self.recorder
        # Björn talks 0-3.2 s, Ich from 3.2 s; the first sentence ends at 3.5 s
        words = [(0.0, 0.5, " Kannst"), (0.5, 1.0, " du"), (1.0, 2.0, " das"),
                 (2.0, 3.5, " prüfen?"), (3.6, 4.0, " Ja,"), (4.0, 4.5, " mache"),
                 (4.5, 5.0, " ich.")]
        segs = [(0.0, 5.0, "Kannst du das prüfen? Ja, mache ich.", words)]
        turns = [(0.0, 3.2, "Björn"), (3.2, 6.0, "Ich")]
        text = "[00:00] Kannst du das prüfen? Ja, mache ich.\n"
        out = r._relabel_transcript(text, turns, segs)
        self.assertIn("Björn: Kannst du das prüfen?", out)
        self.assertIn("Ich: Ja, mache ich.", out)
        self.assertNotIn("Ich: prüfen", out)

    def test_tolerant_word_comparison(self):
        r = self.recorder
        segs = [(0.0, 2.0, "Hallo, Welt!", [(0.0, 1.0, " Hallo,"), (1.0, 2.0, " Welt!")])]
        out = r._relabel_transcript("[00:00] hallo Welt\n", [(0.0, 2.0, "Ich")], segs)
        self.assertIn("Ich: Hallo, Welt!", out)  # word path despite punctuation/case

    def test_collapsed_word_times_are_spread(self):
        spread = self.recorder._spread_collapsed(
            10.0, 10.0, 14.0, [(10.0, 10.0, " ein"), (10.0, 10.0, " längeres"),
                               (10.0, 10.0, " Wort")])
        self.assertAlmostEqual(spread[0][0], 10.0)
        self.assertAlmostEqual(spread[-1][1], 14.0)
        self.assertGreater(spread[1][1] - spread[1][0], spread[0][1] - spread[0][0])

    def test_ollama_context_size(self):
        size = common.ollama_context_size
        self.assertEqual(size([{"content": "kurz"}]), 4096)
        self.assertEqual(size([{"content": "x" * 30000}]), 16384)
        self.assertEqual(size([{"content": "x" * 10 ** 6}]), 32768)

    def test_chapter_digest_thins_long_transcripts(self):
        text = "\n\n".join(f"[{i // 60:02d}:{i % 60:02d}] " + "wort " * 40
                           for i in range(0, 3600, 10))
        digest = self.recorder._chapter_digest(text)
        self.assertLessEqual(len(digest), 15000)
        self.assertIn("[00:00]", digest)
        self.assertIn("[59:", digest)  # the end of the recording is still covered

    def test_claude_login_expired(self):
        self.assertTrue(common.claude_login_expired('{"api_error_status":401}'))
        self.assertTrue(common.claude_login_expired("OAuth access token has expired"))
        self.assertFalse(common.claude_login_expired('{"result":"ok"}'))

    def test_persona(self):
        self.assertEqual(common.persona_genitive("Sam"), "Sams")
        self.assertEqual(common.persona_genitive("Max"), "Max'")
        self.assertEqual(common.persona_genitive("Jonas"), "Jonas'")
        filled = common.persona_fill("Du hilfst {N}. {ABOUT}{G} Frage:",
                                     {"user_name": "Sam", "user_about": "Werkstudent"})
        self.assertEqual(filled, "Du hilfst Sam. Werkstudent. Sams Frage:")
        self.assertTrue(common.persona_name({"user_name": ""}))  # system account fallback


class TestMemory(unittest.TestCase):
    """Long-term memory: indexing, hybrid search, facts, assistant, inbox."""

    def setUp(self):
        import importlib
        import tempfile
        from unittest import mock
        try:
            self.memory = importlib.import_module("memory")
            self.recorder = importlib.import_module("recorder")
        except Exception as exc:
            self.skipTest(f"import: {exc}")
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.rec = root / "recordings"
        self.rec.mkdir()
        m = self.memory
        patches = {"RECORDINGS_DIR": self.rec, "DATA_DIR": root,
                   "DB_PATH": root / "memory.db", "VEC_PATH": root / "v.npy",
                   "VEC_IDS_PATH": root / "i.npy", "INBOX_DIR": root / "inbox",
                   "MANUAL_TASKS": root / "tasks.json",
                   "ASSISTANT_CHAT": root / "assistant.json"}
        self.patchers = [mock.patch.object(m, k, v) for k, v in patches.items()]
        self.patchers.append(mock.patch.object(m, "embedder", return_value=None))
        self.patchers.append(mock.patch.object(self.recorder, "RECORDINGS_DIR", self.rec))
        for pt in self.patchers:
            pt.start()
        self._write("20261118-131622_Import", "Berechnete Felder im Vertriebsreport",
                    "[00:16] Björn: Das ist wie ein berechnetes Feld, ich will das "
                    "nicht vorher in der Datenbank berechnen.\n\n"
                    "[00:32] Ich: Ich schaue mir das an und schicke dir ein Update per Mail.\n")
        self._write("20260902-075635_Import", "Onboarding ERP",
                    "[00:03] Sprecher 2: Wir haben das ERP von Version 15 auf Version 19 "
                    "geupgradet, das läuft im Webbrowser.\n")

    def tearDown(self):
        for pt in self.patchers:
            pt.stop()
        self.tmp.cleanup()

    def _write(self, base, title, text):
        (self.rec / f"{base}.meta.json").write_text(json.dumps(
            {"title": title, "created": f"{base[:4]}-{base[4:6]}-{base[6:8]}T10:00:00"}))
        (self.rec / f"{base}.txt").write_text(text, encoding="utf-8")

    def test_chunks_keep_time_and_speakers(self):
        chunks = self.memory.chunk_transcript(
            "[01:00] Björn: " + "wort " * 150 + "\n\n[03:00] Ich: ende")
        self.assertEqual(chunks[0]["start"], 60)
        self.assertIn("Björn", chunks[0]["speakers"])
        self.assertTrue(chunks[0]["text"].startswith("Björn: wort"))
        self.assertGreaterEqual(len(chunks), 2)

    def test_sync_search_and_incremental(self):
        r = self.memory.sync()
        self.assertEqual(r["changed"], 2)
        hits = self.memory.search("berechnetes Feld Datenbank")
        self.assertEqual(hits[0]["ref"], "20261118-131622_Import")
        self.assertEqual(hits[0]["start"], 16)
        hits = self.memory.search("ERP Version 19")
        self.assertEqual(hits[0]["ref"], "20260902-075635_Import")
        self.assertEqual(self.memory.sync()["changed"], 0)  # nothing changed
        (self.rec / "20260902-075635_Import.txt").unlink()
        (self.rec / "20260902-075635_Import.meta.json").unlink()
        self.assertEqual(self.memory.sync()["changed"], 1)  # removed source dropped
        self.assertEqual(self.memory.search("ERP Version"), [])

    def test_learn_adds_and_updates_facts(self):
        self._write("20261118-131622_Import", "Berechnete Felder im Vertriebsreport",
                    "[00:16] Björn: " + "Wir besprechen den Vertriebsreport und die Felder. " * 8)
        self.memory.sync()
        answers = [{"facts": [{"op": "add", "subject": "Björn",
                               "text": "Björn ist Sams Chef bei Fuhrmann."}]}]

        def fake(cfg, messages, **kw):
            return answers.pop(0)
        self.memory.learn("rec:20261118-131622_Import", {}, llm=fake)
        facts = self.memory.relevant_facts("Wer ist Björn?")
        self.assertEqual(facts[0]["text"], "Björn ist Sams Chef bei Fuhrmann.")
        fid = facts[0]["id"]
        answers.append({"facts": [{"op": "update", "id": fid, "subject": "Björn",
                                   "text": "Björn ist Sams Chef und Teamleiter."}]})
        self.memory.learn("rec:20261118-131622_Import", {}, llm=fake)
        facts = self.memory.all_facts()
        self.assertEqual(len(facts), 1)
        self.assertIn("Teamleiter", facts[0]["text"])

    def test_assistant_cites_sources_and_keeps_history(self):
        from unittest import mock
        seen = {}

        def fake(cfg, messages, **kw):
            seen["prompt"] = messages[-1]["content"]
            return "Björn will das in der Anzeige rechnen [Q1]."
        with mock.patch.object(self.recorder, "llm_chat", fake):
            r = self.recorder.assistant_answer("Was will Björn beim Report?", {})
        self.assertIn("[Q1]", seen["prompt"])
        self.assertEqual(r["sources"][0]["ref"], "20261118-131622_Import")
        hist = json.loads(self.memory.ASSISTANT_CHAT.read_text())
        self.assertEqual(hist[-1]["q"], "Was will Björn beim Report?")

    def test_inbox_add_extracts_tasks(self):
        from unittest import mock

        def fake(cfg, messages, **kw):
            return {"title": "Mail Björn: Reports", "image_text": "",
                    "tasks": [{"task": "Reports für Vertrieb freischalten", "priority": "hoch",
                               "mine": True, "owner": "Ich", "from": "Björn", "due": "",
                               "time": ""}]}
        with mock.patch.object(self.recorder, "llm_chat", fake):
            r = self.recorder.inbox_add("Hi Sam, bitte die Reports freischalten. Björn", None, {})
        self.assertEqual(r["mine"], 1)
        self.assertIn("Reports für Vertrieb freischalten", self.memory.open_tasks_text())

    def test_task_answer_uses_source_window(self):
        from unittest import mock
        seen = {}

        def fake(cfg, messages, **kw):
            seen["prompt"] = messages[-1]["content"]
            return "Schritt 1 ..."
        payload = {"task": {"task": "Update per Mail schicken", "time": "[00:32]",
                            "from": "Björn"},
                   "source": "recording", "ref": "20261118-131622_Import",
                   "title": "Berechnete Felder", "question": "Wie gehe ich das an?"}
        with mock.patch.object(self.recorder, "llm_chat", fake):
            r = self.recorder.task_answer(payload, {})
        self.assertEqual(r["answer"], "Schritt 1 ...")
        self.assertIn("Update per Mail", seen["prompt"])
        self.assertIn("[00:32] Ich:", seen["prompt"])  # transcript around the mark

    def test_inbox_reconciles_with_known_tasks(self):
        from unittest import mock
        tpath = self.rec / "20261118-131622_Import.tasks.json"
        tpath.write_text(json.dumps({"tasks": [
            {"task": "Fertigungsreports für Lars freischalten", "priority": "mittel",
             "mine": True, "from": "Björn", "due": "", "due_date": "", "done": False}]}))
        seen = {}

        def fake(cfg, messages, **kw):
            seen["prompt"] = messages[-1]["content"]
            return {"title": "Mail Björn: To-dos", "image_text": "",
                    "summary": "Eine neu, eine bekannt.",
                    "tasks": [
                        {"task": "Reports für Lars freischalten", "priority": "hoch",
                         "mine": True, "owner": "Ich", "from": "Björn", "due": "bis Freitag",
                         "due_date": "2026-12-05", "order": 1,
                         "existing_id": "rec:20261118-131622_Import#0"},
                        {"task": "Ticket 774 klären", "priority": "mittel", "mine": True,
                         "owner": "Ich", "from": "Björn", "due": "", "due_date": "",
                         "order": 2, "existing_id": ""}]}
        with mock.patch.object(self.recorder, "llm_chat", fake):
            r = self.recorder.inbox_add("1. Reports für Lars\n2. Ticket 774", None, {})
        self.assertIn("[rec:20261118-131622_Import#0]", seen["prompt"])
        self.assertEqual((r["tasks"], r["updated"]), (1, 1))
        old = json.loads(tpath.read_text())["tasks"][0]
        self.assertEqual((old["due_date"], old["order"], old["priority"]),
                         ("2026-12-05", 1, "hoch"))
        self.assertEqual([x["status"] for x in r["list"]], ["bekannt", "neu"])

    def test_task_ask_by_id_saves_chat(self):
        from unittest import mock
        tpath = self.rec / "20261118-131622_Import.tasks.json"
        tpath.write_text(json.dumps({"tasks": [
            {"task": "Update per Mail schicken", "mine": True, "time": "[00:32]"}]}))
        with mock.patch.object(self.recorder, "llm_chat", lambda *a, **k: "Kurz schreiben."):
            r = self.recorder.task_ask_by_id("rec:20261118-131622_Import#0", "Wie?", "T", {})
        self.assertEqual(r, {"answer": "Kurz schreiben."})
        chat = json.loads(tpath.read_text())["tasks"][0]["chat"]
        self.assertEqual((chat[0]["q"], chat[0]["a"], chat[0]["title"]),
                         ("Wie?", "Kurz schreiben.", "T"))
        self.assertIn("error", self.recorder.task_ask_by_id("manual#9", "x", "", {}))

    def test_due_date_normalisation(self):
        n = self.recorder._norm_due_date
        self.assertEqual(n("2026-12-05"), "2026-12-05")
        self.assertEqual(n("5.12.2026"), "2026-12-05")
        self.assertEqual(n("bis Freitag"), "")
        self.assertEqual(n("2026-13-40"), "")

    def test_images_need_claude(self):
        with self.assertRaises(RuntimeError):
            common.llm_chat({"llm_provider": "ollama"}, [{"role": "user", "content": "x"}],
                            files=["/tmp/x.png"])


if __name__ == "__main__":
    unittest.main()
