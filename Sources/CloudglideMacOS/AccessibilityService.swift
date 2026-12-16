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
        package let isHidden: Bool
        package let hasZeroOrInvalidSize: Bool

        package init(
            role: String,
            subrole: String = "",
            isSecure: Bool = false,
            title: String = "",
            description: String = "",
            shortValue: String = "",
            frameSummary: String? = nil,
            isHidden: Bool = false,
            hasZeroOrInvalidSize: Bool = false
        ) {
            self.role = role
            self.subrole = subrole
            self.isSecure = isSecure
            self.title = title
            self.description = description
            self.shortValue = shortValue
            self.frameSummary = frameSummary
            self.isHidden = isHidden
            self.hasZeroOrInvalidSize = hasZeroOrInvalidSize
        }
    }

    package enum SnapshotPriorityTier: Int, Comparable, Sendable {
        case input = 0
        case control = 1
        case structural = 2
        case label = 3

        package static func < (lhs: SnapshotPriorityTier, rhs: SnapshotPriorityTier) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    package struct SnapshotNodeCandidate: Sendable, Equatable {
        package let attributes: BatchedElementAttributes
        package let depth: Int

        package init(attributes: BatchedElementAttributes, depth: Int) {
            self.attributes = attributes
            self.depth = depth
        }
    }

    private static let elementAttributes = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
        kAXValueAttribute, kAXPositionAttribute, kAXSizeAttribute, "AXHidden"
    ]
    private static let treeAttributes = elementAttributes + [kAXVisibleChildrenAttribute, kAXChildrenAttribute]
    private static let hiddenSlotIndex = 7
    private static let visibleChildrenSlotIndex = 8
    private static let childrenSlotIndex = 9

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
        let rawPoint = batch.point(5)
        let rawSize = batch.size(6)
        let hasZeroOrInvalidSize: Bool
        if let s = rawSize {
            hasZeroOrInvalidSize = !(s.width > 0 && s.height > 0 && s.width.isFinite && s.height.isFinite)
        } else {
            hasZeroOrInvalidSize = false
        }
        var frame: String?
        if let p = rawPoint, let s = rawSize, s.width > 0, s.height > 0,
           let x = Int(exactly: p.x.rounded(.towardZero)), let y = Int(exactly: p.y.rounded(.towardZero)),
           let width = Int(exactly: s.width.rounded(.towardZero)), let height = Int(exactly: s.height.rounded(.towardZero)) {
            frame = "@(\(x),\(y) \(width)x\(height)pt)"
        }
        return BatchedElementAttributes(
            role: role, subrole: subrole, isSecure: secure, title: batch.string(2) ?? "",
            description: batch.string(3) ?? "", shortValue: value, frameSummary: frame,
            isHidden: batch.bool(hiddenSlotIndex) == true,
            hasZeroOrInvalidSize: hasZeroOrInvalidSize
        )
    }

    private static let forbiddenBundleIDsLowercased: Set<String> = Set(
        SafetyPolicy().forbiddenBundleIDs.map { $0.lowercased() }
    )

    private static let inputRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"
    ]

    private static let controlRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
        "AXMenuItem", "AXLink", "AXTab", "AXSlider", "AXDisclosureTriangle",
        "AXSegmentedControl", "AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton"
    ]

    private static let structuralRoles: Set<String> = [
        "AXToolbar", "AXSheet", "AXDialog", "AXPopover", "AXMenu", "AXWindow"
    ]

    private static let leafRoles: Set<String> = [
        "AXStaticText", "AXImage", "AXScrollBar", "AXValueIndicator",
        "AXSplitter", "AXSlider", "AXProgressIndicator", "AXIncrementor"
    ]

    private static let interestingRoles: Set<String> = inputRoles
        .union(controlRoles)
        .union(structuralRoles)
        .union(["AXStaticText", "AXMenuBarItem"])

    package static func priorityTier(for role: String) -> SnapshotPriorityTier? {
        if inputRoles.contains(role) { return .input }
        if controlRoles.contains(role) { return .control }
        if structuralRoles.contains(role) { return .structural }
        if role == "AXStaticText" || role == "AXMenuBarItem" { return .label }
        return nil
    }

    private static func fallbackSubroleLabel(for subrole: String) -> String {
        switch subrole {
        case "AXCloseButton": return "Close"
        case "AXMinimizeButton": return "Minimize"
        case "AXZoomButton": return "Zoom"
        case "AXFullScreenButton": return "Full Screen"
        default: return ""
        }
    }

    package static func formatElementLine(
        _ attributes: BatchedElementAttributes,
        index: Int,
        depth: Int
    ) -> String? {
        guard !attributes.isSecure, !attributes.isHidden, !attributes.hasZeroOrInvalidSize else { return nil }
        let label = [attributes.title, attributes.description, fallbackSubroleLabel(for: attributes.subrole)]
            .first(where: { !$0.isEmpty }) ?? ""
        let value = attributes.shortValue
        let allowEmptyInput = inputRoles.contains(attributes.role) && attributes.frameSummary != nil
        guard !label.isEmpty || !value.isEmpty || allowEmptyInput else { return nil }
        let indent = String(repeating: "  ", count: min(max(depth, 0), 4))
        let shortRole = attributes.role.replacingOccurrences(of: "AX", with: "")
        var parts = ["[\(index)] \(shortRole)"]
        if !label.isEmpty { parts.append("\"\(label.prefix(60))\"") }
        if !value.isEmpty && value != label { parts.append("val=\"\(value.prefix(50))\"") }
        if let frameStr = attributes.frameSummary {
            parts.append(frameStr)
        }
        return indent + parts.joined(separator: " ")
    }

    package static func formatFocusedElementLine(_ attributes: BatchedElementAttributes) -> String? {
        guard !attributes.isSecure, !attributes.isHidden, !attributes.hasZeroOrInvalidSize,
              !attributes.role.isEmpty else { return nil }
        let label = [attributes.title, attributes.description, fallbackSubroleLabel(for: attributes.subrole)]
            .first(where: { !$0.isEmpty }) ?? ""
        let value = attributes.shortValue
        let hasFrame = attributes.frameSummary != nil
        let isInteractive = inputRoles.contains(attributes.role) || controlRoles.contains(attributes.role)
        guard !label.isEmpty || !value.isEmpty || (isInteractive && hasFrame) else { return nil }
        let shortRole = attributes.role.replacingOccurrences(of: "AX", with: "")
        var parts = ["[Focused] \(shortRole)"]
        if !label.isEmpty { parts.append("\"\(label.prefix(60))\"") }
        if !value.isEmpty && value != label { parts.append("val=\"\(value.prefix(50))\"") }
        if let frameStr = attributes.frameSummary {
            parts.append(frameStr)
        }
        return parts.joined(separator: " ")
    }

    /// Selects and formats AX snapshot candidates by priority tier (inputs -> controls -> structural -> labels),
    /// culling hidden, zero-size, and secure elements while preserving BFS order within each tier.
    package static func selectPrioritizedSnapshotLines(
        from candidates: [SnapshotNodeCandidate],
        focused: BatchedElementAttributes? = nil,
        budget: Int,
        startingIndex: Int = 0
    ) -> (focusedLine: String?, lines: [String], nextIndex: Int) {
        let focusedLine = focused.flatMap(formatFocusedElementLine)
        guard budget > 0 else { return (focusedLine, [], startingIndex) }

        var byTier: [[SnapshotNodeCandidate]] = Array(repeating: [], count: 4)
        for candidate in candidates {
            let attrs = candidate.attributes
            guard !attrs.isSecure, !attrs.isHidden, !attrs.hasZeroOrInvalidSize,
                  let tier = priorityTier(for: attrs.role) else { continue }
            byTier[tier.rawValue].append(candidate)
        }

        var lines: [String] = []
        lines.reserveCapacity(min(budget, candidates.count))
        var nextIndex = startingIndex
        for tierBucket in byTier {
            for candidate in tierBucket {
                if lines.count >= budget { break }
                if let line = formatElementLine(candidate.attributes, index: nextIndex, depth: candidate.depth) {
                    lines.append(line)
                    nextIndex += 1
                }
            }
            if lines.count >= budget { break }
        }
        return (focusedLine, lines, nextIndex)
    }

    private static func preferredChildren(of batch: AXBatch, limit: Int) -> [AXUIElement] {
        let visible = batch.elements(visibleChildrenSlotIndex, limit: limit)
        if !visible.isEmpty { return visible }
        return batch.elements(childrenSlotIndex, limit: limit)
    }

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
        let appInfo = AXBatch(axApp, [kAXFocusedWindowAttribute, kAXMenuBarAttribute, kAXFocusedUIElementAttribute])
        let focusedWindowEl = appInfo.element(0)
        let windowInfo = focusedWindowEl.map {
            AXBatch($0, [kAXTitleAttribute, kAXCloseButtonAttribute, kAXMinimizeButtonAttribute, kAXZoomButtonAttribute, "AXSheets"])
        }
        let windowTitle = windowInfo?.string(0) ?? ""

        // Explicitly inspect the currently focused UI element (0 extra IPC when returned by appInfo).
        var focusedUIEl = appInfo.element(2)
        if focusedUIEl == nil {
            let systemWide = createSystemWideElement()
            var focusedRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
               let ref = focusedRef, CFGetTypeID(ref) == AXUIElementGetTypeID() {
                let el = ref as! AXUIElement
                var focusedPid: pid_t = 0
                if AXUIElementGetPid(el, &focusedPid) == .success, focusedPid == pid {
                    focusedUIEl = el
                }
            }
        }
        var focusedLine: String?
        if let focusedEl = focusedUIEl {
            let focusedAttrs = decode(AXBatch(focusedEl, elementAttributes))
            if focusedAttrs.isSecure {
                snapshotCache.invalidate()
                return .failure(.secureTextFieldFocused)
            }
            focusedLine = formatFocusedElementLine(focusedAttrs)
        }

        var lines: [String] = []
        var counter = 0
        let totalBudget = max(maxElements, 65)

        func collectBFS(
            root: AXUIElement,
            limit: Int,
            prefetched: AXBatch? = nil,
            skipElements: [AXUIElement] = [],
            maxTimeMs: Double = 110.0
        ) -> [SnapshotNodeCandidate] {
            guard limit > 0 else { return [] }
            let deadlineMs = MonotonicClock.nowMs() + maxTimeMs
            let maxVisited = max(limit * 4, 180)
            var queue: [(element: AXUIElement, depth: Int, prefetched: AXBatch?)] = [(root, 0, prefetched)]
            var head = 0
            var visited = 0
            var inputsCount = 0
            var controlsCount = 0
            var collected: [SnapshotNodeCandidate] = []
            collected.reserveCapacity(min(limit * 2, 160))

            while head < queue.count && visited < maxVisited {
                if visited > 0 && visited % 12 == 0 && MonotonicClock.nowMs() >= deadlineMs {
                    break
                }
                let item = queue[head]
                head += 1
                visited += 1

                let node = item.prefetched ?? AXBatch(item.element, item.depth < maxDepth ? treeAttributes : elementAttributes)
                let attributes = decode(node)
                if attributes.isSecure || attributes.isHidden { continue }

                let isSkipped = skipElements.contains { CFEqual($0, item.element) }
                if !attributes.hasZeroOrInvalidSize, !isSkipped, let tier = priorityTier(for: attributes.role) {
                    collected.append(SnapshotNodeCandidate(attributes: attributes, depth: item.depth))
                    if tier == .input {
                        inputsCount += 1
                    } else if tier == .control {
                        controlsCount += 1
                    }
                    if inputsCount >= 8 && controlsCount >= limit {
                        break
                    }
                }

                guard item.depth < maxDepth, !leafRoles.contains(attributes.role) else { continue }
                if attributes.hasZeroOrInvalidSize && item.depth >= 2 { continue }

                let childLimit = item.depth <= 1 ? 48 : 32
                for child in preferredChildren(of: node, limit: childLimit) {
                    if queue.count >= maxVisited * 2 { break }
                    queue.append((child, item.depth + 1, nil))
                }
            }
            return collected
        }

        func appendPrioritized(_ candidates: [SnapshotNodeCandidate], limit: Int) {
            let remaining = min(limit, totalBudget - counter)
            guard remaining > 0 else { return }
            let selected = selectPrioritizedSnapshotLines(from: candidates, budget: remaining, startingIndex: counter)
            lines.append(contentsOf: selected.lines)
            counter = selected.nextIndex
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
                    let candidates = collectBFS(root: win, limit: min(14, totalBudget - counter), prefetched: info, maxTimeMs: 45.0)
                    appendPrioritized(candidates, limit: 14)
                }
            }
        }

        // 2. Pin the currently focused UI element right near the top so the vision model always knows keyboard focus.
        if let focusedLine {
            lines.append(focusedLine)
        }

        // 3. Inspect menu bar: prioritize any open dropdown menu immediately, deferring closed menu bar items
        // until after interactive window controls so the menu bar never crowds out window buttons/inputs.
        var closedMenuBarItems: [BatchedElementAttributes] = []
        if let menuBar = appInfo.element(1) {
            let bar = AXBatch(menuBar, [kAXChildrenAttribute])
            if bar[0] != nil {
                var openMenus: [(AXUIElement, AXBatch)] = []
                for item in bar.elements(0, limit: 16) {
                    let info = AXBatch(item, treeAttributes)
                    if closedMenuBarItems.count < 10 {
                        closedMenuBarItems.append(decode(info, roleOverride: "AXMenuBarItem"))
                    }
                    for child in preferredChildren(of: info, limit: 4) {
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
                        let candidates = collectBFS(root: menu, limit: min(18, totalBudget - counter), prefetched: info, maxTimeMs: 45.0)
                        appendPrioritized(candidates, limit: 18)
                    }
                    closedMenuBarItems.removeAll(keepingCapacity: false)
                }
            }
        }

        // 4. Focused window sheets / alerts / popovers + traffic-light buttons + priority-tiered BFS window contents.
        var baseSkipElements: [AXUIElement] = focusedUIEl.map { [$0] } ?? []
        var windowCandidates: [SnapshotNodeCandidate] = []
        if let windowEl = focusedWindowEl, let windowInfo {
            let sheets = windowInfo.elements(4)
            if !sheets.isEmpty {
                lines.append("[Active Sheet / Dialog]")
                for sheet in sheets.prefix(2) {
                    let sheetCandidates = collectBFS(root: sheet, limit: min(16, totalBudget - counter), skipElements: baseSkipElements, maxTimeMs: 55.0)
                    appendPrioritized(sheetCandidates, limit: 16)
                }
            }
            for index in 1...3 {
                if let button = windowInfo.element(index) {
                    let isAlreadyFocused = baseSkipElements.contains { CFEqual($0, button) }
                    if !isAlreadyFocused {
                        let attrs = decode(AXBatch(button, elementAttributes))
                        if !attrs.isSecure && !attrs.isHidden && !attrs.hasZeroOrInvalidSize {
                            windowCandidates.append(SnapshotNodeCandidate(attributes: attrs, depth: 0))
                            baseSkipElements.append(button)
                        }
                    }
                }
            }
            windowCandidates.append(contentsOf: collectBFS(
                root: windowEl,
                limit: max(0, totalBudget - counter),
                skipElements: baseSkipElements,
                maxTimeMs: 110.0
            ))
        } else {
            // Fallback: inspect any visible dialog/alert window of the frontmost app when focusedWindow is nil.
            var allWinsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &allWinsRef) == .success,
               let allWins = allWinsRef as? [AXUIElement] {
                for win in allWins.prefix(2) {
                    windowCandidates.append(contentsOf: collectBFS(
                        root: win,
                        limit: max(0, totalBudget - counter),
                        skipElements: baseSkipElements,
                        maxTimeMs: 75.0
                    ))
                }
            }
        }

        // Emit interactive window controls (inputs + buttons/tabs/links) first, then closed Menu Bar items,
        // then structural headers and visible static text labels so decorative text never starves controls.
        let interactiveCandidates = windowCandidates.filter { candidate in
            guard let tier = priorityTier(for: candidate.attributes.role) else { return false }
            return tier == .input || tier == .control
        }
        let contextCandidates = windowCandidates.filter { candidate in
            guard let tier = priorityTier(for: candidate.attributes.role) else { return false }
            return tier == .structural || tier == .label
        }

        appendPrioritized(interactiveCandidates, limit: totalBudget - counter)

        if !closedMenuBarItems.isEmpty && counter < totalBudget {
            var menuBarLines: [String] = []
            let menuBudget = min(closedMenuBarItems.count, max(0, totalBudget - counter))
            var nextIdx = counter
            for item in closedMenuBarItems {
                if menuBarLines.count >= menuBudget { break }
                if let line = formatElementLine(item, index: nextIdx, depth: 0) {
                    menuBarLines.append(line)
                    nextIdx += 1
                }
            }
            if !menuBarLines.isEmpty {
                lines.append("[Menu Bar]")
                lines.append(contentsOf: menuBarLines)
                counter = nextIdx
            }
        }

        appendPrioritized(contextCandidates, limit: totalBudget - counter)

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
