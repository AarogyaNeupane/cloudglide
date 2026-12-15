# Skydive Reverse Engineering Findings (REA) and Comparison with Codex Computer Use

This report documents verifiable static and structural findings from reverse-engineering **Skydive** installed locally on this Mac using the **REA (`reverse-engineer-anything`)** skill and CLI (`/opt/homebrew/bin/rea-agents` v6.3.0) plus macOS native Mach-O / SQLite inspection utilities.

Every statement below separates **Observed Facts**, **Inferences**, and **Limitations / Unknowns**. Findings from `~/Projects/codex-internals/` (ChatGPT/Codex Computer Use) are kept strictly separate from Skydive.

---

## 1. Target Identity and REA Evidence Provenance

- **Installed Application**: `~/.codex/skydive/Skydive.app`
- **Bundle Identifier**: `com.openai.sky.dive`
- **Version**: `26.1213.1002518` (build `1002518`), `LSMinimumSystemVersion: 26.0`, commit `8669f6d18f21afd95f8c96c3555a3cce6f89c687`
- **Main Binary**: `~/.codex/skydive/Skydive.app/Contents/MacOS/Skydive` (17 MB, `arm64` Mach-O)
  - REA `inspect_artifact` Evidence ID: `ev_0d025e83c8a698ae0814a33a917ecaa1641aa95420c1e4f9a684f7b1cd6f62e4` (bundle SHA-256 `a928ca009be1144186893c32f4154661838e01c3cf26d66c609985c5c8cbd382`, 71 artifact nodes)
  - REA `inspect_macho` Evidence ID: `ev_d6d50ab4687ba950c797ab39ed5762a8ceb99db61335634014fe7d4d1f0206b6` (binary SHA-256 `c6dfa0abf5501b8c53484a120be7c5f487249180c50e381c9316dc7205dcf172`)
- **Companion Helper**: `Contents/SharedSupport/SkydiveHelper.app` (`com.openai.sky.dive.agent`, 249 KB, `LSUIElement = true`) registered via `Contents/Library/LaunchAgents/SkydiveHelper.plist`.
- **Entitlements** (`codesign -d --entitlements -`):
  - `com.apple.application-identifier`: `2DC432GLL2.com.openai.sky.dive`
  - `com.apple.security.application-groups`: `2DC432GLL2.com.openai.sky.Skydive`
  - `com.apple.security.automation.apple-events`: `true`
  - `com.apple.security.device.audio-input`: `true`
- **REA Analysis Engine Boundary (Explicit Limitation)**:
  - `rea-agents doctor --json` confirmed Hopper, Ghidra, and IDA are not installed on this host (`missing_analysis_engine`).
  - Therefore, static findings are grounded in REA's native macOS artifact/Mach-O inspection, linked framework tables (`otool -L`), ObjC/Swift type metadata (`otool -ov`), embedded Swift file paths, SQLite DDL statements compiled into the binary, `Info.plist`, entitlements, bundled resources, and on-disk directory layout. No Hopper/Ghidra decompiled pseudocode was produced, and no live process injection or network MITM was performed.

---

## 2. Observed Architecture of Skydive

### 2.1 Native Swift + LiveKit WebRTC Client (Observed Facts)
- **Language & Frameworks**: Skydive is a native Swift/AppKit/SwiftUI/Metal macOS app (minimum macOS 26.0), NOT Electron.
- **Transport**: Links `@rpath/LiveKitWebRTC.framework/LiveKitWebRTC` directly. Embedded modules and classes include:
  - `SkydiveTransceiver/TransceiverPeer.swift` (`TransceiverPeer`, `WebRTCReservation`, `DirectAudioDevice`, `ExternalScreenEncoder`, `ExternalScreenEncoderFactory`, `PreparedScreenEncoder`, `FrameMetadata`, `TransceiverTelemetryReporter`, `LKRTCDataChannelDelegate`)
  - Telemetry strings confirm WebRTC signaling + data channel setup (`offer_to_data_channel_open_ms`, `data_channel_open_to_session_created_ms`, `Connected to Transceiver over WebRTC`, `Transceiver rejected the WebRTC offer`).
  - Audio & video parameters in defaults keys: `skydive.audioSampleRate`, `skydive.audioWindowSeconds`, `skydive.opusPacketMilliseconds`, `skydive.displayFrameRate`, `skydive.compositeVideoCursor`, `skydive.includeSkydiveUI`.
