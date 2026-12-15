# Isolated macOS verification

## Which model ran where?

The two end-to-end visual trials below requested `gpt-6.2-sol` through the signed-in host's Codex CLI. The disposable guest ran the Cloudglide engine, ScreenCaptureKit, native input and Calculator. It had no Codex login. No credentials went to Revyl. Only the empty test desktop and its bounded context went to the host adapter. The recorded model identifier is the one supplied to the CLI. The provider's internal routing is opaque.

The QA relay transported observations and decisions. The host did not choose coordinates or execute input. The guest allowed only clicks on enabled Calculator keys, waits and completion. It checked the target using Accessibility immediately before dispatch. The expected number was kept on the host for an independent AX read after the turn. The first transport attempt timed out before any click. I verified zero on the display and switched the reply transport to an atomic write through standard input.

- In Spanish, the first request asked for the first two decimal digits of pi. Cloudglide clicked 1, then 4, then checked the [display](evidence/probe-final.jpg). The [record](evidence/probe-result.json) shows three decisions, 34.15 seconds including transport, 58,386 input tokens (37,248 cached) and 377 output tokens.
- In English, the second request asked for the two smallest primes in ascending order. The updated engine clicked 2, then 3, then checked the [display](evidence/probe-primes.jpg). The [record](evidence/probe-primes.json) shows three decisions, 34.62 seconds including transport, 58,615 input tokens (34,176 cached) and 376 output tokens.

These two examples used text instructions and separate image requests. They do not establish microphone latency, model-side video streaming, a general success rate or a dollar cost.

### Local control across apps

The [host](evidence/host-33.txt) and [guest](evidence/revyl-33.txt) each passed 33 automated test groups. Separately, the signed app accepted three [typed instructions](evidence/cross-app.txt) without a model login. A Spanish request restored a minimized test app with randomly arranged buttons and [selected Mint](evidence/directed.jpg). An English request switched to [Calculator and clicked 8](evidence/calcdirected.jpg), taking the display from 23 to 238. A third request switched back and [selected Slate](evidence/slate.jpg). The timestamps include CLI transport and polling.

Palette is a disposable AppKit fixture. Its counter increments on every press. The [initial 24-command run](evidence/control-timing.txt) and [release repeat](evidence/control-timing-release.txt) timed Return through the first matching AX label update and checked for an extra press 550 ms later. The measured interval excludes typing, model inference and speech. Each command named a control. Only the evaluator knew the expected counter. After quitting Palette, an additional command [launched it and selected Amber](evidence/cold.jpg) on a freshly shuffled layout.

### Pointer timing on the same layout

The guest reported Reduce Motion enabled and a 60 Hz display. Two consecutive 24-command runs used the same window, button layout, language sequence and evaluator. Each produced 24 expected counter changes and no second press within 550 ms. The [fixed-wait build](evidence/paired-fixed.txt) measured p50 417.6 ms and p95 433.3 ms. The [adaptive build](evidence/paired-adaptive.txt) measured p50 190.7 ms and p95 197.9 ms. Percentiles are nearest ranks 12 and 23 out of 24. The runner samples at roughly 8 ms intervals, so decimals identify the observations without implying submillisecond accuracy.

The updated app skips the old 215 ms wait when motion is reduced. It also makes fewer redundant AX reads. No effect size can be assigned to either change in isolation. Animated cursor latency needs a separate measurement with Reduce Motion disabled. The adaptive build also switched back to Calculator and then Palette in the last two [cross-app checks](evidence/cross-app.txt). Both 33-group logs above are from this build. The disposable guest was stopped with release confirmed.

### Bilingual speech check

On the host, macOS `say` produced two AIFF files at 170 words per minute using Mónica and Samantha. The signed app's `voice-test` ran each file six times using Cohere Transcribe 2 Nano Q8_0 on Metal. The first transcript of each was passed unchanged to the guest's text composer. See [decodes and observed labels](evidence/bilingual-voice.txt). Starting at 238, the Spanish command [changed the display to 2,389](evidence/spanish.jpg) and the English command [changed it to 23,895](evidence/english.jpg). The first assertion expected unformatted digits. An independent AX read confirmed the thousands separator before the next command. No click was repeated. This split test omits the microphone, voice activity detection and interruption by speech.

