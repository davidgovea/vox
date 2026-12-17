#!/usr/bin/env python3
"""Persistent MLX ASR worker for Vox.

All MLX model loading, inference, and unloading run on a single dedicated
worker thread (FIFO queue) so MLX per-thread streams stay consistent and
async warmups never collide with transcription.

Speaks newline-delimited JSON over stdin/stdout:
  {"cmd": "warmup", "model": "...", "idle_unload_seconds": 1800}
  {"cmd": "transcribe", "path": "/path/to/clip.wav", "model": "..."}
  {"cmd": "unload"}
  {"cmd": "status"}
"""

from __future__ import annotations

import gc
import json
import queue
import re
import sys
import threading
import time
from typing import Any

import numpy as np

SAMPLE_RATE = 16_000

# Moonshine was trained on <=30s segments (max_position_embeddings=194) and
# collapses (empty output or silent truncation) on longer single-pass inputs.
MOONSHINE_SINGLE_PASS_MAX_S = 25.0
MOONSHINE_MIN_CHUNK_S = 12.0
MOONSHINE_TARGET_CHUNK_S = 20.0
MOONSHINE_MAX_CHUNK_S = 26.0
MOONSHINE_MIN_SILENCE_RMS = 0.0004
MOONSHINE_MIN_SILENCE_PEAK = 0.003


def log(msg: str) -> None:
    print(msg, file=sys.stderr, flush=True)


def load_mono_16k(audio_path: str, sr: int = SAMPLE_RATE) -> np.ndarray:
    """Load any supported audio file (wav, m4a, etc.) as 1D float32 mono @ 16kHz."""
    try:
        from mlx_audio.audio_io import read as audio_read  # type: ignore

        audio, _ = audio_read(
            audio_path, dtype="float32", sample_rate=sr, nchannels=1
        )
        arr = np.asarray(audio, dtype=np.float32)
    except Exception:
        import soundfile as sf  # type: ignore

        arr, file_sr = sf.read(audio_path, dtype="float32", always_2d=False)
        if arr.ndim > 1:
            arr = arr.mean(axis=1)
        if file_sr != sr and len(arr) > 0:
            # Linear resample fallback if soundfile rate differs
            new_len = int(round(len(arr) * (sr / float(file_sr))))
            x_old = np.linspace(0.0, 1.0, num=len(arr), endpoint=False)
            x_new = np.linspace(0.0, 1.0, num=new_len, endpoint=False)
            arr = np.interp(x_new, x_old, arr).astype(np.float32)

    if arr.ndim > 1:
        arr = arr.reshape(-1)
    return np.ascontiguousarray(arr, dtype=np.float32)


def normalize_quiet_audio(audio: np.ndarray) -> np.ndarray:
    """Gently boost quiet studio/USB mic recordings without amplifying silence.

    Leaves normal-level audio and pure silence untouched.
    """
    if audio.size == 0:
        return audio
    peak = float(np.max(np.abs(audio)))
    if peak < 0.005 or peak >= 0.35:
        return audio
    gain = min(8.0, 0.45 / peak)
    if gain <= 1.1:
        return audio
    return np.clip(audio * gain, -1.0, 1.0).astype(np.float32, copy=False)


def chunk_audio_silence_aware(
    audio: np.ndarray,
    sr: int = SAMPLE_RATE,
    min_chunk_s: float = MOONSHINE_MIN_CHUNK_S,
    target_chunk_s: float = MOONSHINE_TARGET_CHUNK_S,
    max_chunk_s: float = MOONSHINE_MAX_CHUNK_S,
    single_pass_max_s: float = MOONSHINE_SINGLE_PASS_MAX_S,
) -> list[tuple[int, int]]:
    """Split long audio into <= max_chunk_s chunks at quietest pause points."""
    n = int(audio.size)
    if n == 0:
        return []
    if n <= int(single_pass_max_s * sr):
        return [(0, n)]

    win = max(1, int(0.15 * sr))  # 150ms RMS window for pause detection
    hop = max(1, int(0.025 * sr))  # 25ms step
    min_samples = int(min_chunk_s * sr)
    target_samples = int(target_chunk_s * sr)
    max_samples = int(max_chunk_s * sr)

    # Precompute cumulative squared energy for O(1) window RMS queries
    sq = np.empty(n + 1, dtype=np.float64)
    sq[0] = 0.0
    np.cumsum(audio.astype(np.float64) ** 2, out=sq[1:])

    chunks: list[tuple[int, int]] = []
    start = 0
    while start < n:
        remaining = n - start
        if remaining <= max_samples:
            chunks.append((start, n))
            break

        search_start = start + min_samples
        search_end = min(n - win, start + max_samples)
        if search_end <= search_start:
            cut = min(n, start + max_samples)
            chunks.append((start, cut))
            start = cut
            continue

        target = start + target_samples
        positions = np.arange(search_start, search_end + 1, hop, dtype=np.int64)
        energies = (sq[positions + win] - sq[positions]) / float(win)
        rms_vals = np.sqrt(np.maximum(energies, 0.0))
        # Tiny tie-breaker toward target_chunk_s when multiple silent pauses exist
        dist_penalty = np.abs(positions - target) / float(max_samples) * 0.0004
        best_idx = int(np.argmin(rms_vals + dist_penalty))
        cut = int(positions[best_idx]) + win // 2

        chunks.append((start, cut))
        start = cut

    return chunks


