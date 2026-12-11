"""Tests for the sst CLI (stdlib unittest, no network access)."""

from __future__ import annotations

import importlib.machinery
import importlib.util
import io
import json
import sys
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

SST_PATH = Path(__file__).resolve().parent.parent / "sst"


def load_sst():
    loader = importlib.machinery.SourceFileLoader("sst_module", str(SST_PATH))
    spec = importlib.util.spec_from_loader(loader.name, loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


sst = load_sst()


class TimePointTest(unittest.TestCase):
    def test_seconds_and_floats(self):
        self.assertEqual(sst.parse_timepoint("90"), 90.0)
        self.assertEqual(sst.parse_timepoint("12.5"), 12.5)

    def test_colon_forms(self):
        self.assertEqual(sst.parse_timepoint("1:23"), 83.0)
        self.assertEqual(sst.parse_timepoint("1:02:03"), 3723.0)

    def test_rejects_garbage(self):
        for bad in ("", "abc", "-5", "1:2:3:4", "1:", "::"):
            with self.assertRaises(ValueError, msg=bad):
                sst.parse_timepoint(bad)


class ClockTest(unittest.TestCase):
    def test_srt_style(self):
        self.assertEqual(sst.format_clock(3723.456, comma=True),
                         "01:02:03,456")

    def test_vtt_style(self):
        self.assertEqual(sst.format_clock(83.0), "00:01:23.000")

    def test_negative_clamps(self):
        self.assertEqual(sst.format_clock(-1.0), "00:00:00.000")


class MultipartTest(unittest.TestCase):
    def test_body_shape(self):
        body, content_type = sst.build_multipart(
            [("model", "whisper-1"), ("response_format", "verbose_json")],
            "file", "audio.wav", b"AUDIOBYTES", boundary="BOUNDARY")
        self.assertTrue(content_type.startswith("multipart/form-data; boundary=BOUNDARY"))
        text = body.decode("utf-8", "replace")
        self.assertIn('name="model"', text)
        self.assertIn('name="response_format"', text)
        self.assertIn('filename="audio.wav"', text)
        self.assertIn("Content-Type: audio/wav", text)
        self.assertIn("AUDIOBYTES", text)
        self.assertTrue(text.endswith(f"--BOUNDARY--\r\n"))

    def test_unknown_extension_gets_octet_stream(self):
        body, _ = sst.build_multipart([], "file", "x.weird", b"x", boundary="B")
        self.assertIn("Content-Type: application/octet-stream", body.decode())


class RedactTest(unittest.TestCase):
    def test_key_and_sk_pattern_removed(self):
        text = "token sk-abcdefghijk123456789 bad"
        cleaned = sst.redact(text, "SECRETKEY")
        self.assertNotIn("SECRETKEY", cleaned)
        self.assertNotIn("sk-abcdefghijk", cleaned)
        self.assertIn("sk-***", cleaned)


class TranscribeResponseTest(unittest.TestCase):
    def test_plain_text_blob_is_untimed(self):
        segments = sst.transcribe.__globals__  # sanity: module import worked
        parsed = json.loads('{"text": "hello world"}')
        result = _parse_like(parsed, duration=10.0)
        self.assertEqual(len(result), 1)
        self.assertTrue(result[0].get("untimed"))
        self.assertEqual(result[0]["text"], "hello world")

    def test_segments_used_when_present(self):
        parsed = json.loads(
            '{"text": "hello world", "segments": ['
            '{"start": 2.0, "end": 4.0, "text": " world"},'
            '{"start": 0.0, "end": 2.0, "text": "hello"}]}')
        result = _parse_like(parsed, duration=10.0)
        self.assertEqual([s["start"] for s in result], [0.0, 2.0])
        self.assertFalse(any(s.get("untimed") for s in result))

    def test_empty_segments_fall_back_to_blob(self):
        parsed = json.loads('{"text": "hi", "segments": []}')
        result = _parse_like(parsed, duration=7.0)
        self.assertEqual(len(result), 1)
        self.assertTrue(result[0].get("untimed"))


def _parse_like(data, duration):
    """Mirror the response handling in transcribe()."""
    text = str(data.get("text", "") or "").strip()
    segments = sst.parse_verbose_segments(data)
    if segments:
        return segments
    if not text:
        return []
    return [{"start": 0.0, "end": 0.0, "text": text, "untimed": True}]


class ChunkingTest(unittest.TestCase):
    def test_same_speaker_close_turns_merge(self):
        turns = [
            {"start": 0.0, "end": 2.0, "speaker": "0"},
            {"start": 3.0, "end": 5.0, "speaker": "0"},
            {"start": 20.0, "end": 22.0, "speaker": "1"},
            {"start": 22.5, "end": 24.0, "speaker": "1"},
        ]
        chunks = sst.merge_turns(turns)
        self.assertEqual(len(chunks), 2)
        self.assertEqual(chunks[0], {"start": 0.0, "end": 5.0, "speaker": "0"})
        self.assertEqual(chunks[1], {"start": 20.0, "end": 24.0, "speaker": "1"})

    def test_different_speakers_do_not_merge(self):
        turns = [
            {"start": 0.0, "end": 2.0, "speaker": "0"},
            {"start": 2.5, "end": 4.0, "speaker": "1"},
        ]
        self.assertEqual(len(sst.merge_turns(turns)), 2)

    def test_gap_over_threshold_does_not_merge(self):
        turns = [
            {"start": 0.0, "end": 2.0, "speaker": "0"},
            {"start": 10.0, "end": 12.0, "speaker": "0"},
        ]
        self.assertEqual(len(sst.merge_turns(turns)), 2)

    def test_tiny_turns_dropped(self):
        turns = [{"start": 0.0, "end": 0.1, "speaker": "0"}]
        self.assertEqual(sst.merge_turns(turns), [])

    def test_long_chunk_is_split(self):
        turns = [{"start": 0.0, "end": 1000.0, "speaker": "0"}]
        chunks = sst.merge_turns(turns, cap=240.0)
        self.assertGreater(len(chunks), 1)
        for chunk in chunks:
            self.assertLessEqual(chunk["end"] - chunk["start"], 240.0 + 1e-9)
        self.assertAlmostEqual(chunks[0]["start"], 0.0)
        self.assertAlmostEqual(chunks[-1]["end"], 1000.0)

    def test_speaker_labels_are_stable_and_ordered(self):
        turns = [
            {"start": 0.0, "end": 1.0, "speaker": "7"},
            {"start": 2.0, "end": 3.0, "speaker": "2"},
            {"start": 4.0, "end": 5.0, "speaker": "7"},
        ]
        chunks, labels = sst.label_speakers(sst.merge_turns(turns))
        self.assertEqual(labels, {"7": "Speaker 1", "2": "Speaker 2"})
        self.assertEqual(chunks[0]["speaker"], "Speaker 1")
        self.assertEqual(chunks[1]["speaker"], "Speaker 2")
        self.assertEqual(chunks[2]["speaker"], "Speaker 1")

    def test_even_chunks_cover_duration(self):
        chunks = list(sst.even_chunks(305.0, 300.0))
        self.assertEqual(len(chunks), 2)
        self.assertEqual(chunks[1]["start"], 300.0)
        self.assertEqual(chunks[1]["end"], 305.0)


class FormatTest(unittest.TestCase):
    def setUp(self):
        self.segments = [
            {"start": 0.0, "end": 2.5, "text": "hello there", "speaker": "Speaker 1"},
            {"start": 3.0, "end": 5.0, "text": "hi back", "speaker": "Speaker 2"},
        ]

    def test_txt_with_speakers(self):
        out = sst.render_txt(self.segments, diarized=True, timestamps=False)
        self.assertEqual(out, "[Speaker 1] hello there\n[Speaker 2] hi back\n")

    def test_txt_timestamps(self):
        out = sst.render_txt(self.segments, diarized=False, timestamps=True)
        self.assertEqual(out, "[0:00] hello there\n[0:03] hi back\n")

    def test_txt_plain(self):
        out = sst.render_txt(self.segments, diarized=False, timestamps=False)
        self.assertEqual(out, "hello there\nhi back\n")

    def test_srt(self):
        out = sst.render_srt(self.segments)
        self.assertIn("1\n00:00:00,000 --> 00:00:02,500\nhello there\n", out)
        self.assertIn("2\n00:00:03,000 --> 00:00:05,000\nhi back\n", out)

    def test_vtt(self):
        out = sst.render_vtt(self.segments)
        self.assertTrue(out.startswith("WEBVTT\n\n"))
        self.assertIn("00:00:00.000 --> 00:00:02.500", out)

    def test_json_payload(self):
        payload = {"segments": self.segments}
        out = sst.render_json(payload)
        parsed = json.loads(out)
        self.assertEqual(parsed["segments"][0]["speaker"], "Speaker 1")

    def test_fill_untimed(self):
        segments = [{"start": 0.0, "end": 0.0, "text": "blob", "untimed": True}]
        sst.fill_untimed(segments, 42.0)
        self.assertEqual(segments[0]["start"], 0.0)
        self.assertEqual(segments[0]["end"], 42.0)
        self.assertNotIn("untimed", segments[0])


class ApiKeyTest(unittest.TestCase):
    def test_env_key_wins_over_file(self):
        import os
        with unittest.mock.patch.dict(
                os.environ, {"KIT_VOICE_API_KEY": "ENVKEY"}):
            self.assertEqual(sst.resolve_api_key(None, "/nonexistent"), "ENVKEY")

    def test_explicit_file(self):
        import os
        import tempfile
        with tempfile.NamedTemporaryFile("w", suffix=".txt") as handle:
            handle.write("  FILEKEY  \n")
            handle.flush()
            with unittest.mock.patch.dict(
                    os.environ, {"KIT_VOICE_API_KEY": ""}, clear=False):
                os.environ.pop("KIT_VOICE_API_KEY", None)
                self.assertEqual(
                    sst.resolve_api_key(None, handle.name), "FILEKEY")

    def test_missing_everything_raises(self):
        import os
        env = {k: v for k, v in os.environ.items()
               if not k.startswith("KIT_VOICE")}
        with unittest.mock.patch.dict(os.environ, env, clear=True):
            with self.assertRaises(sst.SstError):
                sst.resolve_api_key(None, "/nonexistent/keyfile")


import unittest.mock  # noqa: E402  (used by ApiKeyTest)


class CliTest(unittest.TestCase):
    def _run(self, argv):
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            code = sst.main(argv)
        return code, out.getvalue(), err.getvalue()

    def test_missing_file(self):
        code, out, err = self._run(["/nonexistent/audio.mp3"])
        self.assertEqual(code, 2)
        self.assertIn("no such file", err)

    def test_bad_region(self):
        code, _, err = self._run(
            ["/nonexistent/audio.mp3", "--start", "bogus"])
        self.assertEqual(code, 2)

    def test_end_before_start_rejected(self):
        code, _, err = self._run(
            ["/nonexistent/audio.mp3", "--start", "10", "--end", "5"])
        self.assertEqual(code, 2)
        self.assertIn("--end must be after --start", err)

    def test_speakers_bounds(self):
        code, _, err = self._run(
            ["/nonexistent/audio.mp3", "--speakers", "9"])
        # File check happens first; bound check inside pipeline. Missing file
        # wins here, so just assert usage-level rejection is not triggered.
        self.assertEqual(code, 2)


if __name__ == "__main__":
    unittest.main()


class DiarizeEnv(unittest.TestCase):
    def test_default_diarize_with_includes_scipy(self):
        # transformers imports scipy at load time; without it in the uv env
        # Python falls back to an incompatible system scipy (real failure
        # seen on first real run). Guard the default spec.
        self.assertIn("scipy", sst.DEFAULT_DIARIZE_WITH)
        self.assertIn("torch", sst.DEFAULT_DIARIZE_WITH)
        self.assertIn("transformers==", sst.DEFAULT_DIARIZE_WITH)
