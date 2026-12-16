import Foundation
import AppKit
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Metal
import Carbon
@preconcurrency import ScreenCaptureKit
import ImageIO
import UniformTypeIdentifiers
import os
import CloudglideCore

public enum ScreenCaptureError: Error, LocalizedError, Sendable {
    case permissionDenied
    case noDisplayFound
    case encodingFailed
    case blockedForSensitiveContent(String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Screen Recording permission is not granted. Enable Cloudglide in System Settings > Privacy & Security > Screen & System Audio Recording."
        case .noDisplayFound:
            return "No active macOS display was found for capture."
        case .encodingFailed:
            return "Failed to encode captured frame as JPEG."
        case .blockedForSensitiveContent(let reason):
            return "Screen capture blocked: \(reason)"
        }
    }
}

private struct FocusStamp: Sendable, Equatable {
    let app: StreamFocusStamp
    let windowNumber: CGWindowID?

    var pid: pid_t { app.pid }
    var bundleID: String { app.bundleID }

    static func current(excluding excludedWindowIDs: Set<CGWindowID>) -> FocusStamp {
        let app = ActiveFocusTracker.syncFromWorkspace()
        return FocusStamp(
            app: app,
            windowNumber: AccessibilityService.topWindowNumber(for: app.pid, excluding: excludedWindowIDs)
        )
    }
}

/// Dispatch sources are thread-safe, but the Swift 6.0 SDK lacks a Sendable conformance.
private final class MemoryPressureMonitor: @unchecked Sendable {
    let source = DispatchSource.makeMemoryPressureSource(
        eventMask: [.warning, .critical], queue: DispatchQueue.global(qos: .utility)
    )

    deinit { source.cancel() }
}

private struct SendablePixelBuffer: @unchecked Sendable {
    let value: CVPixelBuffer
}

private struct SendableStreamBox: @unchecked Sendable {
    let stream: SCStream
}

private struct CachedScreenshotFilter: @unchecked Sendable {
    let displayID: UInt32
    let excludedWindowIDs: Set<CGWindowID>
    let descriptor: DisplayDescriptor
    let filter: SCContentFilter
    let cachedAtMs: Double
}

private struct BufferedStreamSample: Sendable {
    let generation: UInt64
    let capturedAt: Date
    let monotonicMs: Double
    let display: DisplayDescriptor
    let pixelWidth: Int
    let pixelHeight: Int
    let focus: StreamFocusStamp
    let pixelBuffer: SendablePixelBuffer
}

private final class StreamSampleStore: Sendable {
    private struct State: Sendable {
        var activeGeneration: UInt64?
        var sample: BufferedStreamSample?
        var lastInvalidatedMs: Double = 0
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func activate(generation: UInt64) {
        let displaced = lock.withLock { state -> BufferedStreamSample? in
            let old = state.sample
            state.activeGeneration = generation
            state.sample = nil
            return old
        }
        _ = displaced
    }

    func deactivateAndClear() {
        let nowMs = MonotonicClock.nowMs()
        let displaced = lock.withLock { state -> BufferedStreamSample? in
            let old = state.sample
            state.activeGeneration = nil
            state.sample = nil
            state.lastInvalidatedMs = max(state.lastInvalidatedMs, nowMs)
            return old
        }
        _ = displaced
    }

    func deactivate(ifGeneration generation: UInt64) {
        let nowMs = MonotonicClock.nowMs()
        let displaced = lock.withLock { state -> BufferedStreamSample? in
            guard state.activeGeneration == generation else { return nil }
            let old = state.sample
            state.activeGeneration = nil
            state.sample = nil
            state.lastInvalidatedMs = max(state.lastInvalidatedMs, nowMs)
            return old
        }
        _ = displaced
    }

    func clearSample(for generation: UInt64) {
        let nowMs = MonotonicClock.nowMs()
        let displaced = lock.withLock { state -> BufferedStreamSample? in
            guard state.activeGeneration == generation else { return nil }
            let old = state.sample
            state.sample = nil
            state.lastInvalidatedMs = max(state.lastInvalidatedMs, nowMs)
            return old
        }
        _ = displaced
    }

    func invalidateBufferedSample() {
        let nowMs = MonotonicClock.nowMs()
        let displaced = lock.withLock { state -> BufferedStreamSample? in
            let old = state.sample
            state.sample = nil
            state.lastInvalidatedMs = max(state.lastInvalidatedMs, nowMs)
            return old
        }
        _ = displaced
    }

    func isActive(generation: UInt64) -> Bool {
        lock.withLock { $0.activeGeneration == generation }
    }

    func store(_ sample: BufferedStreamSample, for generation: UInt64) {
        let displaced = lock.withLock { state -> BufferedStreamSample? in
            guard state.activeGeneration == generation,
                  sample.monotonicMs >= state.lastInvalidatedMs else {
                return sample
            }
            let old = state.sample
            state.sample = sample
            return old
        }
        _ = displaced
    }

    func snapshot(for generation: UInt64) -> (sample: BufferedStreamSample?, lastInvalidatedMs: Double) {
        lock.withLock { state in
            let sample = (state.activeGeneration == generation) ? state.sample : nil
            return (sample, state.lastInvalidatedMs)
        }
    }
}

private final class StreamOutputBridge: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let generation: UInt64
    private let display: DisplayDescriptor
    private let expectedWidth: Int
    private let expectedHeight: Int
    private let maxAllowedWidth: Int
    private let store: StreamSampleStore
    private let onStop: @Sendable (UInt64) -> Void

