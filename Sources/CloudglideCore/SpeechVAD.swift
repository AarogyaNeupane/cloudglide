import Foundation
#if canImport(Accelerate)
import Accelerate
#endif

/// Fixed-size pre-roll. Only the transition into speech needs a linear copy.
private struct FloatRingBuffer: Sendable {
    private var storage: [Float]
    private var head = 0
    private var count = 0

    init(capacity: Int) {
        storage = [Float](repeating: 0, count: capacity)
    }

    mutating func append(_ slice: ArraySlice<Float>) {
        slice.withUnsafeBufferPointer { append(buffer: $0) }
    }

    mutating func append(buffer: UnsafeBufferPointer<Float>) {
        guard let source = buffer.baseAddress, !buffer.isEmpty else { return }
        let capacity = storage.count
        let length = min(capacity, buffer.count)
        let start = source + (buffer.count - length)
        let write = (head + count) % capacity
        let first = min(length, capacity - write)
        storage.withUnsafeMutableBufferPointer { output in
            let dst = output.baseAddress!
            (dst + write).update(from: start, count: first)
            if first < length {
                dst.update(from: start + first, count: length - first)
            }
        }
        count += length
        if count > capacity {
            head = (write + length) % capacity
            count = capacity
        }
    }

    func copyOut(into destination: inout [Float]) {
        destination.removeAll(keepingCapacity: true)
        let first = min(count, storage.count - head)
        destination.append(contentsOf: storage[head..<(head + first)])
        if first < count {
            destination.append(contentsOf: storage[..<(count - first)])
        }
    }

    mutating func replace(withSuffixOf source: [Float], maxCount: Int) {
        removeAll()
        append(source.suffix(maxCount))
    }

    mutating func removeAll() {
        head = 0
        count = 0
    }
}

/// 16 kHz mono Voice Activity Detector (VAD) tuned for hands-free desktop assistants.
///
/// Combines four lightweight DSP cues so background noise (AC, fans,
/// room murmur, keyboard taps, mouse clicks) never keeps an utterance hanging after the user
/// stops talking, while natural mid-sentence pauses (up to ~420-560 ms) never cut speech in half:
/// 1. Speech-band filter (~220 Hz - 3,400 Hz) rejecting low-frequency rumble and high-frequency hiss.
/// 2. Lag-autocorrelation voicing periodicity (85 Hz - 320 Hz human pitch band) + Zero-Crossing Rate.
/// 3. Speaker-locked loudness tracking (updated ONLY on clearly voiced speech frames, never decayed by noise).
/// 4. Sustained speech-resume confirmation (50 ms) + strong-speech deadlock timeout (750 ms) so
///    transient clicks or elevated room noise can never reset or stall end-of-speech detection.
public struct SpeechVADEngine: Sendable {
    public enum Event: Sendable {
        case speechStarted
        case previewReady([Float])
        /// Trailing silence reached `endpointCandidateSilenceFrames`. If the speaker stays silent,
        /// `utteranceCompleted` will carry exactly these samples, so work derived from them can start early.
        case endpointCandidate([Float])
        /// Speech resumed after an `endpointCandidate`; anything derived from it is obsolete.
        case endpointCandidateRevoked
        case utteranceCompleted(samples: [Float], voiceEndMs: Double)
    }

    public static let sampleRate: Double = 16_000
    public static let frameSamples: Int = 160              // 10 ms analysis frame
    public static let frameDurationMs: Double = 10.0
    public static let leadInSamples: Int = 4_800           // 300 ms pre-roll
    public static let maxUtteranceSamples: Int = 400_000   // 25.0 s ceiling
    public static let maxTrailingSilenceSamples: Int = 3_200 // 200 ms acoustic tail kept for STT

    private static let hpfAlpha: Float = 0.918             // ~220 Hz 1st-order HPF (cuts fan/AC rumble)
    private static let lpfAlpha: Float = 0.57              // ~3,400 Hz 1st-order LPF (cuts hiss/rustle)
    private static let initialNoiseFloor: Float = 0.0025
    private static let minNoiseFloor: Float = 0.0008
    private static let maxNoiseFloor: Float = 0.090
    private static let minStartThreshold: Float = 0.011
    private static let minHoldThreshold: Float = 0.007

    // Speech onset gating (rejects clicks, keyboard taps, and short room thumps)
    private static let triggerVoicedFrames: Int = 12       // 120 ms speech-like frames
    private static let triggerConsecutiveFrames: Int = 7   // 70 ms unbroken speech
    private static let triggerStrongFrames: Int = 4        // 40 ms clearly voiced above start threshold
    private static let preTriggerAbortSilenceFrames: Int = 18 // 180 ms silence cancels false start
    private static let preTriggerMaxFrames: Int = 80       // 800 ms cap on unconfirmed candidate

    // Balanced endpointing: crisp on short commands, patient on natural mid-sentence pauses
    private static let shortSpeechCutoffFrames: Int = 220  // 2.2 s threshold between short and longer speech
    private static let shortSilenceEndpointFrames: Int = 42 // 420 ms silence ends short command cleanly
    private static let longSilenceEndpointFrames: Int = 56  // 560 ms silence preserves natural breaths mid-sentence
    private static let maxNoStrongVoiceFrames: Int = 75    // 750 ms without real speech breaks any noise deadlock
    private static let resumeSpeechConfirmFrames: Int = 5  // 50 ms sustained speech required to cancel countdown

    /// Equal to the retained acoustic tail, so the candidate is the same prefix `finishUtterance` trims to.
    public static let endpointCandidateSilenceFrames: Int = maxTrailingSilenceSamples / frameSamples

