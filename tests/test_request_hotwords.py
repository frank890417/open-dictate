"""Per-request "hotwords" on the transcribe command: affects that utterance only. No model, synthetic audio."""

from __future__ import annotations

import sys
import tempfile
import unittest
import wave
from pathlib import Path
from unittest import mock

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_dictate_v070 as v070  # noqa: E402  (also puts daemon/ on sys.path)

dictated = v070.dictated


class RequestHotwords(unittest.TestCase):
    def _daemon(self, native=True):
        return v070.DaemonWithRouter()._daemon(native=native)

    def _send(self, d, **extra):
        with tempfile.TemporaryDirectory() as tmp:
            wav = Path(tmp) / "speech.wav"
            with wave.open(str(wav), "wb") as w:
                w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000)
                w.writeframes((v070._speech(3.0) * 32767).astype(np.int16).tobytes())
            with mock.patch.object(dictated, "LOG_DIR", Path(tmp) / "log"), \
                    mock.patch.object(dictated, "SHADOW_LOG_DIR", Path(tmp) / "shadow"), \
                    mock.patch.object(dictated, "ASR_PROMPT", "full"), \
                    mock.patch.object(dictated, "log_line"):
                return d.handle_transcribe({"wav": str(wav), **extra})

    def test_extra_terms_go_first_and_only_for_that_request(self):
        d = self._daemon()
        shared = d.hotwords
        self._send(d, hotwords=["Alpha", "Muse"])
        self.assertEqual(d.router.hotwords, ["Alpha", "Muse", "吳哲宇"], "extras first, de-duplicated")
        self._send(d)
        self.assertIs(d.router.hotwords, shared, "the next request gets the untouched shared list")
        self.assertEqual(shared, ["吳哲宇", "Muse"])

    def test_bad_values_are_ignored(self):
        d = self._daemon()
        for bad in ("Alpha", 3, None, [], [1, None, "  ", "a,b", "甲、乙", "x" * 41]):
            self._send(d, hotwords=bad)
            self.assertEqual(d.router.hotwords, ["吳哲宇", "Muse"], repr(bad))
        self.assertEqual(len(dictated.request_hotwords([f"w{i}" for i in range(100)])), dictated.REQUEST_HOTWORDS_MAX)

    def test_echo_guard_follows_the_list_that_was_sent(self):
        d = self._daemon()
        terms = [f"term{i}" for i in range(8)]
        d.router.transcribe = lambda *a, **k: (
            {"text": ", ".join(terms), "segments": [{"text": ", ".join(terms), "no_speech_prob": 0.0}]},
            {"asr_where": "studio", "body": (b"x", "audio/flac")})
        out = self._send(d, hotwords=terms)
        self.assertEqual(out, {"ok": False, "error": "no_speech"}, "reading the extra list back is not speech")

    def test_whisper_prompt_carries_extras_only_when_asked(self):
        class Lex:
            def build_initial_prompt(self, max_chars=600):
                return "Beta, Gamma"

        plain = dictated.build_whisper_prompt(Lex(), with_seed=False)
        with_extra = dictated.build_whisper_prompt(Lex(), with_seed=False, extra=["Alpha"])
        self.assertTrue(with_extra.startswith("Alpha、"))
        self.assertNotIn("Alpha", plain)
        d = self._daemon(native=False)
        d.lex.build_initial_prompt = lambda max_chars=600: "Beta, Gamma"
        self._send(d, hotwords=["Alpha"])
        self.assertIn("Alpha", d.router.prompt)
        self._send(d)
        self.assertEqual(d.router.prompt, "SHORT")


if __name__ == "__main__":
    unittest.main()
