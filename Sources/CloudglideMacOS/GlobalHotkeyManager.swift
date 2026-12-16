import AppKit
import Carbon

public enum VoiceHotkeyMode: String, CaseIterable, Sendable {
    case hybrid, pushToTalk, toggle
}

/// Interprets one voice shortcut using monotonic timestamps supplied by the caller.
public struct VoiceHotkeyStateMachine: Sendable {
    public enum Action: Equatable, Sendable {
        case none, triggerToggle, startHold, endHold
        case scheduleHoldTimer(TimeInterval)
    }

    public fileprivate(set) var mode: VoiceHotkeyMode
    private let holdThresholdSeconds: TimeInterval
    private let debounceSeconds: TimeInterval
    private let hasHoldCallbacks: Bool
    private var pressTimestamp: TimeInterval?
    private var lastTriggerTimestamp: TimeInterval?
    public var isKeyDown: Bool { pressTimestamp != nil }
    public private(set) var holdActive = false
    public private(set) var cancelled = false

    public init(mode: VoiceHotkeyMode = .hybrid,
                holdThresholdSeconds: TimeInterval = 0.24,
                debounceSeconds: TimeInterval = 0.18,
                hasHoldCallbacks: Bool = false) {
        self.mode = mode
        self.holdThresholdSeconds = holdThresholdSeconds
        self.debounceSeconds = debounceSeconds
        self.hasHoldCallbacks = hasHoldCallbacks
    }

    public mutating func keyDown(at now: TimeInterval) -> Action {
        guard !isKeyDown else { return .none }
        pressTimestamp = now
        guard hasHoldCallbacks, mode != .toggle else { return toggle(at: now) }
        if mode == .pushToTalk {
            holdActive = true
            return .startHold
        }
        return .scheduleHoldTimer(holdThresholdSeconds)
    }

    public mutating func holdTimerFired(at now: TimeInterval) -> Action {
        guard mode == .hybrid, hasHoldCallbacks, let pressTimestamp,
              !holdActive, !cancelled,
              now >= pressTimestamp + (holdThresholdSeconds - 0.005) else { return .none }
        holdActive = true
        return .startHold
    }

    public mutating func keyUp(at now: TimeInterval) -> Action {
        guard isKeyDown else { return .none }
        pressTimestamp = nil
        defer {
            holdActive = false
            cancelled = false
        }
        guard !cancelled else { return .none }
        if holdActive { return .endHold }
        // A delayed timer may never have started a hold, even after the threshold.
        guard mode == .hybrid, hasHoldCallbacks else { return .none }
        return toggle(at: now)
    }

    public mutating func cancelActiveHold() {
        cancelled = isKeyDown
        holdActive = false
    }

    private mutating func toggle(at now: TimeInterval) -> Action {
        if let lastTriggerTimestamp, now <= lastTriggerTimestamp + debounceSeconds { return .none }
        lastTriggerTimestamp = now
        return .triggerToggle
    }
}

/// Carbon delivers shortcuts on the app event loop even without Input Monitoring.
@MainActor
public final class GlobalHotkeyManager {
    private static let modeKey = "voiceHotkeyMode"
    private let userDefaults: UserDefaults?
    private var voiceState: VoiceHotkeyStateMachine
    private var voice: EventHotKeyRef?
    private var fallback: EventHotKeyRef?
    private var composer: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var retry: Task<Void, Never>?
    private var holdTimer: Task<Void, Never>?
    private var escapeMonitor: Any?
    private var triggerVoice: (() -> Void)?
    private var triggerComposer: (() -> Void)?
    private var startVoiceHold: (() -> Void)?
    private var endVoiceHold: (() -> Void)?
    private var voiceKeyDown: (() -> Void)?
    private var lastComposerPress: TimeInterval?
    public private(set) var voiceStatus: OSStatus = -1
    public private(set) var composerStatus: OSStatus = -1
    public var onChange: ((String?, Bool) -> Void)?
    public var shortcut: String? { voice != nil ? "⌃Space" : fallback != nil ? "⌃⌥Space" : nil }

    public var voiceHotkeyMode: VoiceHotkeyMode {
        get { voiceState.mode }
        set {
            guard newValue != voiceState.mode else { return }
            cancelActiveHold()
            voiceState.mode = newValue
            userDefaults?.set(newValue.rawValue, forKey: Self.modeKey)
        }
    }

    public init(userDefaults: UserDefaults? = .standard) {
        self.userDefaults = userDefaults
        let mode = userDefaults?.string(forKey: Self.modeKey).flatMap(VoiceHotkeyMode.init(rawValue:))
        voiceState = VoiceHotkeyStateMachine(mode: mode ?? .hybrid)
    }