    /// First partial preview fires sooner to give speculative prewarming a ~300 ms head start,
    /// while subsequent previews keep the 950 ms cadence to protect GPU decode budget.
    public static let firstPreviewFrames: Int = 65         // 650 ms into speech for first partial preview
    public static let previewIntervalFrames: Int = 95      // 950 ms between subsequent partial previews
    private static let minPreviewVoicedFrames: Int = 20    // 200 ms of voiced speech before emitting a preview
    private static let maxPreviewTrailingSilenceFrames: Int = 2
    private static let noiseWindowFrames: Int = 30         // 300 ms rolling minimum window during speech

    private static let busyBargeInVoicedFrames: Int = 22
    private static let busyBargeInConsecutiveFrames: Int = 12

    // Pitch autocorrelation window at 16 kHz: 50 samples (320 Hz) ... 188 samples (85 Hz)
    private static let pitchMinLag: Int = 50
    private static let pitchMaxLag: Int = 188
    private static let pitchLagCount = (pitchMaxLag - pitchMinLag) / 3 + 1
    private static let pitchHistorySize: Int = 400         // 25 ms rolling speech-band history

    public var assistantBusy: Bool = false
    public var pushToTalkActive: Bool = false

    public private(set) var inSpeech: Bool = false
    public private(set) var triggered: Bool = false
    public private(set) var noiseFloor: Float = SpeechVADEngine.initialNoiseFloor
    /// Peak normalized correlation of the most recent analysis frame, or zero below the pitch gate.
    public private(set) var lastPitchPeriodicity: Float = 0

    /// Includes pre-roll and any tentative onset. Wait for `speechStarted` before streaming.
    public var currentSpeechSampleCount: Int { inSpeech ? speechSamples.count : 0 }

    public func currentSpeechBufferSnapshot() -> [Float] {
        inSpeech ? speechSamples : []
    }

    public func takeRecentSpeechSamples(since offset: Int) -> [Float] {
        let clamped = max(0, offset)
        guard inSpeech, clamped < speechSamples.count else { return [] }
        return Array(speechSamples[clamped...])
    }

    private var lastFrameTimestampMs: Double = 0
    private var leadIn = FloatRingBuffer(capacity: Self.leadInSamples)
    private var speechSamples: [Float] = []
    private var activeSpeechFrames: Int = 0
    private var voicedFrames: Int = 0
    private var strongOnsetFrames: Int = 0
    private var consecutiveVoicedFrames: Int = 0
    private var maxConsecutiveVoicedFrames: Int = 0
    private var trailingSilenceFrames: Int = 0
    private var silenceBreakVoicedFrames: Int = 0
    private var framesSinceStrongSpeech: Int = 0
    private var speakerVoiceEnergy: Float = 0
    private var lastPreviewAudioFrames: Int = 0
    private var lastVoiceSampleCount: Int = 0
    private var lastStrongVoiceSampleCount: Int = 0
    private var lastVoiceAtMs: Double = 0
    private var lastStrongVoiceAtMs: Double = 0
    private var endpointCandidateOpen: Bool = false

    private var windowMinEnergy: Float = .greatestFiniteMagnitude
    private var windowFrameCount: Int = 0

    // Filter state (VAD analysis only; raw PCM sent to STT stays untouched)
    private var hpfPrevX: Float = 0
    private var hpfPrevY: Float = 0
    private var lpfPrevY: Float = 0
    // Mirrored writes make the full chronological window contiguous even across a wrap.
    private var bandHistory = [Float](repeating: 0, count: 2 * Self.pitchHistorySize)
    private var bandWriteIndex = 0
    private var bandCount = 0
    private var pitchEnergy = [Double](repeating: 0, count: Self.frameSamples + 2)
    private var pitchLanes = [Float](repeating: 0, count: Self.pitchMaxLag + Self.frameSamples)
    private static let useVectorKernel = !_isDebugAssertConfiguration()

    public init() {
        speechSamples.reserveCapacity(Self.leadInSamples + 16_000)
    }

    public mutating func resetAll() {
        pushToTalkActive = false
        lastFrameTimestampMs = 0
        leadIn.removeAll()
        resetUtterance()
        noiseFloor = Self.initialNoiseFloor
        hpfPrevX = 0
        hpfPrevY = 0
        lpfPrevY = 0
        bandWriteIndex = 0
        bandCount = 0
        lastPitchPeriodicity = 0
    }

    public mutating func resetUtterance() {
        speechSamples.removeAll(keepingCapacity: true)
        inSpeech = false
        triggered = false
        activeSpeechFrames = 0
        voicedFrames = 0
        strongOnsetFrames = 0
        consecutiveVoicedFrames = 0
        maxConsecutiveVoicedFrames = 0
        trailingSilenceFrames = 0
        silenceBreakVoicedFrames = 0
        framesSinceStrongSpeech = 0
        speakerVoiceEnergy = 0
        lastPreviewAudioFrames = 0
        lastVoiceSampleCount = 0
        lastStrongVoiceSampleCount = 0
        lastVoiceAtMs = 0
        lastStrongVoiceAtMs = 0
        endpointCandidateOpen = false
        windowMinEnergy = .greatestFiniteMagnitude
        windowFrameCount = 0
    }

    private mutating func startSpeech(at timestampMs: Double, energy: Float) {
        // All per-utterance counters are zero while idle (including after a false start).
        inSpeech = true
        leadIn.copyOut(into: &speechSamples)
        leadIn.removeAll()
        speakerVoiceEnergy = energy
        lastVoiceSampleCount = speechSamples.count
        lastStrongVoiceSampleCount = speechSamples.count
        lastVoiceAtMs = timestampMs
        lastStrongVoiceAtMs = timestampMs
    }