    private static let machTimebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    init(
        generation: UInt64,
        display: DisplayDescriptor,
        expectedWidth: Int,
        expectedHeight: Int,
        maxAllowedWidth: Int,
        store: StreamSampleStore,
        onStop: @escaping @Sendable (UInt64) -> Void
    ) {
        self.generation = generation
        self.display = display
        self.expectedWidth = expectedWidth
        self.expectedHeight = expectedHeight
        self.maxAllowedWidth = maxAllowedWidth
        self.store = store
        self.onStop = onStop
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferIsValid(sampleBuffer) else { return }
        guard store.isActive(generation: generation) else { return }
        let focus = ActiveFocusTracker.fastFocus()
        guard focus.pid > 0, !AccessibilityService.isForbiddenBundleID(focus.bundleID),
              !IsSecureEventInputEnabled() else {
            store.clearSample(for: generation)
            AccessibilityService.snapshotCache.invalidate()
            return
        }

        guard let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let attachments = attachmentsArray.first,
              let statusRaw = attachments[.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRaw) else {
            return
        }

        switch status {
        case .complete:
            break
        case .idle, .started:
            // Never rejuvenate an older sample when the display is idle or starting.
            return
        case .blank, .suspended, .stopped:
            store.clearSample(for: generation)
            return
        @unknown default:
            return
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0,
              width == expectedWidth, height == expectedHeight,
              width <= maxAllowedWidth else {
            store.clearSample(for: generation)
            return
        }

        let arrivalMs = MonotonicClock.nowMs()
        let arrivalDate = Date()
        let frameMs: Double
        if let rawDisplayTime = attachments[.displayTime] as? NSNumber,
           rawDisplayTime.uint64Value > 0 {
            let displayMs = Self.machAbsoluteTimeToMs(rawDisplayTime.uint64Value)
            let deltaMs = arrivalMs - displayMs
            frameMs = (deltaMs >= 0 && deltaMs < 1_000) ? displayMs : arrivalMs
        } else {
            frameMs = arrivalMs
        }
        let capturedAt = arrivalDate.addingTimeInterval(-(arrivalMs - frameMs) / 1_000.0)
        guard focus.focusGeneration == ActiveFocusTracker.currentGeneration else { return }

        let sample = BufferedStreamSample(
            generation: generation,
            capturedAt: capturedAt,
            monotonicMs: frameMs,
            display: display,
            pixelWidth: width,
            pixelHeight: height,
            focus: focus,
            pixelBuffer: SendablePixelBuffer(value: pixelBuffer)
        )
        store.store(sample, for: generation)
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        store.deactivate(ifGeneration: generation)
        onStop(generation)
    }

    private static func machAbsoluteTimeToMs(_ ticks: UInt64) -> Double {
        let denom = UInt64(max(1, machTimebase.denom))
        let numer = UInt64(machTimebase.numer)
        let (quotient, remainder) = ticks.quotientAndRemainder(dividingBy: denom)
        let ns = quotient &* numer &+ (remainder &* numer) / denom
        return Double(ns) / 1_000_000.0
    }
}

/// Real-time macOS screen capture backed by ScreenCaptureKit with a local SCStream,
/// single-sample backpressure, on-demand JPEG/AX conversion, and explicit fresh-frame fallback.
public actor ScreenCaptureService: ScreenCaptureProvider {
    private static let maxAllowedWidth: Int = 1440
    private static let maxLatestFrameAgeMs: Double = 250
    private static let metalDevice = MTLCreateSystemDefaultDevice()
    private static let ciContext: CIContext = {
        let options: [CIContextOption: Any] = [.cacheIntermediates: false, .priorityRequestLow: false]
        if let device = metalDevice {
            return CIContext(mtlDevice: device, options: options)
        }
        return CIContext(options: options)
    }()
    private static let jpegColorSpace: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static let jpegQualityOption = CIImageRepresentationOption(
        rawValue: kCGImageDestinationLossyCompressionQuality as String
    )
    package static let isUsingMetalCIContext = metalDevice != nil

    private let pressureMonitor = MemoryPressureMonitor()
    private let focusHook: UUID
    private var lastConvertedLumaSignature: UInt64?
    private var lastJPEGSourceMs: Double?
    private var lastConvertedFrame: ScreenFrame?
    private var lastConvertedFocus: FocusStamp?
    private let maxBufferSize: Int
    private let maxImageWidth: Int
    private let jpegQuality: Double
    private var sequence: UInt64 = 0
    private var selectedDisplayID: UInt32?
    private var excludeWindowIDs: Set<CGWindowID> = []

    private var isContinuousCaptureRequested: Bool = false
    private var requestedIntervalMs: UInt64 = 100
    private var streamGeneration: UInt64 = 0
    private var bufferEpoch: UInt64 = 0
    private var streamLifecycleTask: Task<Void, Never>?
    private var pendingStopTask: Task<Void, Never>?
    private var activeStream: SendableStreamBox?
    private var activeStreamOutput: StreamOutputBridge?
    private var activeStreamDisplayID: UInt32?
    private var activeStreamDisplay: DisplayDescriptor?

    private let sampleStore = StreamSampleStore()
    private let streamQueue = DispatchQueue(label: "com.cloudglide.screencapture.stream", qos: .userInteractive)
    private var cachedFilter: CachedScreenshotFilter?
    private static let filterCacheTTLMs: Double = 5_000

    public init(maxBufferSize: Int = 8, maxImageWidth: Int = 1024, jpegQuality: Double = 0.60) {
        self.maxBufferSize = maxBufferSize
        self.maxImageWidth = maxImageWidth
        self.jpegQuality = jpegQuality
        focusHook = ActiveFocusTracker.addInvalidationHook { [weak sampleStore] in
            sampleStore?.invalidateBufferedSample()
        }
        let source = pressureMonitor.source
        source.setEventHandler { @Sendable [weak self] in
            Task { await self?.handleMemoryPressure() }
        }
        source.activate()
    }

    private func handleMemoryPressure() {
        invalidateCachedFrames()
        cachedFilter = nil
        Self.ciContext.clearCaches()
        AccessibilityService.invalidateCaches()
    }

    deinit {
        ActiveFocusTracker.removeInvalidationHook(focusHook)
        streamLifecycleTask?.cancel()
        sampleStore.deactivateAndClear()
        if let box = activeStream {
            if let output = activeStreamOutput {
                try? box.stream.removeStreamOutput(output, type: .screen)
            }
            box.stream.stopCapture { _ in }
        }
    }

    public func setExcludedWindowIDs(_ ids: Set<CGWindowID>) {
        guard excludeWindowIDs != ids else { return }
        excludeWindowIDs = ids
        cachedFilter = nil
        invalidateCachedFrames()
        if isContinuousCaptureRequested {
            restartContinuousStream()
        }
    }

    public func selectDisplay(_ displayID: UInt32?) {
        let previousEffective = effectiveDisplayID(for: selectedDisplayID)
        let nextEffective = effectiveDisplayID(for: displayID)
        selectedDisplayID = displayID

        let streamMatches = (activeStreamDisplayID == nil || activeStreamDisplayID == nextEffective)
        guard previousEffective != nextEffective || !streamMatches else { return }

        cachedFilter = nil
        clearConvertedFrame()
        sampleStore.deactivateAndClear()
        if isContinuousCaptureRequested {
            restartContinuousStream()
        }
    }

    /// Starts a local ScreenCaptureKit stream (no audio, no cursor, <=1440px, 8-12 fps)
    /// keeping only the latest raw sample in memory so `latestFrame()` can convert on demand.
    public func startContinuousCapture(intervalMs: UInt64 = 500) {
        requestedIntervalMs = Self.streamFrameIntervalMs(for: intervalMs)
        isContinuousCaptureRequested = true
        restartContinuousStream()
    }

    public func stopContinuousCapture() {
        isContinuousCaptureRequested = false
        streamGeneration &+= 1
        clearConvertedFrame()
        streamLifecycleTask?.cancel()
        streamLifecycleTask = nil
        sampleStore.deactivateAndClear()
        teardownActiveStream()
    }

    public func currentDisplayTopology() async -> [DisplayDescriptor] {
        Self.enumerateDisplays()
    }

    public static func enumerateDisplays() -> [DisplayDescriptor] {
        var displayCount: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &displayCount)
        guard displayCount > 0 else { return [] }

        var ids = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        CGGetActiveDisplayList(displayCount, &ids, &displayCount)
        let mainID = CGMainDisplayID()

        return ids.map { id in
            let bounds = CGDisplayBounds(id)
            let mode = CGDisplayCopyDisplayMode(id)
            let scale: Double
            if let mode, bounds.width > 0 {
                scale = max(1.0, Double(mode.pixelWidth) / Double(bounds.width))
            } else {
                scale = 2.0
            }
            return DisplayDescriptor(
                displayID: id,
                cgBounds: Rect2D(x: bounds.origin.x, y: bounds.origin.y, width: bounds.size.width, height: bounds.size.height),
                scaleFactor: scale,
                isPrimary: id == mainID
            )
        }
    }

