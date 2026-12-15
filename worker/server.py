#!/usr/bin/env python3
"""Persistent MLX ASR worker for Vox.

Speaks newline-delimited JSON over stdin/stdout:
  {"cmd": "warmup", "model": "...", "idle_unload_seconds": 1800}
  {"cmd": "transcribe", "path": "/path/to/clip.wav", "model": "..."}
  {"cmd": "unload"}
  {"cmd": "status"}
"""

from __future__ import annotations

import gc
import json
import sys
import threading
import time
from typing import Any


def log(msg: str) -> None:
    print(msg, file=sys.stderr, flush=True)


class ModelManager:
    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._model_id: str | None = None
        self._backend: str | None = None
        self._model: Any = None
        self._last_used: float = 0.0
        self._idle_unload_seconds: int = 1800
        self._stop_event = threading.Event()
        self._reaper = threading.Thread(target=self._idle_reaper, daemon=True)
        self._reaper.start()

    def _idle_reaper(self) -> None:
        while not self._stop_event.wait(15.0):
            with self._lock:
                if (
                    self._model is not None
                    and self._idle_unload_seconds > 0
                    and (time.monotonic() - self._last_used) >= self._idle_unload_seconds
                ):
                    log(f"Idle timeout ({self._idle_unload_seconds}s) reached; unloading {self._model_id}")
                    self._unload_locked()

    def _unload_locked(self) -> None:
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

    def _load_locked(self, model_id: str) -> int:
        if self._model is not None and self._model_id == model_id:
            self._last_used = time.monotonic()
            return 0

        if self._model is not None:
            self._unload_locked()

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

    def warmup_async(self, model_id: str, idle_unload_seconds: int) -> str:
        with self._lock:
            self._idle_unload_seconds = idle_unload_seconds
            if self._model is not None and self._model_id == model_id:
                self._last_used = time.monotonic()
                return "ready"

        def _bg() -> None:
            with self._lock:
                try:
                    self._load_locked(model_id)
                except Exception as exc:
                    log(f"Warmup failed for {model_id}: {exc}")

        threading.Thread(target=_bg, daemon=True).start()
        return "warming"

    def transcribe(self, audio_path: str, model_id: str, idle_unload_seconds: int) -> dict[str, Any]:
        with self._lock:
            self._idle_unload_seconds = idle_unload_seconds
            load_ms = self._load_locked(model_id)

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

    def unload(self) -> dict[str, Any]:
        with self._lock:
            self._unload_locked()
        return {"ok": True, "loaded": False}

    def status(self) -> dict[str, Any]:
        with self._lock:
            return {
                "ok": True,
                "loaded": self._model is not None,
                "model": self._model_id,
                "backend": self._backend,
                "idle_unload_seconds": self._idle_unload_seconds,
            }


def main() -> None:
    manager = ModelManager()
    for raw_line in sys.stdin:
        line = raw_line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
            cmd = req.get("cmd")
            if cmd == "warmup":
                model = req["model"]
                idle = int(req.get("idle_unload_seconds", 1800))
                state = manager.warmup_async(model, idle)
                resp = {"ok": True, "status": state}
            elif cmd == "transcribe":
                model = req["model"]
                path = req["path"]
                idle = int(req.get("idle_unload_seconds", 1800))
                resp = manager.transcribe(path, model, idle)
            elif cmd == "unload":
                resp = manager.unload()
            elif cmd == "status":
                resp = manager.status()
            else:
                resp = {"ok": False, "error": f"Unknown command: {cmd}"}
        except Exception as exc:
            resp = {"ok": False, "error": str(exc)}

        sys.stdout.write(json.dumps(resp) + "\n")
        sys.stdout.flush()


if __name__ == "__main__":
    main()