- **Input Control & Human-Yield Safety**:
  - Modules: `DesktopControl/DesktopInput.swift`, `DesktopControl/DesktopText.swift`, `DesktopControl/ClickPacing.swift`, `DesktopControl/PointerHover.swift`, `Skydive/VirtualInput.swift`, `Skydive/PhysicalInputMonitor.swift`, `Skydive/PointerPassthrough.swift`, `Skydive/DisplayFrameFence`.
  - User-yield strings directly in the binary:
    - `"Extra time before clicks and drag starts can resume after you move the mouse."`
    - `"Extra time before commands can resume after you click, drag, or scroll."`
    - `"Extra time before keyboard commands, clicks, and drag starts can resume after key or modifier input."`
    - Defaults keys: `skydive.clickQuietPeriodMilliseconds`, `skydive.keyboardQuietPeriodMilliseconds`.
  - Display-change reconciliation prompt string observed in binary:
    - `"Continue the unfinished tasks silently using the new picture. The display changed, and earlier actions may already have taken effect. Verify their effects before repeating an action and use only current coordinates."`
- **Visual Overlay, Virtual Cursor, and Ink Annotations**:
  - `Skydive/AgentCursorView.swift`, `Skydive/ActivityPlatter.swift`, `Skydive/LauncherPanel.swift`, `Skydive/GlassComposer.swift`, `Skydive/GlassMicrophoneWaveform.swift`, `Skydive/BlossomMetalSurface.swift` (bundled Metal shaders `BlossomSurface.metal`, `DockMotionBlur.metal`, `SubmittedInk.metallib`).
  - Annotation / Ink subsystem: `DesktopControl/DesktopDrawingOverlay`, `DesktopDrawingNode`, `DrawingLabelLayer.swift`, `InkMotion.swift`, `InkTracking.swift`, `InkCursor`, `LocalAnnotationBoard`.
  - Coordinate note in binary: `"Drawing sizes use picture pixels, the same units as click coordinates."`
- **Global Shortcut Helper**:
  - `SkydiveHelper.app` manages global Carbon hotkeys (`CarbonHotKey`, `SkydiveShortcutAgent` over `NSXPCConnection`) to wake the launcher panel cleanly.

---

## 3. How Skydive Stores and Retrieves Memory & Context (Observed Facts vs Unknowns)

This was investigated specifically from the Skydive binary and its local macOS containers.

### 3.1 On-Disk Storage Observed
1. **Primary Task & Continuity Store**:
   - Path: `~/Library/Application Support/com.openai.sky.dive/Tasks/<account_hash>/primary.sqlite3` (+ `-wal`, `-shm`; observed ~16 MB main + ~4.2 MB WAL on this Mac).
   - **Unknown file encoding**. Plain SQLite could not read the schema. The client includes key management symbols. Encryption is plausible but unverified.
2. **Local Input Statistics**:
   - Path: `~/Library/Group Containers/2DC432GLL2.com.openai.sky.Skydive/Library/Application Support/LocalInputStatistics/activity.sqlite3`
   - Plain SQLite schema observed: `CREATE TABLE activity (local_hour TEXT, metric TEXT, total REAL NOT NULL CHECK(total > 0), PRIMARY KEY(local_hour, metric)) WITHOUT ROWID;`

### 3.2 Compiled SQLite Schemas Observed Inside the Skydive Binary
Static extraction of `CREATE TABLE` statements from the `Skydive` binary reveals **two complementary relational layers**:

1. **ContextJournal & Note Files (Local Session/Task/Preference Continuity)**:
   - `tasks(id, title, state, reason, hidden, origin_cursor, created, changed, activated, deactivated)`
   - `note_files(task_id, path, contents, touched, PRIMARY KEY(task_id, path))`
     - **Observed SQL distinction between permanent memory/preferences and per-task notes**:
       ```sql
       SELECT 1 FROM note_files WHERE task_id=0
       AND (path IN ('memory.md','preferences.md') OR path GLOB 'preferences.md/*')
       ```
     - `task_id = 0` stores account-wide permanent notes (`memory.md`) and preferences (`preferences.md`, `preferences.md/*`), while `task_id > 0` stores per-task notes (`skydive.notesPerTask`, `SkydiveNotesView.swift`, `SkydiveNotesWindow`).
   - `context_windows`, `context_inputs`, `context_input_media`, `context_items`: track input sequences, video/audio decoder starts, and window ordinals (`ContextWindowHistory`, `ContextJournal`).
   - `history_sessions`, `history_entries`, `history_tasks`, `history_typed_requests`, `history_reply_state`, `history_assistant_chunks`, `history_message_chunks`: store resumable conversation items and reply state.
2. **PrimaryTaskStore & Synced Encrypted Archive**:
   - `state(singleton, revision, last_update_id, last_digest, writer_epoch, next_task_id, ...)`
   - `pending(sequence, id, kind, payload, accepted)` (outbox: `PrimaryTaskStore.Outbox`)
   - `files(id, owner_task_id, revision, ciphertext, wire_bytes)` + `file_task_refs` + `file_item_refs`
   - `history_items(id, kind, created, expires_at, revision, record)` + `history_blobs(id, item_id, media_type, byte_count, sealed)` (8 MiB max blob, 32 MiB update limit)
   - `history_session(singleton, number, id, confirmed, activity, writer_pid, writer_process)`
   - UI controls observed in binary strings: `"Clear permanent memory?"`, `"Clear shared memory?"`, `"Clear saved memory for this account."`, `"Permanent memory can hold at most ..."`, `". Task notes, conversation text, and log entries are kept."`

### 3.3 Inferences & Explicit Unknowns (Server-Side Boundary)
- **Inference**: Skydive keeps client-encrypted task/preference notes (`memory.md`, `preferences.md`, per-task `note_files`) plus an outbox/checkpoint protocol (`A Skydive history checkpoint requires a resumed session`) so interrupted sessions can resume cleanly and sync encrypted blobs across devices or sessions.
- **Explicit Unknowns (Server-Side)**: Exact server-side inference pipeline, GPT-6 multimodal token packing, remote Transceiver media-to-token routing, and server-side safety classifiers are NOT in the client binary and cannot be observed statically.

---

## 4. Comparison: `codex-internals` (ChatGPT/Codex Computer Use) vs Skydive vs Cloudglide

| Dimension | ChatGPT/Codex CUA (`codex-internals`) | Skydive (`Skydive.app` REA) | Cloudglide (This Implementation) |
|---|---|---|---|
| **Primary Transport** | MCP `cua_repl` -> `node_repl` -> Unix socket -> `SkyComputerUseService` | Native Swift app + `LiveKitWebRTC` video/audio + data channel to `Transceiver` | Modular Swift package (`CloudglideCore` / `Providers` / `MacOS` / `UI`); adapter-agnostic (Codex CLI, Claude CLI, ACP JSON-RPC 2.0, OpenAI-compatible, Gemini) |
| **Perception Loop** | Discrete `getAXState` / `getScreenshot` per JS call + AX diff + settle wait | Continuous WebRTC screen video + live audio + `DisplayFrameFence` | Continuous ScreenCaptureKit buffer + 64-bit dHash change fence + compact AXUIElement summary |
| **Input & Human Yield** | Window-targeted `CGEventPostToPid`, private SPIs, Esc overlay | `DesktopControl`, `PhysicalInputMonitor`, mouse/keyboard quiet periods, `PointerPassthrough` | Public HID `CGEvent` tagged with custom `userData` marker (`0x43474C44`), `PhysicalInputMonitor` quiet period + Esc barge-in, `InputStateLedger` stuck-key release |
| **Visual Layer** | Virtual `AgentCursor` + `SkyLensView` + Esc pill | Native macOS 26 Glass `LauncherPanel`, `ActivityPlatter`, Metal `BlossomSurface`, `DesktopDrawingOverlay` ink | Native macOS 26/27 Liquid Glass (`.glassEffect`, `GlassEffectContainer`) floating island + click-through `AnnotationOverlayController` + real system pointer |
| **Memory** | `Skysight` rolling recorder -> markdown summaries -> `MEMORY.md` | Local SQLite-related symbols (`note_files`: `task_id=0` for `memory.md`/`preferences.md`, `task_id>0` for task notes) + `history_entries` + synced outbox | Local SQLite3 (WAL + FTS5) with `task_id=0` preferences/global vs `task_id>0` task notes, restart recovery, secret minimization guard, inspect/edit/forget UI & CLI |

