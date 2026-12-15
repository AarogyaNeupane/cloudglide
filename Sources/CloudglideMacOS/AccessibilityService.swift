import Foundation
import AppKit
import ApplicationServices
import Carbon
import os
import CloudglideCore

public enum SensitiveCaptureReason: Error, Sendable, Equatable {
    case forbiddenApplication(bundleID: String)
    case secureTextFieldFocused
    case secureEventInputActive

    public var errorMessage: String {
        switch self {
        case .forbiddenApplication(let bundleID):
            return "frontmost application (\(bundleID)) is blocked by safety policy."
        case .secureTextFieldFocused:
            return "focused accessibility element is a secure text field."
        case .secureEventInputActive:
            return "macOS secure event input is active."
        }
    }
}

public struct ActiveAppSnapshot: Sendable, Equatable {
    public let appName: String
    public let bundleID: String
    public let pid: pid_t
    public let windowTitle: String
    public let axSummary: String

    public init(appName: String, bundleID: String, pid: pid_t, windowTitle: String, axSummary: String) {
        self.appName = appName
        self.bundleID = bundleID
        self.pid = pid
        self.windowTitle = windowTitle
        self.axSummary = axSummary
    }
}

/// Keeps the original slot indices even when AX reports an error for a single attribute.
struct AXBatch {
    private let values: [AnyObject?]
    var succeeded: Bool { !values.isEmpty }

    init(_ element: AXUIElement, _ attributes: [String]) {
        // A timeout set on an application element need not carry over to its children.
        AXUIElementSetMessagingTimeout(element, AccessibilityService.axMessagingTimeoutSeconds)
        var result: CFArray?
        let status = AXUIElementCopyMultipleAttributeValues(
            element, attributes as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &result
        )
        guard status == .success, let slots = result as? [AnyObject], slots.count == attributes.count else {
            values = []
            return
        }
        // A single AX request necessarily receives all slots at once. Drop sensitive
        // content here, before a caller can retain it in a desktop or tree snapshot.
        var decoded: [AnyObject?] = slots
        if let valueIndex = attributes.firstIndex(of: kAXValueAttribute) {
            for index in attributes.indices where attributes[index] == kAXSubroleAttribute || attributes[index] == kAXRoleAttribute {
                if (slots[index] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) == kAXSecureTextFieldSubrole {
                    decoded[valueIndex] = nil
                    if let selected = attributes.firstIndex(of: kAXSelectedTextAttribute) { decoded[selected] = nil }
                    break
                }
            }
        }
        values = decoded
    }

    init(rawValues: [AnyObject?]) {
        values = rawValues
    }

    subscript(index: Int) -> AnyObject? {
        guard values.indices.contains(index), let object = values[index] else { return nil }
        let type = CFGetTypeID(object)
        if type == CFNullGetTypeID() { return nil }
        if type == AXValueGetTypeID(), AXValueGetType(object as! AXValue) == .axError { return nil }
        return object
    }