    @discardableResult
    public func registerHotkeys(onVoiceTrigger: @escaping () -> Void,
                                onComposerTrigger: @escaping () -> Void,
                                onVoiceHoldStart: (() -> Void)? = nil,
                                onVoiceHoldEnd: (() -> Void)? = nil,
                                holdThresholdSeconds: TimeInterval = 0.24,
                                onVoiceKeyDown: (() -> Void)? = nil) -> Bool {
        unregister()
        triggerComposer = onComposerTrigger
        configureVoiceHandlers(onVoiceTrigger: onVoiceTrigger,
                               onVoiceHoldStart: onVoiceHoldStart,
                               onVoiceHoldEnd: onVoiceHoldEnd,
                               holdThresholdSeconds: holdThresholdSeconds,
                               onVoiceKeyDown: onVoiceKeyDown)
        let types = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        ]
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var key = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &key) == noErr,
                  key.signature == 0x43474C44, (1...3).contains(key.id) else { return OSStatus(eventNotHandledErr) }
            let manager = Unmanaged<GlobalHotkeyManager>.fromOpaque(context).takeUnretainedValue()
            let id = key.id
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            MainActor.assumeIsolated {
                manager.handleHotkey(id: id, pressed: pressed)
            }
            return noErr
        }, types.count, types, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard status == noErr else {
            voiceStatus = status
            composerStatus = status
            onChange?(nil, false)
            return false
        }
        registerMissing()
        retry = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled, let self, self.voice == nil || self.composer == nil else { return }
                self.registerMissing()
            }
        }
        return voice != nil && composer != nil
    }

    /// Configures the voice hotkey callbacks and state machine without installing Carbon hotkeys.
    /// In `.hybrid` mode, `onVoiceKeyDown` fires immediately on initial key-down before the hold
    /// threshold timer elapses so callers can pre-arm audio capture at t=0 ms with zero clipped syllables.
    public func configureVoiceHandlers(onVoiceTrigger: @escaping () -> Void,
                                       onVoiceHoldStart: (() -> Void)? = nil,
                                       onVoiceHoldEnd: (() -> Void)? = nil,
                                       holdThresholdSeconds: TimeInterval = 0.24,
                                       onVoiceKeyDown: (() -> Void)? = nil) {
        stopHoldTimer()
        triggerVoice = onVoiceTrigger
        startVoiceHold = onVoiceHoldStart
        endVoiceHold = onVoiceHoldEnd
        voiceKeyDown = onVoiceKeyDown
        voiceState = VoiceHotkeyStateMachine(mode: voiceHotkeyMode,
                                             holdThresholdSeconds: holdThresholdSeconds,
                                             hasHoldCallbacks: onVoiceHoldStart != nil && onVoiceHoldEnd != nil)
    }

    public func handleVoiceKeyEvent(pressed: Bool, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if pressed {
            perform(voiceState.keyDown(at: now))
        } else {
            stopHoldTimer()
            perform(voiceState.keyUp(at: now))
        }
    }

    private func handleHotkey(id: UInt32, pressed: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        if id == 2 {
            guard pressed else { return }
            if let lastComposerPress, now <= lastComposerPress + 0.18 { return }
            lastComposerPress = now
            triggerComposer?()
            return
        }
        if pressed {
            if escapeMonitor == nil {
                escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    if event.keyCode == 53 { self?.cancelActiveHold() }
                    return event
                }
            }
            handleVoiceKeyEvent(pressed: true, at: now)
        } else {
            removeEscapeMonitor()
            handleVoiceKeyEvent(pressed: false, at: now)
        }
    }

    private func perform(_ action: VoiceHotkeyStateMachine.Action) {
        switch action {
        case .none: break
        case .triggerToggle: triggerVoice?()
        case .startHold: startVoiceHold?()
        case .endHold: endVoiceHold?()
        case .scheduleHoldTimer(let delay):
            voiceKeyDown?()
            guard voiceState.isKeyDown, !voiceState.cancelled else { return }
            holdTimer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.holdTimer = nil
                self.perform(self.voiceState.holdTimerFired(at: ProcessInfo.processInfo.systemUptime))
            }
        }
    }

    public func cancelActiveHold() {
        stopHoldTimer()
        voiceState.cancelActiveHold()
    }

    private func stopHoldTimer() {
        holdTimer?.cancel()
        holdTimer = nil
    }

    private func removeEscapeMonitor() {
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        escapeMonitor = nil
    }

    private func registerMissing() {
        func bind(_ id: UInt32, _ code: Int, _ modifiers: Int, _ result: inout EventHotKeyRef?) -> OSStatus {
            RegisterEventHotKey(UInt32(code), UInt32(modifiers), EventHotKeyID(signature: 0x43474C44, id: id),
                                GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &result)
        }
        // Keep a held fallback registered until Carbon delivers its release.
        if voice == nil, !voiceState.isKeyDown {
            voiceStatus = bind(1, kVK_Space, controlKey, &voice)
            if voice != nil, let ref = fallback { UnregisterEventHotKey(ref); fallback = nil }
            if voice == nil && fallback == nil { _ = bind(3, kVK_Space, controlKey | optionKey, &fallback) }
        }
        if composer == nil { composerStatus = bind(2, kVK_ANSI_J, cmdKey | shiftKey, &composer) }
        onChange?(shortcut, composer != nil)
    }

    public func unregister() {
        retry?.cancel()
        retry = nil
        stopHoldTimer()
        removeEscapeMonitor()
        voiceState = VoiceHotkeyStateMachine(mode: voiceHotkeyMode)
        lastComposerPress = nil
        triggerVoice = nil
        triggerComposer = nil
        startVoiceHold = nil
        endVoiceHold = nil
        voiceKeyDown = nil
        for ref in [voice, fallback, composer].compactMap({ $0 }) { UnregisterEventHotKey(ref) }
        if let handler { RemoveEventHandler(handler) }
        voice = nil
        fallback = nil
        composer = nil
        handler = nil
        voiceStatus = -1
        composerStatus = -1
    }
}
