import Foundation
import AppKit
import ApplicationServices
import Carbon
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

/// Inspects the frontmost macOS application's Accessibility tree cleanly and boundedly.
public enum AccessibilityService {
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
        if isForbiddenBundleID(bundleID) {
            return .forbiddenApplication(bundleID: bundleID)
        }
        if IsSecureEventInputEnabled() {
            return .secureEventInputActive
        }
        if isFocusedElementSecure(pid: pid) {
            return .secureTextFieldFocused
        }
        return nil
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
        let app = NSWorkspace.shared.frontmostApplication
        let appName = app?.localizedName ?? "Desktop"
        let bundleID = app?.bundleIdentifier ?? ""
        let pid = app?.processIdentifier ?? 0

        if let reason = sensitiveCaptureReason(bundleID: bundleID, pid: pid) {
            return .failure(reason)
        }

        guard pid > 0, AXIsProcessTrusted() else {
            return .success(ActiveAppSnapshot(appName: appName, bundleID: bundleID, pid: pid, windowTitle: "", axSummary: ""))
        }

        let axApp = AXUIElementCreateApplication(pid)
        var focusedWindowRef: CFTypeRef?
        let winStatus = AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &focusedWindowRef)
        let focusedWindowEl: AXUIElement? = (winStatus == .success && focusedWindowRef != nil && CFGetTypeID(focusedWindowRef!) == AXUIElementGetTypeID())
            ? (focusedWindowRef as! AXUIElement)
            : nil
        let windowTitle = focusedWindowEl.flatMap { copyStringAttr($0, kAXTitleAttribute as CFString) } ?? ""

        var lines: [String] = []
        var counter = 0
        let totalBudget = max(maxElements, 65)

        func describeElement(_ element: AXUIElement, depth: Int, roleOverride: String? = nil) {
            guard counter < totalBudget else { return }
            let role = roleOverride ?? (copyStringAttr(element, kAXRoleAttribute as CFString) ?? "")
            if role == kAXSecureTextFieldSubrole { return }
            let isSecure = Self.isSecureSubrole(element)
            let title = copyStringAttr(element, kAXTitleAttribute as CFString) ?? ""
            let desc = copyStringAttr(element, kAXDescriptionAttribute as CFString) ?? ""
            let subrole = copyStringAttr(element, kAXSubroleAttribute as CFString) ?? ""
            let value = isSecure ? "" : copyShortValue(element)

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
            if let frameStr = copyFrameSummary(element) {
                parts.append(frameStr)
            }
            lines.append(indent + parts.joined(separator: " "))
            counter += 1
        }

        func walk(_ element: AXUIElement, depth: Int, limit: Int) {
            guard counter < limit, depth <= maxDepth else { return }
            let role = copyStringAttr(element, kAXRoleAttribute as CFString) ?? ""
            if role == kAXSecureTextFieldSubrole { return }

            if Self.interestingRoles.contains(role) {
                let isSecure = Self.isSecureSubrole(element)
                describeElement(element, depth: depth, roleOverride: role)
                if isSecure { return }
            }

            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let children = childrenRef as? [AXUIElement] {
                for child in children.prefix(32) {
                    if counter >= limit { break }
                    walk(child, depth: depth + 1, limit: limit)
                }
            }
        }

        // 1. Active native macOS system overlays / popups / sheets (CoreServicesUIAgent, Control Center, Spotlight, alerts).
        // Pre-filter with CGWindowListCopyWindowInfo (~0.1 ms) so we pay zero cross-process AX IPC when no system popup is visible.
        let activeOverlayPIDs = Self.onScreenOverlayPIDs()
        if !activeOverlayPIDs.isEmpty {
            for sysBundle in Self.nativeSystemOverlayBundleIDs {
                if counter >= totalBudget { break }
                guard let running = NSRunningApplication.runningApplications(withBundleIdentifier: sysBundle).first,
                      running.processIdentifier != pid,
                      activeOverlayPIDs.contains(running.processIdentifier) else { continue }
                let sysApp = AXUIElementCreateApplication(running.processIdentifier)
                var sysWinsRef: CFTypeRef?
                guard AXUIElementCopyAttributeValue(sysApp, kAXWindowsAttribute as CFString, &sysWinsRef) == .success,
                      let sysWins = sysWinsRef as? [AXUIElement], !sysWins.isEmpty else { continue }
                var addedHeader = false
                for win in sysWins.prefix(3) {
                    if counter >= min(totalBudget, 18) { break }
                    guard copyFrameSummary(win) != nil else { continue }
                    if !addedHeader {
                        lines.append("[Native macOS Popup: \(running.localizedName ?? sysBundle)]")
                        addedHeader = true
                    }
                    walk(win, depth: 0, limit: min(totalBudget, counter + 14))
                }
            }
        }

        // 2. Open menus or sheets/popovers on the frontmost app (prioritized so open dropdowns & dialogs are always visible)
        var menuBarRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXMenuBarAttribute as CFString, &menuBarRef) == .success,
           let menuBarObj = menuBarRef,
           CFGetTypeID(menuBarObj) == AXUIElementGetTypeID() {
            let menuBar = menuBarObj as! AXUIElement
            var menuItemsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(menuBar, kAXChildrenAttribute as CFString, &menuItemsRef) == .success,
               let barItems = menuItemsRef as? [AXUIElement] {
                var openMenus: [AXUIElement] = []
                for item in barItems.prefix(16) {
                    var subRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(item, kAXChildrenAttribute as CFString, &subRef) == .success,
                       let subs = subRef as? [AXUIElement] {
                        for sub in subs {
                            if copyStringAttr(sub, kAXRoleAttribute as CFString) == "AXMenu" {
                                openMenus.append(sub)
                            }
                        }
                    }
                }
                if !openMenus.isEmpty {
                    lines.append("[Open Menu]")
                    for menu in openMenus.prefix(2) {
                        walk(menu, depth: 0, limit: min(totalBudget, counter + 18))
                    }
                } else {
                    lines.append("[Menu Bar]")
                    for item in barItems.prefix(12) {
                        if counter >= min(totalBudget, 24) { break }
                        describeElement(item, depth: 0, roleOverride: "AXMenuBarItem")
                    }
                }
            }
        }

        // 3. Focused window sheets / alerts / popovers + window traffic-light buttons + window contents
        if let windowEl = focusedWindowEl {
            // Expose window close / minimize / zoom buttons explicitly
            for btnAttr in [kAXCloseButtonAttribute, kAXMinimizeButtonAttribute, kAXZoomButtonAttribute] {
                var btnRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(windowEl, btnAttr as CFString, &btnRef) == .success,
                   let btnObj = btnRef,
                   CFGetTypeID(btnObj) == AXUIElementGetTypeID() {
                    describeElement(btnObj as! AXUIElement, depth: 0)
                }
            }
            // Expose attached modal sheets first (e.g. Save / Don't Save / Print / Native alerts)
            var sheetsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(windowEl, "AXSheets" as CFString, &sheetsRef) == .success,
               let sheets = sheetsRef as? [AXUIElement], !sheets.isEmpty {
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

        if let reason = sensitiveCaptureReason() {
            return .failure(reason)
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

        return .success(ActiveAppSnapshot(
            appName: appName,
            bundleID: bundleID,
            pid: pid,
            windowTitle: windowTitle,
            axSummary: lines.joined(separator: "\n")
        ))
    }

    /// Assists clicks on stubborn native macOS menu bar items or pop-up buttons that sometimes require
    /// an explicit AXPress / AXShowMenu in addition to a CoreGraphics mouse click.
    /// Never fires on ordinary push buttons so normal buttons are never double-clicked.
    @discardableResult
    public static func assistNativeMenuOrPopupIfClosed(at cgPoint: CGPoint) -> Bool {
        guard AXIsProcessTrusted(), sensitiveCaptureReason() == nil else { return false }
        let systemWide = AXUIElementCreateSystemWide()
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
        guard !isSecureElement(el) else { return false }
        let role = copyStringAttr(el, kAXRoleAttribute as CFString) ?? ""
        guard role == "AXMenuBarItem" || role == "AXPopUpButton" || role == "AXMenuButton" else {
            return false
        }
        // Only assist if the menu did not already open from the CGEvent click
        var childrenRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenRef) == .success,
           let children = childrenRef as? [AXUIElement],
           children.contains(where: { copyStringAttr($0, kAXRoleAttribute as CFString) == "AXMenu" }) {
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
        let systemWide = AXUIElementCreateSystemWide()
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
        guard !isSecureElement(el) else { return nil }
        let role = copyStringAttr(el, kAXRoleAttribute as CFString) ?? ""
        let title = copyStringAttr(el, kAXTitleAttribute as CFString) ?? copyStringAttr(el, kAXDescriptionAttribute as CFString) ?? ""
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
        let axApp = AXUIElementCreateApplication(running.processIdentifier)
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
           let focused = focusedRef,
           CFGetTypeID(focused) == AXUIElementGetTypeID() {
            let el = focused as! AXUIElement
            guard !isSecureElement(el) else { return nil }
            if let v = copyStringAttr(el, kAXValueAttribute as CFString), !v.isEmpty {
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
        let role = copyStringAttr(el, kAXRoleAttribute as CFString) ?? ""
        if role == kAXSecureTextFieldSubrole { return nil }
        if role == "AXTextArea" || role == "AXTextField" {
            if isSecureSubrole(el) { return nil }
            if let v = copyStringAttr(el, kAXValueAttribute as CFString) {
                return v
            }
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

    private static func onScreenOverlayPIDs() -> Set<pid_t> {
        guard let infoList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }
        var pids: Set<pid_t> = []
        for info in infoList {
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha > 0.01 else { continue }
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            // Skip tiny menu-bar status icons (layer 25, height <= 28 pt); keep popovers, alerts, Control Center, Spotlight
            if let bounds = info[kCGWindowBounds as String] as? [String: Any],
               let height = (bounds["Height"] as? NSNumber)?.doubleValue,
               height <= 28 && layer >= 24 {
                continue
            }
            if let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, ownerPID > 0 {
                pids.insert(ownerPID)
            }
        }
        return pids
    }

    private static func isFocusedElementSecure(pid: pid_t) -> Bool {
        guard AXIsProcessTrusted() else { return false }

        let systemWide = AXUIElementCreateSystemWide()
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
        let axApp = AXUIElementCreateApplication(pid)
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
           let focused = focusedRef,
           CFGetTypeID(focused) == AXUIElementGetTypeID() {
            return isSecureElement(focused as! AXUIElement)
        }
        return false
    }

    private static func isSecureSubrole(_ el: AXUIElement) -> Bool {
        copyStringAttr(el, kAXSubroleAttribute as CFString) == kAXSecureTextFieldSubrole
    }

    private static func isSecureElement(_ el: AXUIElement) -> Bool {
        if let subrole = copyStringAttr(el, kAXSubroleAttribute as CFString), !subrole.isEmpty {
            return subrole == kAXSecureTextFieldSubrole
        }
        return copyStringAttr(el, kAXRoleAttribute as CFString) == kAXSecureTextFieldSubrole
    }

    private static func copyStringAttr(_ el: AXUIElement, _ attr: CFString) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr, &ref) == .success, let str = ref as? String else {
            return nil
        }
        return str.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func copyShortValue(_ el: AXUIElement) -> String {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &ref) == .success, let ref else {
            return ""
        }
        if let s = ref as? String {
            return s.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let n = ref as? NSNumber {
            return n.stringValue
        }
        return ""
    }

    private static func copyFrameSummary(_ el: AXUIElement) -> String? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef, let sizeVal = sizeRef else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        AXValueGetValue(posVal as! AXValue, .cgPoint, &pt)
        AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz)
        guard sz.width > 0 && sz.height > 0 else { return nil }
        return "@(\(Int(pt.x)),\(Int(pt.y)) \(Int(sz.width))x\(Int(sz.height))pt)"
    }
}
