import AppKit
import Carbon

/// Carbon delivers shortcuts on the app event loop even without Input Monitoring.
@MainActor
public final class GlobalHotkeyManager {
    private var voice: EventHotKeyRef?
    private var fallback: EventHotKeyRef?
    private var composer: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var retry: Task<Void, Never>?
    private var triggerVoice: (() -> Void)?
    private var triggerComposer: (() -> Void)?
    private var lastPress: TimeInterval = 0
    public private(set) var voiceStatus: OSStatus = -1
    public private(set) var composerStatus: OSStatus = -1
    public var onChange: ((String?, Bool) -> Void)?
    public var shortcut: String? { voice != nil ? "⌃Space" : fallback != nil ? "⌃⌥Space" : nil }

    public init() {}

    @discardableResult
    public func registerHotkeys(onVoiceTrigger: @escaping () -> Void, onComposerTrigger: @escaping () -> Void) -> Bool {
        unregister()
        triggerVoice = onVoiceTrigger
        triggerComposer = onComposerTrigger
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var key = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &key) == noErr,
                  key.signature == 0x43474C44 else { return OSStatus(eventNotHandledErr) }
            let manager = Unmanaged<GlobalHotkeyManager>.fromOpaque(context).takeUnretainedValue()
            let id = key.id
            MainActor.assumeIsolated {
                let now = ProcessInfo.processInfo.systemUptime
                guard now - manager.lastPress > 0.18 else { return }
                manager.lastPress = now
                if id == 2 { manager.triggerComposer?() } else { manager.triggerVoice?() }
            }
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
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

    private func registerMissing() {
        func bind(_ id: UInt32, _ code: Int, _ modifiers: Int, _ result: inout EventHotKeyRef?) -> OSStatus {
            RegisterEventHotKey(UInt32(code), UInt32(modifiers), EventHotKeyID(signature: 0x43474C44, id: id),
                                GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &result)
        }
        if voice == nil {
            voiceStatus = bind(1, kVK_Space, controlKey, &voice)
            if voice != nil, let ref = fallback { UnregisterEventHotKey(ref); fallback = nil }
            if voice == nil && fallback == nil { _ = bind(3, kVK_Space, controlKey | optionKey, &fallback) }
        }
        if composer == nil { composerStatus = bind(2, kVK_ANSI_J, cmdKey | shiftKey, &composer) }
        onChange?(shortcut, composer != nil)
    }

    public func unregister() {
        retry?.cancel()
        for ref in [voice, fallback, composer].compactMap({ $0 }) { UnregisterEventHotKey(ref) }
        if let handler { RemoveEventHandler(handler) }
        voice = nil
        fallback = nil
        composer = nil
        handler = nil
    }
}
