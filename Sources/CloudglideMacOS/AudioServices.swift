import Foundation
@preconcurrency import AVFoundation
@preconcurrency import Dispatch
import os
import CloudglideCore

/// A bounded FIFO for one capture generation. Only the first write to an empty
/// ring schedules a drain. A stale tap cannot overwrite a newer session.
public final class AudioRingBuffer: Sendable {
    private struct State: Sendable {
        var samples: [Float]
        var token = 0
        var readIndex = 0
        var count = 0
    }

    private let state: OSAllocatedUnfairLock<State>

    public init(maxQueuedSamples: Int = 32_000) {
        precondition(maxQueuedSamples > 0)
        state = OSAllocatedUnfairLock(initialState: State(samples: [Float](repeating: 0, count: maxQueuedSamples)))
    }

    public func reset(token: Int) {
        state.withLock {
            $0.token = token
            $0.readIndex = 0
            $0.count = 0
        }
    }

    /// The pointer is borrowed only for the synchronous, locked bulk copy.
    public func enqueue(samples: UnsafePointer<Float>, count: Int, token: Int) -> Bool {
        state.withLockUnchecked { state in
            guard state.token == token, count > 0 else { return false }
            let schedule = state.count == 0
            let capacity = state.samples.count
            let length = min(count, capacity)
            let source = samples.advanced(by: count - length)
            let writeIndex = (state.readIndex + state.count) % capacity
            let first = min(length, capacity - writeIndex)
            state.samples.withUnsafeMutableBufferPointer { buffer in
                let base = buffer.baseAddress!
                base.advanced(by: writeIndex).update(from: source, count: first)
                if first < length {
                    base.update(from: source.advanced(by: first), count: length - first)
                }
            }
            let overflow = max(0, state.count + length - capacity)
            state.readIndex = (state.readIndex + overflow) % capacity
            state.count += length - overflow
            return schedule
        }
    }

    /// Append all available samples in FIFO order. The destination stays with
    /// the caller and can reuse its capacity across drains.
    @discardableResult
    public func drain(into destination: inout [Float], token: Int) -> Bool {
        state.withLockUnchecked { state in
            guard state.token == token, state.count > 0 else { return false }
            let first = min(state.count, state.samples.count - state.readIndex)
            destination.append(contentsOf: state.samples[state.readIndex..<(state.readIndex + first)])
            if first < state.count {
                destination.append(contentsOf: state.samples.prefix(state.count - first))
            }
            state.readIndex = (state.readIndex + state.count) % state.samples.count
            state.count = 0
            return true
        }
    }
}

/// One instance per installed tap. AVAudioEngine serializes calls for that tap,
/// so pre-allocated scratch buffers eliminate per-callback PCM allocations safely.
private final class TapScratchBuffers: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let ratio: Double
    private var mono: AVAudioPCMBuffer?
    private var converted: AVAudioPCMBuffer

    init?(converter: AVAudioConverter, monoFallbackFormat: AVAudioFormat?) {
        self.converter = converter
        ratio = converter.outputFormat.sampleRate / converter.inputFormat.sampleRate
        let initialFrames: AVAudioFrameCount = 4_096
        if let monoFallbackFormat {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: monoFallbackFormat, frameCapacity: initialFrames) else { return nil }
            mono = buffer
        }
        let capacity = AVAudioFrameCount(max(2_048, ceil(Double(initialFrames) * ratio) + 64))
        guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else { return nil }
        converted = output
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let frames = buffer.frameLength
        guard frames > 0 else { return nil }
        let required = AVAudioFrameCount(ceil(Double(frames) * ratio) + 64)
        if required > converted.frameCapacity {
            guard let larger = AVAudioPCMBuffer(pcmFormat: converted.format, frameCapacity: required) else { return nil }
            converted = larger
        }
        let sourceBuffer: AVAudioPCMBuffer
        if let mono {
            if frames > mono.frameCapacity {
                guard let larger = AVAudioPCMBuffer(pcmFormat: mono.format, frameCapacity: frames) else { return nil }
                self.mono = larger
                guard let src = buffer.floatChannelData?[0], let dst = larger.floatChannelData?[0] else { return nil }
                larger.frameLength = frames
                dst.update(from: src, count: Int(frames))
                sourceBuffer = larger
            } else {
                guard let src = buffer.floatChannelData?[0], let dst = mono.floatChannelData?[0] else { return nil }
                mono.frameLength = frames
                dst.update(from: src, count: Int(frames))
                sourceBuffer = mono
            }
        } else {
            sourceBuffer = buffer
        }

        converted.frameLength = converted.frameCapacity
        var error: NSError?
        var supplied = false
        let status = converter.convert(to: converted, error: &error) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return sourceBuffer
        }
        guard status != .error, error == nil else {
            converter.reset()
            return nil
        }
        return converted
    }
}