### What Was Transferable vs Specific
- **Transferable from `codex-internals`**: Synthetic event marking to detect human intervention; virtual agent cursor for immediate spatial legibility; combining Accessibility structure with visual screenshots; per-action human-readable status titles; explicit safety confirmation tiers.
- **Specific to `codex-internals` (not copied blindly)**: Private SPI `dlopen` (`WindowServerSPI`, `CGEventTapCreateForPid`), OpenAI team-signed Unix socket auth, and the JS REPL sandbox (which adds latency and complexity unnecessary for a standalone voice-first assistant).
- **Transferable from Skydive REA**: Pure native Swift macOS architecture; `DisplayFrameFence` stale-frame protection; post-human-input quiet periods; clean separation of permanent preferences (`task_id = 0`) vs per-task progress notes (`task_id > 0`); on-screen visual annotations in image-pixel coordinates.

---

## 5. How T3 Code Connects to Subscriptions (Verified from `T3 Code (Nightly).app`)

Inspected `/Applications/T3 Code (Nightly).app/Contents/Resources/app.asar` (`apps/server/dist/runtimeLayer-CYN3UFMD.mjs`) and `orchestrator_capabilities`:

T3 Code does **not** use a single mechanism; it uses a **driver-per-provider** architecture:
1. **Codex (ChatGPT subscription)**: Spawns `codex app-server` (190 references in `runtimeLayer`) over stdio JSON-RPC using the user's `~/.codex` ChatGPT login (`codex login`), plus optional shadow-home `authOverlay` isolation.
2. **Claude (`claudeAgent`)**: Uses `@anthropic-ai/claude-agent-sdk` driving the installed `claude` CLI authenticated via `claude.ai` OAuth in macOS Keychain (`claude login`).
3. **Antigravity & ACP Registry (Devin, etc.)**: Uses **ACP (Agent Client Protocol, `@agentclientprotocol/sdk`, 617 references)** over stdio JSON-RPC 2.0 (`initialize`, `session/new`, `session/prompt`, `session/update`, `session/cancel`).
4. **Cursor & OpenCode**: Vendor SDKs (`@cursor/sdk`, `@opencode-ai/sdk`).
5. **In-App Login (`ProviderAuthTerminal`)**: Runs each provider's official login CLI so users authenticate subscriptions cleanly without raw API keys.

**How Cloudglide implements the same open, subscription-friendly pattern**:
- Ships native adapters for **Codex subscription (`codex exec`)**, **Claude subscription (`claude -p --input-format stream-json`)**, **standard ACP stdio JSON-RPC 2.0 (`ACPProvider`)**, **OpenAI-compatible / local endpoints**, and **Gemini API**, plus in-app **Connect** buttons inside the Liquid Glass Models panel.

---

## 6. Voice and visual feedback

[LiveKit pipelines](https://docs.livekit.io/agents/models/pipelines/) compare modular speech recognition, model and speech synthesis with native voice models. A modular pipeline allows independent local recognition and tool selection. It also needs explicit endpoint detection. Turn-based voice models can combine recognition and generation but still depend on how the provider handles interruption and tools. Full duplex depends on a continuous model transport and the model's ability to listen while acting.

Cloudglide runs AVAudioEngine and Cohere Transcribe 2 Nano inside the app. It uses partial local decodes and a final utterance for actions. A voice interruption cancels work while the microphone stays open. Responses are visual. A local screen stream supplies fresh images for discrete provider requests. These are Cloudglide design choices. They do not establish the architecture of any private inference service.