    public func latestFrame() async throws -> ScreenFrame {
        try Task.checkCancellation()
        guard CGPreflightScreenCaptureAccess() else {
            throw ScreenCaptureError.permissionDenied
        }

        let currentFocus = FocusStamp.current(excluding: excludeWindowIDs)
        try enforcePrivacyGuard(focus: currentFocus)

        let displays = Self.enumerateDisplays()
        let targetDisplayID = effectiveDisplayID(for: selectedDisplayID)
        if let targetDescriptor = displays.first(where: { $0.displayID == targetDisplayID }) ?? displays.first {
            let expectedDims = Self.outputDimensions(
                widthPoints: targetDescriptor.cgBounds.width,
                heightPoints: targetDescriptor.cgBounds.height,
                scaleFactor: targetDescriptor.scaleFactor,
                maxImageWidth: maxImageWidth
            )
            if isContinuousCaptureRequested,
               let activeDisplay = activeStreamDisplay,
               activeDisplay != targetDescriptor {
                sampleStore.deactivateAndClear()
                clearConvertedFrame()
                restartContinuousStream()
            }
            let storeSnapshot = sampleStore.snapshot(for: streamGeneration)
            let bufferedSample = isContinuousCaptureRequested ? storeSnapshot.sample : nil

            if let last = lastConvertedFrame {
                let lastAgeMs = MonotonicClock.nowMs() - last.monotonicMs
                let sampleIsNewer = bufferedSample.map { $0.monotonicMs > last.monotonicMs } ?? false
                if !sampleIsNewer,
                   !AccessibilityService.isForbiddenBundleID(last.frontmostBundleID),
                   last.monotonicMs >= storeSnapshot.lastInvalidatedMs,
                   lastAgeMs >= 0 && lastAgeMs < Self.maxLatestFrameAgeMs,
                   MonotonicClock.nowMs() - (lastJPEGSourceMs ?? last.monotonicMs) < Self.maxLatestFrameAgeMs,
                   last.display == targetDescriptor,
                   last.imageWidth == expectedDims.width,
                   last.imageHeight == expectedDims.height,
                   last.imageWidth <= Self.maxAllowedWidth,
                   lastConvertedFocus == currentFocus,
                   currentFocus.app.focusGeneration == ActiveFocusTracker.currentGeneration {
                    return last
                }
            }

            if let sample = bufferedSample {
                let displayMatches = sample.display == targetDescriptor
                    && sample.pixelWidth == expectedDims.width
                    && sample.pixelHeight == expectedDims.height
                    && sample.pixelWidth <= Self.maxAllowedWidth

                if !displayMatches {
                    sampleStore.clearSample(for: streamGeneration)
                    clearConvertedFrame()
                    if isContinuousCaptureRequested {
                        restartContinuousStream()
                    }
                } else {
                    let sampleAgeMs = MonotonicClock.nowMs() - sample.monotonicMs
                    if sampleAgeMs >= 0 && sampleAgeMs < Self.maxLatestFrameAgeMs {
                        if sample.focus == currentFocus.app,
                           sample.focus.focusGeneration == ActiveFocusTracker.currentGeneration {
                            if let converted = try await buildFrameFromSample(
                                sample,
                                currentFocus: currentFocus,
                                lastInvalidatedMs: storeSnapshot.lastInvalidatedMs,
                                expectedWidth: expectedDims.width,
                                expectedHeight: expectedDims.height
                            ) {
                                let finalAgeMs = MonotonicClock.nowMs() - converted.monotonicMs
                                if finalAgeMs >= 0 && finalAgeMs < Self.maxLatestFrameAgeMs,
                                   sample.focus.focusGeneration == ActiveFocusTracker.currentGeneration,
                                   sample.generation == streamGeneration,
                                   sample.monotonicMs >= sampleStore.snapshot(for: streamGeneration).lastInvalidatedMs {
                                    return converted
                                }
                            }
                        } else {
                            sampleStore.clearSample(for: streamGeneration)
                        }
                    }
                }
            }
        }

        try Task.checkCancellation()
        return try await captureFreshFrame()
    }