/// All mutable DSP state is confined to vadQueue. The locked output is the
/// only handoff to main, so a synchronous flush can collect earlier events
/// even when their asynchronous main-queue delivery is still waiting.
package final class VADPipelineWorker: @unchecked Sendable {
    package static let streamingChunkSamples = 3_840 // 240 ms at 16 kHz

    package struct Output: Sendable {
        package enum DeliveryItem: Sendable {
            case event(SpeechVADEngine.Event)
            case streamingChunk([Float])
        }

        package var items: [DeliveryItem] = []
        package var level: Float?

        package var events: [SpeechVADEngine.Event] {
            items.compactMap {
                guard case .event(let event) = $0 else { return nil }
                return event
            }
        }

        package var streamingChunks: [[Float]] {
            items.compactMap {
                guard case .streamingChunk(let samples) = $0 else { return nil }
                return samples
            }
        }
    }

    package enum Command: Sendable {
        case beginPushToTalk, endPushToTalk, finishUtterance
    }

    package fileprivate(set) var vad = SpeechVADEngine()
    private var pendingSamples: [Float] = []
    private var pendingReadCursor = 0
    private var streamingBuffer: [Float] = []
    private var streamingReadCursor = 0
    private var streamingActive = false
    private var streamingEmittedSamples = 0
    private var lastAudioLevelAtMs: Double = 0
    private var activeToken = 0
    private let ready = OSAllocatedUnfairLock(initialState: Output())

    package init(maxQueuedSamples: Int) {
        // Reserve room for a full ring even just before half-capacity compaction.
        pendingSamples.reserveCapacity(2 * (maxQueuedSamples + SpeechVADEngine.frameSamples))
        streamingBuffer.reserveCapacity(2 * Self.streamingChunkSamples)
    }

    package func reset(token: Int, assistantBusy: Bool) {
        activeToken = token
        pendingSamples.removeAll(keepingCapacity: true)
        pendingReadCursor = 0
        resetStreaming()
        lastAudioLevelAtMs = 0
        vad.resetAll()
        vad.assistantBusy = assistantBusy
        ready.withLock { $0 = Output() }
    }

    package func takeOutput() -> Output {
        ready.withLock { output in
            defer { output = Output() }
            return output
        }
    }

    /// Returns true when a new main-queue delivery is needed.
    @discardableResult
    package func drain(_ ring: AudioRingBuffer, token: Int) -> Bool {
        guard token == activeToken, ring.drain(into: &pendingSamples, token: token) else { return false }

        let frameSamples = SpeechVADEngine.frameSamples
        let totalFrames = (pendingSamples.count - pendingReadCursor) / frameSamples
        guard totalFrames > 0 else { return false }
        let nowMs = MonotonicClock.nowMs()
        var peak: Float = 0
        var batch = Output()
        for frameIndex in 0..<totalFrames {
            let end = pendingReadCursor + frameSamples
            let frameTime = nowMs - Double(totalFrames - 1 - frameIndex) * SpeechVADEngine.frameDurationMs
            let samples = pendingSamples[pendingReadCursor..<end]
            let frame = vad.processFrame(samples, timestampMs: frameTime)
            pendingReadCursor = end
            peak = max(peak, frame.level)
            for event in frame.events { append(event, to: &batch) }
            if streamingActive && vad.inSpeech {
                appendStreamingFrame(samples, to: &batch)
            }
        }

        if pendingReadCursor == pendingSamples.count {
            pendingSamples.removeAll(keepingCapacity: true)
            pendingReadCursor = 0
        } else if pendingReadCursor >= max(4_096, pendingSamples.capacity / 2) {
            pendingSamples.removeFirst(pendingReadCursor)
            pendingReadCursor = 0
        }

        let sendLevel = lastAudioLevelAtMs == 0 || nowMs - lastAudioLevelAtMs >= 33
        guard sendLevel || !batch.items.isEmpty else { return false }
        if sendLevel {
            lastAudioLevelAtMs = nowMs
            batch.level = peak
        }
        return ready.withLock { [batch] output in
            if output.items.isEmpty, output.level == nil {
                output = batch
                return true
            }
            output.items.append(contentsOf: batch.items)
            if let level = batch.level { output.level = level }
            return false
        }
    }

    package func flush(_ command: Command, ring: AudioRingBuffer, token: Int) -> Output {
        guard token == activeToken else { return Output() }
        drain(ring, token: token)
        var output = takeOutput()
        let event: SpeechVADEngine.Event?
        switch command {
        case .beginPushToTalk:
            event = vad.beginPushToTalk(timestampMs: MonotonicClock.nowMs())
        case .endPushToTalk:
            event = vad.endPushToTalk(extraSamples: takePendingSuffix())
        case .finishUtterance:
            event = vad.inSpeech ? vad.finishUtterance(extraSamples: takePendingSuffix()) : nil
        }
        if let event {
            append(event, to: &output)
        } else if command != .beginPushToTalk {
            resetStreaming()
        }
        return output
    }

    private func resetStreaming() {
        streamingBuffer.removeAll(keepingCapacity: true)
        streamingReadCursor = 0
        streamingActive = false
        streamingEmittedSamples = 0
    }

    private func append(_ event: SpeechVADEngine.Event, to output: inout Output) {
        switch event {
        case .speechStarted:
            output.items.append(.event(event))
            resetStreaming()
            streamingActive = true
            streamingBuffer.append(contentsOf: vad.currentSpeechBufferSnapshot())
            emitFullChunks(to: &output)
        case .utteranceCompleted(let samples, _):
            // The final clip includes the sub-frame suffix and may trim trailing silence.
            while streamingActive && streamingEmittedSamples < samples.count {
                let end = min(streamingEmittedSamples + Self.streamingChunkSamples, samples.count)
                output.items.append(.streamingChunk(Array(samples[streamingEmittedSamples..<end])))
                streamingEmittedSamples = end
            }
            resetStreaming()
            output.items.append(.event(event))
        default:
            output.items.append(.event(event))
        }
    }

    private func appendStreamingFrame(_ frame: ArraySlice<Float>, to output: inout Output) {
        let trackedCount = streamingEmittedSamples + streamingBuffer.count - streamingReadCursor
        let added = vad.currentSpeechSampleCount - trackedCount
        guard added > 0 else { return } // The onset snapshot already contains its triggering frame.
        if added <= frame.count {
            streamingBuffer.append(contentsOf: frame.prefix(added))
        } else {
            streamingBuffer.append(contentsOf: vad.takeRecentSpeechSamples(since: trackedCount))
        }
        emitFullChunks(to: &output)
    }

    private func emitFullChunks(to output: inout Output) {
        while streamingBuffer.count - streamingReadCursor >= Self.streamingChunkSamples {
            let end = streamingReadCursor + Self.streamingChunkSamples
            output.items.append(.streamingChunk(Array(streamingBuffer[streamingReadCursor..<end])))
            streamingReadCursor = end
            streamingEmittedSamples += Self.streamingChunkSamples
        }
        if streamingReadCursor == streamingBuffer.count {
            streamingBuffer.removeAll(keepingCapacity: true)
            streamingReadCursor = 0
        } else if streamingReadCursor >= Self.streamingChunkSamples {
            streamingBuffer.removeFirst(streamingReadCursor)
            streamingReadCursor = 0
        }
    }

    private func takePendingSuffix() -> [Float] {
        let suffix = Array(pendingSamples[pendingReadCursor...])
        pendingSamples.removeAll(keepingCapacity: true)
        pendingReadCursor = 0
        return suffix
    }
}

