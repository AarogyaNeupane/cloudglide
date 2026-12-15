import Foundation

/// App-agnostic parser for a single spoken/typed instruction that launches or focuses
/// an installed application and then controls a named element or scrolls in it.
///
/// Supports unambiguous English and Spanish clauses without any hardcoded app names or
/// per-app templates. Fails closed (`nil`) for ambiguous, negated, deferred, multi-operation,
/// risky, or sensitive requests so the general visual path can take over safely.
public struct DirectedDesktopRequest: Equatable, Sendable {
    public enum Form: String, Equatable, Sendable {
        case launchThenAction
        case actionInApplication
    }

    /// The exact original user instruction, preserved verbatim.
    public let originalInstruction: String
    /// Extracted application name candidate for `InstalledApplicationIndex.resolve`.
    public let applicationName: String
    /// Single-action clause guaranteed to parse cleanly with `DesktopRequest.parse`.
    public let actionCommand: String
    /// Validated follow-up desktop action (`.click`, `.point`, or `.scroll` only).
    public let action: DesktopRequest
    /// Syntactic form that matched.
    public let form: Form

    public init(
        originalInstruction: String,
        applicationName: String,
        actionCommand: String,
        action: DesktopRequest,
        form: Form
    ) {
        self.originalInstruction = originalInstruction
        self.applicationName = applicationName
        self.actionCommand = actionCommand
        self.action = action
        self.form = form
    }

    // MARK: - Normalization & Grammar Patterns