    private func resolveScreenshotFilter(
        targetDisplayID: UInt32,
        displays: [DisplayDescriptor],
        forceRefresh: Bool = false
    ) async throws -> (descriptor: DisplayDescriptor, filter: SCContentFilter) {
        let nowMs = MonotonicClock.nowMs()
        if !forceRefresh,
           let cached = cachedFilter,
           cached.displayID == targetDisplayID,
           cached.excludedWindowIDs == excludeWindowIDs,
           (nowMs - cached.cachedAtMs) < Self.filterCacheTTLMs,
           let liveDesc = displays.first(where: { $0.displayID == targetDisplayID }),
           liveDesc == cached.descriptor {
            return (cached.descriptor, cached.filter)
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        try Task.checkCancellation()

        guard let scDisplay = content.displays.first(where: { $0.displayID == targetDisplayID }) ?? content.displays.first else {
            throw ScreenCaptureError.noDisplayFound
        }

        let descriptor = displays.first(where: { $0.displayID == scDisplay.displayID })
            ?? DisplayDescriptor(
                displayID: scDisplay.displayID,
                cgBounds: Rect2D(x: 0, y: 0, width: Double(scDisplay.width), height: Double(scDisplay.height)),
                scaleFactor: 2.0,
                isPrimary: scDisplay.displayID == CGMainDisplayID()
            )

        let filter = Self.makeContentFilter(
            display: scDisplay,
            windows: content.windows,
            excludeWindowIDs: excludeWindowIDs
        )
        cachedFilter = CachedScreenshotFilter(
            displayID: scDisplay.displayID,
            excludedWindowIDs: excludeWindowIDs,
            descriptor: descriptor,
            filter: filter,
            cachedAtMs: MonotonicClock.nowMs()
        )
        return (descriptor, filter)
    }

    public func captureFreshFrame() async throws -> ScreenFrame {
        try await captureFreshFrame(retryFocusChange: true)
    }

    private func captureFreshFrame(retryFocusChange: Bool) async throws -> ScreenFrame {
        try Task.checkCancellation()
        guard CGPreflightScreenCaptureAccess() else {
            throw ScreenCaptureError.permissionDenied
        }

        let startEpoch = bufferEpoch
        let preCaptureFocus = FocusStamp.current(excluding: excludeWindowIDs)
        try enforcePrivacyGuard(focus: preCaptureFocus)

        let displays = Self.enumerateDisplays()
        let targetDisplayID = effectiveDisplayID(for: selectedDisplayID)
        var (descriptor, filter) = try await resolveScreenshotFilter(targetDisplayID: targetDisplayID, displays: displays)
        try Task.checkCancellation()

        let dims = Self.outputDimensions(
            widthPoints: descriptor.cgBounds.width,
            heightPoints: descriptor.cgBounds.height,
            scaleFactor: descriptor.scaleFactor,
            maxImageWidth: maxImageWidth
        )

        let config = SCStreamConfiguration()
        config.width = dims.width
        config.height = dims.height
        config.showsCursor = true
        config.scalesToFit = true
        config.preservesAspectRatio = true
        config.capturesAudio = false

        // Overlap GPU screen capture and Accessibility tree inspection concurrently.
        async let axResultTask = Task.detached(priority: .userInitiated) {
            AccessibilityService.captureFrontmostSnapshotGuarded()
        }.value

        let cgImage: CGImage
        do {
            cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            // Cached SCContentFilter may have gone stale after display/window change; refresh once transparently.
            cachedFilter = nil
            let refreshed = try await resolveScreenshotFilter(targetDisplayID: targetDisplayID, displays: Self.enumerateDisplays(), forceRefresh: true)
            descriptor = refreshed.descriptor
            filter = refreshed.filter
            cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        }
        let capturedAt = Date()
        let monotonicMs = MonotonicClock.nowMs()

        try Task.checkCancellation()
        guard cgImage.width > 0, cgImage.height > 0, cgImage.width <= Self.maxAllowedWidth else {
            throw ScreenCaptureError.encodingFailed
        }

        let dHash = Self.computeDHash(cgImage)
        guard let jpegData = Self.encodeJPEG(cgImage, quality: jpegQuality) else {
            throw ScreenCaptureError.encodingFailed
        }

        let axResult = await axResultTask
        try Task.checkCancellation()
        let focusAfter = FocusStamp.current(excluding: excludeWindowIDs)
        try enforcePrivacyGuard(focus: focusAfter)

        let axSnapshot: ActiveAppSnapshot
        switch axResult {
        case .success(let snapshot):
            axSnapshot = snapshot
        case .failure(let reason):
            invalidateCachedFrames()
            throw ScreenCaptureError.blockedForSensitiveContent(reason.errorMessage)
        }

        // A new AX read alone cannot make pixels captured during an app switch safe.
        guard startEpoch == bufferEpoch, preCaptureFocus == focusAfter,
              axSnapshot.pid == focusAfter.pid, axSnapshot.bundleID == focusAfter.bundleID,
              focusAfter.app.focusGeneration == ActiveFocusTracker.currentGeneration else {
            if retryFocusChange { return try await captureFreshFrame(retryFocusChange: false) }
            throw ScreenCaptureError.blockedForSensitiveContent("capture context changed during the screenshot.")
        }
        sequence &+= 1
        let frame = ScreenFrame(
            sequence: sequence,
            capturedAt: capturedAt,
            monotonicMs: monotonicMs,
            display: descriptor,
            imageWidth: cgImage.width,
            imageHeight: cgImage.height,
            jpegData: jpegData,
            perceptualHash: dHash,
            frontmostApp: axSnapshot.appName,
            frontmostBundleID: axSnapshot.bundleID,
            windowTitle: axSnapshot.windowTitle,
            axSummary: axSnapshot.axSummary
        )

        storeConvertedFrame(frame, focus: focusAfter, epoch: startEpoch)
        return frame
    }

    private func restartContinuousStream() {
        streamGeneration &+= 1
        let generation = streamGeneration
        streamLifecycleTask?.cancel()
        streamLifecycleTask = nil
        sampleStore.deactivateAndClear()
        teardownActiveStream()

        streamLifecycleTask = Task { [weak self] in
            await self?.startStream(for: generation)
        }
    }

    private func startStream(for generation: UInt64) async {
        if let stopTask = pendingStopTask {
            await stopTask.value
            if streamGeneration == generation {
                pendingStopTask = nil
            }
        }
        guard !Task.isCancelled,
              isContinuousCaptureRequested,
              streamGeneration == generation,
              CGPreflightScreenCaptureAccess() else {
            return
        }

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            return
        }

        guard !Task.isCancelled,
              isContinuousCaptureRequested,
              streamGeneration == generation else {
            return
        }

        let displays = Self.enumerateDisplays()
        let targetDisplayID = effectiveDisplayID(for: selectedDisplayID)
        guard let scDisplay = content.displays.first(where: { $0.displayID == targetDisplayID }) ?? content.displays.first else {
            return
        }

        let descriptor = displays.first(where: { $0.displayID == scDisplay.displayID })
            ?? DisplayDescriptor(
                displayID: scDisplay.displayID,
                cgBounds: Rect2D(x: 0, y: 0, width: Double(scDisplay.width), height: Double(scDisplay.height)),
                scaleFactor: 2.0,
                isPrimary: scDisplay.displayID == CGMainDisplayID()
            )

        let dims = Self.outputDimensions(
            widthPoints: descriptor.cgBounds.width,
            heightPoints: descriptor.cgBounds.height,
            scaleFactor: descriptor.scaleFactor,
            maxImageWidth: maxImageWidth
        )

        let filter = Self.makeContentFilter(
            display: scDisplay,
            windows: content.windows,
            excludeWindowIDs: excludeWindowIDs
        )

        let config = SCStreamConfiguration()
        config.width = dims.width
        config.height = dims.height
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = false
        config.capturesAudio = false
        if #available(macOS 15.0, *) {
            config.captureMicrophone = false
        }
        config.scalesToFit = true
        config.preservesAspectRatio = true
        config.queueDepth = 2
        config.minimumFrameInterval = CMTime(value: CMTimeValue(requestedIntervalMs), timescale: 1_000)

