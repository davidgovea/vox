import unittest

import numpy as np

from server import (
    MOONSHINE_MAX_CHUNK_S,
    SAMPLE_RATE,
    chunk_audio_silence_aware,
    collapse_repetition_loop,
    normalize_quiet_audio,
)


class WorkerReliabilityTests(unittest.TestCase):
    def test_short_audio_stays_single_chunk(self) -> None:
        audio = np.ones(int(18.0 * SAMPLE_RATE), dtype=np.float32) * 0.1
        spans = chunk_audio_silence_aware(audio, sr=SAMPLE_RATE)
        self.assertEqual(spans, [(0, audio.size)])

    def test_long_audio_splits_at_silent_pauses(self) -> None:
        # 65s audio with loud speech (0.2) and 0.5s silent pauses at 19.0s and 39.0s
        total = int(65.0 * SAMPLE_RATE)
        audio = np.full(total, 0.2, dtype=np.float32)
        audio[int(18.75 * SAMPLE_RATE) : int(19.25 * SAMPLE_RATE)] = 0.0
        audio[int(38.75 * SAMPLE_RATE) : int(39.25 * SAMPLE_RATE)] = 0.0
        audio[int(56.75 * SAMPLE_RATE) : int(57.25 * SAMPLE_RATE)] = 0.0

        spans = chunk_audio_silence_aware(audio, sr=SAMPLE_RATE)
        self.assertGreaterEqual(len(spans), 3)
        # Contiguous coverage with zero gaps/overlaps
        self.assertEqual(spans[0][0], 0)
        self.assertEqual(spans[-1][1], total)
        for prev, curr in zip(spans, spans[1:]):
            self.assertEqual(prev[1], curr[0])
        for start, end in spans:
            self.assertLessEqual((end - start) / SAMPLE_RATE, MOONSHINE_MAX_CHUNK_S + 0.1)

        # First cut should land inside the 18.75s-19.25s silence window
        first_cut_s = spans[0][1] / SAMPLE_RATE
        self.assertGreaterEqual(first_cut_s, 18.75)
        self.assertLessEqual(first_cut_s, 19.25)

    def test_normalize_quiet_audio_boosts_quiet_speech_not_silence(self) -> None:
        silence = np.full(1600, 0.0005, dtype=np.float32)
        out_silence = normalize_quiet_audio(silence)
        np.testing.assert_array_equal(out_silence, silence)

        quiet = np.full(1600, 0.02, dtype=np.float32)
        out_quiet = normalize_quiet_audio(quiet)
        self.assertGreater(float(np.max(np.abs(out_quiet))), 0.1)
        self.assertLessEqual(float(np.max(np.abs(out_quiet))), 0.46)

        loud = np.full(1600, 0.6, dtype=np.float32)
        out_loud = normalize_quiet_audio(loud)
        np.testing.assert_array_equal(out_loud, loud)

    def test_collapse_repetition_loop(self) -> None:
        spam = " ".join(["testing"] * 18)
        self.assertEqual(collapse_repetition_loop(spam), "testing")

        phrase_loop = "hello world " + " ".join(["this is a test"] * 6)
        self.assertEqual(
            collapse_repetition_loop(phrase_loop),
            "hello world this is a test this is a test",
        )

        normal = "It was very very good and I want to keep this normal sentence."
        self.assertEqual(collapse_repetition_loop(normal), normal)


if __name__ == "__main__":
    unittest.main()