def collapse_repetition_loop(text: str) -> str:
    """Collapse pathological decoder repetition loops (e.g. 'testing testing ...').

    Only triggers when the same 1-5 word phrase repeats 4+ times consecutively,
    keeping at most 2 occurrences so natural speech ('very, very good') is untouched.
    """
    words = text.split()
    if len(words) < 6:
        return text

    norm = [re.sub(r"[^a-z0-9']+", "", w.lower()) for w in words]
    n = len(words)
    for period in range(1, 6):
        # Scan for a run of >= 4 identical consecutive n-grams of length `period`
        i = 0
        while i + period * 4 <= n:
            unit = norm[i : i + period]
            if not any(unit):
                i += 1
                continue
            repeats = 1
            while i + (repeats + 1) * period <= n and norm[
                i + repeats * period : i + (repeats + 1) * period
            ] == unit:
                repeats += 1
            if repeats >= 4:
                # Keep 2 occurrences if the loop started mid-utterance, or 1 if it's a single-word spam
                keep = 1 if period == 1 and repeats >= 6 else 2
                kept = words[: i + keep * period] + words[i + repeats * period :]
                return collapse_repetition_loop(" ".join(kept))
            i += 1
    return text


def _clear_mlx_cache() -> None:
    try:
        import mlx.core as mx  # type: ignore

        if hasattr(mx, "clear_cache"):
            mx.clear_cache()
        elif hasattr(mx, "metal") and hasattr(mx.metal, "clear_cache"):
            mx.metal.clear_cache()
    except Exception:
        pass