### Reproduce these trials

Use a clean, authorized disposable Mac as described below. On the host after a release build, run `bash scripts/build-control-probes.sh`. Upload only `.build/control-qa/tools.tgz` in addition to the app bundle. Extract in the guest workspace beside Cloudglide.app. These tools are separate from the product.

1. For a visual trial, bring a fresh Calculator to the front, confirm 0 and inspect the guest screen for sensitive content. Keep the host signed in. Run the following on the host. Each trial consumes subscription quota.

   ```sh
   python3 scripts/run-control-probe.py "$SESSION" .build/control-qa/probe \
     'Use only the mouse to enter the two smallest prime numbers in ascending order as consecutive digits. Click one button per step and check the display before finishing.' \
     23 --share-test-screen
   ```

2. For local input timing, put Palette.app in the guest user's Applications directory. Start Cloudglide through the authorized GUI process described below. Launch Palette, keep its window visible and run `./measure --disposable-guest` on the guest. The runner opens the composer and posts real keyboard events. Leave the guest alone until the report appears.
3. Stop and release the guest after testing. The relay leaves temporary request files inside the disposable guest. Do not save the image.

## Scope and results

On December 14, 2026, a disposable Revyl Mac ran macOS 26.6.2 on arm64 at 1280 × 800. The installed Codex CLI had no login. The Mac exposed audio output only. Cloudglide started without Screen Recording or Accessibility access. The keyboard shortcut for voice displayed the system microphone sheet. Denying access left the keyboard composer usable. No account, developer identity, personal files or authentication data were copied into the guest. Only the signed app, test executable and public, hash-checked speech model were needed. The session was stopped with release confirmed.

- [28/28 release checks](evidence/revyl-tests.txt) passed on the guest before the new application index. These are controlled tests with doubles.
- [Control + Space](evidence/revyl-voice-hotkey.jpg) opened the microphone sheet. After denial, [typing Open TextEdit](evidence/revyl-fallback.jpg) [opened a new blank window](evidence/revyl-textedit.jpg). Launching an application can work without the extra privileges needed to send mouse events. An initial Spanish request included an article that was mistaken for part of the application name. After the first fix, [Abre la Calculadora](evidence/revyl-spanish-fixed.jpg) and [Open the app TextEdit](evidence/revyl-english-fixed.jpg) switched focus.
- Synthetic audio on the guest went through the bundled Cohere recognizer on CPU. All six file decodes yielded “Click the number 7 in calculator.” The first run after loading took 49.6 ms. Later decodes took 37.9 to 45.4 ms. Compilation and model loading time are separate.
- The host's production Codex adapter received that transcript and an image of the clean guest desktop. The first request took 7.334 s and proposed a click at (559, 344). An independent Revyl AX read placed the button at (535, 320) with size 48 × 48. One Revyl coordinate click changed [0](evidence/revyl-clean-calc.jpg) to [7](evidence/revyl-clicked7.jpg). The AX display changed to 7 and a second image request returned 7 in 5.110 s without issuing actions.
- The [automated repeat](evidence/revyl-replay.txt) checked the predicted coordinates against the latest button bounds and dispatched once through the fresh AX reference. Prediction and visual verification took 8.227 s and 5.112 s including helper startup. The fixed expected digit is the test oracle. It is never sent as a coordinate or included in the verification question.

This split test exercises the actual recognizer, subscription, image interpretation and target application. Revyl supplied the final input. Cloudglide's own pointer path was tested separately on the host. These runs cannot establish live microphone latency or native system privileges in a virtual machine. They do not measure generalization across apps.

## Follow-up with native input on December 14