    /// Start recording at key-down, including the most recent pre-roll or a tentative onset.
    public mutating func beginPushToTalk(timestampMs: Double) -> Event? {
        pushToTalkActive = true
        lastFrameTimestampMs = max(lastFrameTimestampMs, timestampMs)
        trailingSilenceFrames = 0
        silenceBreakVoicedFrames = 0
        if inSpeech && triggered {
            guard endpointCandidateOpen else { return nil }
            endpointCandidateOpen = false
            return .endpointCandidateRevoked
        }
        if !inSpeech {
            startSpeech(at: timestampMs, energy: max(noiseFloor * 2.5, Self.minStartThreshold))
        }
        triggered = true
        lastPreviewAudioFrames = 0
        framesSinceStrongSpeech = 0
        lastVoiceSampleCount = speechSamples.count
        lastVoiceAtMs = timestampMs
        return .speechStarted
    }

    /// Release is the endpoint, even if the entire recording was below the voice threshold.
    public mutating func endPushToTalk(extraSamples: [Float] = []) -> Event? {
        pushToTalkActive = false
        guard inSpeech else { return nil }
        appendSpeech(extraSamples[...])
        let end = voicedFrames > 0
            ? min(speechSamples.count, lastVoiceSampleCount + Self.maxTrailingSilenceSamples)
            : speechSamples.count
        let voiceEndMs = voicedFrames > 0 ? lastVoiceAtMs : max(lastVoiceAtMs, lastFrameTimestampMs)
        return completeUtterance(end: end, voiceEndMs: voiceEndMs)
    }

    private mutating func appendSpeech(_ samples: ArraySlice<Float>) {
        let remaining = Self.maxUtteranceSamples - speechSamples.count
        if remaining > 0, !samples.isEmpty {
            speechSamples.append(contentsOf: samples.prefix(remaining))
        }
    }

    /// Processes exactly one 10 ms frame (160 samples at 16 kHz) and returns UI audio level + VAD events.
    public mutating func processFrame(
        _ frame: ArraySlice<Float>,
        timestampMs: Double
    ) -> (level: Float, events: [Event]) {
        lastFrameTimestampMs = timestampMs
        let features = extractFeatures(frame)
        lastPitchPeriodicity = features.periodicity
        let energy = features.bandEnergy
        let normalizedLevel = min(1.0, max(0.0, energy * 10.0))

        // Speech likelihood cue: reject broadband hiss/clicks (high ZCR + low pitch periodicity)
        // and low-frequency rumble (poor speech-band energy ratio).
        let isPitchPeriodic = features.periodicity >= 0.32
        let isSpeechLikeSpectrum = features.bandRatio >= 0.28 && (isPitchPeriodic || features.zcr <= 0.26)
        let isUnvoicedFricative = features.bandRatio >= 0.35 && features.zcr <= 0.44

        let startBoost: Float = assistantBusy ? 1.45 : 1.0
        let startThreshold = max(Self.minStartThreshold, noiseFloor * 2.8 + 0.0045) * startBoost
        let baseHold = max(Self.minHoldThreshold, noiseFloor * 1.9 + 0.0028)
        // Speaker-relative release threshold: tracks ONLY strong speech peaks so room noise
        // below ~30% of the speaker's loudness immediately counts as silence.
        let relativeHold = min(speakerVoiceEnergy * 0.30, 0.045)
        let holdThreshold = max(baseHold, relativeHold)

        var events: [Event] = []

        // Setting the flag alone arms the mic, retaining pre-roll until the first active frame.
        if pushToTalkActive && (!triggered || endpointCandidateOpen),
           inSpeech || (energy >= holdThreshold && isSpeechLikeSpectrum) || energy >= startThreshold,
           let event = beginPushToTalk(timestampMs: timestampMs) {
            events.append(event)
        }
        if !inSpeech {
            leadIn.append(frame)
            if energy < startThreshold || !isSpeechLikeSpectrum {
                updateIdleNoiseFloor(energy: energy)
                return (normalizedLevel, events)
            }

            startSpeech(at: timestampMs, energy: energy)
            windowMinEnergy = energy
        } else {
            appendSpeech(frame)
        }

        activeSpeechFrames += 1
        updateInSpeechNoiseFloor(energy: energy, isPitchPeriodic: isPitchPeriodic)

        // Strong speech frame: genuinely above start threshold (or well above room floor with speech spectrum)
        let strongSpeechFloor = max(startThreshold, speakerVoiceEnergy * 0.36)
        let isStrongSpeech = energy >= strongSpeechFloor && isSpeechLikeSpectrum
        // Continuation voiced frame: keeps natural soft syllable tails/fricatives alive while speaking,
        // without letting flat broadband noise hold the mic open.
        let isVoiced = energy >= holdThreshold && (isSpeechLikeSpectrum || (trailingSilenceFrames == 0 && isUnvoicedFricative))

        if isStrongSpeech {
            if energy > speakerVoiceEnergy {
                speakerVoiceEnergy = speakerVoiceEnergy * 0.65 + energy * 0.35
            } else {
                // Very gentle decay ONLY during real strong speech (never dragged down by background noise)
                speakerVoiceEnergy = speakerVoiceEnergy * 0.996 + energy * 0.004
            }
            framesSinceStrongSpeech = 0
            lastStrongVoiceSampleCount = speechSamples.count
            lastStrongVoiceAtMs = timestampMs
        } else {
            framesSinceStrongSpeech += 1
        }

        if isVoiced {
            voicedFrames += 1
            if isStrongSpeech { strongOnsetFrames += 1 }
            consecutiveVoicedFrames += 1
            if consecutiveVoicedFrames > maxConsecutiveVoicedFrames {
                maxConsecutiveVoicedFrames = consecutiveVoicedFrames
            }

            if trailingSilenceFrames > 0 && !pushToTalkActive {
                // Require 50 ms of sustained speech-like audio before cancelling trailing silence.
                // Never allow a single 10-20 ms click/cough/spike to reset the end-of-speech countdown.
                if isSpeechLikeSpectrum {
                    silenceBreakVoicedFrames += 1
                } else {
                    silenceBreakVoicedFrames = 0
                }
                if silenceBreakVoicedFrames >= Self.resumeSpeechConfirmFrames {
                    trailingSilenceFrames = 0
                    silenceBreakVoicedFrames = 0
                    lastVoiceSampleCount = speechSamples.count
                    lastVoiceAtMs = timestampMs
                } else {
                    trailingSilenceFrames += 1
                }
            } else {
                trailingSilenceFrames = 0
                lastVoiceSampleCount = speechSamples.count
                lastVoiceAtMs = timestampMs
            }
        } else {
            consecutiveVoicedFrames = 0
            silenceBreakVoicedFrames = 0
            trailingSilenceFrames += 1
        }

        if !triggered {
            let reqVoiced = assistantBusy ? Self.busyBargeInVoicedFrames : Self.triggerVoicedFrames
            let reqConsec = assistantBusy ? Self.busyBargeInConsecutiveFrames : Self.triggerConsecutiveFrames
            let reqStrong = assistantBusy ? max(Self.triggerStrongFrames + 3, 7) : Self.triggerStrongFrames
            if voicedFrames >= reqVoiced,
               maxConsecutiveVoicedFrames >= reqConsec,
               strongOnsetFrames >= reqStrong {
                triggered = true
                lastPreviewAudioFrames = 0
                events.append(.speechStarted)
            } else if trailingSilenceFrames >= Self.preTriggerAbortSilenceFrames ||
                      activeSpeechFrames >= Self.preTriggerMaxFrames ||
                      speechSamples.count >= Self.maxUtteranceSamples {
                abortCandidateSpeech()
                return (normalizedLevel, events)
            }
        }

        let requiredPreviewFrames = lastPreviewAudioFrames == 0
            ? Self.firstPreviewFrames
            : Self.previewIntervalFrames
        if triggered,
           voicedFrames >= Self.minPreviewVoicedFrames,
           activeSpeechFrames - lastPreviewAudioFrames >= requiredPreviewFrames,
           trailingSilenceFrames < Self.maxPreviewTrailingSilenceFrames,
           framesSinceStrongSpeech < 25 {
            lastPreviewAudioFrames = activeSpeechFrames
            events.append(.previewReady(speechSamples))
        }

        // At the duration cap, retain the bounded prefix until key-up.
        if pushToTalkActive { return (normalizedLevel, events) }

        let endpointSilenceFrames = activeSpeechFrames <= Self.shortSpeechCutoffFrames
            ? Self.shortSilenceEndpointFrames
            : Self.longSilenceEndpointFrames

        if endpointCandidateOpen && trailingSilenceFrames == 0 {
            endpointCandidateOpen = false
            events.append(.endpointCandidateRevoked)
        } else if triggered, !endpointCandidateOpen,
                  trailingSilenceFrames == Self.endpointCandidateSilenceFrames,
                  trailingSilenceFrames < endpointSilenceFrames,
                  silenceBreakVoicedFrames == 0,
                  framesSinceStrongSpeech + framesUntilSilenceEndpoint() <= Self.maxNoStrongVoiceFrames,
                  speechSamples.count < Self.maxUtteranceSamples {
            endpointCandidateOpen = true
            let end = min(speechSamples.count, lastVoiceSampleCount + Self.maxTrailingSilenceSamples)
            events.append(.endpointCandidate(Array(speechSamples.prefix(end))))
        }

        // End speech cleanly on natural silence OR if 750 ms pass without genuine strong speech
        // (breaks elevated room/fan/chatter deadlocks without cutting real mid-sentence pauses).
        // Defer the silence endpoint while sustained speech resumption is being confirmed so a
        // speaker resuming right near the 420/560 ms boundary is never cut mid-syllable.
        let reachedSilenceEndpoint = triggered
            && trailingSilenceFrames >= endpointSilenceFrames
            && silenceBreakVoicedFrames == 0
        let reachedNoiseDeadlockBreaker = triggered && framesSinceStrongSpeech >= Self.maxNoStrongVoiceFrames

        if reachedSilenceEndpoint || reachedNoiseDeadlockBreaker || speechSamples.count >= Self.maxUtteranceSamples {
            let preferStrongTrim = reachedNoiseDeadlockBreaker && !reachedSilenceEndpoint
            if let completed = finishUtterance(
                extraSamples: [],
                preferStrongTrim: preferStrongTrim,
                retainTailInLeadIn: true
            ) {
                events.append(completed)
            }
        }

        return (normalizedLevel, events)
    }

