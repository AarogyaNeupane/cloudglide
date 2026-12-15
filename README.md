<p align="left">
  <img src="assets/icon.svg" width="64" height="64" alt="Cloudglide">
</p>

# Cloudglide

A native macOS assistant for Apple Silicon that lets you control your Mac by voice or text using the AI subscriptions you already pay for. Built in Swift 6 and Metal with on-device speech recognition.

<p align="center">
  <img src="assets/screenshots/macbook-demo-overview.png" width="100%" alt="Cloudglide running on macOS">
</p>

## Installation

1. Download `Cloudglide-0.4.0-macos-arm64.dmg` (~7.6 MB) from **Releases**.
2. Open the disk image and drag **Cloudglide.app** into **Applications**.
3. Open Cloudglide to finish the three-step setup inside the floating island:
   - **Agent:** Confirm a compatible signed-in CLI detected on your Mac, or connect one manually (including an OpenAI API key stored in Keychain or a local Custom ACP binary).
   - **Permissions:** Grant Screen Recording, Accessibility, and Microphone access in System Settings.
   - **Voice:** Download **Cohere Transcribe 2 Nano** (default) or pick another supported local model. Voice models are downloaded on first run rather than bundled inside the DMG.

<p align="center">
  <img src="assets/screenshots/welcome-onboarding.png" width="49%" alt="Cloudglide Welcome Assistant">
  <img src="assets/screenshots/voice-models-menu.png" width="49%" alt="Cloudglide local voice models">
</p>

## Bring Your Own Subscriptions

Cloudglide checks standard macOS paths (`Homebrew`, `~/.local/bin`, `~/.opencode/bin`, `~/.bun/bin`, `nvm`, `volta`, and `mise`) for signed-in CLIs and uses them directly. Credentials stay with your CLI tools or macOS Keychain.

- **ChatGPT / Codex** (`codex`)
- **Claude Code** (`claude`)
- **OpenCode** (`opencode`)
- **Antigravity** (`agy`)
- **Cursor** (`cursor-agent`)
- **Devin** (`devin`)
- **OpenAI API** (`gpt-4.1`, `gpt-4.1-mini`, `gpt-4o`, `gpt-4o-mini` via Keychain)
- **Custom ACP** (any local ACP-compatible agent binary)

Open the composer with `Command + Shift + J`, or right-click the floating island to open **Settings** (`Agent`, `Position`, `Permissions`, `Memory`). The island can be dragged freely anywhere on screen and snaps magnetically to center.

<p align="center">
  <img src="assets/screenshots/island-settings-morph.png" width="100%" alt="Cloudglide floating island and settings">
</p>

## Controls & Shortcuts

| Action | Shortcut or Command |
|---|---|
| Talk | `Control + Space` or click the mic button |
| Type | `Command + Shift + J` or click the island |
| Stop or interrupt | Press `Escape`, move the mouse deliberately, or speak again |
| Turn off voice mode | `"stop listening"`, `"turn off"`, `"apágate"`, `"deja de escuchar"` |
| Find on page | `"find X on this page"`, `"busca la palabra X en esta página"` (native `⌘F`) |
| Smooth zoom | `"zoom in"`, `"zoom out"`, `"acerca"`, `"aleja"` (smooth scroll zoom at cursor) |
| Tabs & navigation | `"new tab"`, `"close tab"`, `"reload"`, `"go back"`, `"save"`, `"undo"`, `"copy"` |

Routine prompts sent to the active chat execute directly. Sensitive or destructive actions (such as deleting files, sending external mail, broadcasts, or payments) ask for confirmation first (`"yes"`, `"sí, dale"` to allow; `"no"`, `"cancel"` to stop).

## On-Device Speech Recognition

Speech recognition runs locally on Apple Silicon Metal through [CTranscribe 0.6.0](https://github.com/handy-computer/transcribe.cpp/releases/tag/v0.6.0). Audio is never uploaded to the cloud. Models are saved in `~/Library/Application Support/Cloudglide/Models/` and verified by SHA-256 on download.

| Model | Notes | Size | Languages |
|---|---|---|---|
| **Cohere Transcribe 2 Nano (Q8_0)** | Default | ~503 MB | 14 (auto-detect) |
| **NVIDIA Parakeet TDT v3 (Q5_K_M)** | Fastest | ~524 MB | 25 |
| **Whisper Large v3 Turbo (Q5_K_M)** | Broadest coverage | ~591 MB | 99+ |
| **Moonshine Streaming Small (Q8_0)** | Lightest | ~189 MB | English |

## Building From Source

Requires macOS 14+ on Apple Silicon and Swift 6 (macOS 26 SDK for native Liquid Glass). SwiftPM fetches `CTranscribe 0.6.0` automatically.

```sh
./scripts/build-app.sh release
./scripts/build-dmg.sh 0.4.0
codesign --verify --deep --strict dist/Cloudglide.app
codesign --verify dist/Cloudglide-0.4.0-macos-arm64.dmg
```

Run the test suite and environment check:

```sh
swift run cloudglide-tests
.build/release/cloudglide doctor
```

CLI commands that send screen context (`run`, `demo`, `benchmark`) require `--share-screen`.

## Documentation

- [Architecture & Measurements](docs/ARCHITECTURE.md)

## License

MIT. See [LICENSE](LICENSE).
