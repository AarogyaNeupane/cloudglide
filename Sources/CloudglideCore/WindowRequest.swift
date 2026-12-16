import Foundation

/// Parser for unambiguous single-window requests in English and Spanish.
/// Only matches direct requests targeting the current/frontmost window; returns `nil` for
/// app-named requests, quit/hide commands, sheet/dialog dismissals, destructive confirmations,
/// multi-window commands, negated/deferred clauses, or compound instructions.
public enum WindowRequest: Sendable, Equatable {
    case close
    case minimize
    case tileLeft
    case tileRight
    case maximize
    case center

    private static let outerTrimSet = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: ".!?¿¡,"))

    private static let whitespaceRegex: NSRegularExpression = IntentRegex.compile(#"\s+"#)
    private static let politePrefixRegex: NSRegularExpression = IntentRegex.compile(#"(?i)^(?:(?:hey|ey|oye|eh|mira|hola|buenas|hi|hello|cloudglide|please|por\s+favor|porfa|disculpa|perdona|excuse\s+me|sorry|a\s+ver|bueno|vale|ok|okay|alright)[,¿¡!?\s]+)+"#)
    private static let trailingPoliteRegex: NSRegularExpression = IntentRegex.compile(#"(?i)(?:[,\s]+(?:por\s+favor|porfa|please))+$"#)

    private static let negatedOrDeferredRegex: NSRegularExpression = IntentRegex.compile(#"(?i)^(?:no|not|don['’]?t|dont|do\s+not|never|nunca|jam[aá]s|if|when|later|after|before|si|cuando|luego|despu[eé]s|despues|m[aá]s\s+tarde|mas\s+tarde|antes)\s+"#)
    private static let postModalNegationRegex: NSRegularExpression = IntentRegex.compile(#"(?i)^(?:no|not|never|nunca|jam[aá]s)\s+"#)

    private static let politeModalRegex: NSRegularExpression = IntentRegex.compile(#"(?i)^(?:(?:me\s+)?(?:puedes|podr[ií]as|podrias|pod[eé]s|podes)\s+|(?:quiero|quisiera|necesito|me\s+gustar[ií]a|me\s+gustaria)\s+(?:que\s+(?:me\s+)?)?|(?:hazme\s+el\s+favor\s+de|te\s+importa)\s+|(?:can|could|would|will)\s+you\s+(?:please\s+)?|i(?:\s+would|['’]d)\s+like\s+(?:you\s+)?to\s+|i\s+(?:want|need)\s+(?:you\s+)?to\s+|please\s+|por\s+favor\s+)"#)

    private static let forbiddenPunctuationRegex: NSRegularExpression = IntentRegex.compile(#"(?:;|&&|\|\||\||`|\$|<|>|/|\\|\(|\)|\[|\]|\{|\}|:)"#)

    private static let englishTileSuffixRegex: NSRegularExpression = IntentRegex.compile(
        #" (?:(?:to|on) (?:the )?)?(?:left|right)(?: (?:half|side)(?: of the screen)?)?$"#
    )

    private static let spanishTileSuffixRegex: NSRegularExpression = IntentRegex.compile(
        #" (?:a|en) la (?:mitad )?(?:izquierda|derecha)(?: de la pantalla)?$"#
    )

    private static let englishWindowTargets: Set<Substring> = [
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

    private static let spanishWindowTargets: Set<Substring> = [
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
        if IntentRegex.matches(forbiddenPunctuationRegex, in: text) {
            return nil
        }

        let cleaned = normalizeUtterance(text)
        guard !cleaned.isEmpty, cleaned.count <= 160 else { return nil }

        // Reject any remaining internal comma so compound or trailing clauses never match.
        if cleaned.contains(",") {
            return nil
        }

        if IntentRegex.matches(negatedOrDeferredRegex, in: cleaned) {
            return nil
        }

        let unwrapped = stripPoliteModal(cleaned)
        guard !unwrapped.isEmpty else { return nil }

        if IntentRegex.matches(postModalNegationRegex, in: unwrapped) {
            return nil
        }

        // After stripping polite wrappers, only letters and spaces may remain.
        guard unwrapped.allSatisfy({ $0.isLetter || $0 == " " }) else {
            return nil
        }

        let folded = unwrapped
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "es_ES"))

        return parseCommand(folded)
    }

    private static func parseCommand(_ text: String) -> Self? {
        if text == "fill screen" || text == "fill the screen" { return .maximize }

        // Treat "me cierras" and similar Spanish requests as one verb. Match the
        // entire target separately to avoid generating every verb/target pairing.
        let verbStart = text.hasPrefix("me ") ? text.dropFirst(3) : text[...]
        guard let separator = verbStart.firstIndex(of: " ") else { return nil }
        let verb = text[..<separator]
        let target = text[text.index(after: separator)...]

        if englishWindowTargets.contains(target) {
            switch verb {
            case "close": return .close
            case "minimize", "minimise": return .minimize
            case "maximize", "maximise", "expand": return .maximize
            case "center", "centre": return .center
            default: return nil
            }
        }
        if spanishWindowTargets.contains(target) {
            switch verb {
            case "cierra", "cerrar", "cierre", "cierres", "cierrame", "cerrarme", "me cierras", "me cerrarias":
                return .close
            case "minimiza", "minimizar", "minimice", "minimices", "minimizame", "minimizarme", "me minimizas", "me minimizarias":
                return .minimize
            case "maximiza", "maximizar", "maximice", "maximices", "maximizame", "maximizarme", "me maximizas", "me maximizarias",
                 "agranda", "agrandar", "agrande", "agrandes", "agrandame", "agrandarme", "me agrandas", "me agrandarias":
                return .maximize
            case "centra", "centrar", "centre", "centres", "centrame", "centrarme", "me centras", "me centrarias":
                return .center
            default: return nil
            }
        }

        switch verb {
        case "tile", "snap", "move", "put":
            guard let suffix = IntentRegex.firstRange(englishTileSuffixRegex, in: text),
                  suffix.lowerBound > separator,
                  englishWindowTargets.contains(text[target.startIndex..<suffix.lowerBound]) else { return nil }
            return text[suffix].contains("left") ? .tileLeft : .tileRight
        case "pon", "poner", "ponga", "pongas", "ponme", "ponerme", "me pones", "me pondrias",
             "mueve", "mover", "mueva", "muevas", "mueveme", "moverme", "me mueves", "me moverias",
             "coloca", "colocar", "divide", "dividir":
            if verb == "divide" || verb == "dividir" {
                if target == "a la izquierda" { return .tileLeft }
                if target == "a la derecha" { return .tileRight }
            }
            return parseSpanishTile(String(target))
        case "ventana", "esta", "la":
            // Spanish also permits "ventana a la izquierda" without a verb.
            return parseSpanishTile(text)
        default:
            return nil
        }
    }

    private static func parseSpanishTile(_ text: String) -> Self? {
        guard let suffix = IntentRegex.firstRange(spanishTileSuffixRegex, in: text),
              spanishWindowTargets.contains(text[..<suffix.lowerBound]) else { return nil }
        return text[suffix].contains("izquierda") ? .tileLeft : .tileRight
    }

    private static func normalizeUtterance(_ input: String) -> String {
        var text = input.trimmingCharacters(in: outerTrimSet)
        // Prefix, suffix and modal removal only trim the edges, so collapse whitespace once.
        text = IntentRegex.replacing(whitespaceRegex, in: text, with: " ")
        text = IntentRegex.replacing(politePrefixRegex, in: text, with: "")
        text = IntentRegex.replacing(trailingPoliteRegex, in: text, with: "")
        return text.trimmingCharacters(in: outerTrimSet)
    }

    private static func stripPoliteModal(_ text: String) -> String {
        let stripped = IntentRegex.replacing(politeModalRegex, in: text, with: "")
        return stripped.trimmingCharacters(in: .whitespaces)
    }
}
