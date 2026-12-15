import Foundation
@preconcurrency import AVFoundation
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
/// and the converter only borrows its input during the synchronous conversion.
private final class TapScratchBuffers: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let ratio: Double
    private var mono: AVAudioPCMBuffer?
    private var converted: AVAudioPCMBuffer
    private var nextInput: AVAudioPCMBuffer?
    // Swift bridges a closure to a fresh Objective-C block on each convert call.
    // Cache the same public method's IMP and its native block before installing the tap.
    private typealias InputBlock = @convention(block) (
        AVAudioPacketCount, UnsafeMutablePointer<AVAudioConverterInputStatus>
    ) -> AVAudioBuffer?
    private typealias Convert = @convention(c) (
        AVAudioConverter, Selector, AVAudioBuffer, AutoreleasingUnsafeMutablePointer<NSError?>?, InputBlock
    ) -> AVAudioConverterOutputStatus
    private let selector = #selector(AVAudioConverter.convert(to:error:withInputFrom:))
    private let convertBuffer: Convert
    private lazy var inputBlock: InputBlock = { [unowned self] _, status in
        guard let input = nextInput else {
            status.pointee = .noDataNow
            return nil
        }
        nextInput = nil
        status.pointee = .haveData
        return input
    }

    init?(converter: AVAudioConverter, monoFallbackFormat: AVAudioFormat?) {
        self.converter = converter
        guard let implementation = converter.method(for: selector) else { return nil }
        convertBuffer = unsafeBitCast(implementation, to: Convert.self)
        ratio = converter.outputFormat.sampleRate / converter.inputFormat.sampleRate
        let initialFrames: AVAudioFrameCount = 4_096
        if let monoFallbackFormat {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: monoFallbackFormat, frameCapacity: initialFrames) else { return nil }
            mono = buffer
        }
        let capacity = AVAudioFrameCount(max(2_048, ceil(Double(initialFrames) * ratio) + 64))
        guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else { return nil }
        converted = output
        _ = inputBlock // Create the reusable converter callback before the first tap.
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let frames = buffer.frameLength
        guard frames > 0 else { return nil }
        let required = AVAudioFrameCount(ceil(Double(frames) * ratio) + 64)
        if required > converted.frameCapacity {
            guard let larger = AVAudioPCMBuffer(pcmFormat: converted.format, frameCapacity: required) else { return nil }
            converted = larger
        }
        if let mono, frames > mono.frameCapacity {
            guard let larger = AVAudioPCMBuffer(pcmFormat: mono.format, frameCapacity: frames) else { return nil }
            self.mono = larger
        }
        if let mono {
            guard let src = buffer.floatChannelData?[0], let dst = mono.floatChannelData?[0] else { return nil }
            mono.frameLength = frames
            dst.update(from: src, count: Int(frames))
            nextInput = mono
        } else {
            nextInput = buffer
        }

        converted.frameLength = converted.frameCapacity
        var error: NSError?
        let status = convertBuffer(converter, selector, converted, &error, inputBlock)
        nextInput = nil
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
private final class VADPipelineWorker: @unchecked Sendable {
    struct Output: Sendable {
        var events: [SpeechVADEngine.Event] = []
        var level: Float?
    }

    enum Command {
        case beginPushToTalk, endPushToTalk, finishUtterance
    }

    var vad = SpeechVADEngine()
    private var pendingSamples: [Float] = []
    private var pendingReadCursor = 0
    private var drainScratch: [Float] = []
    private var lastAudioLevelAtMs: Double = 0
    private var activeToken = 0
    private let ready = OSAllocatedUnfairLock(initialState: Output())

    init(maxQueuedSamples: Int) {
        // Reserve room for a full ring even just before half-capacity compaction.
        pendingSamples.reserveCapacity(2 * (maxQueuedSamples + SpeechVADEngine.frameSamples))
        drainScratch.reserveCapacity(SpeechVADEngine.frameSamples)
    }

    func reset(token: Int, assistantBusy: Bool) {
        activeToken = token
        pendingSamples.removeAll(keepingCapacity: true)
        pendingReadCursor = 0
        drainScratch.removeAll(keepingCapacity: true)
        lastAudioLevelAtMs = 0
        vad.resetAll()
        vad.assistantBusy = assistantBusy
        ready.withLock { $0 = Output() }
    }