    func string(_ index: Int) -> String? {
        (self[index] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func bool(_ index: Int) -> Bool? {
        (self[index] as? NSNumber)?.boolValue
    }

    func element(_ index: Int) -> AXUIElement? {
        guard let value = self[index], CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    func elements(_ index: Int, limit: Int = .max) -> [AXUIElement] {
        guard let array = self[index] as? [AnyObject] else { return [] }
        return array.prefix(limit).compactMap { object in
            guard CFGetTypeID(object) == AXUIElementGetTypeID() else { return nil }
            return (object as! AXUIElement)
        }
    }

    private func axValue(_ index: Int, type: AXValueType) -> AXValue? {
        guard let object = self[index], CFGetTypeID(object) == AXValueGetTypeID() else { return nil }
        let value = object as! AXValue
        return AXValueGetType(value) == type ? value : nil
    }

    func point(_ index: Int) -> CGPoint? {
        var point = CGPoint.zero
        guard let value = axValue(index, type: .cgPoint), AXValueGetValue(value, .cgPoint, &point) else { return nil }
        return point
    }

    func size(_ index: Int) -> CGSize? {
        var size = CGSize.zero
        guard let value = axValue(index, type: .cgSize), AXValueGetValue(value, .cgSize, &size) else { return nil }
        return size
    }
}

/// The caller must supply the live privacy decision on every lookup, including cache hits.
package final class FrontmostSnapshotCache: Sendable {
    package struct Key: Equatable, Sendable {
        let pid: pid_t
        let bundleID: String
        let windowNumber: CGWindowID?
        let secureEventInput: Bool
        let maxElements: Int
        let maxDepth: Int
        let focusGeneration: UInt64

        package init(pid: pid_t, bundleID: String, windowNumber: CGWindowID?, secureEventInput: Bool,
                     maxElements: Int, maxDepth: Int, focusGeneration: UInt64) {
            self.pid = pid
            self.bundleID = bundleID
            self.windowNumber = windowNumber
            self.secureEventInput = secureEventInput
            self.maxElements = maxElements
            self.maxDepth = maxDepth
            self.focusGeneration = focusGeneration
        }

        var isSensitive: Bool {
            secureEventInput || AccessibilityService.isForbiddenBundleID(bundleID)
        }
    }

    private struct State: Sendable {
        var entry: (key: Key, snapshot: ActiveAppSnapshot, storedMs: Double)?
        var revision: UInt64 = 0

        mutating func invalidate() {
            revision &+= 1
            entry = nil
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    package init() {}

    func readRevision() -> UInt64 { state.withLock { $0.revision } }

    package func invalidate() { state.withLock { $0.invalidate() } }

    package func lookup(key: Key, sensitiveReason: SensitiveCaptureReason?, nowMs: Double) -> ActiveAppSnapshot? {
        state.withLock { state in
            guard sensitiveReason == nil, !key.isSensitive else {
                state.invalidate()
                return nil
            }
            guard let entry = state.entry else { return nil }
            guard entry.key == key, (0..<60).contains(nowMs - entry.storedMs) else {
                state.invalidate()
                return nil
            }
            return entry.snapshot
        }
    }

    package func store(_ snapshot: ActiveAppSnapshot, key: Key, sensitiveReason: SensitiveCaptureReason?,
                       nowMs: Double, expectedRevision: UInt64? = nil) {
        state.withLock { state in
            guard sensitiveReason == nil, !key.isSensitive,
                  snapshot.pid == key.pid, snapshot.bundleID == key.bundleID else {
                state.invalidate()
                return
            }
            // Don't repopulate a cache invalidated while a tree walk was in flight.
            if let expectedRevision, expectedRevision != state.revision { return }
            state.entry = (key, snapshot, nowMs)
            state.revision &+= 1
        }
    }
}

struct StreamFocusStamp: Equatable, Sendable {
    let pid: pid_t
    let bundleID: String
    let focusGeneration: UInt64
}

enum ActiveFocusTracker {
    private struct State: Sendable {
        var focus = StreamFocusStamp(pid: 0, bundleID: "", focusGeneration: 0)
        var hooks: [UUID: @Sendable () -> Void] = [:]
    }
    private static let state = OSAllocatedUnfairLock(initialState: State())

    // NotificationCenter retains this process-lifetime observer. Install it off the frame callback.
    private static let observeActivations: Void = {
        _ = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil
        ) { notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            _ = update(app ?? NSWorkspace.shared.frontmostApplication, observedGeneration: nil)
        }
    }()

    static func fastFocus() -> StreamFocusStamp { state.withLock { $0.focus } }
    static var currentGeneration: UInt64 { fastFocus().focusGeneration }

    static func syncFromWorkspace() -> StreamFocusStamp {
        _ = observeActivations
        let generation = currentGeneration
        return update(NSWorkspace.shared.frontmostApplication, observedGeneration: generation)
    }

    private static func update(_ app: NSRunningApplication?, observedGeneration: UInt64?) -> StreamFocusStamp {
        let pid = app?.processIdentifier ?? 0
        let bundleID = app?.bundleIdentifier ?? ""
        let change = state.withLock { state -> (StreamFocusStamp, [@Sendable () -> Void]?) in
            let old = state.focus
            // A workspace read must never overwrite a more recent activation notification.
            if let observedGeneration,
               observedGeneration != old.focusGeneration || (pid == old.pid && bundleID == old.bundleID) {
                return (old, nil)
            }
            state.focus = StreamFocusStamp(pid: pid, bundleID: bundleID, focusGeneration: old.focusGeneration &+ 1)
            return (state.focus, Array(state.hooks.values))
        }
        if let hooks = change.1 {
            for hook in hooks { hook() }
            AccessibilityService.invalidateCaches()
        }
        return change.0
    }

    static func addInvalidationHook(_ hook: @escaping @Sendable () -> Void) -> UUID {
        _ = syncFromWorkspace()
        let token = UUID()
        state.withLock { $0.hooks[token] = hook }
        return token
    }

    static func removeInvalidationHook(_ token: UUID) {
        state.withLock { $0.hooks[token] = nil }
    }
}

/// Inspects the frontmost macOS application's Accessibility tree cleanly and boundedly.
public enum AccessibilityService {
    package static let axMessagingTimeoutSeconds: Float = 0.18

    private static func createApplicationElement(pid: pid_t) -> AXUIElement {
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, axMessagingTimeoutSeconds)
        return element
    }

    private static func createSystemWideElement() -> AXUIElement {
        let element = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(element, axMessagingTimeoutSeconds)
        return element
    }

    package struct WindowListEntry: Sendable, Equatable {
        package let windowID: CGWindowID
        package let ownerPID: pid_t
        package let layer: Int
        package let alpha: Double
        package let height: Double
    }

    private final class WindowListCache: @unchecked Sendable {
        // Use NSLock rather than an unfair spin lock because cache misses perform WindowServer Mach IPC.
        private let lock = NSLock()
        private var entries: [WindowListEntry] = []
        private var refreshedMs: Double?
        private var _refreshCount: UInt64 = 0

        var refreshCount: UInt64 {
            lock.lock()
            defer { lock.unlock() }
            return _refreshCount
        }

        func invalidate() {
            lock.lock()
            entries = []
            refreshedMs = nil
            lock.unlock()
        }

        func read(forceRefresh: Bool) -> [WindowListEntry] {
            lock.lock()
            defer { lock.unlock() }
            if !forceRefresh, let time = refreshedMs, MonotonicClock.nowMs() - time < 40 {
                return entries
            }
            let windows = CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
            ) as? [[String: Any]] ?? []
            entries = windows.compactMap { info in
                guard let owner = info[kCGWindowOwnerPID as String] as? NSNumber, owner.int32Value > 0 else { return nil }
                let bounds = info[kCGWindowBounds as String] as? [String: Any]
                return WindowListEntry(
                    windowID: (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value ?? 0,
                    ownerPID: owner.int32Value,
                    layer: (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0,
                    alpha: (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1,
                    height: (bounds?["Height"] as? NSNumber)?.doubleValue ?? .infinity
                )
            }
            refreshedMs = MonotonicClock.nowMs()
            _refreshCount &+= 1
            return entries
        }
    }

    private static let windowList = WindowListCache()
    package static var windowListRefreshCount: UInt64 { windowList.refreshCount }
    package static let snapshotCache = FrontmostSnapshotCache()

    package static func invalidateCaches() {
        snapshotCache.invalidate()
        windowList.invalidate()
    }

    package static func cachedOnScreenWindowList(forceRefresh: Bool = false) -> [WindowListEntry] {
        windowList.read(forceRefresh: forceRefresh)
    }

    package static func topWindowNumber(
        for pid: pid_t, excluding excludedWindowIDs: Set<CGWindowID>, forceRefresh: Bool = false
    ) -> CGWindowID? {
        guard pid > 0 else { return nil }
        return topWindowNumber(for: pid, excluding: excludedWindowIDs, in: cachedOnScreenWindowList(forceRefresh: forceRefresh))
    }

    private static func topWindowNumber(
        for pid: pid_t, excluding excludedWindowIDs: Set<CGWindowID>, in windows: [WindowListEntry]
    ) -> CGWindowID? {
        windows.first {
            $0.ownerPID == pid && $0.layer == 0 && $0.alpha > 0.01 &&
                $0.windowID != 0 && !excludedWindowIDs.contains($0.windowID)
        }?.windowID
    }

    private static func onScreenOverlayPIDs(in windows: [WindowListEntry]) -> Set<pid_t> {
        // Exclude tiny menu bar icons, retaining popovers and alerts.
        Set(windows.lazy.filter { $0.alpha > 0.01 && !($0.height <= 28 && $0.layer >= 24) }.map(\.ownerPID))
    }

    package struct BatchedElementAttributes: Sendable, Equatable {
        package let role: String
        package let subrole: String
        package let isSecure: Bool
        package let title: String
        package let description: String
        package let shortValue: String
        package let frameSummary: String?
    }

    private static let elementAttributes = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
        kAXValueAttribute, kAXPositionAttribute, kAXSizeAttribute
    ]
    private static let treeAttributes = elementAttributes + [kAXChildrenAttribute]

    package static func decodeBatchedElementAttributes(
        rawValues: [AnyObject?], roleOverride: String? = nil
    ) -> BatchedElementAttributes {
        decode(AXBatch(rawValues: rawValues), roleOverride: roleOverride)
    }

    private static func decode(_ batch: AXBatch, roleOverride: String? = nil) -> BatchedElementAttributes {
        let rawRole = batch.string(0) ?? ""
        let role = roleOverride ?? rawRole
        let subrole = batch.string(1) ?? ""
        let secure = role == kAXSecureTextFieldSubrole || rawRole == kAXSecureTextFieldSubrole ||
            subrole == kAXSecureTextFieldSubrole
        var value = ""
        if !secure {
            if let text = batch[4] as? String {
                value = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            } else if let number = batch[4] as? NSNumber {
                value = number.stringValue
            }
        }
        var frame: String?
        if let p = batch.point(5), let s = batch.size(6), s.width > 0, s.height > 0,
           let x = Int(exactly: p.x.rounded(.towardZero)), let y = Int(exactly: p.y.rounded(.towardZero)),
           let width = Int(exactly: s.width.rounded(.towardZero)), let height = Int(exactly: s.height.rounded(.towardZero)) {
            frame = "@(\(x),\(y) \(width)x\(height)pt)"
        }
        return BatchedElementAttributes(
            role: role, subrole: subrole, isSecure: secure, title: batch.string(2) ?? "",
            description: batch.string(3) ?? "", shortValue: value, frameSummary: frame
        )
    }

    private static let forbiddenBundleIDsLowercased: Set<String> = Set(
        SafetyPolicy().forbiddenBundleIDs.map { $0.lowercased() }
    )

    private static let interestingRoles: Set<String> = [
        "AXButton", "AXTextField", "AXTextArea", "AXSearchField", "AXStaticText",
        "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXComboBox", "AXMenuButton",
        "AXMenuBarItem", "AXMenuItem", "AXMenu", "AXPopover",
        "AXLink", "AXTab", "AXSlider", "AXToolbar", "AXSheet", "AXDialog", "AXWindow",
        "AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton"
    ]

    private static let nativeSystemOverlayBundleIDs: [String] = [
        "com.apple.CoreServicesUIAgent",
        "com.apple.UserNotificationCenter",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.Spotlight",
        "com.apple.loginwindow"
    ]

    public static func isForbiddenBundleID(_ bundleID: String) -> Bool {
        !bundleID.isEmpty && forbiddenBundleIDsLowercased.contains(bundleID.lowercased())
    }

    public static func sensitiveCaptureReason() -> SensitiveCaptureReason? {
        let app = NSWorkspace.shared.frontmostApplication
        return sensitiveCaptureReason(
            bundleID: app?.bundleIdentifier ?? "",
            pid: app?.processIdentifier ?? 0
        )
    }

    public static func sensitiveCaptureReason(bundleID: String, pid: pid_t) -> SensitiveCaptureReason? {
        sensitiveCaptureReason(bundleID: bundleID, pid: pid, secureEventInput: IsSecureEventInputEnabled())
    }

    private static func sensitiveCaptureReason(
        bundleID: String, pid: pid_t, secureEventInput: Bool
    ) -> SensitiveCaptureReason? {
        let reason: SensitiveCaptureReason
        if isForbiddenBundleID(bundleID) {
            reason = .forbiddenApplication(bundleID: bundleID)
        } else if secureEventInput {
            reason = .secureEventInputActive
        } else if isFocusedElementSecure(pid: pid) {
            reason = .secureTextFieldFocused
        } else {
            return nil
        }
        snapshotCache.invalidate()
        return reason
    }

    public static func captureFrontmostSnapshot(maxElements: Int = 45, maxDepth: Int = 5) -> ActiveAppSnapshot {
        switch captureFrontmostSnapshotGuarded(maxElements: maxElements, maxDepth: maxDepth) {
        case .success(let snapshot):
            return snapshot
        case .failure:
            let app = NSWorkspace.shared.frontmostApplication
            return ActiveAppSnapshot(
                appName: app?.localizedName ?? "Desktop",
                bundleID: app?.bundleIdentifier ?? "",
                pid: app?.processIdentifier ?? 0,
                windowTitle: "",
                axSummary: ""
            )
        }
    }

    internal static func captureFrontmostSnapshotGuarded(
        maxElements: Int = 45,
        maxDepth: Int = 5
    ) -> Result<ActiveAppSnapshot, SensitiveCaptureReason> {
        let focus = ActiveFocusTracker.syncFromWorkspace()
        let pid = focus.pid
        let bundleID = focus.bundleID
        let secureEventInput = IsSecureEventInputEnabled()
        if let reason = sensitiveCaptureReason(bundleID: bundleID, pid: pid, secureEventInput: secureEventInput) {
            return .failure(reason)
        }

        let appName = pid > 0 ? NSRunningApplication(processIdentifier: pid)?.localizedName ?? "Desktop" : "Desktop"
        guard pid > 0, AXIsProcessTrusted() else {
            snapshotCache.invalidate()
            return .success(ActiveAppSnapshot(appName: appName, bundleID: bundleID, pid: pid, windowTitle: "", axSummary: ""))
        }

        let windows = cachedOnScreenWindowList()
        let key = FrontmostSnapshotCache.Key(
            pid: pid, bundleID: bundleID, windowNumber: topWindowNumber(for: pid, excluding: [], in: windows),
            secureEventInput: secureEventInput, maxElements: maxElements, maxDepth: maxDepth, focusGeneration: focus.focusGeneration
        )
        if let hit = snapshotCache.lookup(key: key, sensitiveReason: nil, nowMs: MonotonicClock.nowMs()),
           ActiveFocusTracker.currentGeneration == focus.focusGeneration {
            return .success(hit)
        }
        let revision = snapshotCache.readRevision()
        let axApp = createApplicationElement(pid: pid)
        let appInfo = AXBatch(axApp, [kAXFocusedWindowAttribute, kAXMenuBarAttribute])
        let focusedWindowEl = appInfo.element(0)
        let windowInfo = focusedWindowEl.map {
            AXBatch($0, [kAXTitleAttribute, kAXCloseButtonAttribute, kAXMinimizeButtonAttribute, kAXZoomButtonAttribute, "AXSheets"])
        }
        let windowTitle = windowInfo?.string(0) ?? ""

        var lines: [String] = []
        var counter = 0
        let totalBudget = max(maxElements, 65)

        func describeElement(_ attributes: BatchedElementAttributes, depth: Int) {
            guard counter < totalBudget, !attributes.isSecure else { return }
            let role = attributes.role
            let title = attributes.title
            let desc = attributes.description
            let subrole = attributes.subrole
            let value = attributes.shortValue

            let fallbackSubroleLabel: String = {
                switch subrole {
                case "AXCloseButton": return "Close"
                case "AXMinimizeButton": return "Minimize"
                case "AXZoomButton": return "Zoom"
                case "AXFullScreenButton": return "Full Screen"
                default: return ""
                }
            }()
            let label = [title, desc, fallbackSubroleLabel].first(where: { !$0.isEmpty }) ?? ""
            guard !label.isEmpty || !value.isEmpty else { return }
            let indent = String(repeating: "  ", count: min(depth, 4))
            let shortRole = role.replacingOccurrences(of: "AX", with: "")
            var parts = ["[\(counter)] \(shortRole)"]
            if !label.isEmpty { parts.append("\"\(label.prefix(60))\"") }
            if !value.isEmpty && value != label { parts.append("val=\"\(value.prefix(50))\"") }
            if let frameStr = attributes.frameSummary {
                parts.append(frameStr)
            }
            lines.append(indent + parts.joined(separator: " "))
            counter += 1
        }

        func walk(_ element: AXUIElement, depth: Int, limit: Int, prefetched: AXBatch? = nil) {
            guard counter < limit, depth <= maxDepth else { return }
            let node = prefetched ?? AXBatch(element, depth < maxDepth ? treeAttributes : elementAttributes)
            let attributes = decode(node)
            guard !attributes.isSecure else { return }
            if interestingRoles.contains(attributes.role) {
                describeElement(attributes, depth: depth)
            }
            guard depth < maxDepth, counter < limit else { return }
            for child in node.elements(7, limit: 32) {
                if counter >= limit { break }
                walk(child, depth: depth + 1, limit: limit)
            }
        }

        // 1. Active native macOS system overlays / popups / sheets (CoreServicesUIAgent, Control Center, Spotlight, alerts).
        // Pre-filter with CGWindowListCopyWindowInfo (~0.1 ms) so we pay zero cross-process AX IPC when no system popup is visible.
        let activeOverlayPIDs = Self.onScreenOverlayPIDs(in: windows)
        if !activeOverlayPIDs.isEmpty {
            for sysBundle in Self.nativeSystemOverlayBundleIDs {
                if counter >= totalBudget { break }
                guard let running = NSRunningApplication.runningApplications(withBundleIdentifier: sysBundle).first,
                      running.processIdentifier != pid,
                      activeOverlayPIDs.contains(running.processIdentifier) else { continue }
                let sysApp = createApplicationElement(pid: running.processIdentifier)
                var sysWinsRef: CFTypeRef?
                guard AXUIElementCopyAttributeValue(sysApp, kAXWindowsAttribute as CFString, &sysWinsRef) == .success,
                      let sysWins = sysWinsRef as? [AXUIElement], !sysWins.isEmpty else { continue }
                var addedHeader = false
                for win in sysWins.prefix(3) {
                    if counter >= min(totalBudget, 18) { break }
                    let info = AXBatch(win, treeAttributes)
                    guard decode(info).frameSummary != nil else { continue }
                    if !addedHeader {
                        lines.append("[Native macOS Popup: \(running.localizedName ?? sysBundle)]")
                        addedHeader = true
                    }
                    walk(win, depth: 0, limit: min(totalBudget, counter + 14), prefetched: info)
                }
            }
        }

        // 2. Open menus or sheets/popovers on the frontmost app (prioritized so open dropdowns & dialogs are always visible)
        if let menuBar = appInfo.element(1) {
            let bar = AXBatch(menuBar, [kAXChildrenAttribute])
            if bar[0] != nil {
                var items: [BatchedElementAttributes] = []
                var openMenus: [(AXUIElement, AXBatch)] = []
                for item in bar.elements(0, limit: 16) {
                    let info = AXBatch(item, treeAttributes)
                    if items.count < 12 {
                        items.append(decode(info, roleOverride: "AXMenuBarItem"))
                    }
                    for child in info.elements(7) {
                        let menu = AXBatch(child, treeAttributes)
                        if menu.string(0) == "AXMenu" {
                            openMenus.append((child, menu))
                            if openMenus.count == 2 { break }
                        }
                    }
                    if openMenus.count == 2 { break }
                }
                if !openMenus.isEmpty {
                    lines.append("[Open Menu]")
                    for (menu, info) in openMenus {
                        walk(menu, depth: 0, limit: min(totalBudget, counter + 18), prefetched: info)
                    }
                } else {
                    lines.append("[Menu Bar]")
                    for item in items {
                        if counter >= min(totalBudget, 24) { break }
                        describeElement(item, depth: 0)
                    }
                }
            }
        }

        // 3. Focused window sheets / alerts / popovers + window traffic-light buttons + window contents
        if let windowEl = focusedWindowEl, let windowInfo {
            for index in 1...3 {
                if let button = windowInfo.element(index) {
                    describeElement(decode(AXBatch(button, elementAttributes)), depth: 0)
                }
            }
            let sheets = windowInfo.elements(4)
            if !sheets.isEmpty {
                lines.append("[Active Sheet / Dialog]")
                for sheet in sheets.prefix(2) {
                    walk(sheet, depth: 0, limit: min(totalBudget, counter + 16))
                }
            }
            walk(windowEl, depth: 0, limit: totalBudget)
        } else {
            // Fallback: inspect any visible dialog/alert window of the frontmost app when focusedWindow is nil
            var allWinsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &allWinsRef) == .success,
               let allWins = allWinsRef as? [AXUIElement] {
                for win in allWins.prefix(2) {
                    walk(win, depth: 0, limit: totalBudget)
                }
            }
        }

        // Expose currently running regular GUI app names (excluding credential/forbidden apps) so the model
        // always knows exact installed titles like "T3 Code (Nightly)" and corrects voice STT typos effortlessly.
        let openAppNames = NSWorkspace.shared.runningApplications
            .filter { running in
                running.activationPolicy == .regular && !running.isTerminated
                    && !Self.isForbiddenBundleID(running.bundleIdentifier ?? "")
                    && (running.bundleIdentifier?.lowercased() ?? "") != "dev.cloudglide.desktop"
            }
            .compactMap { $0.localizedName }
            .filter { !$0.isEmpty }
        if !openAppNames.isEmpty {
            let unique = Array(NSOrderedSet(array: openAppNames).compactMap { $0 as? String }).prefix(16)
            lines.insert("[Open Apps] " + unique.joined(separator: ", "), at: 0)
        }

        let after = ActiveFocusTracker.syncFromWorkspace()
        if let reason = sensitiveCaptureReason(bundleID: after.bundleID, pid: after.pid) {
            return .failure(reason)
        }
        let snapshot = ActiveAppSnapshot(
            appName: appName, bundleID: bundleID, pid: pid,
            windowTitle: windowTitle, axSummary: lines.joined(separator: "\n")
        )
        if appInfo.succeeded, windowInfo?.succeeded != false, after == focus,
           ActiveFocusTracker.currentGeneration == focus.focusGeneration {
            snapshotCache.store(snapshot, key: key, sensitiveReason: nil, nowMs: MonotonicClock.nowMs(), expectedRevision: revision)
        }
        return .success(snapshot)
    }

    /// Assists clicks on stubborn native macOS menu bar items or pop-up buttons that sometimes require
    /// an explicit AXPress / AXShowMenu in addition to a CoreGraphics mouse click.
    /// Never fires on ordinary push buttons so normal buttons are never double-clicked.
    @discardableResult
    public static func assistNativeMenuOrPopupIfClosed(at cgPoint: CGPoint) -> Bool {
        guard AXIsProcessTrusted(), sensitiveCaptureReason() == nil else { return false }
        let systemWide = createSystemWideElement()
        var elRef: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(cgPoint.x), Float(cgPoint.y), &elRef) == .success,
              let el = elRef else {
            return false
        }
        var elPid: pid_t = 0
        if AXUIElementGetPid(el, &elPid) == .success,
           let bid = NSRunningApplication(processIdentifier: elPid)?.bundleIdentifier,
           isForbiddenBundleID(bid) {
            return false
        }
        let info = AXBatch(el, [kAXSubroleAttribute, kAXRoleAttribute, kAXChildrenAttribute])
        guard !isSecure(info) else { return false }
        let role = info.string(1) ?? ""
        guard role == "AXMenuBarItem" || role == "AXPopUpButton" || role == "AXMenuButton" else {
            return false
        }
        // Only assist if the menu did not already open from the CGEvent click
        if info.elements(2).contains(where: { copyStringAttr($0, kAXRoleAttribute as CFString) == "AXMenu" }) {
            return false
        }
        if AXUIElementPerformAction(el, kAXShowMenuAction as CFString) == .success {
            return true
        }
        return AXUIElementPerformAction(el, kAXPressAction as CFString) == .success
    }

    /// Inspects the UI element directly under a screen point via the system-wide Accessibility server
    /// (works across normal apps, menu bar extras, Dock, alerts, sheets, and Notification Center).
    public static func elementSummaryAt(cgPoint: CGPoint) -> String? {
        guard AXIsProcessTrusted(), sensitiveCaptureReason() == nil else { return nil }
        let systemWide = createSystemWideElement()
        var elRef: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(cgPoint.x), Float(cgPoint.y), &elRef) == .success,
              let el = elRef else {
            return nil
        }
        var elPid: pid_t = 0
        if AXUIElementGetPid(el, &elPid) == .success,
           let bid = NSRunningApplication(processIdentifier: elPid)?.bundleIdentifier,
           isForbiddenBundleID(bid) {
            return nil
        }
        let info = AXBatch(el, [kAXSubroleAttribute, kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute])
        guard info.succeeded, !isSecure(info) else { return nil }
        let role = info.string(1) ?? ""
        let title = info.string(2) ?? info.string(3) ?? ""
        return "\(role) \(title)".trimmingCharacters(in: .whitespaces)
    }

    /// Reads the focused text content of an app (useful for verifying reversible text-entry demos).
    public static func readFocusedTextValue(bundleID: String) -> String? {
        guard AXIsProcessTrusted(),
              !isForbiddenBundleID(bundleID),
              !IsSecureEventInputEnabled() else {
            return nil
        }
        guard let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else {
            return nil
        }
        let axApp = createApplicationElement(pid: running.processIdentifier)
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
           let focused = focusedRef,
           CFGetTypeID(focused) == AXUIElementGetTypeID() {
            let el = focused as! AXUIElement
            let info = AXBatch(el, [kAXSubroleAttribute, kAXRoleAttribute, kAXValueAttribute])
            guard info.succeeded, !isSecure(info) else { return nil }
            if let v = info.string(2), !v.isEmpty {
                return v
            }
        }
        // Fallback: search windows for AXTextArea/AXTextField
        var winsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef) == .success,
           let wins = winsRef as? [AXUIElement] {
            for win in wins {
                if let found = findFirstTextAreaValue(win, depth: 0), !found.isEmpty {
                    return found
                }
            }
        }
        return nil
    }