        let output = StreamOutputBridge(
            generation: generation,
            display: descriptor,
            expectedWidth: dims.width,
            expectedHeight: dims.height,
            maxAllowedWidth: Self.maxAllowedWidth,
            store: sampleStore,
            onStop: { [weak self] stoppedGeneration in
                Task { await self?.handleStreamDidStop(generation: stoppedGeneration) }
            }
        )

        let stream = SCStream(filter: filter, configuration: config, delegate: output)
        do {
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: streamQueue)
        } catch {
            return
        }

        _ = ActiveFocusTracker.syncFromWorkspace()
        sampleStore.activate(generation: generation)
        do {
            try await stream.startCapture()
        } catch {
            sampleStore.deactivate(ifGeneration: generation)
            try? stream.removeStreamOutput(output, type: .screen)
            return
        }

        let box = SendableStreamBox(stream: stream)
        guard !Task.isCancelled,
              isContinuousCaptureRequested,
              streamGeneration == generation else {
            sampleStore.deactivate(ifGeneration: generation)
            try? stream.removeStreamOutput(output, type: .screen)
            let previousStop = pendingStopTask
            pendingStopTask = Task {
                await previousStop?.value
                try? await box.stream.stopCapture()
            }
            return
        }

        activeStream = box
        activeStreamOutput = output
        activeStreamDisplayID = descriptor.displayID
        activeStreamDisplay = descriptor
    }

    private func teardownActiveStream() {
        let box = activeStream
        let output = activeStreamOutput
        activeStream = nil
        activeStreamOutput = nil
        activeStreamDisplayID = nil
        activeStreamDisplay = nil

        guard let box else { return }
        if let output {
            try? box.stream.removeStreamOutput(output, type: .screen)
        }
        let previousStop = pendingStopTask
        pendingStopTask = Task {
            await previousStop?.value
            try? await box.stream.stopCapture()
        }
    }

    private func handleStreamDidStop(generation: UInt64) {
        guard streamGeneration == generation else { return }
        sampleStore.deactivate(ifGeneration: generation)
        clearConvertedFrame()
        if let box = activeStream, let output = activeStreamOutput {
            try? box.stream.removeStreamOutput(output, type: .screen)
        }
        activeStream = nil
        activeStreamOutput = nil
        activeStreamDisplayID = nil
        activeStreamDisplay = nil
    }

    private func buildFrameFromSample(
        _ sample: BufferedStreamSample,
        currentFocus: FocusStamp,
        lastInvalidatedMs: Double,
        expectedWidth: Int,
        expectedHeight: Int
    ) async throws -> ScreenFrame? {
        try Task.checkCancellation()
        guard sampleStore.isActive(generation: sample.generation),
              sample.focus == currentFocus.app, sample.monotonicMs >= lastInvalidatedMs else { return nil }

        let epoch = bufferEpoch
        let buffer = sample.pixelBuffer.value
        let hash = Self.computeDHashAndSignature(from: buffer)
        if hash == nil, CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA {
            return nil
        }

        async let axResultTask = Task.detached(priority: .userInitiated) {
            AccessibilityService.captureFrontmostSnapshotGuarded()
        }.value

        // Keep a local copy of the candidate across the suspension. Another capture may
        // replace the actor's cache while the detached AX walk is running.
        let candidate: ScreenFrame?
        // Reusing a JPEG must not indefinitely renew the age of its actual pixels.
        let sourceMs = lastJPEGSourceMs
        if let hash, let last = lastConvertedFrame, let sourceMs,
           sourceMs >= lastInvalidatedMs,
           (0..<Self.maxLatestFrameAgeMs).contains(sample.monotonicMs - sourceMs),
           last.perceptualHash == hash.dHash,
           lastConvertedLumaSignature == hash.lumaSignature,
           lastConvertedFocus == currentFocus, last.display == sample.display,
           last.imageWidth == expectedWidth, last.imageHeight == expectedHeight,
           !AccessibilityService.isForbiddenBundleID(last.frontmostBundleID),
           last.monotonicMs >= lastInvalidatedMs, !last.jpegData.isEmpty,
           (0..<Self.maxLatestFrameAgeMs).contains(sample.monotonicMs - last.monotonicMs) {
            candidate = last
        } else {
            candidate = nil
        }

        func encodeSample() -> (data: Data?, dHash: UInt64)? {
            let width = CVPixelBufferGetWidth(buffer)
            let height = CVPixelBufferGetHeight(buffer)
            guard width == expectedWidth, height == expectedHeight,
                  width > 0, height > 0, width <= Self.maxAllowedWidth else { return nil }
            if let dHash = hash?.dHash,
               let jpeg = Self.encodeJPEG(from: buffer, quality: jpegQuality) {
                return (jpeg, dHash)
            }
            guard let image = Self.makeCGImage(from: buffer),
                  image.width == expectedWidth, image.height == expectedHeight,
                  image.width > 0, image.height > 0, image.width <= Self.maxAllowedWidth else { return nil }
            let dHash = hash?.dHash ?? Self.computeDHash(image)
            return (Self.encodeJPEG(image, quality: jpegQuality), dHash)
        }

        // Process a privacy failure even when the encoder also failed.
        var encoded = candidate == nil ? encodeSample() : nil
        var jpegSourceMs = sample.monotonicMs
        let axSnapshot: ActiveAppSnapshot
        switch await axResultTask {
        case .success(let snapshot):
            axSnapshot = snapshot
        case .failure(let reason):
            invalidateCachedFrames()
            throw ScreenCaptureError.blockedForSensitiveContent(reason.errorMessage)
        }
        try Task.checkCancellation()
        if let candidate, let sourceMs {
            if candidate.windowTitle == axSnapshot.windowTitle && candidate.axSummary == axSnapshot.axSummary {
                encoded = (candidate.jpegData, candidate.perceptualHash)
                jpegSourceMs = sourceMs
            } else {
                encoded = encodeSample()
            }
        }
        guard let encoded else { return nil }
        guard let jpegData = encoded.data else { throw ScreenCaptureError.encodingFailed }
        try Task.checkCancellation()

        let focusAfter = FocusStamp.current(excluding: excludeWindowIDs)
        try enforcePrivacyGuard(focus: focusAfter)
        guard focusAfter == currentFocus,
              axSnapshot.pid == focusAfter.pid, axSnapshot.bundleID == focusAfter.bundleID,
              sample.focus.focusGeneration == ActiveFocusTracker.currentGeneration,
              epoch == bufferEpoch, isContinuousCaptureRequested,
              sample.generation == streamGeneration, sampleStore.isActive(generation: sample.generation),
              sample.monotonicMs >= sampleStore.snapshot(for: sample.generation).lastInvalidatedMs,
              (0..<Self.maxLatestFrameAgeMs).contains(MonotonicClock.nowMs() - jpegSourceMs) else { return nil }

        sequence &+= 1
        let frame = ScreenFrame(
            sequence: sequence,
            capturedAt: sample.capturedAt,
            monotonicMs: sample.monotonicMs,
            display: sample.display,
            imageWidth: expectedWidth,
            imageHeight: expectedHeight,
            jpegData: jpegData,
            perceptualHash: encoded.dHash,
            frontmostApp: axSnapshot.appName,
            frontmostBundleID: axSnapshot.bundleID,
            windowTitle: axSnapshot.windowTitle,
            axSummary: axSnapshot.axSummary
        )
        storeConvertedFrame(frame, focus: focusAfter, epoch: epoch, lumaSignature: hash?.lumaSignature, jpegSourceMs: jpegSourceMs)
        return frame
    }

    private func clearConvertedFrame() {
        bufferEpoch &+= 1
        lastConvertedFrame = nil
        lastConvertedFocus = nil
        lastConvertedLumaSignature = nil
        lastJPEGSourceMs = nil
    }

    private func invalidateCachedFrames() {
        clearConvertedFrame()
        sampleStore.invalidateBufferedSample()
    }

    private func enforcePrivacyGuard(focus: FocusStamp? = nil) throws {
        let reason: SensitiveCaptureReason?
        if let focus {
            reason = AccessibilityService.sensitiveCaptureReason(bundleID: focus.bundleID, pid: focus.pid)
        } else {
            reason = AccessibilityService.sensitiveCaptureReason()
        }
        if let reason {
            invalidateCachedFrames()
            throw ScreenCaptureError.blockedForSensitiveContent(reason.errorMessage)
        }
    }

    private func storeConvertedFrame(
        _ frame: ScreenFrame, focus: FocusStamp, epoch: UInt64, lumaSignature: UInt64? = nil, jpegSourceMs: Double? = nil
    ) {
        guard epoch == bufferEpoch, maxBufferSize > 0,
              frame.monotonicMs >= (lastConvertedFrame?.monotonicMs ?? 0) else { return }
        lastConvertedFrame = frame
        lastConvertedFocus = focus
        lastConvertedLumaSignature = lumaSignature
        lastJPEGSourceMs = jpegSourceMs
    }

    private func effectiveDisplayID(for requested: UInt32?) -> UInt32 {
        requested ?? CGMainDisplayID()
    }

    private static func streamFrameIntervalMs(for requestedIntervalMs: UInt64) -> UInt64 {
        // Keep local stream refresh in an interactive 8-12 fps band (83-125 ms), defaulting to 10 fps.
        if requestedIntervalMs >= 83 && requestedIntervalMs <= 125 {
            return requestedIntervalMs
        }
        return 100
    }

    private static func makeContentFilter(
        display: SCDisplay,
        windows: [SCWindow],
        excludeWindowIDs: Set<CGWindowID>
    ) -> SCContentFilter {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let excludedWindows = windows.filter {
            excludeWindowIDs.contains($0.windowID) || $0.owningApplication?.processID == ownPID
        }
        return SCContentFilter(display: display, excludingWindows: excludedWindows)
    }

    private static func outputDimensions(
        widthPoints: Double,
        heightPoints: Double,
        scaleFactor: Double,
        maxImageWidth: Int
    ) -> (width: Int, height: Int) {
        let cappedMaxWidth = max(1, min(maxImageWidth, maxAllowedWidth))
        let safeW = max(1.0, widthPoints)
        let safeH = max(1.0, heightPoints)
        let aspect = safeH / safeW
        let outW = max(1, min(cappedMaxWidth, Int(safeW * scaleFactor)))
        let outH = max(1, Int((Double(outW) * aspect).rounded()))
        return (outW, outH)
    }

    package static func makeCGImage(from pixelBuffer: CVPixelBuffer) -> CGImage? {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else { return nil }
        // Headless Core Image can return a non-nil but black image for BGRA buffers.
        // On that path take an owned copy so the image survives unlocking the buffer.
        if !isUsingMetalCIContext, CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA {
            guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
            let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer), stride >= width * 4,
                  let data = CFDataCreate(nil, base.assumingMemoryBound(to: UInt8.self), stride * height),
                  let provider = CGDataProvider(data: data) else { return nil }
            let format = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue))
            return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                           bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: format,
                           provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        }
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        return ciContext.createCGImage(ciImage, from: CGRect(x: 0, y: 0, width: width, height: height))
    }

    /// Encodes a live CVPixelBuffer directly via the Metal CIContext when available,
    /// avoiding an intermediate CPU CGImage readback, with safe fallback to makeCGImage + ImageIO.
    package static func encodeJPEG(from pixelBuffer: CVPixelBuffer, quality: Double) -> Data? {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else { return nil }
        let clampedQuality = min(max(quality, 0.0), 1.0)
        if isUsingMetalCIContext {
            let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
            let options: [CIImageRepresentationOption: Any] = [
                jpegQualityOption: clampedQuality
            ]
            if let data = ciContext.jpegRepresentation(of: ciImage, colorSpace: jpegColorSpace, options: options),
               !data.isEmpty {
                return data
            }
        }
        guard let image = makeCGImage(from: pixelBuffer) else { return nil }
        return encodeJPEG(image, quality: clampedQuality)
    }

    package static func encodeJPEG(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: min(max(quality, 0.0), 1.0)]
        CGImageDestinationAddImage(dest, image, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    package static func computeDHash(from pixelBuffer: CVPixelBuffer) -> UInt64? {
        computeDHashAndSignature(from: pixelBuffer)?.dHash
    }

    @inline(__always)
    private static func readBGRALuma(_ rowPtr: UnsafePointer<UInt8>, byteOffset: Int) -> Int {
        let pixel = rowPtr.advanced(by: byteOffset)
        let b = Int(truncatingIfNeeded: pixel[0])
        let g = Int(truncatingIfNeeded: pixel[1])
        let r = Int(truncatingIfNeeded: pixel[2])
        return (77 &* r &+ 150 &* g &+ 29 &* b) &>> 8
    }

    /// Computes a 9x8 dHash and high-sensitivity FNV-1a luminance signature directly from BGRA memory.
    /// Uses 2x2 quarter-cell box-averaged luma per 9x8 cell plus 4x4 interior accent samples on
    /// full-size frames so thin text/button/caret changes are caught while keeping 0 Hamming distance
    /// parity against CGImage dHash and < 1.5 µs/frame cost in Release.
    package static func computeDHashAndSignature(from pixelBuffer: CVPixelBuffer) -> (dHash: UInt64, lumaSignature: UInt64)? {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetPlaneCount(pixelBuffer) == 0 else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0,
              CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer), stride >= width * 4 else { return nil }
        var hash: UInt64 = 0
        var signature: UInt64 = 0xcbf29ce484222325

        if width >= 18 && height >= 16 {
            let maxX = width &- 1
            let maxY = height &- 1
            // Precompute the 9x2 horizontal byte offsets on the stack (zero heap allocation, 18 divisions total).
            withUnsafeTemporaryAllocation(of: Int.self, capacity: 18) { xPtr in
                var c = 0
                while c < 9 {
                    xPtr[c &* 2] = (((c &* 4 &+ 1) &* width) / 36) &* 4
                    xPtr[c &* 2 &+ 1] = min(maxX, ((c &* 4 &+ 3) &* width) / 36) &* 4
                    c &+= 1
                }
                var row = 0
                while row < 8 {
                    let y0 = ((row &* 4 &+ 1) &* height) / 32
                    let y1 = min(maxY, ((row &* 4 &+ 3) &* height) / 32)
                    let rowPtr0 = base.advanced(by: y0 &* stride).assumingMemoryBound(to: UInt8.self)
                    let rowPtr1 = base.advanced(by: y1 &* stride).assumingMemoryBound(to: UInt8.self)
                    var previous: UInt8 = 0
                    var col = 0
                    while col < 9 {
                        let bx0 = xPtr[col &* 2]
                        let bx1 = xPtr[col &* 2 &+ 1]
                        let sum = readBGRALuma(rowPtr0, byteOffset: bx0)
                            &+ readBGRALuma(rowPtr0, byteOffset: bx1)
                            &+ readBGRALuma(rowPtr1, byteOffset: bx0)
                            &+ readBGRALuma(rowPtr1, byteOffset: bx1)
                        let luma = UInt8(truncatingIfNeeded: (sum &+ 2) &>> 2)
                        signature = (signature ^ UInt64(truncatingIfNeeded: sum)) &* 0x100000001b3
                        if col > 0, previous < luma {
                            hash |= 1 &<< (row &* 8 &+ col &- 1)
                        }
                        previous = luma
                        col &+= 1
                    }
                    row &+= 1
                }
            }
            // 4x4 interior accent samples (20%, 40%, 60%, 80% of width & height — disjoint from 9x8 2x2 grid).
            let ax0 = min(maxX, width / 5) &* 4
            let ax1 = min(maxX, (2 &* width) / 5) &* 4
            let ax2 = min(maxX, (3 &* width) / 5) &* 4
            let ax3 = min(maxX, (4 &* width) / 5) &* 4
            var ay = 1
            while ay <= 4 {
                let y = min(maxY, (ay &* height) / 5)
                let rowPtr = base.advanced(by: y &* stride).assumingMemoryBound(to: UInt8.self)
                signature = (signature ^ UInt64(truncatingIfNeeded: readBGRALuma(rowPtr, byteOffset: ax0))) &* 0x100000001b3
                signature = (signature ^ UInt64(truncatingIfNeeded: readBGRALuma(rowPtr, byteOffset: ax1))) &* 0x100000001b3
                signature = (signature ^ UInt64(truncatingIfNeeded: readBGRALuma(rowPtr, byteOffset: ax2))) &* 0x100000001b3
                signature = (signature ^ UInt64(truncatingIfNeeded: readBGRALuma(rowPtr, byteOffset: ax3))) &* 0x100000001b3
                ay &+= 1
            }
            return (hash, signature)
        }

        // Explicit counters and fixed-width conversions keep the inner loop cheap even at -Onone.
        var row = 0
        while row < 8 {
            let srcY = min(height - 1, ((row * 2 + 1) * height) / 16)
            let rowPtr = base.advanced(by: srcY * stride).assumingMemoryBound(to: UInt8.self)
            var previous: UInt8 = 0
            var col = 0
            while col < 9 {
                let srcX = min(width - 1, ((col * 2 + 1) * width) / 18)
                let luma = UInt8(truncatingIfNeeded: readBGRALuma(rowPtr, byteOffset: srcX * 4))
                signature = (signature ^ UInt64(truncatingIfNeeded: luma)) &* 0x100000001b3
                if col > 0, previous < luma {
                    hash |= 1 &<< (row * 8 + col - 1)
                }
                previous = luma
                col += 1
            }
            row += 1
        }
        return (hash, signature)
    }

    /// Reference path for screenshots and unsupported stream formats.
    package static func computeDHash(_ image: CGImage) -> UInt64 {
        var pixels = [UInt8](repeating: 0, count: 9 * 8)
        pixels.withUnsafeMutableBytes { bytes in
            guard let ctx = CGContext(
                data: bytes.baseAddress, width: 9, height: 8, bitsPerComponent: 8, bytesPerRow: 9,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return }
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: 9, height: 8))
        }
        return FrameHash.dHash9x8(pixels)
    }
}