    /// Frames of continued silence until the silence endpoint fires. The short endpoint applies
    /// only if it is reached before the utterance crosses the short-speech cutoff.
    private func framesUntilSilenceEndpoint() -> Int {
        let toShort = Self.shortSilenceEndpointFrames - trailingSilenceFrames
        if activeSpeechFrames + toShort <= Self.shortSpeechCutoffFrames {
            return max(0, toShort)
        }
        return max(0, Self.longSilenceEndpointFrames - trailingSilenceFrames)
    }

    public mutating func finishUtterance(extraSamples: [Float] = [], preferStrongTrim: Bool = false) -> Event? {
        finishUtterance(extraSamples: extraSamples, preferStrongTrim: preferStrongTrim, retainTailInLeadIn: false)
    }

    private mutating func finishUtterance(
        extraSamples: [Float],
        preferStrongTrim: Bool,
        retainTailInLeadIn: Bool
    ) -> Event? {
        guard inSpeech else { return nil }
        appendSpeech(extraSamples[...])
        let voiceEndMs = preferStrongTrim ? lastStrongVoiceAtMs : lastVoiceAtMs
        let trimAnchor = preferStrongTrim ? lastStrongVoiceSampleCount : lastVoiceSampleCount
        let end = triggered ? min(speechSamples.count, trimAnchor + Self.maxTrailingSilenceSamples) : 0
        return completeUtterance(end: end, voiceEndMs: voiceEndMs, retainTailInLeadIn: retainTailInLeadIn)
    }