/// Microphone PCM stays in memory. The speech model receives only bounded, voiced clips.
@MainActor
public final class AudioCaptureService {
    public struct Callbacks {
        public var onAudioLevel: (Float) -> Void
        public var onSpeechStart: () -> Void
        public var onPreview: ([Float]) -> Void
        public var onEndpointCandidate: ([Float]) -> Void
        public var onEndpointCandidateRevoked: () -> Void
        public var onUtteranceAudioReady: ([Float], Double) -> Void
        /// Confirmed 16 kHz mono PCM, including pre-roll and a possible short final chunk.
        public var onStreamingAudioChunk: ([Float]) -> Void

        public init(
            onAudioLevel: @escaping (Float) -> Void = { _ in },
            onSpeechStart: @escaping () -> Void = {},
            onPreview: @escaping ([Float]) -> Void = { _ in },
            onEndpointCandidate: @escaping ([Float]) -> Void = { _ in },
            onEndpointCandidateRevoked: @escaping () -> Void = {},
            onUtteranceAudioReady: @escaping ([Float], Double) -> Void = { _, _ in },
            onStreamingAudioChunk: @escaping ([Float]) -> Void = { _ in }
        ) {
            self.onAudioLevel = onAudioLevel
            self.onSpeechStart = onSpeechStart
            self.onPreview = onPreview
            self.onEndpointCandidate = onEndpointCandidate
            self.onEndpointCandidateRevoked = onEndpointCandidateRevoked
            self.onUtteranceAudioReady = onUtteranceAudioReady
            self.onStreamingAudioChunk = onStreamingAudioChunk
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

    private static let maxQueuedSamples = 32_000 // Two seconds at 16 kHz.
    private let ring = AudioRingBuffer(maxQueuedSamples: AudioCaptureService.maxQueuedSamples)
    private let vadQueue = DispatchQueue(label: "dev.cloudglide.audio.vad", qos: .userInteractive)
    private let worker = VADPipelineWorker(maxQueuedSamples: AudioCaptureService.maxQueuedSamples)

    /// Raised while Cloudglide is actively thinking/acting so room noise, breathing, or speaker cues
    /// never accidentally abort an in-flight turn, while clear human speech still interrupts immediately.
    public var assistantBusy = false {
        didSet {
            guard assistantBusy != oldValue else { return }
            vadQueue.sync { [worker, assistantBusy] in worker.vad.assistantBusy = assistantBusy }
        }
    }

    public private(set) var isPushToTalkActive = false

    private var engine: AVAudioEngine?
    private var tapInstalled = false
    private var configObserver: EngineObserver?
    private var reconfigureTask: Task<Void, Never>?

    private var isListening = false
    private var callbacks = Callbacks()
    private var generation = 0
    private var pendingDelivery: ArraySlice<VADPipelineWorker.Output.DeliveryItem> = []
    private var pendingLevel: Float?

    public init() {}

    public func start(callbacks: Callbacks) throws {
        stop()
        self.callbacks = callbacks
        do {
            try startEngine(token: generation)
            isListening = true
        } catch {
            stop()
            throw error
        }
    }

    public func stop() {
        reconfigureTask?.cancel()
        reconfigureTask = nil
        isListening = false
        callbacks = Callbacks()
        resetPipeline()
        teardownEngine()
    }

    private func resetPipeline() {
        generation &+= 1
        pendingDelivery = []
        pendingLevel = nil
        isPushToTalkActive = false
        ring.reset(token: generation)
        vadQueue.sync { [worker, generation, assistantBusy] in
            worker.reset(token: generation, assistantBusy: assistantBusy)
        }
    }

    public func beginPushToTalk(callbacks: Callbacks) throws {
        if isListening {
            self.callbacks = callbacks
        } else {
            try start(callbacks: callbacks)
        }
        isPushToTalkActive = true
        flush(.beginPushToTalk)
    }

    @discardableResult
    public func endPushToTalk() -> Bool {
        let wasActive = isPushToTalkActive
        isPushToTalkActive = false
        guard isListening else {
            vadQueue.sync { [worker] in worker.vad.pushToTalkActive = false }
            return false
        }
        // A route change can finish the hold before its key-up arrives.
        guard wasActive else { return false }
        return flush(.endPushToTalk)
    }

    @discardableResult
    public func finishUtterance() -> Bool {
        guard isListening else { return false }
        return isPushToTalkActive ? endPushToTalk() : flush(.finishUtterance)
    }

    @discardableResult
    private func flush(_ command: VADPipelineWorker.Command) -> Bool {
        let token = generation
        let output = vadQueue.sync { [worker, ring] in
            worker.flush(command, ring: ring, token: token)
        }
        return deliver(output, token: token)
    }

    private func startEngine(token: Int) throws {
        let newEngine = AVAudioEngine()
        let inputNode = newEngine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            throw NSError(domain: "CloudglideAudio", code: 1, userInfo: [NSLocalizedDescriptionKey: "No active audio input device"])
        }

        guard let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: SpeechVADEngine.sampleRate, channels: 1, interleaved: false) else {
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

        guard let scratch = TapScratchBuffers(converter: converter, monoFallbackFormat: monoFallbackFormat) else {
            throw NSError(domain: "CloudglideAudio", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate microphone buffers"])
        }
        engine = newEngine
        installAudioTap(inputNode, hwFormat: hwFormat, scratch: scratch, token: token)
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

        // Stop the producer before draining the old route's final samples.
        teardownEngine()
        finishUtterance()
        guard !Task.isCancelled, isListening, generation == expectedToken else { return }
        resetPipeline()
        let newToken = generation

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

    // Build the dispatch block once, outside the real-time tap callback.
    private nonisolated func installAudioTap(
        _ node: AVAudioInputNode,
        hwFormat: AVAudioFormat,
        scratch: TapScratchBuffers,
        token: Int
    ) {
        let drain: @Sendable @convention(block) () -> Void = { [weak self, worker, ring] in
            guard worker.drain(ring, token: token) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isListening, self.generation == token else { return }
                self.deliver(self.worker.takeOutput(), token: token)
            }
        }
        node.installTap(onBus: 0, bufferSize: 1_024, format: hwFormat) { [ring, vadQueue] buffer, _ in
            guard let converted = scratch.convert(buffer),
                  let samples = converted.floatChannelData?[0] else { return }
            if ring.enqueue(samples: samples, count: Int(converted.frameLength), token: token) {
                vadQueue.async(execute: drain)
            }
        }
    }

    /// Exercise the same delivery and cancellation path without starting an audio engine.
    package func testDeliver(using inputSamples: [Float], callbacks: Callbacks, pushToTalk: Bool = false) {
        precondition(!isListening && inputSamples.count <= Self.maxQueuedSamples)
        self.callbacks = callbacks
        isListening = true
        let token = generation
        defer { if generation == token { stop() } }
        if pushToTalk {
            isPushToTalkActive = true
            flush(.beginPushToTalk)
        }
        guard generation == token else { return }
        if !inputSamples.isEmpty {
            _ = ring.enqueue(samples: inputSamples, count: inputSamples.count, token: token)
            vadQueue.sync { [worker, ring] in _ = worker.drain(ring, token: token) }
            deliver(worker.takeOutput(), token: token)
        }
        if generation == token { finishUtterance() }
    }

    @discardableResult
    private func deliver(_ output: VADPipelineWorker.Output, token: Int) -> Bool {
        guard isListening, generation == token else { return false }
        var completed = false
        // A callback may synchronously finish the utterance. Its tail and completion
        // must follow any chunks still waiting in the outer batch.
        if pendingDelivery.isEmpty {
            pendingDelivery = output.items[...]
        } else {
            pendingDelivery.append(contentsOf: output.items)
        }
        if let level = output.level { pendingLevel = level }
        while !pendingDelivery.isEmpty {
            // A callback may stop or restart capture before the rest of the batch.
            guard isListening, generation == token else { return completed }
            switch pendingDelivery.removeFirst() {
            case .streamingChunk(let samples):
                callbacks.onStreamingAudioChunk(samples)
            case .event(.speechStarted):
                callbacks.onSpeechStart()
            case .event(.previewReady(let samples)):
                callbacks.onPreview(samples)
            case .event(.endpointCandidate(let samples)):
                callbacks.onEndpointCandidate(samples)
            case .event(.endpointCandidateRevoked):
                callbacks.onEndpointCandidateRevoked()
            case .event(.utteranceCompleted(let samples, let voiceEndMs)):
                completed = true
                callbacks.onUtteranceAudioReady(samples, voiceEndMs)
            }
        }
        guard isListening, generation == token else { return completed }
        pendingDelivery = []
        if let level = pendingLevel {
            pendingLevel = nil
            callbacks.onAudioLevel(level)
        }
        return completed
    }
}
