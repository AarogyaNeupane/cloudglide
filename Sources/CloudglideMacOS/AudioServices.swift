import Foundation
@preconcurrency import AVFoundation
import os
import CloudglideCore

/// Microphone PCM stays in memory. The speech model receives only bounded, voiced clips.
@MainActor
public final class AudioCaptureService {
    public struct Callbacks {
        public var onAudioLevel: (Float) -> Void
        public var onSpeechStart: () -> Void
        public var onPreview: ([Float]) -> Void
        public var onUtteranceAudioReady: ([Float], Double) -> Void

        public init(
            onAudioLevel: @escaping (Float) -> Void = { _ in },
            onSpeechStart: @escaping () -> Void = {},
            onPreview: @escaping ([Float]) -> Void = { _ in },
            onUtteranceAudioReady: @escaping ([Float], Double) -> Void = { _, _ in }
        ) {
            self.onAudioLevel = onAudioLevel
            self.onSpeechStart = onSpeechStart
            self.onPreview = onPreview
            self.onUtteranceAudioReady = onUtteranceAudioReady
        }
    }

    private final class AudioChunkQueue: Sendable {
        private struct State {
            var token: Int = 0
            var chunks: [[Float]] = []
            var queuedSamples: Int = 0
            var drainScheduled: Bool = false
        }

        private let maxQueuedSamples: Int
        private let state = OSAllocatedUnfairLock(initialState: State())

        init(maxQueuedSamples: Int) {
            self.maxQueuedSamples = maxQueuedSamples
        }

        func reset(token: Int) {
            state.withLock { state in
                state.token = token
                state.chunks.removeAll(keepingCapacity: true)
                state.queuedSamples = 0
                state.drainScheduled = false
            }
        }

        func isValid(token: Int) -> Bool {
            state.withLock { $0.token == token }
        }

        func enqueue(_ chunk: [Float], token: Int) -> Bool {
            state.withLock { state in
                guard state.token == token, !chunk.isEmpty else { return false }
                state.chunks.append(chunk)
                state.queuedSamples += chunk.count
                if state.queuedSamples > maxQueuedSamples, state.chunks.count > 1 {
                    var dropCount = 0
                    while state.queuedSamples > maxQueuedSamples, state.chunks.count - dropCount > 1 {
                        state.queuedSamples -= state.chunks[dropCount].count
                        dropCount += 1
                    }
                    if dropCount > 0 {
                        state.chunks.removeFirst(dropCount)
                    }
                }
                if state.drainScheduled {
                    return false
                }
                state.drainScheduled = true
                return true
            }
        }

        func takeAll(token: Int) -> [[Float]] {
            state.withLock { state in
                guard state.token == token else { return [] }
                let result = state.chunks
                state.chunks.removeAll(keepingCapacity: true)
                state.queuedSamples = 0
                state.drainScheduled = false
                return result
            }
        }
    }

    private final class EngineObserver: @unchecked Sendable {
        private let observer: any NSObjectProtocol

        init(engine: AVAudioEngine, handler: @escaping @Sendable () -> Void) {
            self.observer = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: nil
            ) { _ in
                handler()
            }
        }

