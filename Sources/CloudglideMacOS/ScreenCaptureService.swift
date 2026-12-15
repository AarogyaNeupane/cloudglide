import Foundation
import AppKit
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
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
    let pid: pid_t
    let bundleID: String
    let windowNumber: CGWindowID?

    static func current(excluding excludedWindowIDs: Set<CGWindowID>) -> FocusStamp {
        let app = NSWorkspace.shared.frontmostApplication
        let pid = app?.processIdentifier ?? 0
        let bundleID = app?.bundleIdentifier ?? ""
        guard pid > 0 else {
            return FocusStamp(pid: 0, bundleID: "", windowNumber: nil)
        }
        return FocusStamp(
            pid: pid,
            bundleID: bundleID,
            windowNumber: topWindowNumber(for: pid, excluding: excludedWindowIDs)
        )
    }

    private static func topWindowNumber(for pid: pid_t, excluding excludedWindowIDs: Set<CGWindowID>) -> CGWindowID? {
        guard let infoList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return nil
        }
        for info in infoList {
            guard let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  ownerPID == pid else {
                continue
            }
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            guard layer == 0 else { continue }
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha > 0.01 else { continue }
            guard let number = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  number != 0,
                  !excludedWindowIDs.contains(number) else {
                continue
            }
            return number
        }
        return nil
    }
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
    let focus: FocusStamp
    let pixelBuffer: SendablePixelBuffer
}

private final class StreamSampleStore: Sendable {
    private struct State: Sendable {
        var activeGeneration: UInt64?
        var excludedWindowIDs: Set<CGWindowID> = []
        var sample: BufferedStreamSample?
        var lastInvalidatedMs: Double = 0
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func activate(generation: UInt64, excludedWindowIDs: Set<CGWindowID>) {
        let displaced = lock.withLock { state -> BufferedStreamSample? in
            let old = state.sample
            state.activeGeneration = generation
            state.excludedWindowIDs = excludedWindowIDs
            state.sample = nil
            return old
        }
        _ = displaced
    }

