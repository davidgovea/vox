#!/usr/bin/env python3
"""ASR benchmark & eval harness for Vox.

Benchmarks local MLX ASR models (Parakeet, Moonshine, Qwen3-ASR, etc.) on real
dictation clips in isolated subprocesses so cold-load time and peak RSS RAM are
measured accurately without cross-model contamination.

Usage:
  uv run --project worker python scripts/eval_asr.py [clip1.wav clip2.wav ...]
  uv run --project worker python scripts/eval_asr.py --refs refs.json
"""

from __future__ import annotations

import argparse
import json
import re
import resource
import subprocess
import sys
import time
import wave
from pathlib import Path
from typing import Any

DEFAULT_MODELS = [
    ("Parakeet v3 (0.6B)", "mlx-community/parakeet-tdt-0.6b-v3"),
    ("Moonshine Base (61M)", "UsefulSensors/moonshine-base"),
    ("Qwen3-ASR 0.6B (4-bit)", "mlx-community/Qwen3-ASR-0.6B-4bit"),
]


def wav_duration_sec(path: Path) -> float:
    try:
        with wave.open(str(path), "rb") as w:
            return w.getnframes() / float(w.getframerate())
    except Exception:
        return 0.0


def normalize_words(text: str) -> list[str]:
    cleaned = re.sub(r"[^a-z0-9\s']", " ", text.lower())
    return [w for w in cleaned.split() if w]


def word_error_rate(ref: str, hyp: str) -> float:
    r = normalize_words(ref)
    h = normalize_words(hyp)
    if not r:
        return 0.0 if not h else 1.0
    dp = [[0] * (len(h) + 1) for _ in range(len(r) + 1)]
    for i in range(len(r) + 1):
        dp[i][0] = i
    for j in range(len(h) + 1):
        dp[0][j] = j
    for i in range(1, len(r) + 1):
        for j in range(1, len(h) + 1):
            cost = 0 if r[i - 1] == h[j - 1] else 1
            dp[i][j] = min(
                dp[i - 1][j] + 1,      # deletion
                dp[i][j - 1] + 1,      # insertion
                dp[i - 1][j - 1] + cost,  # substitution
            )
    return dp[len(r)][len(h)] / float(len(r))


def run_single_model_worker(model_id: str, clip_paths: list[str]) -> dict[str, Any]:
    t0 = time.monotonic()
    lower = model_id.lower()
    if "parakeet" in lower:
        from parakeet_mlx import from_pretrained  # type: ignore

        model = from_pretrained(model_id)
        backend = "parakeet_mlx"
    else:
        from mlx_audio.stt.utils import load_model  # type: ignore

        model = load_model(model_id)
        backend = "mlx_audio"
    load_ms = int((time.monotonic() - t0) * 1000)

    results = []
    for p in clip_paths:
        dur = wav_duration_sec(Path(p))
        ts = time.monotonic()
        if backend == "parakeet_mlx":
            out = model.transcribe(p)
        else:
            out = model.generate(p)
        elapsed_ms = int((time.monotonic() - ts) * 1000)
        text = getattr(out, "text", str(out)).strip()
        results.append(
            {
                "clip": Path(p).name,
                "path": p,
                "duration_s": round(dur, 2),
                "elapsed_ms": elapsed_ms,
                "rtfx": round(dur / max(elapsed_ms / 1000.0, 1e-4), 1) if dur > 0 else 0.0,
                "text": text,
            }
        )

    # macOS ru_maxrss is in bytes
    peak_rss_mb = round(resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / (1024 * 1024), 1)
    return {
        "model_id": model_id,
        "load_ms": load_ms,
        "peak_rss_mb": peak_rss_mb,
        "clips": results,
    }


