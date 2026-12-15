import Foundation
import AppKit
import CoreGraphics

/// Passive monitor that detects physical human mouse/keyboard input and Escape cancellation
/// without capturing or storing user keystrokes or pointer trajectories.
/// Filters out Cloudglide's own synthetic CGEvents by userData marker and source PID.
@MainActor
public final class PhysicalInputMonitor {
    private static let ownPID: Int64 = Int64(ProcessInfo.processInfo.processIdentifier)

    // Deliberate movement thresholds (squared points) to ignore sensor jitter and desk vibration.
    private static let moveThresholdPoints: CGFloat = 14.0
    private static let moveThresholdSquared: CGFloat = moveThresholdPoints * moveThresholdPoints
    private static let dragThresholdPoints: CGFloat = 6.0
    private static let dragThresholdSquared: CGFloat = dragThresholdPoints * dragThresholdPoints

    // Short rolling window for net displacement and cooldowns to avoid high event load.
    private static let motionWindowSeconds: TimeInterval = 0.25
    private static let motionCooldownSeconds: TimeInterval = 0.25
    private static let scrollCooldownSeconds: TimeInterval = 0.12

    private var globalMouseMonitor: Any?
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?
    private var onPhysicalInput: ((Bool) -> Void)?

    // Transient relative displacement accumulator only (never stores coordinates or trajectories).
    private var accumulatedDX: CGFloat = 0
    private var accumulatedDY: CGFloat = 0
    private var moveWindowStart: TimeInterval?
    private var lastMotionNotifyTime: TimeInterval?
    private var lastScrollNotifyTime: TimeInterval?

    public init() {}

    public func start(onPhysicalInput: @escaping (Bool) -> Void) {
        stop()
        self.onPhysicalInput = onPhysicalInput

        let mouseMask: NSEvent.EventTypeMask = [
            .leftMouseDown,
            .rightMouseDown,
            .otherMouseDown,
            .leftMouseDragged,
            .rightMouseDragged,
            .otherMouseDragged,
            .mouseMoved,
            .scrollWheel
        ]

        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: mouseMask) { [weak self] event in
            self?.handleGlobalMouse(event)
        }

        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard !Self.isSyntheticEvent(event) else { return }
            let isEsc = event.keyCode == 53
            self?.resetMotionAccumulator()
            self?.onPhysicalInput?(isEsc)
        }

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            if event.keyCode == 53, !Self.isSyntheticEvent(event) {
                self?.resetMotionAccumulator()
                self?.onPhysicalInput?(true)
                return nil
            }
            return event
        }
    }

    public func stop() {
        if let m = globalMouseMonitor { NSEvent.removeMonitor(m) }
        if let m = globalKeyMonitor { NSEvent.removeMonitor(m) }
        if let m = localKeyMonitor { NSEvent.removeMonitor(m) }
        globalMouseMonitor = nil
        globalKeyMonitor = nil
        localKeyMonitor = nil
        onPhysicalInput = nil
        resetMotionAccumulator()
        lastMotionNotifyTime = nil
        lastScrollNotifyTime = nil
    }

    private func handleGlobalMouse(_ event: NSEvent) {
        if Self.isSyntheticEvent(event) {
            switch event.type {
            case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
                resetMotionAccumulator()
            default:
                break
            }
            return
        }

        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            resetMotionAccumulator()
            onPhysicalInput?(false)

        case .scrollWheel:
            // Ignore post-lift trackpad momentum so inertia does not trigger false cancellations.
            if event.phase.isEmpty && !event.momentumPhase.isEmpty {
                return
            }
            let now = event.timestamp
            if let last = lastScrollNotifyTime, (now - last) < Self.scrollCooldownSeconds {
                return
            }
            lastScrollNotifyTime = now
            resetMotionAccumulator()
            onPhysicalInput?(false)

        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            handlePointerMotion(event, thresholdSquared: Self.dragThresholdSquared)

        case .mouseMoved:
            handlePointerMotion(event, thresholdSquared: Self.moveThresholdSquared)

        default:
            break
        }
    }

    private func handlePointerMotion(_ event: NSEvent, thresholdSquared: CGFloat) {
        let now = event.timestamp
        if let last = lastMotionNotifyTime, (now - last) < Self.motionCooldownSeconds {
            return
        }

        let dx = event.deltaX
        let dy = event.deltaY
        if dx == 0 && dy == 0 {
            return
        }

        if let windowStart = moveWindowStart, (now - windowStart) <= Self.motionWindowSeconds {
            accumulatedDX += dx
            accumulatedDY += dy
        } else {
            moveWindowStart = now
            accumulatedDX = dx
            accumulatedDY = dy
        }

        let distanceSquared = accumulatedDX * accumulatedDX + accumulatedDY * accumulatedDY
        if distanceSquared >= thresholdSquared {
            resetMotionAccumulator()
            lastMotionNotifyTime = now
            onPhysicalInput?(false)
        }
    }

    private func resetMotionAccumulator() {
        accumulatedDX = 0
        accumulatedDY = 0
        moveWindowStart = nil
    }

    private static func isSyntheticEvent(_ event: NSEvent) -> Bool {
        guard let cg = event.cgEvent else { return false }
        if cg.getIntegerValueField(.eventSourceUserData) == MacOSInputController.syntheticEventMarker {
            return true
        }
        let sourcePID = cg.getIntegerValueField(.eventSourceUnixProcessID)
        return sourcePID > 0 && sourcePID == ownPID
    }
}