    func takeOutput() -> Output {
        ready.withLock { output in
            defer { output = Output() }
            return output
        }
    }

    /// Returns true when a new main-queue delivery is needed.
    @discardableResult
    func drain(_ ring: AudioRingBuffer, token: Int) -> Bool {
        guard token == activeToken, ring.drain(into: &pendingSamples, token: token) else { return false }

        let frameSamples = SpeechVADEngine.frameSamples
        let totalFrames = (pendingSamples.count - pendingReadCursor) / frameSamples
        guard totalFrames > 0 else { return false }
        let nowMs = MonotonicClock.nowMs()
        var peak: Float = 0
        var events: [SpeechVADEngine.Event] = []
        for frameIndex in 0..<totalFrames {
            let end = pendingReadCursor + frameSamples
            let frameTime = nowMs - Double(totalFrames - 1 - frameIndex) * SpeechVADEngine.frameDurationMs
            let frame = vad.processFrame(pendingSamples[pendingReadCursor..<end], timestampMs: frameTime)
            pendingReadCursor = end
            peak = max(peak, frame.level)
            if !frame.events.isEmpty { events.append(contentsOf: frame.events) }
        }

        if pendingReadCursor == pendingSamples.count {
            pendingSamples.removeAll(keepingCapacity: true)
            pendingReadCursor = 0
        } else if pendingReadCursor >= max(4_096, pendingSamples.capacity / 2) {
            pendingSamples.removeFirst(pendingReadCursor)
            pendingReadCursor = 0
        }

        let sendLevel = lastAudioLevelAtMs == 0 || nowMs - lastAudioLevelAtMs >= 33
        guard sendLevel || !events.isEmpty else { return false }
        if sendLevel { lastAudioLevelAtMs = nowMs }
        let batch = Output(events: events, level: sendLevel ? peak : nil)
        return ready.withLock { output in
            if output.events.isEmpty, output.level == nil {
                output = batch
                return true
            }
            output.events.append(contentsOf: batch.events)
            if let level = batch.level { output.level = level }
            return false
        }
    }

    func flush(_ command: Command, ring: AudioRingBuffer, token: Int) -> Output {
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
            guard vad.inSpeech else { return output }
            event = vad.finishUtterance(extraSamples: takePendingSuffix())
        }
        if let event { output.events.append(event) }
        return output
    }

    private func takePendingSuffix() -> [Float] {
        drainScratch.removeAll(keepingCapacity: true)
        drainScratch.append(contentsOf: pendingSamples[pendingReadCursor...])
        pendingSamples.removeAll(keepingCapacity: true)
        pendingReadCursor = 0
        return drainScratch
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

        public init(
            onAudioLevel: @escaping (Float) -> Void = { _ in },
            onSpeechStart: @escaping () -> Void = {},
            onPreview: @escaping ([Float]) -> Void = { _ in },
            onEndpointCandidate: @escaping ([Float]) -> Void = { _ in },
            onEndpointCandidateRevoked: @escaping () -> Void = {},
            onUtteranceAudioReady: @escaping ([Float], Double) -> Void = { _, _ in }
        ) {
            self.onAudioLevel = onAudioLevel
            self.onSpeechStart = onSpeechStart
            self.onPreview = onPreview
            self.onEndpointCandidate = onEndpointCandidate
            self.onEndpointCandidateRevoked = onEndpointCandidateRevoked
            self.onUtteranceAudioReady = onUtteranceAudioReady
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

    @discardableResult
    private func deliver(_ output: VADPipelineWorker.Output, token: Int) -> Bool {
        var completed = false
        for event in output.events {
            // A callback may stop or restart capture before the rest of the batch.
            guard isListening, generation == token else { return completed }
            switch event {
            case .speechStarted:
                callbacks.onSpeechStart()
            case .previewReady(let samples):
                callbacks.onPreview(samples)
            case .endpointCandidate(let samples):
                callbacks.onEndpointCandidate(samples)
            case .endpointCandidateRevoked:
                callbacks.onEndpointCandidateRevoked()
            case .utteranceCompleted(let samples, let voiceEndMs):
                completed = true
                callbacks.onUtteranceAudioReady(samples, voiceEndMs)
            }
        }
        if isListening, generation == token, let level = output.level {
            callbacks.onAudioLevel(level)
        }
        return completed
    }
}