    private static let outerTrimSet = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: ".!?¿¡,"))

    private static let quotePairs: [(Character, Character)] = [
        ("\"", "\""),
        ("«", "»"),
        ("\u{201C}", "\u{201D}")
    ]

    private static let forbiddenSyntaxPattern = #"(?:;|&&|\|\||\||`|\$|<|>|\\|://|\.\.)"#

    private static let politePrefixPattern = #"(?i)^(?:(?:hey|ey|oye|eh|mira|hola|buenas|hi|hello|cloudglide|please|por\s+favor|porfa|disculpa|perdona|excuse\s+me|sorry|a\s+ver|bueno|vale|ok|okay|alright)[,¿¡!?\s]+)+"#
    private static let trailingPolitePattern = #"(?i)(?:[,\s]+(?:por\s+favor|porfa|please))+$"#

    private static let politeModalPattern = #"(?i)^(?:(?:me\s+)?(?:puedes|podr[ií]as|podrias|pod[eé]s|podes)\s+|(?:quiero|quisiera|necesito|me\s+gustar[ií]a|me\s+gustaria)\s+(?:que\s+(?:me\s+)?)?|(?:hazme\s+el\s+favor\s+de|te\s+importa)\s+|(?:can|could|would|will)\s+you\s+(?:please\s+)?|i(?:\s+would|['’]d)\s+like\s+(?:you\s+)?to\s+|i\s+(?:want|need)\s+(?:you\s+)?to\s+|please\s+|por\s+favor\s+)"#

    private static let leadingBlockedPattern = #"(?i)^(?:no|not|don['’]?t|dont|do\s+not|never|nunca|jam[aá]s|jamas|if|when|later|after|before|unless|while|until|si|cuando|luego|despu[eé]s|despues|m[aá]s\s+tarde|mas\s+tarde|antes|mientras|hasta|how|c[oó]mo|como|why|por\s+qu[eé]|por\s+que|did|does|do|is|are|was|were|has|have)\s+"#

    private static let postModalBlockedPattern = #"(?i)^(?:no|not|don['’]?t|dont|do\s+not|never|nunca|jam[aá]s|jamas|later|after|before|then|luego|despu[eé]s|despues|antes)\s+"#

    private static let launchFocusPrefixPattern = #"(?i)^(?:[aá]breme|abreme|[aá]brame|abrame|abra|abre|abras|abrirme|abrir|me\s+abres|me\s+abrir[ií]as|in[ií]ciame|iniciame|inicia|iniciar|l[aá]nzame|lanzame|lanza|lanzar|enf[oó]came|enfocame|enfoca|enfocar|activa|activar|ve\s+a|vete\s+a|ir\s+a|cambia\s+a|cambiar\s+a|pasa\s+a|pasar\s+a|ll[eé]vame\s+a|llevame\s+a|open|launch|start|focus\s+on|focus|activate|switch\s+to|go\s+to|bring\s+up|bring\s+to\s+front)\s+"#

    private static let leadingInPrefixPattern = #"(?i)^(?:in|en)\s+"#

    private static let trailingAppWordPattern = #"(?i)\s+(?:app|aplicaci[oó]n|application)$"#

    private static let leadingDeterminerPattern = #"(?i)^(?:(?:the|this|that|a|an|my|current|active|front|frontmost|focused|other|another|same|el|la|este|esta|ese|esa|un|una|mi|otra|otro|misma|mismo)\s+)+"#

    private static let leadingAppWrapperPattern = #"(?i)^(?:app|aplicaci[oó]n|application)(?:\s+(?:de|of))?\s+"#

    private static let blockedGlobalPhrases: [String] = [
        "without saving", "sin guardar",
        "all windows", "todas las ventanas",
        "force quit", "forzar cierre",
        "then", "afterwards", "luego", "despues", "entonces"
    ]

    private static let forbiddenAppWords: Set<String> = [
        "and", "or", "nor", "y", "o", "ni", "then", "luego", "despues", "entonces", "also", "tambien"
    ]

    private static let forbiddenActionWords: Set<String> = [
        "and", "or", "nor", "y", "o", "ni", "then", "luego", "despues", "entonces", "also", "tambien"
    ]

    private static let ambiguousApplicationNames: Set<String> = [
        // Pronouns, demonstratives, articles, and deictics
        "it", "this", "that", "these", "those", "there", "here", "same", "other", "another",
        "the", "a", "an", "my", "your", "our", "their", "his", "her",
        "current", "active", "front", "frontmost", "focused", "previous", "next", "last", "first",
        "eso", "esto", "aquello", "ella", "el", "la", "los", "las", "un", "una", "unos", "unas",
        "mi", "mis", "tu", "tus", "su", "sus",
        "este", "esta", "estos", "estas", "ese", "esa", "esos", "esas",
        "aquel", "aquella", "aquellos", "aquellas",
        "ahi", "alli", "aqui", "aca", "alla",
        "lo mismo", "otra", "otro", "actual", "activa", "activo", "anterior", "siguiente",
        // Generic containers and UI regions
        "app", "application", "program", "software", "aplicacion", "programa",
        "window", "ventana", "tab", "pestana", "screen", "pantalla",
        "desktop", "escritorio", "page", "pagina", "document", "documento",
        "file", "archivo", "folder", "carpeta",
        "dialog", "dialogo", "sheet", "hoja", "alert", "alerta", "popup", "modal",
        "panel", "sidebar", "barra lateral", "toolbar", "barra de herramientas",
        "menu", "menu bar", "barra de menu",
        "search box", "search bar", "buscador", "cuadro de busqueda",
        "campo", "field", "box", "button", "boton", "link", "enlace",
        "section", "seccion", "background", "fondo", "view", "vista"
    ]

    /// Bare verb targets that commonly form a literal UI button/menu label with "in <app>"
    /// (for example "Open in Safari", "Show in Finder", "Edit in Preview").
    private static let ambiguousVerbBeforeIn: Set<String> = [
        "open", "abrir",
        "show", "mostrar",
        "reveal", "revelar",
        "view", "ver",
        "edit", "editar",
        "share", "compartir",
        "search", "buscar", "find",
        "sign", "log", "logged", "signed",
        "zoom", "check", "plug", "built", "opt", "drop", "fill",
        "iniciar sesion", "entrar"
    ]

    // MARK: - Parsing

    public static func parse(_ input: String) -> DirectedDesktopRequest? {
        guard !input.isEmpty, input.count <= 280 else { return nil }
        guard !input.contains(where: { $0.isNewline || ($0.isASCII && ($0.asciiValue ?? 32) < 32) }) else {
            return nil
        }
        if input.range(of: forbiddenSyntaxPattern, options: .regularExpression) != nil {
            return nil
        }

        let cleaned = normalizeUtterance(input)
        guard !cleaned.isEmpty, cleaned.count <= 260 else { return nil }

        if cleaned.range(of: leadingBlockedPattern, options: .regularExpression) != nil {
            return nil
        }

        let unwrapped = stripPoliteModal(cleaned)
        guard !unwrapped.isEmpty else { return nil }

        if unwrapped.range(of: postModalBlockedPattern, options: .regularExpression) != nil {
            return nil
        }

        let unquotedFolded = DesktopRequest.fold(stripQuotedSegments(unwrapped))
        if containsAnyPhrase(in: unquotedFolded, phrases: blockedGlobalPhrases) {
            return nil
        }

        if let parsed = parseLaunchThenAction(unwrapped, original: input) {
            return parsed
        }
        if let parsed = parseLeadingInApplication(unwrapped, original: input) {
            return parsed
        }
        if let parsed = parseTrailingInApplication(unwrapped, original: input) {
            return parsed
        }
        return nil
    }

    // MARK: - Form 1: Launch/Focus + Action

    private static func parseLaunchThenAction(_ text: String, original: String) -> DirectedDesktopRequest? {
        guard let prefix = text.range(of: launchFocusPrefixPattern, options: .regularExpression) else {
            return nil
        }
        let remainder = String(text[prefix.upperBound...]).trimmingCharacters(in: .whitespaces)
        guard !remainder.isEmpty else { return nil }

        let connectorRanges = topLevelMatches(
            pattern: #"(?i)(?:,\s*(?:(?:and|y)\s+|e\s+(?=[ií]|h[ií]))?|\s+(?:and|y)\s+|\s+e\s+(?=[ií]|h[ií]))"#,
            in: remainder
        )
        guard !connectorRanges.isEmpty else { return nil }

        var candidates: [DirectedDesktopRequest] = []
        for range in connectorRanges {
            let rawApp = String(remainder[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
            let rawAction = String(remainder[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            guard let appName = validateApplicationName(rawApp) else { continue }
            guard let (command, action) = validateActionClause(
                rawAction,
                unwrappedInstruction: text,
                appName: appName
            ) else { continue }

            // Fail closed if the action clause itself appears to target a second application.
            if parseTrailingInApplication(command, original: command) != nil
                || parseLeadingInApplication(command, original: command) != nil {
                continue
            }

            candidates.append(
                DirectedDesktopRequest(
                    originalInstruction: original,
                    applicationName: appName,
                    actionCommand: command,
                    action: action,
                    form: .launchThenAction
                )
            )
        }

        guard candidates.count == 1 else { return nil }
        return candidates[0]
    }

    // MARK: - Form 2A: Leading "in/en [app], <action>"

    private static func parseLeadingInApplication(_ text: String, original: String) -> DirectedDesktopRequest? {
        guard let prefix = text.range(of: leadingInPrefixPattern, options: .regularExpression) else {
            return nil
        }
        let remainder = String(text[prefix.upperBound...]).trimmingCharacters(in: .whitespaces)
        guard !remainder.isEmpty else { return nil }

        let commaRanges = topLevelMatches(pattern: #",\s*"#, in: remainder)
        if commaRanges.count > 1 {
            return nil
        }

        if let comma = commaRanges.first {
            let rawApp = String(remainder[..<comma.lowerBound]).trimmingCharacters(in: .whitespaces)
            let rawAction = String(remainder[comma.upperBound...]).trimmingCharacters(in: .whitespaces)
            guard let appName = validateApplicationName(rawApp),
                  let (command, action) = validateActionClause(
                      rawAction,
                      unwrappedInstruction: text,
                      appName: appName
                  ) else {
                return nil
            }
            if parseTrailingInApplication(command, original: command) != nil {
                return nil
            }
            return DirectedDesktopRequest(
                originalInstruction: original,
                applicationName: appName,
                actionCommand: command,
                action: action,
                form: .actionInApplication
            )
        }

        // Without a comma, only accept if there is a single unambiguous split within the first 1..4 words.
        let spaceRanges = topLevelMatches(pattern: #"\s+"#, in: remainder)
        guard !spaceRanges.isEmpty else { return nil }

        var candidates: [DirectedDesktopRequest] = []
        for (idx, space) in spaceRanges.enumerated() where idx < 4 {
            let rawApp = String(remainder[..<space.lowerBound]).trimmingCharacters(in: .whitespaces)
            let rawAction = String(remainder[space.upperBound...]).trimmingCharacters(in: .whitespaces)
            guard let appName = validateApplicationName(rawApp),
                  let (command, action) = validateActionClause(
                      rawAction,
                      unwrappedInstruction: text,
                      appName: appName
                  ) else {
                continue
            }
            if parseTrailingInApplication(command, original: command) != nil {
                continue
            }
            candidates.append(
                DirectedDesktopRequest(
                    originalInstruction: original,
                    applicationName: appName,
                    actionCommand: command,
                    action: action,
                    form: .actionInApplication
                )
            )
        }

        guard candidates.count == 1 else { return nil }
        return candidates[0]
    }

    // MARK: - Form 2B: Trailing "<action> in/en [app]"

    private static func parseTrailingInApplication(_ text: String, original: String) -> DirectedDesktopRequest? {
        guard topLevelMatches(pattern: #","#, in: text).isEmpty else { return nil }

        let prepRanges = topLevelMatches(pattern: #"(?i)\s+(?:in|en)\s+"#, in: text)
        guard let lastPrep = prepRanges.last else { return nil }

        let rawAction = String(text[..<lastPrep.lowerBound]).trimmingCharacters(in: .whitespaces)
        let rawApp = String(text[lastPrep.upperBound...]).trimmingCharacters(in: .whitespaces)
        guard !rawAction.isEmpty, !rawApp.isEmpty else { return nil }

        guard let appName = validateApplicationName(rawApp) else { return nil }
        guard let (command, action) = validateActionClause(
            rawAction,
            unwrappedInstruction: text,
            appName: appName
        ) else {
            return nil
        }

        switch action {
        case .scroll:
            break
        case .click(let target, _), .point(let target, _, _):
            let foldedTarget = DesktopRequest.fold(target)
            let targetWords = foldedTarget.split(separator: " ").map(String.init)
            // Fail closed if the target itself contains another "in"/"en" preposition.
            if targetWords.contains("in") || targetWords.contains("en") {
                return nil
            }
            // Fail closed if the target is a bare verb that commonly forms "<verb> in <app>" labels.
            if ambiguousVerbBeforeIn.contains(foldedTarget) {
                return nil
            }
        case .typeText, .shortcut, .findInPage:
            return nil
        }

        return DirectedDesktopRequest(
            originalInstruction: original,
            applicationName: appName,
            actionCommand: command,
            action: action,
            form: .actionInApplication
        )
    }

    // MARK: - Validation Helpers

    private static func validateApplicationName(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: outerTrimSet)
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        guard !text.isEmpty, text.count <= 80 else { return nil }

        // Reject quotes, commas, paths, or web URLs in application names.
        if text.contains(where: { "\"«»\u{201C}\u{201D},/\\:;".contains($0) }) {
            return nil
        }
        if text.hasPrefix("'") || text.hasSuffix("'") || text.hasPrefix("\u{2019}") || text.hasSuffix("\u{2019}") {
            return nil
        }
        let lower = text.lowercased()
        if lower.hasPrefix("www.") || lower.contains("http:") || lower.contains("https:") {
            return nil
        }

        if isAmbiguousApplicationName(DesktopRequest.fold(text)) {
            return nil
        }

        if let trailingRange = text.range(of: trailingAppWordPattern, options: .regularExpression) {
            let trimmed = String(text[..<trailingRange.lowerBound]).trimmingCharacters(in: outerTrimSet)
            if !trimmed.isEmpty {
                text = trimmed
            }
        }

        guard text.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
        let words = text.split(separator: " ")
        guard !words.isEmpty, words.count <= 6 else { return nil }

        let folded = DesktopRequest.fold(text)
        guard !folded.isEmpty else { return nil }

        let foldedWords = folded.split(separator: " ").map(String.init)
        if foldedWords.contains(where: { forbiddenAppWords.contains($0) }) {
            return nil
        }

        if isAmbiguousApplicationName(folded) {
            return nil
        }

        if DesktopRequest.isRestrictedSecurityApp(appName: text, bundleID: "") {
            return nil
        }

        let openAssessment = SafetyPolicy().assess(
            action: DesktopAction(kind: .openApp, appName: text, reason: text),
            targetApp: text,
            bundleID: ""
        )
        if openAssessment.tier == .forbidden {
            return nil
        }

        return text
    }

    private static func isAmbiguousApplicationName(_ folded: String) -> Bool {
        if ambiguousApplicationNames.contains(folded) {
            return true
        }
        var stripped = folded
        if let det = stripped.range(of: leadingDeterminerPattern, options: .regularExpression) {
            stripped = String(stripped[det.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
        if stripped.isEmpty || ambiguousApplicationNames.contains(stripped) {
            return true
        }
        if let wrapper = stripped.range(of: leadingAppWrapperPattern, options: .regularExpression) {
            stripped = String(stripped[wrapper.upperBound...]).trimmingCharacters(in: .whitespaces)
            if let det = stripped.range(of: leadingDeterminerPattern, options: .regularExpression) {
                stripped = String(stripped[det.upperBound...]).trimmingCharacters(in: .whitespaces)
            }
            if stripped.isEmpty || ambiguousApplicationNames.contains(stripped) {
                return true
            }
        }
        return false
    }

    private static func validateActionClause(
        _ raw: String,
        unwrappedInstruction: String,
        appName: String
    ) -> (command: String, action: DesktopRequest)? {
        let trimmed = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?¿¡")))
        guard !trimmed.isEmpty, trimmed.count <= 140 else { return nil }

        // Reject internal commas outside quotes so multi-clause tails cannot slip through.
        if !topLevelMatches(pattern: #","#, in: trimmed).isEmpty {
            return nil
        }

        if trimmed.range(of: postModalBlockedPattern, options: .regularExpression) != nil {
            return nil
        }

        // Reject unquoted conjunctions/multi-op words inside the follow-up action clause.
        let unquotedActionTokens = DesktopRequest.tokens(stripQuotedSegments(trimmed))
        if unquotedActionTokens.contains(where: { forbiddenActionWords.contains($0) }) {
            return nil
        }

        guard let action = DesktopRequest.parse(trimmed) else {
            return nil
        }

        switch action {
        case .click(let target, _):
            if DesktopRequest.isTerminalApp(appName: appName, bundleID: "") {
                return nil
            }
            if DesktopRequest.riskyClickReason(
                userText: unwrappedInstruction,
                controlLabels: [target],
                windowTitle: "",
                dialogTexts: [],
                windowRole: "",
                windowSubrole: ""
            ) != nil {
                return nil
            }
            if DesktopRequest.riskyClickReason(
                userText: trimmed,
                controlLabels: [target],
                windowTitle: "",
                dialogTexts: [],
                windowRole: "",
                windowSubrole: ""
            ) != nil {
                return nil
            }
            if DesktopRequest.isCredentialField(role: "", subrole: "", labels: [target, trimmed], value: "") {
                return nil
            }
            let clickAssessment = SafetyPolicy().assess(
                action: DesktopAction(kind: .click, reason: unwrappedInstruction),
                targetApp: appName,
                bundleID: ""
            )
            if clickAssessment.tier == .forbidden || clickAssessment.tier == .consequential {
                return nil
            }
            return (trimmed, action)

        case .point(let target, _, _):
            if DesktopRequest.isCredentialField(role: "", subrole: "", labels: [target, trimmed], value: "") {
                return nil
            }
            return (trimmed, action)

        case .scroll:
            return (trimmed, action)

        case .typeText, .shortcut, .findInPage:
            return nil
        }
    }

    // MARK: - String & Quote Helpers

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
        text.replacingOccurrences(of: politeModalPattern, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    private static func containsAnyPhrase(in foldedText: String, phrases: [String]) -> Bool {
        guard !foldedText.isEmpty else { return false }
        let padded = " " + foldedText + " "
        for phrase in phrases {
            if padded.contains(" " + phrase + " ") {
                return true
            }
        }
        return false
    }

    /// Returns index ranges of quoted segments (matching `"..."`, `«...»`, or curly double quotes).
    private static func quotedRanges(in text: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var idx = text.startIndex
        while idx < text.endIndex {
            let ch = text[idx]
            if let pair = quotePairs.first(where: { $0.0 == ch }) {
                let searchStart = text.index(after: idx)
                if let closeIdx = text[searchStart...].firstIndex(of: pair.1) {
                    let end = text.index(after: closeIdx)
                    ranges.append(idx..<end)
                    idx = end
                    continue
                }
            }
            idx = text.index(after: idx)
        }
        return ranges
    }

    private static func stripQuotedSegments(_ text: String) -> String {
        let ranges = quotedRanges(in: text)
        guard !ranges.isEmpty else { return text }
        var result = ""
        var cursor = text.startIndex
        for range in ranges {
            result.append(contentsOf: text[cursor..<range.lowerBound])
            result.append(" ")
            cursor = range.upperBound
        }
        result.append(contentsOf: text[cursor..<text.endIndex])
        return result
    }

    private static func topLevelMatches(pattern: String, in text: String) -> [Range<String.Index>] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return []
        }
        let quoted = quotedRanges(in: text)
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        var results: [Range<String.Index>] = []
        for match in regex.matches(in: text, options: [], range: fullRange) {
            guard let swiftRange = Range(match.range, in: text) else { continue }
            let insideQuote = quoted.contains { q in
                swiftRange.lowerBound < q.upperBound && swiftRange.upperBound > q.lowerBound
            }
            if !insideQuote {
                results.append(swiftRange)
            }
        }
        return results
    }
}

// MARK: - Directed Desktop Execution Coordinator

public struct DirectedDesktopResolvedApp: Equatable, Sendable {
    public let displayName: String
    public let bundleID: String
    public let bundlePath: String

    public init(displayName: String, bundleID: String, bundlePath: String) {
        self.displayName = displayName
        self.bundleID = bundleID
        self.bundlePath = bundlePath
    }
}

public struct DirectedDesktopRunningApp: Equatable, Sendable {
    public let pid: Int32
    public let displayName: String
    public let bundleID: String
    public let isActive: Bool
    public let isTerminated: Bool

    public init(
        pid: Int32,
        displayName: String,
        bundleID: String,
        isActive: Bool = true,
        isTerminated: Bool = false
    ) {
        self.pid = pid
        self.displayName = displayName
        self.bundleID = bundleID
        self.isActive = isActive
        self.isTerminated = isTerminated
    }
}

public enum DirectedDesktopActionAttempt: Equatable, Sendable {
    /// Follow-up desktop action completed and was verified.
    case completed(String)
    /// Nothing was dispatched to the OS (for example AX target not found, not trusted,
    /// focus drifted before dispatch, or target failed pre-click revalidation).
    case notDispatched(emittedVisualPreview: Bool)
}

public enum DirectedDesktopExecutionOutcome: Equatable, Sendable {
    /// Both verified app launch/focus and follow-up desktop action completed.
    case completed(reply: String)
    /// Application name did not match an installed application; no app was launched.
    case appNotInstalled
    /// Application resolved to an installed app that failed safety/security policy; no app was launched.
    case blockedByPolicy
    /// Application launch was attempted and no follow-up desktop input was dispatched.
    /// `verifiedProgress` is non-nil only when the intended launched PID is still verified foreground.
    case fallbackToVisual(verifiedProgress: String?, shouldClearOverlay: Bool)
}

public struct DirectedDesktopExecutorConfig: Equatable, Sendable {
    public let initialSettleMs: UInt64
    public let retryDelaysMs: [UInt64]
    public let selfPID: Int32
    public let selfBundleID: String?

    public init(
        initialSettleMs: UInt64 = 120,
        retryDelaysMs: [UInt64] = [180, 280],
        selfPID: Int32 = ProcessInfo.processInfo.processIdentifier,
        selfBundleID: String? = Bundle.main.bundleIdentifier
    ) {
        self.initialSettleMs = initialSettleMs
        self.retryDelaysMs = retryDelaysMs
        self.selfPID = selfPID
        self.selfBundleID = selfBundleID
    }
}

public struct DirectedDesktopEnvironment: Sendable {
    public let isStillActive: @Sendable () async -> Bool
    public let resolveApp: @Sendable (String) async throws -> DirectedDesktopResolvedApp?
    public let launchApp: @Sendable (DirectedDesktopResolvedApp) async throws -> DirectedDesktopRunningApp
    public let frontmostApp: @Sendable () async -> DirectedDesktopRunningApp?
    public let isAccessibilityTrusted: @Sendable () async -> Bool
    public let onStatusChange: @Sendable (String) async -> Void
    public let performAction: @Sendable (DirectedDesktopRequest, DirectedDesktopRunningApp) async throws -> DirectedDesktopActionAttempt

    public init(
        isStillActive: @escaping @Sendable () async -> Bool,
        resolveApp: @escaping @Sendable (String) async throws -> DirectedDesktopResolvedApp?,
        launchApp: @escaping @Sendable (DirectedDesktopResolvedApp) async throws -> DirectedDesktopRunningApp,
        frontmostApp: @escaping @Sendable () async -> DirectedDesktopRunningApp?,
        isAccessibilityTrusted: @escaping @Sendable () async -> Bool,
        onStatusChange: @escaping @Sendable (String) async -> Void,
        performAction: @escaping @Sendable (DirectedDesktopRequest, DirectedDesktopRunningApp) async throws -> DirectedDesktopActionAttempt
    ) {
        self.isStillActive = isStillActive
        self.resolveApp = resolveApp
        self.launchApp = launchApp
        self.frontmostApp = frontmostApp
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.onStatusChange = onStatusChange
        self.performAction = performAction
    }
}

/// Coordinates verified app resolution, launch, foreground-PID verification, settling,
/// bounded accessible action execution, and safe visual fallback without duplicating clicks.
public enum DirectedDesktopExecutor {
    public static func execute(
        _ request: DirectedDesktopRequest,
        environment: DirectedDesktopEnvironment,
        config: DirectedDesktopExecutorConfig = DirectedDesktopExecutorConfig(),
        safety: SafetyPolicy = SafetyPolicy()
    ) async throws -> DirectedDesktopExecutionOutcome {
        try await ensureActive(environment)

        guard let resolved = try await environment.resolveApp(request.applicationName) else {
            return .appNotInstalled
        }
        try await ensureActive(environment)

        guard passesPreLaunchPolicy(
            request: request,
            resolved: resolved,
            config: config,
            safety: safety
        ) else {
            return .blockedByPolicy
        }

        await environment.onStatusChange("Opening \(resolved.displayName)")
        try await ensureActive(environment)

        let launched = try await environment.launchApp(resolved)
        try await ensureActive(environment)

        guard isValidLaunch(launched, expected: resolved, selfPID: config.selfPID) else {
            return .fallbackToVisual(verifiedProgress: nil, shouldClearOverlay: false)
        }

        let appName = launched.displayName.isEmpty ? resolved.displayName : launched.displayName

        if config.initialSettleMs > 0 {
            try await Task.sleep(for: .milliseconds(config.initialSettleMs))
            try await ensureActive(environment)
        }

        guard isIntendedForeground(
            await environment.frontmostApp(),
            launched: launched,
            expected: resolved,
            selfPID: config.selfPID
        ) else {
            return .fallbackToVisual(verifiedProgress: nil, shouldClearOverlay: false)
        }

        guard await environment.isAccessibilityTrusted() else {
            try await ensureActive(environment)
            let stillForeground = isIntendedForeground(
                await environment.frontmostApp(),
                launched: launched,
                expected: resolved,
                selfPID: config.selfPID
            )
            return .fallbackToVisual(
                verifiedProgress: stillForeground ? verifiedLaunchProgress(appName: appName) : nil,
                shouldClearOverlay: false
            )
        }

        await environment.onStatusChange(statusLabel(for: request.action, appName: appName))

        for attemptIndex in 0...config.retryDelaysMs.count {
            if attemptIndex > 0 {
                let delayMs = config.retryDelaysMs[attemptIndex - 1]
                if delayMs > 0 {
                    try await Task.sleep(for: .milliseconds(delayMs))
                }
            }
            try await ensureActive(environment)

            guard isIntendedForeground(
                await environment.frontmostApp(),
                launched: launched,
                expected: resolved,
                selfPID: config.selfPID
            ) else {
                return .fallbackToVisual(verifiedProgress: nil, shouldClearOverlay: false)
            }

            let attempt = try await environment.performAction(request, launched)
            try await ensureActive(environment)

            switch attempt {
            case .completed(let reply):
                let trimmed = reply.trimmingCharacters(in: .whitespacesAndNewlines)
                let combined = trimmed.isEmpty ? "\(appName) is active." : "\(appName) is active. \(trimmed)"
                return .completed(reply: combined)

            case .notDispatched(let emittedVisualPreview):
                let stillForeground = isIntendedForeground(
                    await environment.frontmostApp(),
                    launched: launched,
                    expected: resolved,
                    selfPID: config.selfPID
                )
                if emittedVisualPreview || !stillForeground {
                    return .fallbackToVisual(
                        verifiedProgress: stillForeground ? verifiedLaunchProgress(appName: appName) : nil,
                        shouldClearOverlay: emittedVisualPreview
                    )
                }
            }
        }

        try await ensureActive(environment)
        let stillForeground = isIntendedForeground(
            await environment.frontmostApp(),
            launched: launched,
            expected: resolved,
            selfPID: config.selfPID
        )
        return .fallbackToVisual(
            verifiedProgress: stillForeground ? verifiedLaunchProgress(appName: appName) : nil,
            shouldClearOverlay: false
        )
    }

    public static func verifiedLaunchProgress(appName: String) -> String {
        "\(appName) is active in the foreground. No click or scroll was dispatched yet."
    }

    public static func statusLabel(for action: DesktopRequest, appName: String) -> String {
        switch action {
        case .click(let name, _):
            return "Clicking \(name)"
        case .point(let name, _, let move):
            return move ? "Moving to \(name)" : "Pointing to \(name)"
        case .scroll(let direction, _):
            switch direction {
            case .up: return "Scrolling up in \(appName)"
            case .down: return "Scrolling down in \(appName)"
            case .left: return "Scrolling left in \(appName)"
            case .right: return "Scrolling right in \(appName)"
            }
        case .typeText:
            return "Typing in \(appName)"
        case .shortcut:
            return "Acting in \(appName)"
        case .findInPage(let query):
            return "Finding \"\(query)\" in \(appName)"
        }
    }

    private static func ensureActive(_ environment: DirectedDesktopEnvironment) async throws {
        try Task.checkCancellation()
        guard await environment.isStillActive() else {
            throw CancellationError()
        }
    }

    private static func passesPreLaunchPolicy(
        request: DirectedDesktopRequest,
        resolved: DirectedDesktopResolvedApp,
        config: DirectedDesktopExecutorConfig,
        safety: SafetyPolicy
    ) -> Bool {
        guard !resolved.bundleID.isEmpty else { return false }

        if let selfBundle = config.selfBundleID,
           !selfBundle.isEmpty,
           resolved.bundleID.caseInsensitiveCompare(selfBundle) == .orderedSame {
            return false
        }

        if DesktopRequest.isRestrictedSecurityApp(appName: resolved.displayName, bundleID: resolved.bundleID) {
            return false
        }

        let launchAssessment = safety.assess(
            action: DesktopAction(kind: .openApp, appName: resolved.displayName, reason: request.originalInstruction),
            targetApp: resolved.displayName,
            bundleID: resolved.bundleID
        )
        if launchAssessment.tier == .forbidden || launchAssessment.tier == .consequential {
            return false
        }

        let probeKind: DesktopActionKind
        switch request.action {
        case .click:
            if DesktopRequest.isTerminalApp(appName: resolved.displayName, bundleID: resolved.bundleID) {
                return false
            }
            probeKind = .click
        case .point:
            probeKind = .move
        case .scroll:
            probeKind = .scroll
        case .typeText, .shortcut, .findInPage:
            return false
        }

        let actionAssessment = safety.assess(
            action: DesktopAction(kind: probeKind, reason: request.actionCommand),
            targetApp: resolved.displayName,
            bundleID: resolved.bundleID
        )
        if actionAssessment.tier == .forbidden || actionAssessment.tier == .consequential {
            return false
        }

        return true
    }

    private static func isValidLaunch(
        _ launched: DirectedDesktopRunningApp,
        expected: DirectedDesktopResolvedApp,
        selfPID: Int32
    ) -> Bool {
        launched.pid > 0
            && launched.pid != selfPID
            && !launched.isTerminated
            && launched.isActive
            && launched.bundleID == expected.bundleID
    }

    private static func isIntendedForeground(
        _ front: DirectedDesktopRunningApp?,
        launched: DirectedDesktopRunningApp,
        expected: DirectedDesktopResolvedApp,
        selfPID: Int32
    ) -> Bool {
        guard let front else { return false }
        return front.pid == launched.pid
            && front.pid != selfPID
            && !front.isTerminated
            && front.bundleID == expected.bundleID
    }
}