The release suite passed on the [host](evidence/local-tests.txt) and [guest](evidence/revyl-release.txt) with 31 of 31 checks each. The later guest reported Screen Recording and Accessibility access when started from the authorized test process with `./Cloudglide.app/Contents/MacOS/Cloudglide gui`. Microphone permission remained undetermined. LaunchServices in the initial guest had a different authorization state. These results do not imply that a new installation automatically gets permission.

- After moving the [Calculator window](evidence/desktop-calc-current.jpg), the host used the production Codex subscription adapter with gpt-6.2-sol and a Spanish instruction to click the prime number between four and six exactly once. The guest had no subscription credentials. The model proposed (678, 428) after 7.697 seconds with 18,929 input tokens including 14,464 cached, and 158 output tokens. An independent AX inspection placed the 5 button at (654, 404) with size 48 × 48.
- The test bridge checked the proposed point against that button and submitted the matching control name through the guest composer. Cloudglide then resolved and clicked the control itself. The guest pointer ended at (678, 428), and the AX display changed from 0 to [5](evidence/desktop-native-result.jpg). A fresh visual request on the [resulting desktop](evidence/desktop-prime-check.jpg) read 5 in 5.743 seconds without proposing any new action. The bridge and the two model calls were separate from the guest app. This test does not measure an uninterrupted microphone-to-model turn.
- Calendar, Calculator and Preview opened from localized app names. The Chess launch coincided with a connection error, so it is excluded from verified results. A Spanish minimize request set AXMinimized to 1. Reopening Calculator restored it to 0. An English window-close request closed Calculator.
- A 550 ms hold opened the [multiline composer](evidence/desktop-composer-final.jpg). Shift + Return inserted a newline. Escape and Command + Shift + J preserved the entire 111-character draft, checked by selecting and copying the test text. The disposable guests were released.

## Repeat on an empty guest

Use the Revyl CLI for ephemeral Mac lifecycle, native input, screenshots and AX. On a signed-in build Mac, run `bash scripts/build-app.sh` first. Use a dedicated guest with no private content. Do not point the replay at a shared computer. A session consumes Revyl minutes. The two subscription requests consume model quota.

1. Start a disposable Mac with `revyl computer create --os macos --session-profile none --wait --timeout 10m --json --intent "Isolated desktop QA"`. Keep its computer_session_id in SESSION. Arrange cleanup with `trap 'revyl computer stop "$SESSION" --intent "Release isolated QA computer"' EXIT` in a dedicated script.
2. Archive only the app and runner with `COPYFILE_DISABLE=1 tar --no-xattrs -czf /tmp/cloudglide-qa.tgz -C "$PWD/dist" Cloudglide.app -C "$PWD/.build/release" cloudglide-tests`. Upload using `revyl computer upload "$SESSION" /tmp/cloudglide-qa.tgz qa.tgz --intent "Verify release"`. In the guest workspace extract the archive, verify with `codesign --verify --deep --strict Cloudglide.app` and run `DYLD_FRAMEWORK_PATH="$PWD/Cloudglide.app/Contents/Frameworks" ./cloudglide-tests`.
3. Download the pinned public [model](https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf/resolve/e964315c3683c5c767418452ccce0819f455ac11/cohere-transcribe-2.0-nano-Q8_0.gguf) inside the guest. Verify the SHA-256 from the [README](../README.md) before use. On this image the exec shell's HOME points to the workspace. Use the directory shown by Cloudglide's Open Models Folder, or derive the actual support path with `swift -e 'import Foundation; print(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].path)'` and append Cloudglide/Models.
4. Open Calculator on the guest, ensure its basic keypad is visible and the display reads 0. Dismiss other windows and check the guest screenshot before authorizing transmission. Run `python3 scripts/verify-revyl.py "$SESSION" --share-test-screen` on the host. Use `--guest-dir` for an alternate directory containing Cloudglide.app. The script never starts or stops machines. If a click is uncertain, inspect the guest before any retry.
5. Stop the guest and verify release. Do not save the session or upload credentials.