    private static func findFirstTextAreaValue(_ el: AXUIElement, depth: Int) -> String? {
        guard depth <= 6 else { return nil }
        let info = AXBatch(el, [kAXRoleAttribute, kAXSubroleAttribute, kAXValueAttribute])
        guard info.succeeded, !isSecure(info) else { return nil }
        let role = info.string(0)
        if role == "AXTextArea" || role == "AXTextField", let value = info.string(2) {
            return value
        }
        var childrenRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenRef) == .success,
           let children = childrenRef as? [AXUIElement] {
            for c in children.prefix(32) {
                if let found = findFirstTextAreaValue(c, depth: depth + 1) {
                    return found
                }
            }
        }
        return nil
    }

    private static func isFocusedElementSecure(pid: pid_t) -> Bool {
        guard AXIsProcessTrusted() else { return false }

        let systemWide = createSystemWideElement()
        var systemFocusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &systemFocusedRef) == .success,
           let focused = systemFocusedRef,
           CFGetTypeID(focused) == AXUIElementGetTypeID() {
            let el = focused as! AXUIElement
            if isSecureElement(el) {
                return true
            }
            var focusedPid: pid_t = 0
            if pid > 0, AXUIElementGetPid(el, &focusedPid) == .success, focusedPid == pid {
                return false
            }
        }

        guard pid > 0 else { return false }
        let axApp = createApplicationElement(pid: pid)
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
           let focused = focusedRef,
           CFGetTypeID(focused) == AXUIElementGetTypeID() {
            return isSecureElement(focused as! AXUIElement)
        }
        return false
    }

    private static func isSecure(_ roleAndSubrole: AXBatch) -> Bool {
        roleAndSubrole.string(0) == kAXSecureTextFieldSubrole || roleAndSubrole.string(1) == kAXSecureTextFieldSubrole
    }

    private static func isSecureElement(_ el: AXUIElement) -> Bool {
        isSecure(AXBatch(el, [kAXSubroleAttribute, kAXRoleAttribute]))
    }

    private static func copyStringAttr(_ el: AXUIElement, _ attr: CFString) -> String? {
        var ref: CFTypeRef?
        AXUIElementSetMessagingTimeout(el, axMessagingTimeoutSeconds)
        guard AXUIElementCopyAttributeValue(el, attr, &ref) == .success, let str = ref as? String else {
            return nil
        }
        return str.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