    private mutating func completeUtterance(
        end: Int,
        voiceEndMs: Double,
        retainTailInLeadIn: Bool = false
    ) -> Event? {
        let captured = Array(speechSamples.prefix(end))
        if retainTailInLeadIn, end < speechSamples.count {
            leadIn.removeAll()
            let tailStart = max(end, speechSamples.count - Self.leadInSamples)
            leadIn.append(speechSamples[tailStart..<speechSamples.count])
        }
        resetUtterance()
        guard !captured.isEmpty else { return nil }
        return .utteranceCompleted(samples: captured, voiceEndMs: voiceEndMs)
    }

    // MARK: - STT audio conditioning

    /// Canonical 16 kHz PCM conditioner shared by offline and streaming STT paths:
    /// sanitizes non-finite values, removes DC offset / slow mic drift without distorting
    /// already-centered audio, boosts quiet speech with peak-safe AGC (never boosting
    /// noise floors or silent warmups), soft-limits hot peaks, and optionally trims
    /// leading/trailing silence while preserving a 120 ms acoustic margin.
    public static func conditionForSTT(
        _ samples: [Float],
        sampleRate: Int = 16_000,
        trimSilence: Bool = true
    ) -> [Float] {
        guard !samples.isEmpty else { return [] }
        let frameWidth = max(1, sampleRate / 100)
        let frames = (samples.count + frameWidth - 1) / frameWidth

        // Sanitize non-finite samples and inspect global / split means with a vDSP fast path.
        // Any NaN or +/-inf in either half propagates to a non-finite vDSP_meanv result, triggering
        // the exact scalar sanitization fallback only when corrupt samples are actually present.
        var clean = samples
        var hasNonFinite = false
        let midpoint = clean.count / 2
        var globalMean = 0.0
        var firstMean = 0.0
        var secondMean = 0.0
        clean.withUnsafeMutableBufferPointer { buffer in
            let data = buffer.baseAddress!
            var fastMeanValid = false
            #if canImport(Accelerate)
            if buffer.count >= 2 {
                var m1: Float = 0
                var m2: Float = 0
                vDSP_meanv(data, 1, &m1, vDSP_Length(midpoint))
                vDSP_meanv(data + midpoint, 1, &m2, vDSP_Length(buffer.count - midpoint))
                if m1.isFinite && m2.isFinite {
                    firstMean = Double(m1)
                    secondMean = Double(m2)
                    globalMean = (firstMean * Double(midpoint) + secondMean * Double(buffer.count - midpoint))
                        / Double(buffer.count)
                    fastMeanValid = true
                }
            }
            #endif
            if !fastMeanValid {
                var firstHalfSum = 0.0
                var secondHalfSum = 0.0
                for i in 0..<buffer.count {
                    let raw = data[i]
                    if raw.isFinite {
                        if i < midpoint { firstHalfSum += Double(raw) } else { secondHalfSum += Double(raw) }
                    } else {
                        data[i] = 0
                        hasNonFinite = true
                    }
                }
                globalMean = (firstHalfSum + secondHalfSum) / Double(buffer.count)
                firstMean = midpoint > 0 ? firstHalfSum / Double(midpoint) : globalMean
                secondMean = (buffer.count - midpoint) > 0 ? secondHalfSum / Double(buffer.count - midpoint) : globalMean
            }
        }
        let hasSlowDrift = clean.count >= frameWidth * 4 && abs(secondMean - firstMean) > 0.002

        var rms = [Float](repeating: 0, count: frames)
        var framePeaks = [Float](repeating: 0, count: frames)
        var overallPeak: Float = 0

        clean.withUnsafeMutableBufferPointer { buffer in
            let data = buffer.baseAddress!
            if hasSlowDrift {
                let initCount = min(frameWidth, buffer.count)
                var dc = 0.0
                for i in 0..<initCount { dc += Double(data[i]) }
                dc /= Double(initCount)
                for i in 0..<buffer.count {
                    let x = Double(data[i])
                    dc += 0.002 * (x - dc)
                    data[i] = Float(x - dc)
                }
            } else if abs(globalMean) > 1e-5 {
                var negMean = Float(-globalMean)
                #if canImport(Accelerate)
                vDSP_vsadd(data, 1, &negMean, data, 1, vDSP_Length(buffer.count))
                #else
                for i in 0..<buffer.count { data[i] += negMean }
                #endif
            }

            for frame in 0..<frames {
                let start = frame * frameWidth
                let count = min(frameWidth, buffer.count - start)
                #if canImport(Accelerate)
                vDSP_rmsqv(data + start, 1, &rms[frame], vDSP_Length(count))
                vDSP_maxmgv(data + start, 1, &framePeaks[frame], vDSP_Length(count))
                #else
                var sum: Float = 0
                var fPeak: Float = 0
                for i in start..<(start + count) {
                    let v = data[i]
                    sum += v * v
                    fPeak = max(fPeak, abs(v))
                }
                rms[frame] = sqrt(sum / Float(count))
                framePeaks[frame] = fPeak
                #endif
                overallPeak = max(overallPeak, framePeaks[frame])
            }
        }

        // Speech activity boundary detection (preserves pure-silence warmup clips intact).
        // Estimate the reference peak from the 90th percentile of non-silent frames so an isolated
        // keyboard/mouse click never raises `activityFloor` above genuine whisper-level speech.
        var nonSilentPeaks: [Float] = []
        nonSilentPeaks.reserveCapacity(frames)
        for frame in 0..<frames where framePeaks[frame] >= 0.005 {
            nonSilentPeaks.append(framePeaks[frame])
        }
        let referencePeak: Float
        if nonSilentPeaks.count >= 5 {
            nonSilentPeaks.sort()
            referencePeak = nonSilentPeaks[Int(Double(nonSilentPeaks.count - 1) * 0.90)]
        } else {
            referencePeak = overallPeak
        }

        let activityFloor = min(0.006, max(0.002, referencePeak * 0.03))
        var firstActive: Int?
        var lastActive: Int?
        var activePeaks: [Float] = []
        activePeaks.reserveCapacity(frames)
        for frame in 0..<frames {
            if framePeaks[frame] >= 0.015 || rms[frame] >= activityFloor {
                if firstActive == nil { firstActive = frame }
                lastActive = frame
                activePeaks.append(framePeaks[frame])
            }
        }
        guard let first = firstActive, let last = lastActive else {
            return (!hasNonFinite && !hasSlowDrift && abs(globalMean) <= 1e-5) ? samples : clean
        }

        // Compute impulse-immune speech peak (90th percentile of active frame peaks) and speech RMS
        // (excluding isolated click/transient outlier frames) so a single 10-20 ms keyboard or mouse
        // click never disables quiet-speech AGC.
        let speechPeak: Float
        if activePeaks.count >= 5 {
            activePeaks.sort()
            speechPeak = activePeaks[Int(Double(activePeaks.count - 1) * 0.90)]
        } else {
            speechPeak = overallPeak
        }
        let impulseCeiling = max(speechPeak * 2.5, speechPeak + 0.08)

        var activeEnergy = 0.0
        var activeCount = 0
        var trimmedEnergy = 0.0
        var trimmedCount = 0
        for frame in first...last where framePeaks[frame] >= 0.015 || rms[frame] >= activityFloor {
            let count = min(frameWidth, clean.count - frame * frameWidth)
            let level = Double(rms[frame])
            let frameEnergy = level * level * Double(count)
            activeEnergy += frameEnergy
            activeCount += count
            if framePeaks[frame] <= impulseCeiling {
                trimmedEnergy += frameEnergy
                trimmedCount += count
            }
        }
        let speechRMS: Float
        if trimmedCount > 0 {
            speechRMS = Float(sqrt(trimmedEnergy / Double(trimmedCount)))
        } else if activeCount > 0 {
            speechRMS = Float(sqrt(activeEnergy / Double(activeCount)))
        } else {
            speechRMS = 0
        }

        if trimSilence {
            let margin = Int(Double(max(0, sampleRate)) * 0.12)
            let lower = max(0, first * frameWidth - margin)
            let upper = min(clean.count, (last + 1) * frameWidth + margin)
            if lower > 0 || upper < clean.count {
                clean = Array(clean[lower..<upper])
            }
        }

        // Impulse-immune AGC for quiet speech + smooth C1 soft limiter for hot signals and clicks.
        clean.withUnsafeMutableBufferPointer { buffer in
            let data = buffer.baseAddress!
            var peak: Float = 0
            #if canImport(Accelerate)
            vDSP_maxmgv(data, 1, &peak, vDSP_Length(buffer.count))
            #else
            for x in buffer { peak = max(peak, abs(x)) }
            #endif

            var gain: Float = 1
            if speechPeak > 0.95 {
                gain = 0.95 / peak
            } else if speechPeak >= 0.015 && speechPeak < 0.55 && speechRMS >= 0.004 && speechRMS < 0.075 {
                let candidate = min(6.0, 0.095 / speechRMS, 0.88 / speechPeak)
                if candidate > 1.05 { gain = candidate }
            }

            if gain != 1 {
                #if canImport(Accelerate)
                vDSP_vsmul(data, 1, &gain, data, 1, vDSP_Length(buffer.count))
                #else
                for i in 0..<buffer.count { data[i] *= gain }
                #endif
            }

            let effectivePeak = peak * gain
            let triggerPeak: Float = gain > 1 ? 0.78 : 0.88
            guard effectivePeak > triggerPeak else { return }
            let knee: Float = gain > 1 ? 0.78 : 0.85
            let headroom: Float = gain > 1 ? 0.10 : 0.13
            let limit = (gain > 1 ? Float(0.88) : Float(0.98)).nextDown
            // Skip frames whose peak stays below the knee so isolated clicks only touch their own frame.
            var start = 0
            while start < buffer.count {
                let count = min(frameWidth, buffer.count - start)
                var chunkPeak: Float = 0
                #if canImport(Accelerate)
                vDSP_maxmgv(data + start, 1, &chunkPeak, vDSP_Length(count))
                #else
                for i in start..<(start + count) { chunkPeak = max(chunkPeak, abs(data[i])) }
                #endif
                if chunkPeak > knee {
                    for i in start..<(start + count) {
                        let magnitude = abs(data[i])
                        if magnitude > knee {
                            let limited = knee + headroom * tanhf((magnitude - knee) / headroom)
                            data[i] = copysignf(min(limit, limited), data[i])
                        }
                    }
                }
                start += count
            }
        }
        return clean
    }

