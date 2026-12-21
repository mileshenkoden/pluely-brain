# pluely-brain — Claude Code Context

Local macOS AI assistant: `whisper.cpp` STT (`:8786`) + `brain.py` OpenAI-compatible AI proxy (`:8787`, CLI agents / local model servers / API presets + `skills/*.md` + Vision/OCR screenshot solving) + native Swift `Claude Helper.app` floating HUD (invisible on screen share via `sharingType = .none`).

## Commands
- Start full stack (STT + `brain.py` + `Claude Helper.app`): `./start.sh` (override model: `BRAIN_MODEL=sonnet ./start.sh`)
- Stop the full stack: `./stop.sh`
- Build macOS Swift helper app: `./helper/build.sh` (preserve macOS Screen Recording permission across rebuilds: `CODESIGN_IDENTITY="<cert>" ./helper/build.sh`)
- Run tests (stdlib `unittest`, no external deps):
  - `python3 -m unittest test_brain.py`
  - `python3 -m unittest helper/test_swift_logic.py`

## Current State & Key Files
- **Core backend:** `brain.py` (84 KB single-file HTTP proxy, skill loader, CLI/local/API backends, Vision + OCR fallback), `config.json` (mode `0600` — **contains local settings/keys, NEVER commit or print secrets**).
- **macOS Swift app:** `helper/{HelperApp,Models,Views,HintHUD,Capture,ScreenAndMic,MarkdownView}.swift` + `helper/build.sh`.
- **v2.0 architecture:**
  - **Streaming:** `brain.py` streams hints as OpenAI-compatible SSE (CLI engines via `Popen` stream-json; stderr/stdout closed in `finally`); the Swift `Helper` renders deltas live (~40 ms flush) in a two-tier HUD (`### Коротко по суті` / `### Детальніше`, preamble kept in tier 1).
  - **Dual STT:** local `whisper.cpp` (`:8786`) OR direct Deepgram Nova-3 WebSocket (`Capture.swift`, `language=multi` for `auto`, `utterance_end_ms=1000`, flush on `UtteranceEnd`/`stop()`). Changing `sttProvider`/`sttLanguage` restarts live capture.
  - **Auto-hints:** only on explicit `?` or a question/imperative starter in the first words; auto-triggers never cancel an active stream (manual ask / `⌘↩` does).
  - **Config safety:** `saveAndTestConfig` tests via `POST /v1/test` before saving; a failed test rolls `config` back to `lastSavedConfig`.
- **Skills (`skills/*.md`) — 5 base skills:** `interview-technical.md`, `interview-behavioral-star.md`, `interview-coding-live.md`, `sales-objections.md`, `tech-architecture.md` (`interview-concise.md` was removed in v2.0), plus optional `matan-intro-solver-full.md` (flattened 2,846-line file for Pluely's flat loader — read only targeted line ranges!).
- **Runtime logs & local assets:** `brain.log`, `whisper.log`, `models/ggml-large-v3-turbo-q5_0.bin`, `README.md`.

## Project Invariants
- Keep `brain.py` and `test_brain.py` stdlib-only (zero pip dependencies unless explicitly approved).
- Never log, echo, or commit API keys from `config.json`.
- Always run both `test_brain.py` and `helper/test_swift_logic.py` after backend or Swift helper logic changes; rebuild with `./helper/build.sh` after editing `helper/*.swift`.
- Personal/coursework skills (e.g. `skills/matan-*.md`) are gitignored — keep them local only.
