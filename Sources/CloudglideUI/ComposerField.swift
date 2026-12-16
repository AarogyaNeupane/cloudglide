import AppKit
import SwiftUI

/// A plain-text editor with native selection, input methods and undo.
struct ComposerField: NSViewRepresentable {
    @Binding var text: String
    let submit: () -> Void
    let dismiss: () -> Void
    var onHistoryUp: () -> String? = { nil }
    var onHistoryDown: () -> String? = { nil }
    var onManualEdit: (() -> Void)? = nil

    static func height(_ text: String) -> CGFloat {
        let lines = (text + "\u{200B}" as NSString).boundingRect(
            with: NSSize(width: 504, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: NSFont.systemFont(ofSize: 17)])
        return min(126, max(30, ceil(lines.height) + 8))
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 504, height: 30))
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        let input = NSTextView(frame: NSRect(x: 0, y: 0, width: 504, height: 30))
        input.drawsBackground = false
        input.isRichText = false
        input.importsGraphics = false
        input.allowsUndo = true
        input.isVerticallyResizable = true
        input.isHorizontallyResizable = false
        input.autoresizingMask = [.width]
        input.textContainerInset = NSSize(width: 0, height: 4)
        input.textContainer?.lineFragmentPadding = 0
        input.textContainer?.containerSize = NSSize(width: 504, height: CGFloat.greatestFiniteMagnitude)
        input.textContainer?.widthTracksTextView = true
        input.minSize = NSSize(width: 0, height: 30)
        input.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        input.font = .systemFont(ofSize: 17)
        input.textColor = .white
        input.insertionPointColor = .white
        input.isAutomaticQuoteSubstitutionEnabled = false
        input.isAutomaticDashSubstitutionEnabled = false
        input.isAutomaticTextReplacementEnabled = false
        input.setAccessibilityLabel("Message Cloudglide")
        input.setAccessibilityHelp("Return sends. Shift Return inserts a new line. Up on the first line and Down on the last line browse message history. Escape closes the editor.")
        input.delegate = context.coordinator
        scroll.documentView = input
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.owner = self
        guard let input = scroll.documentView as? NSTextView else { return }
        if !input.hasMarkedText(), input.string != text {
            input.string = text
            input.setSelectedRange(NSRange(location: text.utf16.count, length: 0))
        }
        guard !context.coordinator.requestedFocus else { return }
        context.coordinator.requestedFocus = true
        DispatchQueue.main.async { [weak input] in
            guard let input, let window = input.window, window.isKeyWindow else { return }
            window.makeFirstResponder(input)
            input.scrollRangeToVisible(input.selectedRange())
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var owner: ComposerField
        var requestedFocus = false
        private var recallingHistory = false
        init(_ owner: ComposerField) { self.owner = owner }

        func textDidChange(_ notification: Notification) {
            guard !recallingHistory, let input = notification.object as? NSTextView else { return }
            owner.text = input.string
            owner.onManualEdit?()
        }

        // Ask TextKit which visual line the caret occupies, including its side of a soft wrap.
        @MainActor
        private func atHistoryBoundary(_ input: NSTextView, up: Bool) -> Bool {
            let caret = input.selectedRange()
            guard caret.length == 0, input.selectedRanges.count == 1 else { return false }
            if caret.location == (up ? 0 : input.string.utf16.count) { return true }
            guard let layout = input.textLayoutManager,
                  let selection = layout.textSelections.first?.textRanges.first else { return false }
            func lineY(_ range: NSTextRange, upstream: Bool = false) -> CGFloat? {
                var y: CGFloat?
                layout.enumerateTextSegments(in: range, type: .selection, options: upstream ? .upstreamAffinity : []) {
                    _, rect, _, _ in
                    y = rect.minY
                    return false
                }
                return y
            }
            let edge = up ? layout.documentRange.location : layout.documentRange.endLocation
            guard let y = lineY(selection, upstream: input.selectionAffinity == .upstream) else { return false }
            return y == lineY(NSTextRange(location: edge))
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch selector {
            case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.moveDown(_:)):
                let up = selector == #selector(NSResponder.moveUp(_:))
                guard atHistoryBoundary(textView, up: up),
                      let message = up ? owner.onHistoryUp() : owner.onHistoryDown() else { return false }
                recallingHistory = true
                defer { recallingHistory = false }
                // Use a validated edit so Undo can restore the previous draft.
                let range = NSRange(location: 0, length: textView.string.utf16.count)
                guard textView.performValidatedReplacement(in: range, with: NSAttributedString(string: message)) else {
                    return false
                }
                owner.text = message
                let end = NSRange(location: message.utf16.count, length: 0)
                textView.setSelectedRange(end)
                textView.scrollRangeToVisible(end)
                return true
            case #selector(NSResponder.insertNewline(_:)):
                if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                    textView.insertNewlineIgnoringFieldEditor(nil)
                } else { owner.submit() }
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                owner.dismiss()
                return true
            default: return false
            }
        }
    }
}
