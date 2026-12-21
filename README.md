# pluely-brain

> 🇺🇦 Локальний, приватний помічник для нарад і навчання: STT на `whisper.cpp` + OpenAI-сумісний AI-проксі + нативний macOS HUD.

**A privacy-first, local-first assistant for meetings and learning on macOS.** It transcribes speech on-device with `whisper.cpp`, routes questions to the AI backend *you* choose (a local model server, a CLI agent, or any OpenAI-compatible API), and shows concise answers in a small floating HUD. Screenshots can be read with macOS Vision OCR and solved/explained on demand.

## Architecture

```mermaid
flowchart LR
    Mic[Microphone] --> H[Claude Helper.app<br/>Swift HUD]
    Scr[Screenshot<br/>⌃⌥S / ⌃⌥F] --> H
    H -- audio --> W[whisper.cpp server :8786]
    W -- text --> H
    H -- chat / vision --> B[brain.py :8787<br/>OpenAI-compatible proxy]
    B --> S[skills/*.md]
    B --> L[Local servers<br/>Ollama · LM Studio · llama.cpp · MLX]
    B --> C[CLI agents<br/>claude · gemini · qwen · codex]
    B --> A[Cloud APIs<br/>OpenAI · DeepSeek · OpenRouter · …]
    B -- SSE stream --> H
```

## Features
- **Local STT** via `whisper.cpp` (`large-v3-turbo`, quantized); optional Deepgram streaming.
- **Three backend modes:** local model servers, CLI agents, or cloud API presets (DeepSeek, OpenAI, OpenRouter, Anthropic, Gemini, custom).
- **Streaming answers** (OpenAI-compatible SSE) in a two-tier HUD: short summary first, details below.
- **Skills:** plain Markdown prompt files you can toggle, import, or create.
- **Screenshot solving:** region or full-screen capture, macOS Vision OCR fallback so text-only models work too.
- **Stdlib-only backend:** `brain.py` has zero pip dependencies.
- **Floating HUD** excluded from screen capture (`sharingType = .none`) so it doesn't clutter shared screens or recordings.

## Requirements
- macOS 14+ (Apple Silicon recommended), Xcode Command Line Tools (`swiftc`)
- [`whisper.cpp`](https://github.com/ggerganov/whisper.cpp) `whisper-server` (`brew install whisper-cpp`)
- Python 3.9+ (standard library only)
- At least one AI backend (local server, CLI agent, or API key)

## Install
```zsh
git clone https://github.com/mileshenkoden/pluely-brain.git && cd pluely-brain
./scripts/download_model.sh                 # ~547 MB ggml-large-v3-turbo-q5_0.bin → models/
cp config.example.json config.json          # then add your keys (config.json is gitignored)
./helper/build.sh                           # build the Swift HUD
./start.sh                                  # whisper :8786 + brain.py :8787 + HUD
./stop.sh                                   # stop everything
```
Useful env vars: `BRAIN_MODEL=sonnet ./start.sh`, `WHISPER_LANG=uk|en|auto`, `WHISPER_BIN=/path/to/whisper-server`.

### Building the Swift helper
`./helper/build.sh` compiles `helper/*.swift` into `~/Applications/Claude Helper.app` (target `macos14`). Ad-hoc signing makes macOS reset the *Screen Recording* permission after each rebuild; to keep it, sign with a stable certificate:
```zsh
CODESIGN_IDENTITY="My Dev Cert" ./helper/build.sh
```

## Skills
Skills live in `skills/*.md`: optional YAML frontmatter plus Markdown instructions.
```markdown
---
name: Sales & negotiation
description: Handle objections: acknowledge → clarify → value → next step
---
# Sales & negotiation
- Give a short ready-to-say reply first, details below.
```
Enable them in the app or via `active_skills` in `config.json`. Skills you import yourself are best kept out of git.

## API
| Endpoint | Purpose |
|---|---|
| `GET /` | Health check |
| `GET/POST /v1/config` | Read / save settings |
| `GET /v1/local/engines`, `POST /v1/local/models` | Detect local engines, list models |
| `GET/POST /v1/skills`, `/v1/skills/<id>` | List, create, manage skills |
| `POST /v1/test` | Test a backend config before saving |
| `POST /v1/vision` | Screenshot OCR / vision |
| `POST /v1/chat/completions` | OpenAI-compatible chat (SSE streaming supported) |

STT: `curl -s http://127.0.0.1:8786/inference -F "file=@audio.wav" -F "response_format=json"`

## Tests
```zsh
python3 -m unittest test_brain.py
python3 -m unittest helper/test_swift_logic.py
```

## Privacy
- Transcription and OCR run on your machine; audio never leaves it unless you pick Deepgram.
- Text/screenshots go only to the backend you configure. With a local server or CLI agent, nothing is sent to a third-party API by this project.
- Keys live in `config.json` (mode `0600`, gitignored). Never commit it.
- Only record people with their consent and follow the rules of the meetings, courses, or exams you use this in.

## License
MIT, see [LICENSE](LICENSE).
