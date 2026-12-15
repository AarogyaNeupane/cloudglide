import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import CloudglideCore
import CloudglideMacOS

// QA-only probe that runs Cloudglide's real drag executor against on-screen targets.
//
//   probe files  --target LABEL --app BUNDLE_ID FILE...           Cloudglide drags FILEs itself
//   probe finder --target LABEL --app BUNDLE_ID --icon NAME [--legacy]
//                                                                 Drag a visible Finder icon
//
// LABEL is matched against accessibility titles, values and descriptions in the app's windows
// (the fixture's drop zone has aria-label "DROPZONE"). --legacy replays the event sequence that
// Cloudglide used before this change, for before/after comparisons. Prints one JSON line.

struct ProbeError: Error, CustomStringConvertible { let description: String }

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

func frame(of element: AXUIElement) -> CGRect? {
    guard let p = attribute(element, kAXPositionAttribute), let s = attribute(element, kAXSizeAttribute) else { return nil }
    var origin = CGPoint.zero
    var size = CGSize.zero
    guard AXValueGetValue(p as! AXValue, .cgPoint, &origin), AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
    return CGRect(origin: origin, size: size)
}

/// Breadth-first search of an app's windows for the smallest visible element labelled `label`.
func locate(_ label: String, bundleID: String) throws -> CGRect {
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else {
        throw ProbeError(description: "\(bundleID) is not running")
    }
    let root = AXUIElementCreateApplication(app.processIdentifier)
    // Chromium exposes web content to accessibility clients only on request.
    AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    AXUIElementSetAttributeValue(root, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    let deadline = Date().addingTimeInterval(6)
    while Date() < deadline {
        var queue: [AXUIElement] = [root]
        var best: CGRect?
        var visited = 0
        while !queue.isEmpty && visited < 6000 {
            let element = queue.removeFirst()
            visited += 1
            let texts = [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute, kAXFilenameAttribute]
                .compactMap { attribute(element, $0) as? String }
            if texts.contains(label), let rect = frame(of: element), rect.width > 4, rect.height > 4 {
                if best == nil || rect.width * rect.height < best!.width * best!.height { best = rect }
            }
            if let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] {
                queue.append(contentsOf: children)
            }
        }
        if let best { return best }
        Thread.sleep(forTimeInterval: 0.3)
    }
    throw ProbeError(description: "No element labelled \(label) in \(bundleID)")
}

func legacyDrag(from start: CGPoint, to end: CGPoint) async throws {
    // The exact sequence Cloudglide posted before this change.
    let source = CGEventSource(stateID: .privateState)
    func post(_ type: CGEventType, _ point: CGPoint) {
        let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)
        event?.setIntegerValueField(.mouseEventClickState, value: 1)
        event?.setIntegerValueField(.eventSourceUserData, value: MacOSInputController.syntheticEventMarker)
        event?.post(tap: .cghidEventTap)
    }
    post(.mouseMoved, start)
    try await Task.sleep(nanoseconds: 18_000_000)
    post(.leftMouseDown, start)
    for i in 1...12 {
        let f = Double(i) / 12
        post(.leftMouseDragged, CGPoint(x: start.x + (end.x - start.x) * f, y: start.y + (end.y - start.y) * f))
        try await Task.sleep(nanoseconds: 14_000_000)
    }
    post(.leftMouseUp, end)
}

func value(after flag: String, in args: [String]) -> String? {
    guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
    return args[i + 1]
}

@MainActor
func run() async throws -> [String: Any] {
    let args = Array(CommandLine.arguments.dropFirst())
    guard let command = args.first, ["files", "finder"].contains(command),
          let label = value(after: "--target", in: args), let app = value(after: "--app", in: args) else {
        throw ProbeError(description: "usage: probe files|finder --target LABEL --app BUNDLE_ID [--icon NAME] [--legacy] [FILE...]")
    }
    guard AXIsProcessTrusted() else { throw ProbeError(description: "Accessibility permission is required") }

    let displayID = CGMainDisplayID()
    let bounds = CGDisplayBounds(displayID)
    let display = DisplayDescriptor(
        displayID: displayID,
        cgBounds: Rect2D(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height),
        scaleFactor: Double(NSScreen.main?.backingScaleFactor ?? 1),
        isPrimary: true
    )
    // Use one image pixel per display point so targets map 1:1.
    let screenFrame = ScreenFrame(sequence: 1, monotonicMs: MonotonicClock.nowMs(), display: display,
                                  imageWidth: Int(bounds.width), imageHeight: Int(bounds.height),
                                  jpegData: Data(), perceptualHash: 0, frontmostApp: "probe")
    let mapper = CoordinateMapper(primaryDisplayHeight: bounds.height)
    let zone = try locate(label, bundleID: app)
    let target = CGPoint(x: zone.midX, y: zone.midY)
    let controller = MacOSInputController()
    let t0 = MonotonicClock.nowMs()

    if command == "files" {
        let files = args.dropFirst().filter { $0.hasPrefix("/") || $0.hasPrefix("~") }
        let action = DesktopAction(kind: .drag, toX: target.x, toY: target.y, filePaths: Array(files), reason: "Drop files on the drop zone")
        let outcome = try await controller.execute(action: action, frame: screenFrame, mapper: mapper)
        return ["mode": "files", "target": [target.x, target.y], "succeeded": outcome.succeeded, "detail": outcome.detail, "ms": outcome.durationMs]
    }

    guard let icon = value(after: "--icon", in: args) else { throw ProbeError(description: "finder needs --icon NAME") }
    let iconFrame = try locate(icon, bundleID: "com.apple.finder")
    let start = CGPoint(x: iconFrame.midX, y: iconFrame.midY)
    if args.contains("--legacy") {
        try await legacyDrag(from: start, to: target)
        return ["mode": "finder-legacy", "from": [start.x, start.y], "target": [target.x, target.y], "ms": MonotonicClock.nowMs() - t0]
    }
    let action = DesktopAction(kind: .drag, x: start.x, y: start.y, toX: target.x, toY: target.y, reason: "Drag the Finder icon to the drop zone")
    let outcome = try await controller.execute(action: action, frame: screenFrame, mapper: mapper)
    return ["mode": "finder", "from": [start.x, start.y], "target": [target.x, target.y], "succeeded": outcome.succeeded, "detail": outcome.detail, "ms": outcome.durationMs]
}

@main
struct DragDropProbe {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                let result = try await run()
                let data = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
                print(String(decoding: data, as: UTF8.self))
                exit(0)
            } catch {
                print("{\"error\": \"\(error)\"}")
                exit(1)
            }
        }
        app.run()
    }
}
