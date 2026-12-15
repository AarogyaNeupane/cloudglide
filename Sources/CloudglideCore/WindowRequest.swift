import Foundation

/// Parser for unambiguous single-window close and minimize requests in English and Spanish.
/// Only matches direct requests targeting the current/frontmost window; returns `nil` for
/// app-named requests, quit/hide commands, sheet/dialog dismissals, destructive confirmations,
/// multi-window commands, negated/deferred clauses, or compound instructions.
public enum WindowRequest: Sendable, Equatable {
    case close
    case minimize

    private static let outerTrimSet = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: ".!?¿¡,"))

    private static let politePrefixPattern = #"(?i)^(?:(?:hey|ey|oye|eh|mira|hola|buenas|hi|hello|cloudglide|please|por\s+favor|porfa|disculpa|perdona|excuse\s+me|sorry|a\s+ver|bueno|vale|ok|okay|alright)[,¿¡!?\s]+)+"#
    private static let trailingPolitePattern = #"(?i)(?:[,\s]+(?:por\s+favor|porfa|please))+$"#

    private static let negatedOrDeferredPattern = #"(?i)^(?:no|not|don['’]?t|dont|do\s+not|never|nunca|jam[aá]s|if|when|later|after|before|si|cuando|luego|despu[eé]s|despues|m[aá]s\s+tarde|mas\s+tarde|antes)\s+"#
    private static let postModalNegationPattern = #"(?i)^(?:no|not|never|nunca|jam[aá]s)\s+"#

    private static let politeModalPattern = #"(?i)^(?:(?:me\s+)?(?:puedes|podr[ií]as|podrias|pod[eé]s|podes)\s+|(?:quiero|quisiera|necesito|me\s+gustar[ií]a|me\s+gustaria)\s+(?:que\s+(?:me\s+)?)?|(?:hazme\s+el\s+favor\s+de|te\s+importa)\s+|(?:can|could|would|will)\s+you\s+(?:please\s+)?|i(?:\s+would|['’]d)\s+like\s+(?:you\s+)?to\s+|i\s+(?:want|need)\s+(?:you\s+)?to\s+|please\s+|por\s+favor\s+)"#

    private static let forbiddenPunctuationPattern = #"(?:;|&&|\|\||\||`|\$|<|>|/|\\|\(|\)|\[|\]|\{|\}|:)"#

    private static let englishClosePhrases: Set<String> = makeCombinations(
        verbs: ["close"],
        targets: englishWindowTargets
    )

    private static let englishMinimizePhrases: Set<String> = makeCombinations(
        verbs: ["minimize", "minimise"],
        targets: englishWindowTargets
    )

    private static let spanishClosePhrases: Set<String> = makeCombinations(
        verbs: ["cierra", "cerrar", "cierre", "cierres", "cierrame", "cerrarme", "me cierras", "me cerrarias"],
        targets: spanishWindowTargets
    )

    private static let spanishMinimizePhrases: Set<String> = makeCombinations(
        verbs: ["minimiza", "minimizar", "minimice", "minimices", "minimizame", "minimizarme", "me minimizas", "me minimizarias"],
        targets: spanishWindowTargets
    )

    private static let englishWindowTargets: [String] = [
        "window",
        "this window",
        "the window",
        "current window",
        "the current window",
        "this current window",
        "active window",
        "the active window",
        "front window",
        "the front window",
        "frontmost window",
        "the frontmost window",
        "focused window",
        "the focused window",
        "focussed window",
        "the focussed window"
    ]

    private static let spanishWindowTargets: [String] = [
        "ventana",
        "esta ventana",
        "la ventana",
        "ventana actual",
        "la ventana actual",
        "esta ventana actual",
        "ventana activa",
        "la ventana activa",
        "esta ventana activa",
        "ventana enfocada",
        "la ventana enfocada",
        "esta ventana enfocada",
        "la ventana en foco",
        "esta ventana en foco",
        "la ventana frontal",
        "esta ventana frontal",
        "la ventana del frente",
        "la ventana de enfrente",
        "la ventana de delante"
    ]

    public static func parse(_ text: String) -> Self? {
        guard !text.isEmpty, text.count <= 200 else { return nil }
        guard !text.contains(where: { $0.isNewline || ($0.isASCII && ($0.asciiValue ?? 32) < 32) }) else {
            return nil
        }
        if text.range(of: forbiddenPunctuationPattern, options: .regularExpression) != nil {
            return nil
        }

        let cleaned = normalizeUtterance(text)
        guard !cleaned.isEmpty, cleaned.count <= 160 else { return nil }

        // Reject any remaining internal comma so compound or trailing clauses never match.
        if cleaned.contains(",") {
            return nil
        }

        if cleaned.range(of: negatedOrDeferredPattern, options: .regularExpression) != nil {
            return nil
        }

        let unwrapped = stripPoliteModal(cleaned)
        guard !unwrapped.isEmpty else { return nil }

        if unwrapped.range(of: postModalNegationPattern, options: .regularExpression) != nil {
            return nil
        }

        // After stripping polite wrappers, only letters and spaces may remain.
        guard unwrapped.allSatisfy({ $0.isLetter || $0 == " " }) else {
            return nil
        }

        let folded = unwrapped
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "es_ES"))
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if englishClosePhrases.contains(folded) || spanishClosePhrases.contains(folded) {
            return .close
        }
        if englishMinimizePhrases.contains(folded) || spanishMinimizePhrases.contains(folded) {
            return .minimize
        }
        return nil
    }

    private static func normalizeUtterance(_ input: String) -> String {
        var text = input.trimmingCharacters(in: outerTrimSet)
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: politePrefixPattern, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: trailingPolitePattern, with: "", options: .regularExpression)
        text = text.trimmingCharacters(in: outerTrimSet)
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return text
    }

    private static func stripPoliteModal(_ text: String) -> String {
        let stripped = text.replacingOccurrences(of: politeModalPattern, with: "", options: .regularExpression)
        return stripped.trimmingCharacters(in: .whitespaces)
    }

    private static func makeCombinations(verbs: [String], targets: [String]) -> Set<String> {
        var result: Set<String> = []
        result.reserveCapacity(verbs.count * targets.count)
        for verb in verbs {
            for target in targets {
                result.insert("\(verb) \(target)")
            }
        }
        return result
    }
}
