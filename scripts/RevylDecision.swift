import Foundation
import CloudglideCore
import CloudglideProviders

// QA only. Use the same subscription adapter as the app on the signed-in host.
// This process never runs proposed actions or forwards the host's credentials.
@main struct RevylDecision {
    static func main() async {
        let arguments = CommandLine.arguments
        guard arguments.count == 3 else { exit(2) }
        do {
            let image = try Data(contentsOf: URL(fileURLWithPath: arguments[1]))
            let display = DisplayDescriptor(
                displayID: 1, cgBounds: Rect2D(x: 0, y: 0, width: 1280, height: 800),
                scaleFactor: 1, isPrimary: true)
            let frame = ScreenFrame(
                sequence: 1, monotonicMs: MonotonicClock.nowMs(), display: display,
                imageWidth: 1280, imageHeight: 800, jpegData: image, perceptualHash: 0,
                frontmostApp: "Calculator", frontmostBundleID: "com.apple.calculator",
                windowTitle: "Calculator")
            let context = TurnContext(
                turnID: UUID().uuidString, taskID: 0, taskTitle: "Calculator",
                userInstruction: arguments[2], frame: frame, recentHistory: [],
                memoryContext: "", previousOutcomes: [], stepIndex: 0, maxSteps: 4,
                displayChangedSinceLastStep: false)
            let decision = try await CodexSubscriptionProvider().decide(context: context)
            FileHandle.standardOutput.write(try JSONEncoder().encode(decision))
        } catch {
            FileHandle.standardError.write(Data("Decision failed: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
