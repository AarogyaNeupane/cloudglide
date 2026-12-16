# Cloudglide on macOS

## Execution paths

Swift 6 keeps the device-facing layers close to AppKit, SwiftUI, AVFoundation, ScreenCaptureKit and Accessibility. The recognizer is native C/C++ via CTranscribe and uses the available backend. A Rust port would still need these Apple APIs and a UI bridge. There is no measured reason to replace the Swift control loop.

- **CloudglideApp** owns the signed process, shortcuts, menu bar, window exclusions and CLI. The floating panel only takes keyboard focus for the composer. The previous app regains focus on collapse.
- **CloudglideMacOS** captures audio and video locally and implements physical input monitoring, AX inspection, application resolution, keyboard and mouse events. Ordinary commands first use direct resolution or a bounded search of the focused accessibility tree. A local click is sent only after a hit test. If a dispatched action cannot be verified, the app reports uncertainty and avoids an automatic second attempt.
- **CloudglideCore** owns task history, risk policy, coordinates, frame checks, action outcomes and cancellation. The general path gives the model a current image, AX context, task notes and previous outcomes. It can observe again, annotate or act. Model output is a proposed action, never shell code to execute. A search result is not proof of playback. A prepared local action can resume with the visual model without opening a duplicate search.
- **CloudglideProviders** implements native Cohere recognition and adapters for Codex, Claude Code, ACP, OpenAI-compatible endpoints and Gemini. The sign-in UI uses existing CLIs. ACP capabilities depend on the connected agent. API credentials are separate. On this Mac, Codex subscription checks succeeded for text and images. Claude CLI login alone did not establish usable inference. ACP passed a protocol test double. The API adapters were not verified against live accounts.
- **CloudglideUI** coordinates the live session, consent, focus restoration and overlays. Interface controls and accessibility labels use English. Spoken and typed instructions can use other languages. Questions are answered visually in the user's language. Requested dictation stays literal. No TTS runs in the product.

## Finding an application

