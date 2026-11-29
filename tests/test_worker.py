import os
"""Small input-contract tests; no model download or microphone access."""
import importlib.util
import io
import json
from pathlib import Path
import struct
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch
import wave


MODULE_PATH = Path(__file__).resolve().parents[1] / "engine" / "worker.py"
spec = importlib.util.spec_from_file_location("localverbatim_worker", MODULE_PATH)
worker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(worker)


class SpeechLanguageTests(unittest.TestCase):
    def test_resolve_worker_language(self):
        for raw, expected in [
            ("Cantonese", "Cantonese"), (" English ", "English"), ("Chinese", "Chinese"),
            ("Cantonese, , Cantonese", "Cantonese"),
            ("Chinese,Cantonese", None), ("Cantonese,English", None), ("", None), (None, None),
        ]:
            with self.subTest(raw=raw):
                self.assertEqual(worker.resolve_worker_language(raw), expected)

    def test_batch_uses_resolved_language_and_keeps_requested_metadata(self):
        import numpy as np

        items = [{"id": "clip", "path": "clip.wav", "start_frame": 0, "frame_count": 16000}]
        for raw, expected in [("Cantonese", "Cantonese"), ("Chinese,Cantonese", None), ("Cantonese,English", None), ("", None)]:
            with (self.subTest(raw=raw),
                  patch.object(worker, "read_refinement_audio", return_value=np.full(16000, .1, dtype=np.float32)),
                  patch.object(worker, "recognize_refinement_batch", return_value=[("", [], None, None)]) as decode,
                  patch.object(worker, "emit") as emit):
                worker.run_refinement_batch(Mock(), {"language": raw}, items, set(), Mock())
                self.assertEqual(decode.call_args.args[2], expected)
                self.assertEqual(emit.call_args.kwargs["language"], raw)

    def test_live_worker_uses_resolved_language_and_keeps_requested_metadata(self):
        import mlx.core as mx
        from mlx_audio import stt

        languages = ["Cantonese", "Chinese,Cantonese", "Cantonese,English", ""]
        commands = [{"id": str(i), "path": "clip.wav", "language": raw} for i, raw in enumerate(languages)]
        commands.append({"command": "shutdown"})
        with tempfile.TemporaryDirectory() as folder:
            Path(folder, "config.json").touch()
            with (patch.object(worker.sys, "argv", ["worker.py", "--model", folder]),
                  patch.object(worker.sys, "stdin", io.StringIO("\n".join(map(json.dumps, commands)))),
                  patch.object(worker.threading, "Thread"),
                  patch.object(worker, "footprint", return_value=100),
                  patch.object(worker, "emit") as emit,
                  patch.object(worker, "read_audio"),
                  patch.object(worker, "recognize_islands", return_value=("", [], None)) as decode,
                  patch.dict(worker.LIMIT_STATE),
                  patch.object(mx, "set_memory_limit"),
                  patch.object(mx, "set_cache_limit"),
                  patch.object(mx, "eval"),
                  patch.object(stt, "load")):
                self.assertEqual(worker.main(), 0)
        self.assertEqual([call.args[2] for call in decode.call_args_list], ["Cantonese", None, None, None])
        self.assertEqual([call.kwargs["language"] for call in emit.call_args_list if call.args == ("result",)], languages)


class AudioInputContractTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.path = Path(self.temp.name) / "chunk.wav"

    def tearDown(self):
        self.temp.cleanup()

    def write_wav(self, raw, rate=16000, channels=1, width=2):
        with wave.open(str(self.path), "wb") as output:
            output.setframerate(rate)
            output.setnchannels(channels)
            output.setsampwidth(width)
            output.writeframes(raw)

    def test_pcm16_conversion_preserves_signed_range_and_sample_count(self):
        self.write_wav(struct.pack("<5h", -32768, -16384, 0, 16384, 32767))
        result = worker.read_audio(self.path)
        self.assertEqual(result.dtype.name, "float32")
        self.assertEqual(result.tolist(), [-1.0, -0.5, 0.0, 0.5, 32767 / 32768])

    def test_rejects_wrong_rate_and_stereo_instead_of_misinterpreting_audio(self):
        for rate, channels in ((48000, 1), (16000, 2)):
            with self.subTest(rate=rate, channels=channels):
                self.write_wav(b"\x00" * 32, rate=rate, channels=channels)
                with self.assertRaisesRegex(ValueError, "mono 16000"):
                    worker.read_audio(self.path)

    def test_rejects_8bit_pcm_instead_of_reading_as_int16(self):
        self.write_wav(b"\x80" * 100, width=1)
        with self.assertRaisesRegex(ValueError, "PCM16"):
            worker.read_audio(self.path)

    def test_duration_bound_is_checked_at_exact_boundary(self):
        self.write_wav(b"\x00\x00" * (21 * 16000))
        self.assertEqual(len(worker.read_audio(self.path)), 21 * 16000)
        self.write_wav(b"\x00\x00" * (21 * 16000 + 1))
        with self.assertRaisesRegex(ValueError, "21-second"):
            worker.read_audio(self.path)

    def test_empty_file_returns_empty_audio(self):
        self.write_wav(b"")
        self.assertEqual(len(worker.read_audio(self.path)), 0)

    def test_refinement_reads_exact_range_without_loading_full_recording(self):
        self.write_wav(struct.pack("<h", 100) * 16000 + struct.pack("<h", 200) * 16000)
        result = worker.read_refinement_audio(self.path, 16000, 16000)
        self.assertEqual(len(result), 16000)
        self.assertTrue((result == 200 / 32768).all())

    def test_refinement_enforces_bounds_and_rejects_invalid_ranges(self):
        self.write_wav(b"\x00\x00" * (61 * 16000))
        self.assertEqual(len(worker.read_refinement_audio(self.path, 16000, 60 * 16000)), 60 * 16000)
        with self.assertRaisesRegex(ValueError, "60-second"):
            worker.read_refinement_audio(self.path, 0, 60 * 16000 + 1)
        for start, count in [(-1, 100), (0, 0), (61 * 16000, 1), (True, 100), (0, 1.5)]:
            with self.subTest(start=start, count=count), self.assertRaises(ValueError):
                worker.read_refinement_audio(self.path, start, count)

    def test_missing_or_malformed_file_raises(self):
        with self.assertRaises(FileNotFoundError):
            worker.read_audio(self.path)
        self.path.write_bytes(b"invalid wav")
        with self.assertRaises(wave.Error):
            worker.read_audio(self.path)


