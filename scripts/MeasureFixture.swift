import AppKit
import ApplicationServices

// Run only on an empty disposable desktop. No model or network access required.
// Time a real composer submission against an independently observable UI change.
func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
}

func waitFor(_ predicate: () -> Bool) -> Bool {
    let end = ProcessInfo.processInfo.systemUptime + 3.0
    while ProcessInfo.processInfo.systemUptime < end {
        if predicate() { return true }
        RunLoop.current.run(until: Date().addingTimeInterval(0.008))
    }
    return false
}

func key(_ code: CGKeyCode, flags: CGEventFlags = []) {
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)!
        event.flags = flags
        event.post(tap: .cghidEventTap)
    }
}

guard CommandLine.arguments.count == 2, CommandLine.arguments[1] == "--disposable-guest",
      AXIsProcessTrusted(),
      let fixture = NSRunningApplication.runningApplications(withBundleIdentifier: "org.example.disposablepalette").first,
      let glide = NSRunningApplication.runningApplications(withBundleIdentifier: "dev.cloudglide.desktop").first,
      let window = (attribute(AXUIElementCreateApplication(fixture.processIdentifier), "AXWindows") as? [AXUIElement])?.first,
      let label = (attribute(window, "AXChildren") as? [AXUIElement])?.first(where: {
          let value = attribute($0, "AXValue") as? String ?? ""
          return value == "Ready" || value.hasPrefix("Selected ")
      }) else { print("Missing fixture, label or permissions"); exit(1) }

let app = AXUIElementCreateApplication(glide.processIdentifier)
@MainActor func field() -> AXUIElement? {
    guard let item = attribute(app, "AXFocusedUIElement"), CFGetTypeID(item) == AXUIElementGetTypeID() else { return nil }
    let element = item as! AXUIElement
    return attribute(element, "AXRole") as? String == "AXTextArea" ? element : nil
}

@MainActor func reading() -> String { attribute(label, "AXValue") as? String ?? "" }
var count = Int(reading().split(separator: " ").last ?? "0") ?? 0
let choices = ["Amber", "Slate", "Mint", "Ochre", "Opal", "Indigo"]
var results: [Double] = []
for n in 0..<24 {
    guard fixture.isActive, !glide.isActive else { print("Unexpected focus"); exit(2) }
    let name = choices[n % choices.count]
    let message = (n.isMultiple(of: 2) ? "Click button " : "Pulsa el botón ") + name
    key(38, flags: [.maskCommand, .maskShift])
    guard waitFor({ field() != nil }), let input = field(), attribute(input, "AXValue") as? String == "" else {
        print("Expected empty composer"); exit(3)
    }
    RunLoop.current.run(until: Date().addingTimeInterval(0.32))
    guard let current = field(), CFEqual(input, current) else { exit(4) }
    guard AXUIElementSetAttributeValue(input, "AXSelectedText" as CFString, message as CFString) == .success else {
        print("Could not enter the instruction")
        exit(4)
    }
    guard waitFor({ attribute(input, "AXValue") as? String == message }), field() != nil else {
        print("Could not verify text in the composer"); exit(4)
    }
    let start = ProcessInfo.processInfo.systemUptime
    key(36)
    count += 1
    let expected = "Selected " + name + " · " + String(count)
    guard waitFor({ reading() == expected }) else { print("Expected",expected,"got",reading()); exit(5) }
    let ms = (ProcessInfo.processInfo.systemUptime - start) * 1000
    results.append(ms)
    print(n+1, name, String(format: "%.1f ms", ms))
    RunLoop.current.run(until: Date().addingTimeInterval(0.55))
    guard reading() == expected else { print("Unexpected second action"); exit(6) }
}
let values = results.sorted()
print(String(format: "Return to AX change (n=%d) p50 %.1f ms, p95 %.1f ms",values.count,values[11],values[22]))
