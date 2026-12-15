# Vox

Hold-Option macOS menu bar dictation tool built for multimodal AI agents + fast local transcription.

## How it works

Hold **Right Option** (configurable in `~/.config/vox/config.json`) to record. A floating HUD pill shows the resolved target in real time:

- **Ghostty + `herdr` focused pane running `codex`** → saves clip to `~/.local/share/vox/clips/` and pastes the file path (no ASR loaded).
- **Ghostty + `herdr` focused pane running `agy`** → saves clip to `~/.local/share/vox/clips/` and pastes the file path (no ASR loaded).
- **Codex Desktop** → saves clip and pastes it as a file attachment (`NSURL` on `NSPasteboard` + `Cmd+V`, no ASR loaded).
- **Everything else** (plain shell, browser, Slack, notes) → pre-warms local MLX ASR while you speak, transcribes on release, and pastes text.

Press **Escape** while holding Option to cancel. Option+Arrow / Option+Backspace chords pass through untouched.

## Build & Run

```bash
chmod +x scripts/build-app.sh
./scripts/build-app.sh
open dist/Vox.app
```

On first launch, grant **Microphone** and **Accessibility** permissions (needed for the global Option monitor and `Cmd+V` paste).

## Pre-install Python MLX worker environment (optional)

`Vox` runs the worker via `uv run --project <workerDir> python server.py`. To pre-warm the venv once so the first transcription doesn't wait for package downloads:

```bash
cd worker && uv sync
```

## Configuration

Auto-created on first launch at `~/.config/vox/config.json`.

Supported models in `asr.model`:
- `mlx-community/parakeet-tdt-0.6b-v3` (default — fastest, English + EU)
- `mlx-community/Qwen3-ASR-0.6B-4bit` or `mlx-community/Qwen3-ASR-1.7B-4bit` (strongest accuracy/multilingual)
- `mlx-community/moonshine-base-mlx` (ultra-lightweight)

Set `asr.idleUnloadSeconds` to `0` to keep the model warm indefinitely, or e.g. `1800` (30 min).

## Allowing Codex & `agy` to read `~/.local/share/vox/clips` without prompts

- **Codex CLI / Desktop:** When an audio file is attached in the prompt, the Codex client reads the file before sending it to the model (outside the tool sandbox). If you also want sandboxed commands to access the directory, add it under `sandbox_workspace_write.writable_roots` in `~/.codex/config.toml` (read access is already allowed by default on macOS).
- **`agy` (Antigravity CLI):** Add `read_file` / workspace access either by launching with `--add-dir ~/.local/share/vox/clips` (e.g. in your `herdr` agent command) or ensuring `~/.local/share/vox/clips` (or `~`) is in `trustedWorkspaces` in `~/.gemini/antigravity-cli/settings.json`.