        deinit {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // 16 kHz mono PCM timing and VAD parameters
    private static let sampleRate: Double = 16_000
    private static let frameSamples: Int = 160              // 10 ms analysis frame
    private static let frameDurationMs: Double = 10.0
    private static let leadInSamples: Int = 4_800           // 300 ms pre-roll
    private static let maxUtteranceSamples: Int = 400_000   // exact 25.0 s ceiling
    private static let maxTrailingSilenceSamples: Int = 3_200 // 200 ms acoustic tail kept for STT
    private static let maxQueuedSamples: Int = 32_000       // 2.0 s backpressure bound

    private static let hpfAlpha: Float = 0.955              // ~120 Hz 1st-order HPF for VAD energy
    private static let initialNoiseFloor: Float = 0.0025
    private static let minNoiseFloor: Float = 0.0008
    private static let maxNoiseFloor: Float = 0.045
    private static let minStartThreshold: Float = 0.010
    private static let minHoldThreshold: Float = 0.0065

    private static let triggerVoicedFrames: Int = 12        // 120 ms voiced speech
    private static let triggerConsecutiveFrames: Int = 7    // 70 ms unbroken speech (rejects clicks/typing)
    private static let triggerStrongFrames: Int = 4         // 40 ms clearly above start threshold
    private static let preTriggerAbortSilenceFrames: Int = 18 // 180 ms silence cancels false start
    private static let preTriggerMaxFrames: Int = 80        // 800 ms cap on unconfirmed candidate

    private static let shortSpeechCutoffFrames: Int = 250   // 2.5 s threshold between short and long commands
    private static let shortSilenceEndpointFrames: Int = 32 // 320 ms crisp endpoint for short commands
    private static let longSilenceEndpointFrames: Int = 44  // 440 ms endpoint for longer utterances
    private static let previewIntervalFrames: Int = 95      // 950 ms before first preview and between previews
    private static let maxPreviewTrailingSilenceFrames: Int = 2 // never start a preview once silence begins
    private static let noiseWindowFrames: Int = 40          // 400 ms minimum-energy window while in speech
    private static let audioLevelIntervalMs: Double = 33.0  // ~30 Hz UI level updates
    private static let resumeSpeechConfirmFrames: Int = 3   // 30 ms sustained voice required to cancel trailing silence
    private static let busyBargeInVoicedFrames: Int = 22    // 220 ms clear speech required to interrupt an active turn
    private static let busyBargeInConsecutiveFrames: Int = 12 // 120 ms unbroken speech when assistant is busy

    /// Raised while Cloudglide is actively thinking/acting so room noise, breathing, or speaker cues
    /// never accidentally abort an in-flight turn, while clear human speech still interrupts immediately.
    public var assistantBusy: Bool = false

    private var engine: AVAudioEngine?
    private var tapInstalled = false
    private var configObserver: EngineObserver?
    private var reconfigureTask: Task<Void, Never>?
    private let chunkQueue = AudioChunkQueue(maxQueuedSamples: AudioCaptureService.maxQueuedSamples)

    private var isListening = false
    private var callbacks = Callbacks()
    private var generation = 0

    // Streaming audio & VAD state (16 kHz mono float)
    private var pendingSamples: [Float] = []
    private var leadIn: [Float] = []
    private var speechSamples: [Float] = []
    private var inSpeech = false
    private var triggered = false
    private var activeSpeechFrames = 0
    private var voicedFrames = 0
    private var strongOnsetFrames = 0
    private var consecutiveVoicedFrames = 0
    private var maxConsecutiveVoicedFrames = 0
    private var trailingSilenceFrames = 0
    private var silenceBreakVoicedFrames = 0
    private var speechPeakEnergy: Float = 0
    private var lastPreviewAudioFrames = 0
    private var lastVoiceSampleCount = 0
    private var lastVoiceAtMs: Double = 0
    private var lastAudioLevelAtMs: Double = 0

    // Adaptive noise floor & HPF state (VAD only; stored PCM stays untouched)
    private var noiseFloor: Float = AudioCaptureService.initialNoiseFloor
    private var windowMinEnergy: Float = .greatestFiniteMagnitude
    private var windowFrameCount = 0
    private var hpfPrevX: Float = 0
    private var hpfPrevY: Float = 0

    public init() {}

    public func start(callbacks: Callbacks) throws {
        stop()
        self.callbacks = callbacks
        resetAudioPipelineState()
        let token = generation
        chunkQueue.reset(token: token)
        do {
            try startEngine(token: token)
            isListening = true
        } catch {
            generation &+= 1
            chunkQueue.reset(token: generation)
            teardownEngine()
            self.callbacks = Callbacks()
            throw error
        }
    }

    public func stop() {
        generation &+= 1
        reconfigureTask?.cancel()
        reconfigureTask = nil
        chunkQueue.reset(token: generation)
        teardownEngine()
        isListening = false
        callbacks = Callbacks()
        resetAudioPipelineState()
    }

    @discardableResult
    public func finishUtterance() -> Bool {
        finishUtteranceInternal(flushPending: true)
    }

    private func startEngine(token: Int) throws {
        let newEngine = AVAudioEngine()
        let inputNode = newEngine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            throw NSError(domain: "CloudglideAudio", code: 1, userInfo: [NSLocalizedDescriptionKey: "No active audio input device"])
        }

        guard let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Self.sampleRate, channels: 1, interleaved: false) else {
            throw NSError(domain: "CloudglideAudio", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to configure 16 kHz audio converter"])
        }

        var monoFallbackFormat: AVAudioFormat?
        let converter: AVAudioConverter
        if let direct = AVAudioConverter(from: hwFormat, to: targetFormat) {
            converter = direct
        } else if hwFormat.channelCount > 1,
                  hwFormat.commonFormat == .pcmFormatFloat32,
                  !hwFormat.isInterleaved,
                  let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: hwFormat.sampleRate, channels: 1, interleaved: false),
                  let monoConverter = AVAudioConverter(from: mono, to: targetFormat) {
            monoFallbackFormat = mono
            converter = monoConverter
        } else {
            throw NSError(domain: "CloudglideAudio", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to configure 16 kHz audio converter"])
        }

        engine = newEngine
        installAudioTap(
            inputNode,
            hwFormat: hwFormat,
            monoFallbackFormat: monoFallbackFormat,
            targetFormat: targetFormat,
            converter: converter,
            queue: chunkQueue,
            token: token
        )
        tapInstalled = true

        configObserver = EngineObserver(engine: newEngine) { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleReconfigure(expectedToken: token)
            }
        }