    func updateExcludedWindowIDs(_ ids: Set<CGWindowID>) {
        let nowMs = MonotonicClock.nowMs()
        let displaced = lock.withLock { state -> BufferedStreamSample? in
            let old = state.sample
            state.excludedWindowIDs = ids
            state.sample = nil
            state.lastInvalidatedMs = max(state.lastInvalidatedMs, nowMs)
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

    func activeExcludedWindowIDs(for generation: UInt64) -> Set<CGWindowID>? {
        lock.withLock { state in
            guard state.activeGeneration == generation else { return nil }
            return state.excludedWindowIDs
        }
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
        guard let excludedWindowIDs = store.activeExcludedWindowIDs(for: generation) else { return }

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
        let focus = FocusStamp.current(excluding: excludedWindowIDs)
        if AccessibilityService.sensitiveCaptureReason(bundleID: focus.bundleID, pid: focus.pid) != nil {
            store.clearSample(for: generation)
            return
        }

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
    private static let ciContext = CIContext(options: [.cacheIntermediates: false])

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
    }

    deinit {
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
        bufferEpoch &+= 1
        lastConvertedFrame = nil
        lastConvertedFocus = nil
        sampleStore.updateExcludedWindowIDs(ids)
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
        bufferEpoch &+= 1
        lastConvertedFrame = nil
        lastConvertedFocus = nil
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
        bufferEpoch &+= 1
        streamLifecycleTask?.cancel()
        streamLifecycleTask = nil
        sampleStore.deactivateAndClear()
        lastConvertedFrame = nil
        lastConvertedFocus = nil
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
                bufferEpoch &+= 1
                lastConvertedFrame = nil
                lastConvertedFocus = nil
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
                   last.display == targetDescriptor,
                   last.imageWidth == expectedDims.width,
                   last.imageHeight == expectedDims.height,
                   last.imageWidth <= Self.maxAllowedWidth,
                   lastConvertedFocus == currentFocus {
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
                    bufferEpoch &+= 1
                    lastConvertedFrame = nil
                    lastConvertedFocus = nil
                    if isContinuousCaptureRequested {
                        restartContinuousStream()
                    }
                } else {
                    let sampleAgeMs = MonotonicClock.nowMs() - sample.monotonicMs
                    if sampleAgeMs >= 0 && sampleAgeMs < Self.maxLatestFrameAgeMs {
                        if currentFocus == sample.focus {
                            if let converted = try buildFrameFromSample(
                                sample,
                                expectedWidth: expectedDims.width,
                                expectedHeight: expectedDims.height
                            ) {
                                let finalAgeMs = MonotonicClock.nowMs() - converted.monotonicMs
                                if finalAgeMs >= 0 && finalAgeMs < Self.maxLatestFrameAgeMs {
                                    storeConvertedFrame(converted, focus: sample.focus, epoch: bufferEpoch)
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

        var axResult = await axResultTask
        try Task.checkCancellation()
        let focusAfter = FocusStamp.current(excluding: excludeWindowIDs)
        try enforcePrivacyGuard(focus: focusAfter)

        // If focus changed during the concurrent capture, re-read AX once so it strictly matches focusAfter.
        if case .success(let snap) = axResult, snap.pid != focusAfter.pid {
            axResult = AccessibilityService.captureFrontmostSnapshotGuarded()
        }

        let axSnapshot: ActiveAppSnapshot
        switch axResult {
        case .success(let snapshot):
            axSnapshot = snapshot
        case .failure(let reason):
            invalidateCachedFrames()
            throw ScreenCaptureError.blockedForSensitiveContent(reason.errorMessage)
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

        if preCaptureFocus == focusAfter,
           axSnapshot.pid == focusAfter.pid,
           axSnapshot.bundleID == focusAfter.bundleID {
            storeConvertedFrame(frame, focus: focusAfter, epoch: startEpoch)
        }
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
        config.queueDepth = 3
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

        sampleStore.activate(generation: generation, excludedWindowIDs: excludeWindowIDs)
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
        bufferEpoch &+= 1
        lastConvertedFrame = nil
        lastConvertedFocus = nil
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
        expectedWidth: Int,
        expectedHeight: Int
    ) throws -> ScreenFrame? {
        try Task.checkCancellation()
        guard sampleStore.isActive(generation: sample.generation) else { return nil }
        try enforcePrivacyGuard(focus: sample.focus)

        guard let cgImage = Self.makeCGImage(from: sample.pixelBuffer.value) else {
            return nil
        }
        guard cgImage.width == expectedWidth,
              cgImage.height == expectedHeight,
              cgImage.width > 0,
              cgImage.height > 0,
              cgImage.width <= Self.maxAllowedWidth else {
            return nil
        }

        let dHash = Self.computeDHash(cgImage)
        try Task.checkCancellation()
        guard let jpegData = Self.encodeJPEG(cgImage, quality: jpegQuality) else {
            throw ScreenCaptureError.encodingFailed
        }
        try Task.checkCancellation()

        let axSnapshot: ActiveAppSnapshot
        switch AccessibilityService.captureFrontmostSnapshotGuarded() {
        case .success(let snapshot):
            axSnapshot = snapshot
        case .failure(let reason):
            invalidateCachedFrames()
            throw ScreenCaptureError.blockedForSensitiveContent(reason.errorMessage)
        }
        try Task.checkCancellation()

        let focusAfter = FocusStamp.current(excluding: excludeWindowIDs)
        try enforcePrivacyGuard(focus: focusAfter)

        guard focusAfter == sample.focus,
              axSnapshot.pid == sample.focus.pid,
              axSnapshot.bundleID == sample.focus.bundleID,
              isContinuousCaptureRequested,
              sample.generation == streamGeneration,
              sampleStore.isActive(generation: sample.generation) else {
            return nil
        }

        sequence &+= 1
        return ScreenFrame(
            sequence: sequence,
            capturedAt: sample.capturedAt,
            monotonicMs: sample.monotonicMs,
            display: sample.display,
            imageWidth: cgImage.width,
            imageHeight: cgImage.height,
            jpegData: jpegData,
            perceptualHash: dHash,
            frontmostApp: axSnapshot.appName,
            frontmostBundleID: axSnapshot.bundleID,
            windowTitle: axSnapshot.windowTitle,
            axSummary: axSnapshot.axSummary
        )
    }

    private func invalidateCachedFrames() {
        bufferEpoch &+= 1
        lastConvertedFrame = nil
        lastConvertedFocus = nil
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

    private func storeConvertedFrame(_ frame: ScreenFrame, focus: FocusStamp, epoch: UInt64) {
        guard epoch == bufferEpoch, maxBufferSize > 0 else { return }
        lastConvertedFrame = frame
        lastConvertedFocus = focus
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

    private static func makeCGImage(from pixelBuffer: CVPixelBuffer) -> CGImage? {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else { return nil }
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        return ciContext.createCGImage(ciImage, from: CGRect(x: 0, y: 0, width: width, height: height))
    }

    private static func encodeJPEG(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, image, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    /// Downscales to 9x8 grayscale in a tiny stack buffer and computes a 64-bit dHash (<0.2 ms).
    private static func computeDHash(_ image: CGImage) -> UInt64 {
        var pixels = [UInt8](repeating: 0, count: 9 * 8)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &pixels,
            width: 9,
            height: 8,
            bitsPerComponent: 8,
            bytesPerRow: 9,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return 0 }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: 9, height: 8))
        return FrameHash.dHash9x8(pixels)
    }
}