    // MARK: - Lightweight DSP Feature Extraction

    private struct FrameFeatures {
        let bandEnergy: Float
        let bandRatio: Float
        let zcr: Float
        let periodicity: Float
    }

    private mutating func extractFeatures(_ frame: ArraySlice<Float>) -> FrameFeatures {
        let count = frame.count
        guard count > 0 else {
            return FrameFeatures(bandEnergy: 0, bandRatio: 0, zcr: 0, periodicity: 0)
        }

        // ArraySlice always has contiguous storage. Split only at the end of the
        // ring, so neither the filter nor the correlation loop needs a wrap check.
        return frame.withContiguousStorageIfAvailable { samples in
            filter(samples.baseAddress!, count: count)
        }!
    }

    private mutating func filter(_ input: UnsafePointer<Float>, count: Int) -> FrameFeatures {
        var rawSumSq: Float = 0
        var bandSumSq: Float = 0
        var zeroCrossings = 0
        var prevX = hpfPrevX
        var prevHPF = hpfPrevY
        var prevLPF = lpfPrevY
        let size = Self.pitchHistorySize
        var write = bandWriteIndex
        bandHistory.withUnsafeMutableBufferPointer { history in
            var offset = 0
            while offset < count {
                let length = min(size - write, count - offset)
                let dst = history.baseAddress! + write
                let src = input + offset
                var i = 0
                if Self.useVectorKernel, length >= 4 {
                    i = length & ~3
                    Self.filterBlocks(src, into: dst, count: i, previousInput: &prevX, high: &prevHPF,
                                      band: &prevLPF, rawSum: &rawSumSq, bandSum: &bandSumSq, crossings: &zeroCrossings)
                }
                while i < length {
                    let raw = src[i]
                    let x = raw.isFinite ? raw : 0
                    rawSumSq += x * x
                    let hp = Self.hpfAlpha * (prevHPF + x - prevX)
                    let bp = prevLPF + Self.lpfAlpha * (hp - prevLPF)
                    zeroCrossings += (bp >= 0) != (prevLPF >= 0) ? 1 : 0
                    bandSumSq += bp * bp
                    dst[i] = bp
                    dst[i + size] = bp
                    prevX = x
                    prevHPF = hp
                    prevLPF = bp
                    i += 1
                }
                offset += length
                write += length
                if write == size { write = 0 }
            }
        }
        bandWriteIndex = write
        bandCount = min(size, bandCount + count)
        hpfPrevX = prevX
        hpfPrevY = prevHPF
        lpfPrevY = prevLPF

        let bandEnergy = sqrt(bandSumSq / Float(count))
        let rawEnergy = sqrt(rawSumSq / Float(count))
        let bandRatio = rawEnergy > 1e-6 ? min(1.0, bandEnergy / rawEnergy) : 0
        let zcr = Float(zeroCrossings) / Float(count)
        let periodicity = computePitchPeriodicity(bandEnergy: bandEnergy)
        return FrameFeatures(bandEnergy: bandEnergy, bandRatio: bandRatio, zcr: zcr, periodicity: periodicity)
    }