        newEngine.prepare()
        do {
            try newEngine.start()
        } catch {
            teardownEngine()
            throw error
        }
    }

    private func teardownEngine() {
        configObserver = nil
        if let activeEngine = engine {
            if tapInstalled {
                activeEngine.inputNode.removeTap(onBus: 0)
                tapInstalled = false
            }
            activeEngine.stop()
            activeEngine.reset()
            engine = nil
        } else {
            tapInstalled = false
        }
    }

    private func scheduleReconfigure(expectedToken: Int) {
        guard isListening, generation == expectedToken else { return }
        reconfigureTask?.cancel()
        reconfigureTask = Task { @MainActor [weak self] in
            await self?.reconfigureEngine(expectedToken: expectedToken)
        }
    }

    private func reconfigureEngine(expectedToken: Int) async {
        // Debounce rapid macOS route-change bursts (e.g. Bluetooth HFP/A2DP switching)
        try? await Task.sleep(for: .milliseconds(150))
        guard !Task.isCancelled, isListening, generation == expectedToken else { return }

        drainAudioQueue(expectedToken: expectedToken)
        guard !Task.isCancelled, isListening, generation == expectedToken else { return }

        if inSpeech, triggered {
            _ = finishUtteranceInternal(flushPending: true)
            guard !Task.isCancelled, isListening, generation == expectedToken else { return }
        }

        teardownEngine()
        generation &+= 1
        let newToken = generation
        chunkQueue.reset(token: newToken)
        resetAudioPipelineState()

        let retryDelaysMs: [UInt64] = [0, 200, 400, 700]
        for delayMs in retryDelaysMs {
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
            guard !Task.isCancelled, isListening, generation == newToken else { return }
            do {
                try startEngine(token: newToken)
                reconfigureTask = nil
                return
            } catch {
                teardownEngine()
            }
        }

        stop()
    }

    // AVAudioEngine invokes its tap off the main actor. Convert and enqueue into a bounded FIFO.
    private nonisolated func installAudioTap(
        _ node: AVAudioInputNode,
        hwFormat: AVAudioFormat,
        monoFallbackFormat: AVAudioFormat?,
        targetFormat: AVAudioFormat,
        converter: AVAudioConverter,
        queue: AudioChunkQueue,
        token: Int
    ) {
        node.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
            guard self != nil, buffer.frameLength > 0, queue.isValid(token: token) else { return }

            let inputBuffer: AVAudioPCMBuffer
            if let monoFormat = monoFallbackFormat {
                guard let src = buffer.floatChannelData?[0],
                      let monoBuffer = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: buffer.frameLength),
                      let dst = monoBuffer.floatChannelData?[0] else { return }
                monoBuffer.frameLength = buffer.frameLength
                dst.update(from: src, count: Int(buffer.frameLength))
                inputBuffer = monoBuffer
            } else {
                inputBuffer = buffer
            }

            let ratio = targetFormat.sampleRate / inputBuffer.format.sampleRate
            let outFrames = AVAudioFrameCount(max(1, Int(ceil(Double(inputBuffer.frameLength) * ratio)) + 32))
            guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outFrames) else { return }

            var error: NSError?
            var didSupply = false
            let status = converter.convert(to: converted, error: &error) { _, outStatus in
                if didSupply {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                didSupply = true
                outStatus.pointee = .haveData
                return inputBuffer
            }

            if status == .error || error != nil {
                converter.reset()
                return
            }

            let count = Int(converted.frameLength)
            guard count > 0, let channelData = converted.floatChannelData?[0] else { return }
            let chunk = Array(UnsafeBufferPointer(start: channelData, count: count))
            if queue.enqueue(chunk, token: token) {
                Task { @MainActor [weak self] in
                    self?.drainAudioQueue(expectedToken: token)
                }
            }
        }
    }

    private func drainAudioQueue(expectedToken: Int) {
        guard isListening, generation == expectedToken else { return }
        let chunks = chunkQueue.takeAll(token: expectedToken)
        guard !chunks.isEmpty else { return }

        for chunk in chunks {
            pendingSamples.append(contentsOf: chunk)
        }

        let totalFrames = pendingSamples.count / Self.frameSamples
        guard totalFrames > 0 else { return }

        let consumableCount = totalFrames * Self.frameSamples
        let batch = Array(pendingSamples.prefix(consumableCount))
        pendingSamples.removeFirst(consumableCount)

        let nowMs = MonotonicClock.nowMs()
        var batchPeakLevel: Float = 0
        var offset = 0

        for frameIndex in 0..<totalFrames {
            guard isListening, generation == expectedToken else { return }
            let end = offset + Self.frameSamples
            let frameTimeMs = nowMs - Double(totalFrames - 1 - frameIndex) * Self.frameDurationMs
            let level = processFrame(batch[offset..<end], timestampMs: frameTimeMs, expectedToken: expectedToken)
            if level > batchPeakLevel { batchPeakLevel = level }
            offset = end
        }

        guard isListening, generation == expectedToken else { return }

        if lastAudioLevelAtMs == 0 || nowMs - lastAudioLevelAtMs >= Self.audioLevelIntervalMs {
            lastAudioLevelAtMs = nowMs
            callbacks.onAudioLevel(batchPeakLevel)
        }
    }

    private func processFrame(_ frame: ArraySlice<Float>, timestampMs: Double, expectedToken: Int) -> Float {
        let energy = highPassEnergy(frame)
        let normalizedLevel = min(1.0, max(0.0, energy * 10.0))

        let startBoost: Float = assistantBusy ? 1.45 : 1.0
        let startThreshold = max(Self.minStartThreshold, noiseFloor * 2.6 + 0.004) * startBoost
        let baseHold = max(Self.minHoldThreshold, noiseFloor * 1.8 + 0.0025)
        // Track speaker voice loudness so dropping to room tone immediately counts as silence.
        let relativeHold = min(speechPeakEnergy * 0.22, 0.032)
        let holdThreshold = max(baseHold, relativeHold)

        if !inSpeech {
            leadIn.append(contentsOf: frame)
            if leadIn.count > Self.leadInSamples {
                leadIn.removeFirst(leadIn.count - Self.leadInSamples)
            }
            if energy < startThreshold {
                updateIdleNoiseFloor(energy: energy)
                return normalizedLevel
            }

            inSpeech = true
            triggered = false
            speechSamples = leadIn
            leadIn.removeAll(keepingCapacity: true)
            activeSpeechFrames = 0
            voicedFrames = 0
            strongOnsetFrames = 0
            consecutiveVoicedFrames = 0
            maxConsecutiveVoicedFrames = 0
            trailingSilenceFrames = 0
            silenceBreakVoicedFrames = 0
            speechPeakEnergy = energy
            lastPreviewAudioFrames = 0
            lastVoiceSampleCount = speechSamples.count
            lastVoiceAtMs = timestampMs
            windowMinEnergy = energy
            windowFrameCount = 0
        } else {
            let remaining = Self.maxUtteranceSamples - speechSamples.count
            if remaining > 0 {
                if frame.count <= remaining {
                    speechSamples.append(contentsOf: frame)
                } else {
                    speechSamples.append(contentsOf: frame.prefix(remaining))
                }
            }
        }

        activeSpeechFrames += 1
        updateInSpeechNoiseFloor(energy: energy)

        let isStrong = energy >= startThreshold
        let isVoiced = energy >= holdThreshold
        if isVoiced {
            if energy > speechPeakEnergy {
                speechPeakEnergy = speechPeakEnergy * 0.65 + energy * 0.35
            } else {
                speechPeakEnergy = speechPeakEnergy * 0.992 + energy * 0.008
            }
            voicedFrames += 1
            if isStrong { strongOnsetFrames += 1 }
            consecutiveVoicedFrames += 1
            if consecutiveVoicedFrames > maxConsecutiveVoicedFrames {
                maxConsecutiveVoicedFrames = consecutiveVoicedFrames
            }
            if trailingSilenceFrames > 0 {
                // Reject 10-20 ms breaths/clicks so they never reset the end-of-speech countdown.
                silenceBreakVoicedFrames += 1
                if silenceBreakVoicedFrames >= Self.resumeSpeechConfirmFrames || isStrong {
                    trailingSilenceFrames = 0
                    silenceBreakVoicedFrames = 0
                    lastVoiceSampleCount = speechSamples.count
                    lastVoiceAtMs = timestampMs
                } else {
                    trailingSilenceFrames += 1
                }
            } else {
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
                callbacks.onSpeechStart()
                guard isListening, generation == expectedToken else { return normalizedLevel }
            } else if trailingSilenceFrames >= Self.preTriggerAbortSilenceFrames ||
                      activeSpeechFrames >= Self.preTriggerMaxFrames ||
                      speechSamples.count >= Self.maxUtteranceSamples {
                abortCandidateSpeech()
                return normalizedLevel
            }
        }

        if triggered,
           activeSpeechFrames - lastPreviewAudioFrames >= Self.previewIntervalFrames,
           trailingSilenceFrames < Self.maxPreviewTrailingSilenceFrames {
            lastPreviewAudioFrames = activeSpeechFrames
            callbacks.onPreview(speechSamples)
            guard isListening, generation == expectedToken else { return normalizedLevel }
        }

        let endpointSilenceFrames = activeSpeechFrames <= Self.shortSpeechCutoffFrames
            ? Self.shortSilenceEndpointFrames
            : Self.longSilenceEndpointFrames

        if (triggered && trailingSilenceFrames >= endpointSilenceFrames) ||
           speechSamples.count >= Self.maxUtteranceSamples {
            _ = finishUtteranceInternal(flushPending: false)
        }

        return normalizedLevel
    }

    private func highPassEnergy(_ frame: ArraySlice<Float>) -> Float {
        var sumSq: Float = 0
        var prevX = hpfPrevX
        var prevY = hpfPrevY
        for raw in frame {
            let x = raw.isFinite ? raw : 0
            let y = Self.hpfAlpha * (prevY + x - prevX)
            prevX = x
            prevY = y
            sumSq += y * y
        }
        hpfPrevX = prevX
        hpfPrevY = prevY
        return sqrt(sumSq / Float(frame.count))
    }

    private func updateIdleNoiseFloor(energy: Float) {
        let rate: Float = energy < noiseFloor ? 0.08 : 0.015
        let updated = noiseFloor + (energy - noiseFloor) * rate
        noiseFloor = min(Self.maxNoiseFloor, max(Self.minNoiseFloor, updated))
    }

    private func updateInSpeechNoiseFloor(energy: Float) {
        if energy < windowMinEnergy {
            windowMinEnergy = energy
        }
        windowFrameCount += 1
        guard windowFrameCount >= Self.noiseWindowFrames else { return }
        // Steady elevated noise (fans, AC) has no syllable dips; track its floor so utterances never hang.
        if windowMinEnergy > noiseFloor * 1.25 {
            let updated = noiseFloor + (windowMinEnergy - noiseFloor) * 0.45
            noiseFloor = min(Self.maxNoiseFloor, max(Self.minNoiseFloor, updated))
        }
        windowMinEnergy = .greatestFiniteMagnitude
        windowFrameCount = 0
    }

    private func abortCandidateSpeech() {
        let keepCount = min(Self.leadInSamples, speechSamples.count)
        if keepCount > 0 {
            leadIn = Array(speechSamples.suffix(keepCount))
        }
        resetUtteranceState()
    }

    @discardableResult
    private func finishUtteranceInternal(flushPending: Bool) -> Bool {
        guard isListening, inSpeech else { return false }
        if flushPending, !pendingSamples.isEmpty, speechSamples.count < Self.maxUtteranceSamples {
            let remaining = Self.maxUtteranceSamples - speechSamples.count
            speechSamples.append(contentsOf: pendingSamples.prefix(remaining))
            pendingSamples.removeAll(keepingCapacity: true)
        }

        let wasTriggered = triggered
        let voiceEndMs = lastVoiceAtMs
        let captured: [Float]
        if wasTriggered {
            let cappedCount = min(speechSamples.count, Self.maxUtteranceSamples)
            let trimEnd = min(cappedCount, lastVoiceSampleCount + Self.maxTrailingSilenceSamples)
            if trimEnd > 0, trimEnd < speechSamples.count {
                captured = Array(speechSamples.prefix(trimEnd))
            } else if cappedCount < speechSamples.count {
                captured = Array(speechSamples.prefix(cappedCount))
            } else {
                captured = speechSamples
            }
        } else {
            captured = []
        }

        resetUtteranceState()
        guard wasTriggered, !captured.isEmpty else { return false }
        callbacks.onUtteranceAudioReady(captured, voiceEndMs)
        return true
    }

    private func resetUtteranceState() {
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
        speechPeakEnergy = 0
        lastPreviewAudioFrames = 0
        lastVoiceSampleCount = 0
        lastVoiceAtMs = 0
        windowMinEnergy = .greatestFiniteMagnitude
        windowFrameCount = 0
    }

    private func resetAudioPipelineState() {
        pendingSamples.removeAll(keepingCapacity: true)
        leadIn.removeAll(keepingCapacity: true)
        resetUtteranceState()
        lastAudioLevelAtMs = 0
        noiseFloor = Self.initialNoiseFloor
        hpfPrevX = 0
        hpfPrevY = 0
    }
}