class PhysicalFootprintTests(unittest.TestCase):
    def test_memory_limit_uses_installed_ram(self):
        for gib in (8, 16, 24):
            ram = gib * 2**30
            with patch.dict(os.environ, {"LOCALVERBATIM_RAM_BYTES": str(ram), "LOCALVERBATIM_MEMORY_LIMIT_PERCENT": ""}):
                self.assertEqual(worker.memory_limit(), ram * 75 // 100)

    def test_configured_memory_limit_and_live_monitor_update(self):
        ram = 16000
        with patch.dict(os.environ, {"LOCALVERBATIM_RAM_BYTES": str(ram), "LOCALVERBATIM_MEMORY_LIMIT_PERCENT": "75"}):
            self.assertEqual(worker.memory_limit(), 12000)
            self.assertEqual(worker.memory_limit(10), 8000)
            self.assertEqual(worker.memory_limit(100), 15200)
            with patch.dict(worker.LIMIT_STATE), patch.object(worker, "peak", 0):
                worker.update_memory_limit()
                with (patch.object(worker, "footprint", return_value=11000),
                      patch.object(worker.time, "sleep", side_effect=lambda _: worker.update_memory_limit(65)),
                      patch.object(worker, "emit") as emit,
                      patch.object(worker.os, "_exit", side_effect=SystemExit(75))):
                    with self.assertRaises(SystemExit) as error:
                        worker.monitor()
                self.assertEqual(error.exception.code, 75)
                self.assertEqual(emit.call_args.args, ("error",))
                self.assertIn("65% 上限时自动暂停，当前录音会继续完整保存", emit.call_args.kwargs["message"])
                self.assertTrue(emit.call_args.kwargs["fatal"])

    def test_darwin_physical_footprint_is_readable_and_positive(self):
        self.assertGreater(worker.footprint(), 0)


class RecognitionQualityTests(unittest.TestCase):
    class FakeModel:
        def __init__(self, outputs):
            self.outputs = iter(outputs)
            self.calls = []

        def generate(self, data, **kwargs):
            from types import SimpleNamespace
            self.calls.append((len(data), kwargs))
            text, tokens = next(self.outputs)
            return SimpleNamespace(text=text, generation_tokens=tokens)

    def test_normal_repetitions_are_unchanged_without_retry(self):
        import numpy as np
        text = 'Okay, okay. 行行行，问题不大，问题不大。'
        model = self.FakeModel([(text, 30)])
        parts, quality = worker.recognize_guarded(model, np.ones(16000), '', {'hotwords': ['inventory']}, False, lambda: None)
        self.assertEqual(parts[0]['text'], text)
        self.assertIsNone(quality)
        self.assertEqual(len(model.calls), 1)

    def test_loop_retries_audio_without_prompt_and_preserves_failed_output(self):
        import numpy as np
        bad = 'Hello. ' + 'Okay. ' * 200
        good = 'Hello. 纸杯已经放好，午餐清单在桌上。'
        model = self.FakeModel([(bad, 768), (good, 40)])
        parts, quality = worker.recognize_guarded(model, np.ones(480000), '', {'system_prompt': 'context', 'hotwords': ['term']}, True, lambda: None)
        self.assertEqual(parts[0]['text'], good)
        self.assertEqual(model.calls[0][0], model.calls[1][0])
        self.assertNotIn('hotwords', model.calls[1][1])
        self.assertNotIn('system_prompt', model.calls[1][1])
        self.assertEqual(quality['attempts'][0]['text'], bad.strip())
        self.assertEqual(quality['status'], 'recovered')

    def test_non_english_phrase_loops_and_truncated_output_are_detected(self):
        self.assertEqual(worker.quality_problem('谢谢观看' * 30), 'repetition_loop')
        self.assertEqual(worker.quality_problem('unique words', 512, 512), 'token_budget_exhausted')
        self.assertIsNone(worker.quality_problem('好，好，好。Yes, yes, yes.'))

    def test_unrecoverable_loop_is_not_returned_as_a_success(self):
        import numpy as np
        bad = 'Okay. ' * 200
        model = self.FakeModel([(bad, 512), (bad, 512), (bad, 384)])
        with self.assertRaises(worker.RecognitionQualityError) as error:
            worker.recognize_guarded(model, np.ones(16000), '', {}, False, lambda: None)
        self.assertEqual(error.exception.quality['status'], 'failed')
        self.assertEqual(len(error.exception.quality['attempts']), 3)
        self.assertEqual(model.calls[-1][1]['repetition_penalty'], 1.1)

    def test_short_retry_covers_all_audio_and_preserves_real_words(self):
        import numpy as np
        data = np.full(30 * 16000, 0.2, dtype=np.float32)
        spans = worker.retry_spans(data)
        np.testing.assert_array_equal(np.concatenate([data[a:b] for a, b in spans]), data)
        self.assertTrue(all(0 < b - a <= 12 * 16000 for a, b in spans))
        bad = 'Okay. ' * 100
        model = self.FakeModel([(bad, 768), (bad, 768), ('第一段', 5), ('second part', 6), ('最后一段', 5)])
        parts, quality = worker.recognize_guarded(model, data, '', {}, True, lambda: None)
        self.assertEqual([p['text'] for p in parts], ['第一段', 'second part', '最后一段'])
        self.assertEqual([(p['start'], p['end']) for p in parts], [(0, 10), (10, 20), (20, 30)])
        self.assertEqual(quality['status'], 'recovered')


class RefinementBatchTests(unittest.TestCase):
    def test_batched_helper_contract_and_per_item_retries(self):
        import numpy as np
        from mlx_audio.stt.models.qwen3_asr.qwen3_asr import Qwen3ASRModel

        bad = "Okay. " * 100
        model = RecognitionQualityTests.FakeModel([(bad, 768), ("Recovered", 10), (bad, 768), (bad, 384)])
        model.extract_language = lambda text: Qwen3ASRModel.extract_language(model, text)
        model._generate_chunks_batched = Mock(return_value=(
            ["language Chinese<asr_text> 第一段 ", bad, "", "language English<asr_text> Final clip"],
            [20, 768, 0, 14], [0, 0, 0, 0], [True, True, False, True],
        ))
        audios = [np.full(length, .1, dtype=np.float32) for length in (8000, 16000, 24000, 16000)]
        clear_cache = Mock()
        results = worker.recognize_refinement_batch(model, audios, "", {"system_prompt": "Context", "hotwords": ["API"]}, clear_cache)

        (chunks,), options = model._generate_chunks_batched.call_args
        self.assertEqual([len(audio) for audio, _ in chunks], [16000, 16000, 24000, 16000])
        self.assertTrue(all(offset == 0.0 for _, offset in chunks))
        np.testing.assert_array_equal(chunks[0][0][:8000], audios[0])
        self.assertFalse(chunks[0][0][8000:].any())
        self.assertEqual(options["max_tokens"], 1024 * 4)
        self.assertEqual(options["batch_size"], 4)
        self.assertEqual(options["system_prompt"], "Context\nAPI")
        self.assertIsNone(options["language"])
        self.assertIsNone(options["logits_processors"])
        self.assertFalse(options["verbose"])
        self.assertTrue(callable(options["sampler"]))

        self.assertEqual(results[0], ("第一段", [{"start": 0.0, "end": 0.5, "text": "第一段"}], None, None))
        self.assertEqual(results[1][0], "Recovered")
        quality = results[1][2]
        self.assertEqual(quality["status"], "recovered")
        self.assertEqual([a["strategy"] for a in quality["attempts"]], ["batched_original", "without_hints", "short_retry"])
        self.assertEqual(results[2][:3], (None, [], None))
        self.assertIsInstance(results[2][3], worker.RecognitionQualityError)
        self.assertEqual(results[2][3].quality["attempts"][0]["problem"], "token_budget_exhausted")
        self.assertEqual(results[3][0], "Final clip")
        self.assertEqual([length for length, _ in model.calls], [16000, 16000, 24000, 24000])
        self.assertNotIn("hotwords", model.calls[0][1])
        self.assertEqual(model.calls[1][1]["repetition_penalty"], 1.1)
        self.assertEqual(clear_cache.call_count, 5)

    def test_single_item_and_models_without_batch_helper_use_guarded_recognition(self):
        import numpy as np
        audio = np.ones(16000, dtype=np.float32)
        model = RecognitionQualityTests.FakeModel([("One", 10), ("Two", 10), ("Three", 10)])
        fallback = worker.recognize_refinement_batch(model, [audio, audio], "English", {"hotwords": ["API"]}, Mock())
        self.assertEqual([item[0] for item in fallback], ["One", "Two"])
        model._generate_chunks_batched = Mock()
        single = worker.recognize_refinement_batch(model, [audio], "English", {}, Mock())
        self.assertEqual(single[0][0], "Three")
        model._generate_chunks_batched.assert_not_called()
        self.assertTrue(all(options["batch_size"] == 1 for _, options in model.calls))
        self.assertEqual(model.calls[0][1]["hotwords"], ["API"])

    def test_batch_helper_exception_still_clears_cache(self):
        import numpy as np
        audio = np.ones(16000, dtype=np.float32)
        model = Mock()
        model._generate_chunks_batched.side_effect = RuntimeError("batch failed")
        clear_cache = Mock()
        with self.assertRaisesRegex(RuntimeError, "batch failed"):
            worker.recognize_refinement_batch(model, [audio, audio], "English", {}, clear_cache)
        clear_cache.assert_called_once_with()

    def test_worker_protocol_reports_items_in_order_and_handles_batch_errors(self):
        import numpy as np
        import mlx.core as mx
        from mlx_audio import stt

        def batch(*ids, **extra):
            return {"mode": "refinement_batch", "language": "Chinese", **extra, "items": [
                {"id": item_id, "path": item_id, "start_frame": 0, "frame_count": 16000}
                for item_id in ids
            ]}

        commands = [
            {"command": "set_memory_limit", "percent": 65},
            batch("voice", "missing", "silence"),
            batch("invalid-1", "invalid-2", vocabulary=["invalid hint"]),
            batch("backend-1", "silent-peer", "backend-2"),
            {"command": "shutdown"},
        ]
        stdin = io.StringIO("\n".join(map(json.dumps, commands)))
        voiced = np.full(16000, .1, dtype=np.float32)
        with tempfile.TemporaryDirectory() as folder:
            Path(folder, "config.json").touch()
            with (patch.object(worker.sys, "argv", ["worker.py", "--model", folder]),
                  patch.object(worker.sys, "stdin", stdin),
                  patch.object(worker.threading, "Thread"),
                  patch.object(worker, "footprint", return_value=100),
                  patch.object(worker, "emit") as emit,
                  patch.object(worker, "read_refinement_audio", side_effect=[
                      voiced, FileNotFoundError("missing clip"), np.zeros_like(voiced), voiced, np.zeros_like(voiced), voiced,
                  ]),
                  patch.object(worker, "recognize_refinement_batch", side_effect=[
                      [("Recognized", [{"start": 0, "end": 1, "text": "Recognized"}],
                        {"status": "recovered", "attempts": [{"start": 0, "end": 1}]}, None)],
                      RuntimeError("batch backend failed"),
                  ]) as decode,
                  patch.dict(worker.LIMIT_STATE),
                  patch.dict(os.environ, {"LOCALVERBATIM_RAM_BYTES": "100000", "LOCALVERBATIM_MEMORY_LIMIT_PERCENT": "80"}),
                  patch.object(mx, "set_memory_limit") as mlx_limit,
                  patch.object(mx, "set_cache_limit"),
                  patch.object(mx, "eval"),
                  patch.object(stt, "load")):
                self.assertEqual(worker.main(), 0)
                self.assertEqual(worker.LIMIT_STATE, {"bytes": 65000, "percent": 65})

        self.assertEqual([call.args[0] for call in mlx_limit.call_args_list], [68000, 55250])
        ready = next(call.kwargs for call in emit.call_args_list if call.args[0] == "ready")
        self.assertTrue(ready["supports_batch"])
        replies = [(call.args[0], call.kwargs) for call in emit.call_args_list if "id" in call.kwargs]
        self.assertEqual([(kind, event["id"]) for kind, event in replies], [
            ("result", "voice"), ("error", "missing"), ("result", "silence"), ("error", "invalid-1"), ("error", "invalid-2"),
            ("error", "backend-1"), ("result", "silent-peer"), ("error", "backend-2"),
        ])
        self.assertEqual(replies[0][1]["quality"], {"status": "recovered", "attempts": [{"start": 0, "end": 1}]})
        self.assertEqual(replies[1][1]["message"], "missing clip")
        self.assertEqual(replies[2][1]["text"], "")
        self.assertEqual(replies[2][1]["language"], "Chinese")
        self.assertEqual([len(call.args[1]) for call in decode.call_args_list], [1, 2])
        self.assertTrue(all(not event["fatal"] for kind, event in replies if kind == "error"))


class VoicedIslandTests(unittest.TestCase):
    def test_silence_and_short_clicks_never_call_asr(self):
        import numpy as np
        audio = np.zeros(60 * 16000, dtype=np.float32)
        audio[4000] = 0.9
        audio[19840:19840 + 6 * 320] = 0.3
        model = Mock()
        for refining in (True, False):
            self.assertEqual(worker.recognize_islands(model, audio, "", {}, refining, Mock()), ("", [], None))
        model.generate.assert_not_called()

    def test_detects_quiet_speech_and_keeps_continuous_speech(self):
        import numpy as np
        quiet = np.zeros(16000, dtype=np.float32)
        quiet[3200:5760] = 0.009
        self.assertEqual(worker.voiced_islands(quiet), [(0, 11360)])
        voiced = np.full(60 * 16000, 0.019, dtype=np.float32)
        self.assertEqual(worker.voiced_islands(voiced, refining=True), [(0, len(voiced))])
        model = RecognitionQualityTests.FakeModel([("Sixty seconds.", 12)])
        text, parts, _ = worker.recognize_islands(model, voiced, "", {}, True, Mock())
        self.assertEqual(text, "Sixty seconds.")
        self.assertEqual(parts[0]["end"], 60)
        self.assertEqual(model.calls[0][1]["chunk_duration"], 60.0)
        self.assertEqual(model.calls[0][1]["max_tokens"], 1024)

    def test_batch_recognizes_flattened_islands_and_restores_relative_offsets(self):
        import numpy as np
        voice = np.zeros(10 * 16000, dtype=np.float32)
        voice[16000:32000] = voice[96000:112000] = .05
        items = [{"id": name, "path": name, "start_frame": 160000, "frame_count": len(voice)}
                 for name in ("silence", "speech")]
        sent = set()
        with (patch.object(worker, "read_refinement_audio", side_effect=[np.zeros_like(voice), voice]),
              patch.object(worker, "footprint", return_value=0),
              patch.object(worker, "emit") as emit,
              patch.object(worker, "recognize_refinement_batch", return_value=[
                  ("First", [{"start": 0.1, "end": 0.9, "text": "First"}], None, None),
                  ("Second", [{"start": 0.2, "end": 1.0, "text": "Second"}], None, None),
              ]) as recognize):
            worker.run_refinement_batch(Mock(), {}, items, sent, Mock())
        self.assertEqual(sent, {"silence", "speech"})
        self.assertEqual(len(recognize.call_args.args[1]), 2)
        self.assertEqual(emit.call_args_list[0].kwargs["parts"], [])
        self.assertEqual(emit.call_args_list[1].kwargs["parts"], [
            {"start": .75, "end": 1.55, "text": "First"}, {"start": 5.85, "end": 6.65, "text": "Second"},
        ])


class ForcedAlignmentTests(unittest.TestCase):
    @staticmethod
    def item(text, start, end):
        return SimpleNamespace(text=text, start_time=start, end_time=end)

    def test_english_preserves_punctuation_and_splits_after_long_sentences(self):
        import numpy as np
        audio = np.zeros(14 * 16000, dtype=np.float32)
        text = 'We used 0.6, e.g. here.  “Next step!”'
        aligned = [self.item(word, start, end) for word, start, end in [
            ("We", .1, 1), ("used", 1, 2), ("06", 2, 3), ("eg", 3, 6.5),
            ("here", 6.8, 7.3), ("Next", 8.2, 9), ("step", 9, 14.5)]]
        aligner = Mock()
        aligner.generate.return_value = SimpleNamespace(items=aligned)
        self.assertEqual(worker.align_island_to_parts(aligner, audio, text, 2), [
            {"start": 2.1, "end": 9.3, "text": 'We used 0.6, e.g. here.'},
            {"start": 10.2, "end": 16, "text": '“Next step!”'},
        ])
        self.assertEqual(aligner.generate.call_args.kwargs["language"], "English")

    def test_chinese_silence_and_fallback(self):
        import numpy as np
        audio = np.zeros(5 * 16000, dtype=np.float32)
        text = "你好，我在。"
        aligner = Mock()
        aligner.generate.return_value = SimpleNamespace(items=[
            self.item("你", -.3, .24), self.item("好", .2, .48),
            self.item("我", 1.6, 2), self.item("在", 2, 2.5),
        ])
        self.assertEqual(worker.align_island_to_parts(aligner, audio, text, .5), [
            {"start": .5, "end": .98, "text": "你好，"}, {"start": 2.1, "end": 3, "text": "我在。"},
        ])
        self.assertEqual(aligner.generate.call_args.kwargs["language"], "Chinese")
        for mismatched in ([], [self.item("他", 0, 1)]):
            aligner.generate.return_value = SimpleNamespace(items=mismatched)
            self.assertEqual(worker.align_island_to_parts(aligner, audio, text, .5),
                             [{"start": .5, "end": 5.5, "text": text}])
        aligner.generate.side_effect = RuntimeError("unavailable")
        self.assertEqual(worker.align_island_to_parts(aligner, audio, text, .5)[0]["end"], 5.5)

    def test_long_unpunctuated_turn_splits_at_largest_pause(self):
        import numpy as np
        audio = np.zeros(30 * 16000, dtype=np.float32)
        tokens = [self.item("word", t, t + 1.95) for t in (0, 2, 4, 6.6, 8.6, 10.6, 13.4, 15.4, 17.4, 19.4, 21.4, 23.4)]
        aligner = Mock()
        aligner.generate.return_value = SimpleNamespace(items=tokens)
        parts = worker.align_island_to_parts(aligner, audio, " ".join(["word"] * len(tokens)), 0)
        self.assertEqual([(part["start"], part["end"]) for part in parts], [(0, 12.55), (13.4, 25.35)])

    def test_adjacent_sentences_stay_together_when_each_is_under_twenty_two_seconds(self):
        import numpy as np
        audio = np.zeros(25 * 16000, dtype=np.float32)
        text = "Short lead. Words will follow in the same final part."
        times = [(0, 2), (2, 5), (5.1, 7), (7, 9), (9.7, 12), (12, 15),
                 (15, 17), (17, 19), (19, 21), (21, 24)]
        aligner = Mock()
        aligner.generate.return_value = SimpleNamespace(items=[
            self.item(word.rstrip("."), start, end) for word, (start, end) in zip(text.split(), times, strict=True)
        ])
        self.assertEqual(worker.align_island_to_parts(aligner, audio, text, 0),
                         [{"start": 0, "end": 24, "text": text}])

    def test_insufficient_memory_skips_loading(self):
        from mlx_audio import stt
        with tempfile.TemporaryDirectory() as folder:
            Path(folder, "config.json").touch()
            with (patch.object(worker, "footprint", return_value=1_000_000_000),
                  patch.dict(worker.LIMIT_STATE, bytes=2_800_000_000),
                  patch.object(stt, "load") as load):
                self.assertIsNone(worker.get_aligner(folder))
                load.assert_not_called()

    def test_split_parts_keep_raw_transcript_formatting(self):
        import numpy as np
        text = "好的。继续。"
        audio = np.full(4 * 16000, .02, dtype=np.float32)
        model = RecognitionQualityTests.FakeModel([(text, 10)])
        aligner = Mock()
        aligner.generate.return_value = SimpleNamespace(items=[
            self.item("好", .1, .2), self.item("的", .2, .5),
            self.item("继", 1.6, 2), self.item("续", 2, 2.5),
        ])
        with patch.object(worker, "get_aligner", return_value=aligner):
            raw, parts, quality = worker.recognize_islands(model, audio, "", {}, True, Mock(), "local")
        self.assertEqual(raw, text)
        self.assertEqual([part["text"] for part in parts], ["好的。", "继续。"])
        self.assertIsNone(quality)


class PauseBoundaryTests(unittest.TestCase):
    def test_brief_interjections_keep_following_sentence_context(self):
        import numpy as np
        audio = np.r_[np.full(9600, .1), np.zeros(16000),
                      np.full(12800, .1), np.zeros(16000),
                      np.full(96000, .1)].astype(np.float32)
        self.assertEqual(worker.recognition_spans(audio), [(0, len(audio))])

    def test_language_switch_pause_splits_but_preserves_every_sample(self):
        import numpy as np
        audio = np.r_[np.zeros(32000), np.full(48000, .1),
                      np.zeros(16000), np.full(32000, .05), np.zeros(16000)].astype(np.float32)
        spans = worker.recognition_spans(audio)
        self.assertEqual(len(spans), 2)
        self.assertEqual(spans[0][1], 88000)
        self.assertEqual(spans[0][0], 0)
        self.assertEqual(spans[1][1], len(audio))
        np.testing.assert_array_equal(np.concatenate([audio[start:end] for start, end in spans]), audio)

    def test_short_pause_does_not_fragment_a_sentence(self):
        import numpy as np
        audio = np.r_[np.full(32000, .1), np.zeros(4800), np.full(32000, .1)].astype(np.float32)
        self.assertEqual(worker.recognition_spans(audio), [(0, len(audio))])

    def test_leading_and_trailing_silence_do_not_make_empty_utterances(self):
        import numpy as np
        audio = np.r_[np.zeros(48000), np.full(32000, .1), np.zeros(96000)].astype(np.float32)
        self.assertEqual(worker.recognition_spans(audio), [(0, len(audio))])

    def test_quiet_speech_is_not_treated_as_the_gap(self):
        import numpy as np
        audio = np.r_[np.full(32000, .0008), np.zeros(16000), np.full(32000, .0006)].astype(np.float32)
        self.assertEqual(worker.recognition_spans(audio), [(0, 40000), (40000, len(audio))])


class VocabularyTests(unittest.TestCase):
    def test_empty_hints_preserve_default_model_behavior(self):
        self.assertEqual(worker.parse_recognition_hints({}), {})
        self.assertEqual(worker.parse_recognition_hints({"vocabulary": " , \n", "context": "  "}), {})

    def test_multilingual_terms_preserve_phrases_and_deduplicate(self):
        result = worker.parse_recognition_hints({"vocabulary": "API, CSV导出\ninventory，project plan;api、货架号", "context": " 库存计划例会 "})
        self.assertEqual(result["hotwords"], ["API", "CSV导出", "inventory", "project plan", "货架号"])
        self.assertEqual(result["system_prompt"], "库存计划例会")

    def test_hint_sizes_are_bounded(self):
        terms = ",".join("term" + str(index) for index in range(100))
        result = worker.parse_recognition_hints({"vocabulary": terms, "context": "x" * 2000})
        self.assertEqual(len(result["hotwords"]), 40)
        self.assertEqual(len(result["system_prompt"]), 1000)
        self.assertEqual(len(worker.parse_recognition_hints({"vocabulary": "x" * 5000})["hotwords"][0]), 80)

    def test_invalid_hint_shapes_are_rejected(self):
        with self.assertRaises(ValueError):
            worker.parse_recognition_hints({"vocabulary": ["API"]})


if __name__ == "__main__":
    unittest.main()