    /// Evaluate four consecutive outputs of the same high-pass and low-pass cascade.
    /// For the incoming state s = hp[n-1] - x[n-1], s' = a*s + (a-1)*x.
    /// The low-pass state decays by c per sample. Expanding both recurrences
    /// gives the four impulse coefficients below and shortens the dependency chain.
    private static func filterBlocks(
        _ input: UnsafePointer<Float>, into output: UnsafeMutablePointer<Float>, count: Int,
        previousInput: inout Float, high: inout Float, band: inout Float,
        rawSum: inout Float, bandSum: inout Float, crossings: inout Int
    ) {
        typealias Vector = SIMD4<Float>
        let a = hpfAlpha, b = lpfAlpha, c = 1 - b
        let a2 = a * a, c2 = c * c
        let h0 = a * b
        let h1 = h0 * (a + c)
        let h2 = h0 * (a2 + a * c + c2)
        let h3 = h0 * (a2 * a + a2 * c + a * c2 + c2 * c)
        let fromHigh = Vector(h0, h1, h2, h3)
        let fromBand = Vector(c, c2, c2 * c, c2 * c2)
        let k0 = Vector(h0, h1 - h0, h2 - h1, h3 - h2)
        let k1 = Vector(0, h0, h1 - h0, h2 - h1)
        let k2 = Vector(0, 0, h0, h1 - h0)
        let k3 = Vector(0, 0, 0, h0)
        let feedback = Vector(a2 * a, a2, a, 1) * (a - 1)
        var state = high - previousInput
        var rawPower = Vector.zero
        var bandPower = Vector.zero
        var changes = SIMD4<Int32>.zero
        var i = 0
        while i < count {
            var x = UnsafeRawPointer(input + i).loadUnaligned(as: Vector.self)
            let finite = (x .< Float.infinity) .& (x .> -Float.infinity)
            x.replace(with: Vector.zero, where: .!finite)
            rawPower.addProduct(x, x)
            let dx = x * feedback
            let delta = (dx[0] + dx[2]) + (dx[1] + dx[3])
            var y = k0 * x[0]
            y.addProduct(k1, x[1])
            y.addProduct(k2, x[2])
            y.addProduct(k3, x[3])
            y.addProduct(fromHigh, state)
            y.addProduct(fromBand, band)
            state = delta.addingProduct(state, a2 * a2)
            let preceding = Vector(band, y[0], y[1], y[2])
            let changed = (y .>= 0) .!= (preceding .>= 0)
            changes &+= SIMD4<Int32>.zero.replacing(with: 1, where: changed)
            bandPower.addProduct(y, y)
            UnsafeMutableRawPointer(output + i).storeBytes(of: y, as: Vector.self)
            UnsafeMutableRawPointer(output + pitchHistorySize + i).storeBytes(of: y, as: Vector.self)
            band = y[3]
            previousInput = x[3]
            i += 4
        }
        rawSum += rawPower.sum()
        bandSum += bandPower.sum()
        crossings += Int(changes.wrappedSum())
        high = state + previousInput
    }

    private mutating func computePitchPeriodicity(bandEnergy: Float) -> Float {
        let length = Self.pitchMaxLag + Self.frameSamples
        guard bandEnergy > 0.0055, bandCount >= length else { return 0 }
        let oldest = bandCount == Self.pitchHistorySize ? bandWriteIndex : 0
        let start = oldest + bandCount - length
        return bandHistory.withUnsafeBufferPointer { history in
            pitchEnergy.withUnsafeMutableBufferPointer { energy in
                pitchLanes.withUnsafeMutableBufferPointer { lanes in
                    Self.periodicity(history.baseAddress! + start, energy.baseAddress!, lanes.baseAddress!)
                }
            }
        }
    }

