<img src="assets/icon.svg" width="72" height="72" alt="Cloudglide">

# Cloudglide

A native, voice-first, model-agnostic desktop assistant for macOS (Apple Silicon), written in Swift 6 + Metal with on-device Cohere Transcribe 2 Nano speech recognition.

Cloudglide floats cleanly over your desktop, understands natural voice and text commands in English and Spanish, annotates your screen with live spatial ink, and executes desktop actions using whatever AI subscription CLI you already have signed in on your Mac.

## Download

Download the latest signed Apple Silicon release (`Cloudglide-0.3.0-macos-arm64.zip`) from the **Releases** tab, unzip it, and move `Cloudglide.app` to `/Applications`.

## Zero-Setup Subscription Auto-Detection

When you open Cloudglide, it automatically scans your Mac for already authenticated subscription CLIs (including Homebrew, `~/.local/bin`, `~/.opencode/bin`, `~/.bun/bin`, `nvm`, `volta`, and `mise`) and selects the first ready subscription automatically. You do not need to click **Connect** if you are already signed in from your terminal.

Supported subscription transports (compatible with T3 Code):

- **ChatGPT / Codex** (`codex app-server`, persistent warm JSON-RPC session)
- **Claude Code** (`claude -p --input-format stream-json`, persistent warm session with `--strict-mcp-config`)
- **OpenCode** (`opencode acp`, automatic `plan` mode + dynamic `opencode models` discovery for free and connected providers)
- **Antigravity** (`agy acp`, Gemini 4 and Claude models)
- **Cursor** (`cursor-agent acp`, with `cursor_login` authentication)
- **Devin** (`devin acp`)
- **Custom ACP** (any ACP-compatible binary such as Kiro, Gemini CLI, or Muse)

Open the composer (`Command + Shift + J`) and click the sliders icon to switch providers, pick models, or connect an additional account.

## Quick Start

1. Open `Cloudglide.app` and grant **Screen Recording**, **Accessibility**, and **Microphone** in macOS System Settings when prompted.
2. Press **Control + Space** (or click the floating mark) to start a live voice session.
3. Speak naturally in English or Spanish. Interrupt any action at any time by speaking again, moving the mouse deliberately, or pressing **Escape**.
4. **Instant zero-token voice controls:**
   - **Confirm consequential actions:** say `"yes"`, `"go ahead"`, `"do it"`, `"send it"`, `"dale hazlo"`, `"sí"`, or `"envíalo"` (or `"no"`, `"wait"`, `"cancel"`, `"mejor no"` to deny).
   - **Turn off voice mode:** say `"turn off"`, `"stop listening"`, `"go to sleep"`, `"mute yourself"`, `"apágate"`, `"quita el modo de voz"`, or `"deja de escuchar"`.

## Local Speech-to-Text Model

Cloudglide runs [Cohere Transcribe 2 Nano Q8_0](https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf/tree/e964315c3683c5c767418452ccce0819f455ac11) locally on your Mac with zero cloud audio uploads. Place the model file at:

```text
~/Library/Application Support/Cloudglide/Models/cohere-transcribe-2.0-nano-Q8_0.gguf
```

Expected size: `527,797,280` bytes (SHA-256 `2afb16bce03e75f2c25aefc3dbc0eaba8734a98a6ddb3bba50147d6b6fcbcd89`).

## Build From Source (Apple Silicon)

Requires Swift 6 and macOS 14+ SDK (macOS 26+ SDK for native Liquid Glass). SwiftPM fetches the pinned [CTranscribe 0.6.0](https://github.com/handy-computer/transcribe.cpp/releases/tag/v0.6.0) framework automatically.

```sh
./scripts/build-app.sh release
codesign --verify --deep --strict dist/Cloudglide.app
open dist/Cloudglide.app
```

## Verify Locally

```sh
swift run cloudglide-tests
.build/release/cloudglide doctor
```

CLI commands that transmit screen context (`run`, `demo`, `benchmark`) require explicit `--share-screen`.

## Architecture & Notes

- [Architecture, measurements and limitations](docs/ARCHITECTURE.md)
- [Permissions and human priority](docs/PERMISSIONS_REA.md)
- [Cursor and annotation notes](docs/CURSOR_REA.md)
- [Codex UI and focus notes](docs/CODEX_UI_REA.md)
- [Memory, transport and subscriptions](docs/SKYDIVE_REA_FINDINGS.md)
- [Revyl verification notes](docs/REVYL.md)