The voice, typed and model-driven launch paths share an in-memory index of installed application bundles. It reads the application filename, CFBundleName, CFBundleDisplayName and the installed localized names. It tries the full name before removing spoken articles. Ambiguous matches cannot launch via the index. The model never receives the inventory. Launch uses NSWorkspace with an identity check and observes activation. See [Apple bundle keys](https://developer.apple.com/library/archive/documentation/General/Reference/InfoPlistKeyReference/Articles/CoreFoundationKeys.html) and [NSWorkspace](https://developer.apple.com/documentation/appkit/nsworkspace/openapplication(at:configuration:completionhandler:)).

These general mechanisms coexist with language patterns for common requests and specialized YouTube and Spotify paths. The rest of a task may require the current screen and a model decision. Some apps use custom controls with little or no accessibility metadata. A successful launch does not establish that every control in an app is accessible.

An unambiguous request with an app and a control can run through `DirectedDesktopExecutor`. It resolves the installed app, verifies the bundle and foreground PID, and scopes the click, point or scroll to that app. A missing control may be retried while the interface loads, before any input. The visual provider can continue with the original request and verified launch progress. An uncertain click ends the local attempt without a retry.

The model loop treats a UI change as invalidating dependent actions in the same proposal. It records deferred work and observes again. An empty proposal only completes a turn when the provider declares completion and requires no further verification. Replay guards suppress identical one-shot actions within a turn. This can also suppress a legitimate repeated click at the same coordinates. Separate instructions start new turns.

## Timing, user control and data

Local control estimates arrival from the same pointer trajectory used by the display-link animation. A cursor already within two points of the target or Reduce Motion skips animation delay. Other moves account for display refresh and check progress up to a 215 ms cap. A slow AX snapshot (35 ms or more) triggers another target check before dispatch. Arrival timing alone never authorizes a click.

The mic runs throughout a voice session, including during inference and actions. A bounded two-second queue feeds 10 ms mono PCM frames at 16 kHz. Speech onset needs 120 ms of voiced frames with continuity and intensity checks. The detector retains 300 ms of pre-roll and waits 420 ms for short utterances or 560 ms for longer ones. At 25 seconds a clip ends. Preview decoding uses the same local model as the final pass. A new utterance invalidates the previous task. A pending confirmation accepts only a matching turn and explicit approval. No mouse click depends on a speculative transcript.

With voice and screen sharing active, ScreenCaptureKit requests one sample every 100 ms on the selected display. Output excludes Cloudglide and the system cursor. The queue depth is three. Only the latest raw sample is kept. Conversion to JPEG and AX inspection happen on demand. A sample under 250 ms old may seed the first decision when display geometry and focus match. Idle events do not refresh its timestamp. Fresh captures are used for revalidation. The app maps image pixels to global CoreGraphics points and then AppKit coordinates, including scaled and offset displays. A perceptual hash can miss small changes. The stricter expired-frame path also checks accessibility context and rejects frames older than 25 seconds. These checks reduce mistakes without guaranteeing that every target remains unchanged.

During an active voice session with sharing on, the read-only observer checks for changes about once a second. It submits at most one image every six seconds with one request in flight. Compatible subscription adapters must advertise both image support and cancellation. An unchanged scene skips inference. After failure, retry delays increase from 12 to 60 seconds. A matching display and provider can supply a recent untrusted summary for up to 30 seconds. Background responses cannot execute actions, write memory, draw or speak. Speech and foreground work preempt observation. Secure fields and blocked apps invalidate cached frames. Filters cannot guarantee that all private content is excluded.

The idle launcher accepts text in its center and voice at the microphone or mark. Seven strokes spread into horizontal channels driven by recent microphone energy. During execution the same layer lifts above a fixed stop target. It uses a small Metal surface with a vector fallback. Routine pointer feedback appears at the target. VoiceOver can read the status. Access warnings, confirmation requests and errors remain visible. The real pointer follows a display-synchronized curve with a quintic time profile. It eases to rest inside the existing pre-click interval. A ring and short caption identify the target. Pointing alone draws a stroke without moving the physical pointer. Reduced Motion suppresses the animated travel. User movement, clicks and keys cancel obsolete work. Cloudglide tags its own events, tracks held input and releases it on interruption.

The OS permissions are distinct from permission to transmit images. The local “Live screen context” preference applies across connected subscriptions. A session can also share once. A model switch discards the prior visual summary and switches the destination. Stop sharing disables the saved preference. Escape stops the session. Microphone PCM stays local. On the visual path, screen content, accessible text, task notes and the request can reach the selected provider. Use a clean desktop. The Codex adapter uses a temporary private working directory and removes image files after use. Provider retention policies are separate.

SQLite stores preferences, general notes and task progress locally. The app can reopen the last task, update a note by key and forget notes. Automatic filtering does not guarantee removal of every secret. Do not use sensitive material for tests. Local shortcut activity is not a complete persistent task transcript.

## Drag and drop

A `drag` runs as one planned gesture (`DragGesturePlanner`): settle on the source, press and hold for 110 ms, cross the drag threshold with small moves, pause 140 ms for the drag session to start, travel on an eased path, then make several small moves over the target and dwell 240 ms before releasing. Browsers only accept a drop after the page's `dragover` handler has answered, and pages such as YouTube Studio and Gmail arm their drop zone only after `dragenter`. A release on arrival is rejected or opens the file in the tab.

A `drag` with `filePaths` makes Cloudglide the drag source. A small panel appears beside the target, receives the synthetic press, and starts an `NSDraggingSession` with the files' URLs on the drag pasteboard, so no Finder window is needed. The session reports whether the destination accepted the drop. Cloudglide also checks whether the browser window was retitled after a dropped file, which means the page refused the drop and the browser opened the file. Only readable regular files are accepted, and missing names get suggestions from the same folder. A failure that left nothing dropped (a missing file, a covered source, a refused drop) lets the model replan with the exact detail instead of ending the turn. An interrupted drop is cancelled with Escape before the button is released. Hidden files, `~/Library`, system paths and key or credential files need confirmation, and the confirmation shows the path and the reason rather than the model's label. See `scripts/drag-drop/README.md` for the smoke test.

## Measurements on December 14, 2026

Apple M4, macOS 27.0.1, arm64 release build. Percentiles use the nearest rank. These measurements cover separate stages.

| Path | Samples | p50 | p95 | Method |
| --- | ---: | ---: | ---: | --- |
| Local Cohere Transcribe 2 Nano Q8, automatic language | 25 | 39.3 ms | 43.2 ms | Same synthetic Spanish clip, five runs per process after discarding each first pass, Metal MTL0 |
| Local screen read with AX and image encoding | 24 | 32 ms | 58 ms | 1440 × 810, continuous capture enabled, 105 ms between calls to latestFrame |
| Age of the image at return | 24 | 66 ms | 117 ms | Same trace, monotonic timestamp to return |

The first decode of the first process took 712.2 ms. The app warms the model in advance. A separate synthetic PCM replay fed English and Spanish commands to the production voice detector in sequence. Both produced a single clip and the correct launch intent, with a 420 ms end-of-speech interval each. This measured the detector and recognizer, not live human speech. The screen probe produced 24 successive frames. After stopping, a fresh request produced frame 25. No screen content was saved by that probe.

In Calculator, pointing at 7 caused zero pointer position changes over 1.35 s. Clicking Mode yielded 17 observed position changes and opened the menu. The first verifier missed the menu. After comparing menu signatures, a second run in English produced 16 pointer changes, exposed the Basic menu item through Accessibility and completed without the verification error. Direct typing and undo were verified separately in a temporary TextEdit document. Spotify search opened, but playback was not independently confirmed. A single Codex text-only request took 4.885 s (16,640 input tokens including 11,392 cached, 30 output). An isolated screenshot of Cloudglide's listening indicator was then submitted through the actual Codex adapter with a Spanish question. It returned English status, a Spanish explanation of “Listening” and zero actions after 6.589 s (17,846 input tokens including 11,392 cached, 85 output). A separate background observation on a test screen completed in 6.161 s with 17,948 input and 96 output tokens and no actions. See the [Revyl split test](REVYL.md) for independent desktop verification. No per-call price was established. There are insufficient comparable samples for end-to-end voice, provider, action verification or cancellation percentiles. Automated cases are not a real-world task success rate.

## Persistent sessions and live overlays (December 14, 2026)

Voice and typed instructions share `CloudglideViewModel.send()`. After checking for an eligible instant local action, the app checks permissions and screen-sharing consent before calling the active `ModelProvider` through `TurnEngine`. Stop, cancel, stop sharing and confirmation replies stay local.

All three subscription transports keep warm persistent sessions via `ModelProvider.warmUp()` and `ModelProvider.shutdown()`:
- **Codex (`CodexAppServerSession`)**: persistent `codex app-server` JSON-RPC 2.0 daemon over stdio, ephemeral read-only thread, `developerInstructions` set once for prompt KV-cache reuse, `serviceTier: "ultrafast"` on `gpt-6.2-sol` (`"priority"` on other Codex models), `turn/interrupt` on cancellation, and transparent fallback to `codex exec`.
- **Claude Code (`ClaudePersistentSession`)**: persistent `claude -p --input-format stream-json --output-format stream-json --tools "" --system-prompt ...` session with cached system prompt and one-shot fallback.
- **ACP (`ACPPersistentSession`)**: persistent Agent Client Protocol stdio JSON-RPC 2.0 session reusing `initialize` and `session/new` across turns, sending `session/cancel` on barge-in.

Overlay rendering and tactile feedback were upgraded in `OverlayWindows.swift`, `SpatialInk.swift` and `SoundFeedback.swift`:
- **Live glass cursor**: velocity-reactive angled agent cursor with trail, click compression, concentric ripple and clamped dark-glass activity pill; premature 205 ms flight and PID aborts were removed.
- **Spatial ink annotations**: distinct `highlightBox`, `targetRing`, `arrow` and `callout` renderings honoring `colorHex`, edge clamping, island-aware placement and streaming speech cards.
- **Procedural audio cues (`SoundFeedback`)**: 48 kHz mono WAV cues via `NSSound` (voice start/stop, click, annotation, cancel, complete) without touching the `AVAudioEngine` microphone pipeline.

Observed measurements on Apple M4, macOS 27.0.1:
- **Persistent `codex app-server` (`gpt-6.2-sol`, `ultrafast`)**: `initialize` 630 ms, `thread/start` 226 ms, Turn 1 vision image 2,752 ms (`first_delta` 2,658 ms), **Turn 2 warm KV-cache vision image 855 ms (`first_delta` 786 ms)** (vs 6.1 to 9.7 s cold `codex exec`).
- **End-to-end CLI visual annotation run (`cloudglide run --share-screen`)**: cold process launch + `ScreenCaptureKit` + `codex app-server` returned 1 blue `highlightBox` annotation and Spanish reply with 0 actions in **3,828 ms** (20,283 input / 173 output tokens).
- **Automated suite (`swift run cloudglide-tests`)**: **38/38 passed, 0 failed**, including warm multi-turn reuse and cancellation tests for Codex, Claude and ACP persistent sessions.

## Preparing while the user speaks (December 15, 2026)

Partial transcripts already arrive about every 950 ms during speech. `SpeculationController` reads each one with `SpeculativeIntentPredictor`, a lexical matcher for an action verb plus a known app or site in Spanish or English. When the guess is confident enough it requests preparation that cannot change the screen:

- **Installed apps:** `InstalledApplicationIndex` is refreshed (60 s TTL) and the spoken name is resolved, so the committed `openApp` skips the rescan.
- **Websites:** the host is resolved through the system resolver. Its cache is shared with the browser that later opens the URL.

Questions, negated or deferred requests ("no abras", "cuando termine"), abandoned requests ("never mind", "olvídalo") and self-corrections ("abre YouTube, no, mejor Spotify") are handled before matching. Every decision still comes from the model on the final transcript. Speculation never clicks, types, activates an app, opens a URL or sends anything to a provider.

The voice detector also emits `endpointCandidate` after 200 ms of trailing silence. That clip is the exact prefix `utteranceCompleted` delivers if the speaker stays silent, because the detector keeps a 200 ms tail. The app transcribes it immediately and reuses the result only when the final clip is identical. If speech resumes, `endpointCandidateRevoked` discards it and the normal decode runs.

The candidate is only emitted when the silence endpoint will fire before the noise-deadlock breaker, which trims to the last strong voice frame instead. A revoked or mismatched candidate is cancelled. If the recognizer has not started it yet, it never runs.

Ordering is explicit. Utterance identifiers only increase, and an utterance accepts no more partials once it is finalized or cancelled. A late message from an earlier utterance therefore cannot start work.

`defaults write dev.cloudglide.desktop speculativePrewarm -bool false` disables prediction and preparation. The early endpoint transcription stays on, because it reuses only identical audio.

Launching the predicted app hidden (`activates = false`, `hides = true`) was measured but is not shipped. It shows a Dock icon, the app's own startup code runs before the user confirms, and process ownership cannot be proven if the user opens the same app in the meantime.

Measured on an Apple M4 with Cohere Transcribe 2 Nano Q8 on Metal, using `swift run -c release cloudglide-speculation-bench`. The corpus has 24 synthesized Spanish and English commands, each run 3 times, fed through the production detector in 10 ms frames.

| Measure | Result |
| --- | --- |
| Final transcript ready after the endpoint, before → after | p50 41–45 ms → 0 ms, p95 57–78 ms → 0 ms (candidate reused 72/72 in each of two runs) |
| Correct target prepared before the final transcript | 48 of 57 utterances with a target (84%), median lead 791–798 ms, minimum 158 ms |
| Preparation with a wrong target (invisible lookups only) | 3 utterances per run with a superseded guess, 2 of 5 no-action utterances per run |
| Predictor cost | 14–44 µs per transcript |
| App index resolve, stale → prepared | 32–55 ms → 0.2–0.5 ms |
| DNS for YouTube Studio, YouTube Music and Gmail, first → cached | 28–155 ms → 1–51 ms |
| Not shipped: open Chess, Dictionary or Font Book, normal launch → after a hidden prelaunch | 68–209 ms → 11–23 ms |

`say` speech has no hesitations, and real users will revoke more candidates. Each revocation costs at most one extra local decode (about 40 ms of GPU time). A revoked candidate that has not started yet is cancelled. The final decode can only queue behind one that is already running if the utterance ends within one decode time of the revocation. That requires a manual finish or the 25 s cap, since the silence endpoint is at least 420 ms away. Preview decodes on the same recognizer already have this bound. Two scenarios with a 300–350 ms pause were split into two utterances by the existing 420 ms endpoint. That is existing behavior. This measurement does not cover microphone capture or model inference.

## Apple Silicon (M1–M4 Pro / Max) Adaptive Performance, Trust & Safety Architecture

### Hardware adaptation across Apple Silicon

Across Apple Silicon generations (M1 through M4 Pro and Max), Cloudglide adapts CPU concurrency and memory residency to the host Mac without hardcoding fixed M2/16 GB assumptions. `cloudglide doctor` reports CPU brand, `hw.model`, active core count, P-core and E-core counts (`hw.perflevel0.physicalcpu` / `hw.perflevel1.physicalcpu`), physical RAM, Metal GPU and recommended working set size, and the active `Safety Mode`.

- **Speech recognition (`CohereSTTProvider`)**: prefers Metal GPU execution with an F16 KV cache and memory-mapped GGUF weights, scaling CPU helper threads with available performance cores (`optimalCPUThreadCount`, capped 2–8 threads) instead of a fixed M2 thread ceiling. Idle model weights unload after 10 minutes on Macs with under 24 GiB RAM or 30 minutes on 24 GiB+ unified-memory systems, and respond to macOS memory-pressure warnings while deferring eviction across active decodes.
- **SQLite memory store (`MemoryStore`)**: runs in WAL mode with RAM-adaptive page cache and memory-mapping pragmas (`cache_size = -4000` / 16 MiB mmap below 24 GiB; `cache_size = -8000` / 32 MiB mmap at 24 GiB and above).
- **Application index (`InstalledApplicationIndex`)**: scales concurrent bundle inspection workers with the host's active processor count.

### 3-tier safety modes and live execution protections

Settings → General and `cloudglide gui --safety <observeOnly|strict|balanced>` persist the shared `safetyMode` preference; `cloudglide run --safety` overrides it for a single CLI turn. Diagnostics and `cloudglide doctor` report the active mode, and the floating island and composer surface a dedicated `Observe only` cue whenever desktop mutations are locked off.

| Mode | Instant local actions (when enabled) | Agent & execution-layer policy |
| --- | --- | --- |
| Observe Only (`observeOnly`) | Allows only pointer location and shared-screen inspection; blocks all mutating local actions. | Allows only non-mutating actions (`move`, `scroll`, `wait`, `annotate`, `clearAnnotations`, `systemNotify`, `finish`); forbids clicks, drags, drawing, typing, key chords, and app launches/focus switches. |
| Strict (`strict`) | Allows safe reversible actions (window tiling, minimize, pointer locate, find in page, non-closing shortcuts); blocks instant unconfirmed window/tab closes (`close`, `closeTab`). | Disables routine-send auto-approval and streaming mutation overlap; requires explicit confirmation for `⌘W`/`⇧⌘W`, file drops, and terminal input without hard-blocking user-approved commands at the executor boundary. |
| Balanced (`balanced`, default) | Allows all recognized instant local actions. | Enforces hardened `SafetyPolicy` covering credential/auth/2FA managers, destructive shortcuts/commands, and sensitive apps. |

Changing modes immediately cancels any in-flight local action excluded by the new mode and releases held input. At the execution layer:
- `SafetyModeDesktopExecutor` enforces `observeOnly` right before `MacOSInputController` dispatch (including streamed actions), while `CloudglideViewModel.syncSafetyModeToEngine()` bridges live mode updates into `TurnEngine` (which tracks a safety revision to reassess or cancel pending confirmations when the user changes modes mid-turn). Input release stays enabled in every mode, and the noninteractive CLI declines confirmation requests cleanly.
- `MacOSInputController` enforces a live execution-layer circuit breaker right before pointer, drag, stroke, launch, and keyboard events (and before every 1-grapheme Unicode chunk): it checks the actual foreground application against forbidden credential/security bundle IDs and checks `IsSecureEventInputEnabled()` for keyboard dispatch, immediately releasing held inputs on block.

### Action audit trail

Settings → General → Action Audit Log shows the newest 100 in-session outcomes (newest first) across both `Local` and `Agent` sources. Each entry records timestamp, source pill, target app, concise summary, and status (`Done`, `Blocked`, `Denied`, `Cancelled`, or `Failed`). A pre-dispatch local handoff to the agent does not record a false block. `CloudglideViewModel` correlates proposed, confirmed, and started agent actions by ID so policy blocks, user denials, and interruptions attribute the right target app without duplicate entries.

Audit summaries never copy `action.text`, and all fields (`source`, `targetApp`, `summary`, `status`, action reasons, and outcomes) pass through `MemoryStore.containsLikelySecret` before truncation so recognized API keys (`sk-`), GitHub tokens (`ghp_`/`gho_`/`ghs_`/`ghu_`/`ghr_`/`github_pat_`), Google API keys (`AIza`), AWS access keys (`AKIA`), Slack tokens (`xox*`), and private key blocks are replaced with `[redacted sensitive content]`. `Copy Log` exports timestamped lines to the clipboard, `Clear` resets the in-memory log, and Diagnostics exports never include audit entries.

### Voice capture and recognition

On the Core Audio tap, `TapScratchBuffers` reuses preallocated `AVAudioPCMBuffer` instances and allocates only when they need to grow. A lock-protected `AudioRingBuffer` holds the latest 32,000 mono samples (2 s at 16 kHz). `VADPipelineWorker` drains it in 10 ms frames on a serial `.userInteractive` queue off `@MainActor`, throttling UI level updates to once every 33 ms (≈30 Hz).

`SpeechVADEngine` keeps 300 ms of pre-roll (4,800 samples) in a circular `FloatRingBuffer`, filters the speech band (≈220–3,400 Hz) and uses Accelerate’s `vDSP_dotpr` for lag autocorrelation. `conditionForSTT` removes DC offset, applies impulse-resistant automatic gain control (AGC), soft-limits peaks and optionally trims silence.

`GlobalHotkeyManager` handles Carbon press and release events. In `.hybrid`, a tap toggles listening and a 240 ms timer starts a hold. `.pushToTalk` starts a hold on press and `.toggle` toggles listening on press. Between `beginPushToTalk` and `endPushToTalk`, pauses cannot end the utterance. Release finalizes the clip with 0 ms of additional silence required. The clip is capped at 25 seconds.

`CohereSTTProvider` uses `CTranscribe` to load GGUF models in `transcribe.cpp` with memory mapping enabled (`no_mmap = false`), preferring `TRANSCRIBE_BACKEND_METAL` with automatic fallback. Sessions use an F16 KV cache (`TRANSCRIBE_KV_TYPE_F16`). `optimalCPUThreadCount()` scales helper threads with the Mac's performance-core count (`hw.perflevel0.physicalcpu`, falling back to active cores) within a 2–8 thread range across M1–M4 Pro/Max chips, and `recommendedIdleUnloadSeconds` adapts to installed unified memory (600 s below 24 GiB, 1,800 s at 24 GiB and above). The provider filters hallucinations and uses native vocabulary biasing when supported, with post-correction as a fallback.

For compatible models the provider supports incremental decoding via `transcribe_stream_begin`, `transcribe_stream_feed`, `transcribe_stream_finalize` and `transcribe_stream_reset`. `AudioCaptureService.Callbacks.onStreamingAudioChunk` emits 240 ms (3,840-sample) speech-active PCM chunks seeded from pre-roll straight into `CloudglideViewModel`'s serial streaming coordinator for real-time partial hypotheses and instant finalization, falling back seamlessly to offline decoding and speculative `endpointCandidate` reuse for batch models or recovery. Persistent user-defined vocabulary (`setUserVocabularyTerms`) merges ahead of dynamic running-app hints without being overwritten on refresh.

### Screen and Accessibility

`ScreenCaptureService` encodes live `CVPixelBuffer` frames directly to JPEG through a shared Metal `CIContext`. Only the fallback needs CPU `CGImage` readback and ImageIO. On full-size BGRA frames, `computeDHashAndSignature(from:)` reads pixels in place without heap scratch buffers. The 9×8 dHash grid averages 2×2 quarter-cell luma samples per cell. A 64-bit FNV-1a signature mixes cell sums and 4×4 interior accent samples. JPEG reuse checks both hashes, pixel age, focus, display geometry, window title and AX summary.

`AccessibilityService` batches attributes through `AXBatch` and `AXUIElementCopyMultipleAttributeValues` with a 180 ms per-element messaging timeout. It strips secure field values at the AX boundary and excludes secure elements from summaries. Snapshot selection preserves breadth-first order within four priority tiers, `input` → `control` → `structural` → `label`.

### Decisions, memory and transports

`DecisionPrompt.parseDecision` uses the pure Swift `UTF8JSONParser` directly on UTF-8 bytes without `JSONSerialization` or `NSString` bridging. As token deltas arrive, `StreamingDecisionParser` uses the same decoders to emit complete `actions` and `annotations` entries plus the first nonempty `statusLabel`.

The `MemoryStore` actor confines SQLite access, caches `sqlite3_prepare_v2` statements and searches notes with FTS5. Its on-disk settings use `journal_mode = WAL`, `synchronous = NORMAL`, `temp_store = MEMORY`, RAM-adaptive `cache_size` / `mmap_size` (`-4000` / 16 MiB below 24 GiB; `-8000` / 32 MiB at 24 GiB+), `foreign_keys = ON` and `busy_timeout = 2000`. Lock-protected `notesRevision` and `historyRevision` counters let `TurnEngine` reuse unchanged prompt context and history independently across steps of a turn.

OpenRouter, Anthropic, Gemini, OpenAI-compatible and OpenCode Go providers default to the process-wide ephemeral `DirectAPIHTTP.sharedSession`. It allows reuse of negotiated HTTP/2 or HTTP/3 connections, sets `httpMaximumConnectionsPerHost = 6`, requires TLS 1.2+ for HTTPS, disables cookies and URL caching, and refuses redirects to protect credentials. `CodexAppServerSession`, `ClaudePersistentSession` and `ACPPersistentSession` keep subprocesses warm over stdio.

### Metal pacing and local execution

The 64×64-point `ListeningForm` Metal renderer pauses its `MTKView` when hidden, occluded or miniaturized. For visible views, `targetFrameRate(...)` returns 0 FPS (on-demand draws) with Reduce Motion or when idle in Low Power Mode, and 8 FPS otherwise at idle. Active animation requests `max(60, displayMaxFPS)` during listening, execution or visual emphasis such as hover.

`LocalIntent`, `DesktopRequest` and `WindowRequest` use precompiled regexes to recognize narrow, unambiguous command patterns. `WindowRequest` supports single-window `close`, `minimize`, `tileLeft`, `tileRight`, `maximize` and `center` commands in English and Spanish (using guarded off-main AX click verification for close/minimize and AX frame resizing clamped to the display visible work area for tiling/sizing), while strictly rejecting negated, deferred, compound or app-named commands. `InstalledApplicationIndex` rejects ambiguous matches. `DirectedDesktopExecutor` verifies the launched app and foreground PID. `AccessibleDesktop` hit-tests before local clicks and checks for AX changes afterwards. When `fastLocalActionsEnabled` is on (default), the GUI’s `send` path attempts verified local fast-paths subject to the active `SafetyMode` (Find in Page, OS shortcuts, single-window control, unambiguous `LocalIntent` launch/YouTube/cursor-locate, and Spotify pause/resume) before falling through transparently to permissions, screen-sharing consent and the visual model. `MacOSInputController` dispatches Unicode typing in 1-grapheme UTF-16 `CGEvent` chunks (preserving surrogate pairs, combining marks and ZWJ emoji with 4 ms pacing and per-chunk live safety checks) without mutating the clipboard, and activates already-running apps directly before falling back to LaunchServices.

`SafetyPolicy.assess(...)` uses precompiled `NSRegularExpression` matchers under the active `SafetyMode` (`observeOnly`, `strict`, `balanced`) and classifies actions as `.safe`, `.reversible`, `.consequential` or `.forbidden`. It blocks control of macOS credential/auth agents (Keychain Access, Apple Passwords, SecurityAgent, CoreAuthUI, LocalAuthentication.UIAgent, authorizationhost) and password/2FA managers (KeePassXC, 1Password, Bitwarden, Dashlane, Proton Pass, LastPass, Enpass, NordPass, RoboForm, Authy, YubiOATH, MacPass) by bundle ID and application name. It gates destructive shortcuts, recognized destructive command text and sensitive file drops on confirmation. Routine chat sends need explicit send intent and active destination context in `balanced` mode to bypass confirmation; `strict` mode disables that bypass and confirms window/tab closes, all file drops, and terminal input. Drafts do not qualify. Return, newline entry and clicks in System Settings and Mail still require confirmation.

## Design references and limits

[OpenAI's public Skydive description](https://openai.com/index/meet-skydive/) describes continuous model-side video and audio. Cloudglide currently overlaps local capture, speech segmentation and desktop input. Its subscription adapters make discrete model calls. A paused speaker may still be interpreted as finishing an instruction. Some applications expose little AX data. A remote step can take several seconds. The next useful benchmarks are real microphone-to-action timing, multi-display intervention tests and a provider with declared native continuous input.

[Apple's ScreenCaptureKit session](https://developer.apple.com/videos/play/wwdc2022/10155/) informed the bounded stream. Panel resizing uses interruptible [SwiftUI spring transitions](https://developer.apple.com/videos/play/wwdc2023/10158/) and honors Reduce Motion. The pointer timing draws on [Flash and Hogan's motion model](https://pubmed.ncbi.nlm.nih.gov/4020415/). Panel focus and transitions were compared with [Sirius](https://github.com/humanitas-labs/sirius/tree/2f43bd4e209bb298bf04d404842e31f7632bc3ec). The local evidence reports distinguish installed artifacts from inferred behavior.