class MLXActor:
    """Single-thread actor owning all MLX state and streams."""

    def __init__(self) -> None:
        self._queue: queue.Queue[
            tuple[str, dict[str, Any], queue.Queue[dict[str, Any]] | None]
        ] = queue.Queue()
        self._model_id: str | None = None
        self._backend: str | None = None
        self._model: Any = None
        self._last_used: float = 0.0
        self._idle_unload_seconds: int = 1800
        self._thread = threading.Thread(target=self._run, daemon=True)
        self._thread.start()

    def submit_async(self, cmd: str, payload: dict[str, Any]) -> None:
        self._queue.put((cmd, payload, None))

    def call(self, cmd: str, payload: dict[str, Any]) -> dict[str, Any]:
        reply: queue.Queue[dict[str, Any]] = queue.Queue(maxsize=1)
        self._queue.put((cmd, payload, reply))
        return reply.get()

    def _run(self) -> None:
        while True:
            try:
                cmd, payload, reply = self._queue.get(timeout=15.0)
            except queue.Empty:
                self._maybe_unload_idle()
                continue

            if cmd == "_shutdown":
                break

            try:
                if cmd == "warmup":
                    model = payload["model"]
                    self._idle_unload_seconds = int(
                        payload.get("idle_unload_seconds", 1800)
                    )
                    self._load(model)
                    resp = {"ok": True, "status": "ready"}
                elif cmd == "transcribe":
                    model = payload["model"]
                    path = payload["path"]
                    self._idle_unload_seconds = int(
                        payload.get("idle_unload_seconds", 1800)
                    )
                    resp = self._transcribe(path, model)
                elif cmd == "unload":
                    self._unload()
                    resp = {"ok": True, "loaded": False}
                elif cmd == "status":
                    resp = {
                        "ok": True,
                        "loaded": self._model is not None,
                        "model": self._model_id,
                        "backend": self._backend,
                        "idle_unload_seconds": self._idle_unload_seconds,
                    }
                else:
                    resp = {"ok": False, "error": f"Unknown command: {cmd}"}
            except Exception as exc:
                log(f"Worker error on {cmd}: {exc}")
                resp = {"ok": False, "error": str(exc)}

            if reply is not None:
                reply.put(resp)

    def _maybe_unload_idle(self) -> None:
        if (
            self._model is not None
            and self._idle_unload_seconds > 0
            and (time.monotonic() - self._last_used) >= self._idle_unload_seconds
        ):
            log(
                f"Idle timeout ({self._idle_unload_seconds}s) reached; unloading {self._model_id}"
            )
            self._unload()

    def _unload(self) -> None:
        self._model = None
        self._model_id = None
        self._backend = None
        gc.collect()
        _clear_mlx_cache()

    def _load(self, model_id: str) -> int:
        if self._model is not None and self._model_id == model_id:
            self._last_used = time.monotonic()
            return 0

        if self._model is not None:
            self._unload()

        t0 = time.monotonic()
        lower = model_id.lower()
        if "parakeet" in lower:
            from parakeet_mlx import from_pretrained  # type: ignore

            log(f"Loading Parakeet MLX model: {model_id}")
            self._model = from_pretrained(model_id)
            self._backend = "parakeet_mlx"
        else:
            from mlx_audio.stt.utils import load_model  # type: ignore

            log(f"Loading mlx-audio STT model: {model_id}")
            self._model = load_model(model_id)
            self._backend = "moonshine" if "moonshine" in lower else "mlx_audio"

        self._model_id = model_id
        self._last_used = time.monotonic()
        load_ms = int((time.monotonic() - t0) * 1000)
        log(f"Loaded {model_id} ({self._backend}) in {load_ms}ms")
        return load_ms

    def _transcribe_moonshine_chunk(self, chunk: np.ndarray) -> str:
        dur = chunk.size / float(SAMPLE_RATE)
        if dur < 0.08:
            return ""

        peak = float(np.max(np.abs(chunk)))
        rms = float(np.sqrt(np.mean(chunk * chunk)))
        if peak < MOONSHINE_MIN_SILENCE_PEAK and rms < MOONSHINE_MIN_SILENCE_RMS:
            return ""

        max_tokens = max(24, min(256, int(dur * 7.0) + 24))
        result = self._model.generate(chunk, max_tokens=max_tokens)
        text = getattr(result, "text", str(result)).strip()
        gen_tokens = int(getattr(result, "generation_tokens", 0) or 0)

        # Fallback 1: if greedy decoding returned empty on a chunk with clear audio energy,
        # retry once with a slight temperature or split in half if it's a longer chunk.
        if not text and rms >= 0.002 and dur >= 1.0:
            if dur > 12.0:
                mid = chunk.size // 2
                left = self._transcribe_moonshine_chunk(chunk[:mid])
                right = self._transcribe_moonshine_chunk(chunk[mid:])
                return " ".join(p for p in (left, right) if p)
            retry = self._model.generate(chunk, max_tokens=max_tokens, temperature=0.2)
            text = getattr(retry, "text", str(retry)).strip()

        # Fallback 2: guard against runaway repetition loops when hitting max_tokens
        if text:
            collapsed = collapse_repetition_loop(text)
            if collapsed != text and gen_tokens >= max_tokens - 1:
                retry = self._model.generate(
                    chunk, max_tokens=max_tokens, temperature=0.2
                )
                retry_text = collapse_repetition_loop(
                    getattr(retry, "text", str(retry)).strip()
                )
                if retry_text and len(retry_text) >= len(collapsed):
                    text = retry_text
                else:
                    text = collapsed
            else:
                text = collapsed

        return text

    def _transcribe_moonshine(self, audio_path: str) -> tuple[str, int, float]:
        audio = load_mono_16k(audio_path, sr=SAMPLE_RATE)
        duration_s = audio.size / float(SAMPLE_RATE)
        if audio.size == 0:
            return "", 0, 0.0

        audio = normalize_quiet_audio(audio)
        spans = chunk_audio_silence_aware(audio, sr=SAMPLE_RATE)
        parts: list[str] = []
        for start, end in spans:
            part = self._transcribe_moonshine_chunk(audio[start:end])
            if part:
                parts.append(part)

        if len(spans) > 1:
            _clear_mlx_cache()

        text = " ".join(parts).strip()
        return text, len(spans), round(duration_s, 2)

    def _transcribe(self, audio_path: str, model_id: str) -> dict[str, Any]:
        load_ms = self._load(model_id)

        t0 = time.monotonic()
        chunks = 1
        duration_s = 0.0

        if self._backend == "parakeet_mlx":
            result = self._model.transcribe(
                audio_path, chunk_duration=120.0, overlap_duration=15.0
            )
            text = getattr(result, "text", str(result)).strip()
        elif self._backend == "moonshine":
            text, chunks, duration_s = self._transcribe_moonshine(audio_path)
        else:
            result = self._model.generate(audio_path)
            text = getattr(result, "text", str(result)).strip()

        self._last_used = time.monotonic()
        elapsed_ms = int((time.monotonic() - t0) * 1000)
        log(
            f"Transcribed ({self._backend}, dur={duration_s:.1f}s, chunks={chunks}) "
            f"-> {len(text)} chars in {elapsed_ms}ms"
        )
        return {
            "ok": True,
            "text": text,
            "elapsed_ms": elapsed_ms,
            "load_ms": load_ms,
            "chunks": chunks,
            "duration_s": duration_s,
            "model": model_id,
        }


def main() -> None:
    actor = MLXActor()
    for raw_line in sys.stdin:
        line = raw_line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
            cmd = req.get("cmd")
            if cmd == "warmup":
                actor.submit_async("warmup", req)
                resp = {"ok": True, "status": "warming"}
            else:
                resp = actor.call(str(cmd), req)
        except Exception as exc:
            resp = {"ok": False, "error": str(exc)}

        sys.stdout.write(json.dumps(resp) + "\n")
        sys.stdout.flush()


if __name__ == "__main__":
    main()
