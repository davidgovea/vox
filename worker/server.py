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
import sys
import threading
import time
from typing import Any


def log(msg: str) -> None:
    print(msg, file=sys.stderr, flush=True)


class MLXActor:
    """Single-thread actor owning all MLX state and streams."""

    def __init__(self) -> None:
        self._queue: queue.Queue[tuple[str, dict[str, Any], queue.Queue[dict[str, Any]] | None]] = queue.Queue()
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
                    self._idle_unload_seconds = int(payload.get("idle_unload_seconds", 1800))
                    self._load(model)
                    resp = {"ok": True, "status": "ready"}
                elif cmd == "transcribe":
                    model = payload["model"]
                    path = payload["path"]
                    self._idle_unload_seconds = int(payload.get("idle_unload_seconds", 1800))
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
            log(f"Idle timeout ({self._idle_unload_seconds}s) reached; unloading {self._model_id}")
            self._unload()

    def _unload(self) -> None:
        self._model = None
        self._model_id = None
        self._backend = None
        gc.collect()
        try:
            import mlx.core as mx  # type: ignore

            if hasattr(mx, "clear_cache"):
                mx.clear_cache()
            elif hasattr(mx, "metal") and hasattr(mx.metal, "clear_cache"):
                mx.metal.clear_cache()
        except Exception:
            pass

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
            self._backend = "mlx_audio"

        self._model_id = model_id
        self._last_used = time.monotonic()
        load_ms = int((time.monotonic() - t0) * 1000)
        log(f"Loaded {model_id} in {load_ms}ms")
        return load_ms

    def _transcribe(self, audio_path: str, model_id: str) -> dict[str, Any]:
        load_ms = self._load(model_id)

        t0 = time.monotonic()
        if self._backend == "parakeet_mlx":
            result = self._model.transcribe(audio_path)
            text = getattr(result, "text", str(result))
        else:
            result = self._model.generate(audio_path)
            text = getattr(result, "text", str(result))

        self._last_used = time.monotonic()
        elapsed_ms = int((time.monotonic() - t0) * 1000)
        return {
            "ok": True,
            "text": text.strip(),
            "elapsed_ms": elapsed_ms,
            "load_ms": load_ms,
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