    private static func periodicity(
        _ samples: UnsafePointer<Float>, _ prefix: UnsafeMutablePointer<Double>,
        _ lanes: UnsafeMutablePointer<Float>
    ) -> Float {
        // The first two windows start at offsets 0 and 1. For a stride-two
        // shift, subtract the departing sample's square and add the arriving
        // one's. Accumulate those differences independently of the base energies.
        var even: Double = 0, odd: Double = 0
        var evenDelta: Double = 0, oddDelta: Double = 0
        var refEnergy: Float = 0
        prefix[0] = 0
        prefix[1] = 0
        var i = 0
        while i < frameSamples {
            let x = samples[i], y = samples[i + 1]
            let u = samples[i + frameSamples], v = samples[i + frameSamples + 1]
            let reference = samples[i + pitchMaxLag]
            refEnergy += reference * reference
            let x2 = Double(x * x), y2 = Double(y * y)
            even += x2
            odd += y2
            evenDelta += Double(u * u) - x2
            oddDelta += Double(v * v) - y2
            prefix[i + 2] = evenDelta
            prefix[i + 3] = oddDelta
            i += 2
        }
        guard refEnergy > 1e-7 else { return 0 }
        // Preserve the original denominator guard without taking a square root per lag.
        let minimumEnergy = max(1e-12, 1e-14 / refEnergy)

        let lagCount = pitchLagCount
        return withUnsafeTemporaryAllocation(of: Float.self, capacity: 48) { scratch in
            let dots = scratch.baseAddress!
            if useVectorKernel {
                correlateLags(samples, lanes: lanes, dots: dots)
            } else {
                correlateTaps(samples, lanes: lanes, dots: dots)
            }
            var best: Float = 0
            // Starts 0, 3, ... 138 correspond to lags 188, 185, ... 50.
            var index = 0
            while index < lagCount {
                let start = index * 3
                let lagEnergy = Float((start & 1 == 0 ? even : odd) + prefix[start])
                let dot = dots[index]
                if dot > 0 && lagEnergy > minimumEnergy {
                    best = max(best, (dot * dot) / lagEnergy)
                }
                index += 1
            }
            return min(1, sqrt(best / refEnergy))
        }
    }

    /// Unoptimised Swift evaluates SIMD operations lane by lane. Splitting even
    /// and odd samples gives Accelerate contiguous, unit-stride dots in Debug.
    private static func correlateTaps(
        _ samples: UnsafePointer<Float>, lanes: UnsafeMutablePointer<Float>, dots: UnsafeMutablePointer<Float>
    ) {
        let half = (pitchMaxLag + frameSamples) / 2
        let odd = lanes + half
        var i = 0
        while i < half {
            lanes[i] = samples[i * 2]
            odd[i] = samples[i * 2 + 1]
            i += 1
        }
        let ref = lanes + pitchMaxLag / 2
        let count = pitchLagCount
        var index = 0
        while index < count {
            let start = 3 * index
            let shifted = (start & 1 == 0 ? lanes : odd) + start / 2
            #if canImport(Accelerate)
            vDSP_dotpr(ref, 1, shifted, 1, dots + index, 80)
            #else
            var dot: Float = 0
            for tap in 0..<80 { dot += ref[tap] * shifted[tap] }
            dots[index] = dot
            #endif
            index += 1
        }
    }

    /// Transpose by lag step, so each vector holds 16 different lags at one tap.
    /// The 48th lane is padding and never participates in the maximum.
    private static func correlateLags(
        _ samples: UnsafePointer<Float>, lanes: UnsafeMutablePointer<Float>, dots: UnsafeMutablePointer<Float>
    ) {
        // At tap 158 the final padded lane accesses sample 158 + 47 * 3 = 299.
        for i in 0..<100 {
            lanes[i] = samples[3 * i]
            lanes[100 + i] = samples[3 * i + 1]
            lanes[200 + i] = samples[3 * i + 2]
        }

        typealias Vector = SIMD16<Float>
        var first = Vector.zero, middle = Vector.zero, last = Vector.zero
        var tap = 0
        while tap < frameSamples {
            let value = Vector(repeating: samples[pitchMaxLag + tap])
            let offset = (tap % 3) * 100 + tap / 3
            let src = UnsafeRawPointer(lanes + offset)
            first.addProduct(value, src.loadUnaligned(as: Vector.self))
            middle.addProduct(value, src.loadUnaligned(fromByteOffset: 64, as: Vector.self))
            last.addProduct(value, src.loadUnaligned(fromByteOffset: 128, as: Vector.self))
            tap += 2
        }
        UnsafeMutableRawPointer(dots).storeBytes(of: first, as: Vector.self)
        UnsafeMutableRawPointer(dots + 16).storeBytes(of: middle, as: Vector.self)
        UnsafeMutableRawPointer(dots + 32).storeBytes(of: last, as: Vector.self)
    }

    private mutating func updateIdleNoiseFloor(energy: Float) {
        // Track room noise cleanly upward and downward while idle
        let rate: Float = energy < noiseFloor ? 0.08 : 0.035
        let updated = noiseFloor + (energy - noiseFloor) * rate
        noiseFloor = min(Self.maxNoiseFloor, max(Self.minNoiseFloor, updated))
    }

    private mutating func updateInSpeechNoiseFloor(energy: Float, isPitchPeriodic: Bool) {
        // NEVER let voiced/periodic human speech raise the room noise floor (otherwise a fast
        // continuous sentence with no breathing gap inflates noiseFloor and cuts the speaker off!).
        if !isPitchPeriodic {
            if energy < windowMinEnergy {
                windowMinEnergy = energy
            }
            windowFrameCount += 1
        }
        guard windowFrameCount >= Self.noiseWindowFrames else { return }
        if windowMinEnergy.isFinite && windowMinEnergy > noiseFloor * 1.20 {
            let updated = noiseFloor + (windowMinEnergy - noiseFloor) * 0.45
            noiseFloor = min(Self.maxNoiseFloor, max(Self.minNoiseFloor, updated))
        }
        windowMinEnergy = .greatestFiniteMagnitude
        windowFrameCount = 0
    }

    private mutating func abortCandidateSpeech() {
        leadIn.replace(withSuffixOf: speechSamples, maxCount: Self.leadInSamples)
        resetUtterance()
    }
}