def main() -> None:
    parser = argparse.ArgumentParser(description="Evaluate local MLX ASR models on Vox clips")
    parser.add_argument("clips", nargs="*", help="Audio clip paths (defaults to recent clips in ~/.local/share/vox/clips)")
    parser.add_argument("--refs", help="Optional JSON mapping clip filename -> reference transcript")
    parser.add_argument("--json-out", help="Write raw JSON benchmark results to this path")
    parser.add_argument("--single-model", help=argparse.SUPPRESS)
    args = parser.parse_args()

    if args.single_model:
        res = run_single_model_worker(args.single_model, args.clips)
        print(json.dumps(res))
        return

    clips = [Path(c).expanduser() for c in args.clips]
    if not clips:
        clips_dir = Path.home() / ".local/share/vox/clips"
        clips = sorted(clips_dir.glob("*.wav"), key=lambda p: p.stat().st_mtime)[-4:]
    clips = [c for c in clips if c.exists()]
    if not clips:
        print("No clips found to evaluate.", file=sys.stderr)
        sys.exit(1)

    refs: dict[str, str] = {}
    if args.refs:
        refs = json.loads(Path(args.refs).read_text())

    all_results: list[dict[str, Any]] = []
    for label, model_id in DEFAULT_MODELS:
        print(f"==> Evaluating {label} ({model_id})...", file=sys.stderr, flush=True)
        cmd = [sys.executable, __file__, "--single-model", model_id, *[str(c) for c in clips]]
        proc = subprocess.run(cmd, capture_output=True, text=True)
        if proc.returncode != 0:
            print(f"    FAILED: {proc.stderr.strip().splitlines()[-1] if proc.stderr else 'unknown error'}", file=sys.stderr)
            all_results.append({"label": label, "model_id": model_id, "error": proc.stderr.strip()})
            continue
        # Last stdout line is the JSON payload
        payload = json.loads(proc.stdout.strip().splitlines()[-1])
        payload["label"] = label
        if refs:
            wers = []
            for item in payload["clips"]:
                if item["clip"] in refs:
                    w = word_error_rate(refs[item["clip"]], item["text"])
                    item["wer"] = round(w * 100.0, 1)
                    wers.append(w)
            if wers:
                payload["avg_wer_pct"] = round(sum(wers) / len(wers) * 100.0, 1)
        all_results.append(payload)

    if args.json_out:
        Path(args.json_out).write_text(json.dumps(all_results, indent=2))

    # Print summary Markdown table
    print("\n### Model Summary\n")
    has_wer = any("avg_wer_pct" in r for r in all_results)
    header = "| Model | Cold Load | Peak RSS | Avg Inference | Avg RTFx |" + (" Avg WER |" if has_wer else "")
    sep = "| --- | ---: | ---: | ---: | ---: |" + (" ---: |" if has_wer else "")
    print(header)
    print(sep)
    for r in all_results:
        if "error" in r:
            print(f"| {r['label']} | ERROR | - | - | - |" + (" - |" if has_wer else ""))
            continue
        avg_ms = int(sum(c["elapsed_ms"] for c in r["clips"]) / max(1, len(r["clips"])))
        avg_rtfx = round(sum(c["rtfx"] for c in r["clips"]) / max(1, len(r["clips"])), 1)
        wer_col = f" {r.get('avg_wer_pct', '-')}%" + " |" if has_wer else ""
        print(f"| {r['label']} | {r['load_ms']} ms | {r['peak_rss_mb']} MB | {avg_ms} ms | {avg_rtfx}x |{wer_col}")

    print("\n### Side-by-Side Transcripts\n")
    for c in clips:
        name = c.name
        print(f"**{name}** ({wav_duration_sec(c):.1f}s)")
        if name in refs:
            print(f"- **Raw Audio (Reference):** {refs[name]}")
        for r in all_results:
            if "error" in r:
                continue
            match = next((x for x in r["clips"] if x["clip"] == name), None)
            if match:
                wer_str = f", WER {match['wer']}%" if "wer" in match else ""
                print(f"- **{r['label']}** ({match['elapsed_ms']} ms{wer_str}): {match['text']}")
        print()


if __name__ == "__main__":
    main()
