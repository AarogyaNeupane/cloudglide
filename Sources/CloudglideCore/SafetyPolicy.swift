import Foundation

public enum SafetyMode: String, CaseIterable, Codable, Sendable, Equatable {
    case observeOnly, strict, balanced

    public static func normalized(_ raw: String?) -> SafetyMode {
        let key = (raw ?? "").lowercased().filter { !$0.isWhitespace && $0 != "-" && $0 != "_" }
        switch key {
        case "observeonly", "observe", "readonly": return .observeOnly
        case "strict": return .strict
        default: return .balanced
        }
    }
}

public enum ActionRiskTier: String, Codable, Sendable, Equatable {
    case safe
    case reversible
    case consequential
    case forbidden
}

public struct SafetyAssessment: Sendable, Equatable {
    public let tier: ActionRiskTier
    public let reason: String

    public init(tier: ActionRiskTier, reason: String) {
        self.tier = tier
        self.reason = reason
    }
}

public struct SafetyPolicy: Sendable {
    public let forbiddenBundleIDs: Set<String>
    private let forbiddenBundleIDsLowercased: Set<String>
    public let consequentialBundleIDs: Set<String>
    private let consequentialBundleIDsLowercased: Set<String>
    public let requireConfirmationForConsequential: Bool
    public let mode: SafetyMode

    private static let terminalBundleIDsLowercased = Set(DesktopRequest.terminalBundleIDs.map { $0.lowercased() })

    // Match a full application name or the final component of an application path.
    private static let credentialAppName: NSRegularExpression = IntentRegex.compile(
        #"""
        (?:^|/)\s*
        (?:
            (?:(?:apple|icloud)[\s-]*)?passwords? | password\s*manager
          | (?:(?:apple|icloud)\s*)?keychain(?:\s*access)? | security\s*agent
          | (?:1|one)[\s-]*password\d* | keepass(?:[\s-]*xc?)?
          | bitwarden | dashlane | proton[\s-]*pass
          | core\s*auth\s*ui | local\s*authentication(?:[\s.]*ui\s*agent)? | authorization\s*host
          | last\s*pass | enpass | nord\s*pass | robo\s*form | mac\s*pass
          | (?:twilio\s*)?authy | yubi\s*oath | yubi(?:co|key)\s*authenticator
        )
        (?:\s+(?:\d+(?:\.\d+)*|desktop|beta|preview|mini|helper|(?:[-–—]\s*)?password\s*manager))*
        (?:\.app)?\s*$
        """#,
        options: .allowCommentsAndWhitespace
    )

    // List order determines the reported intent. At the same offset match the longest phrase first.
    private static let pointerTerms = [
        "delete account", "delete", "remove", "erase", "empty trash", "purchase", "pay", "checkout",
        "confirm payment", "uninstall", "format disk", "eliminar", "borrar", "pagar", "comprar",
        "force push", "merge pull request", "publish", "deploy", "revoke", "factory reset",
        "wipe", "destroy", "terminate", "close account", "place order", "submit order",
        "transfer", "wire", "sign out", "log out",
        "send", "enviar"
    ]
    private static let pointerIntent: NSRegularExpression = IntentRegex.compile(
        #"\b(?:\#(pointerTerms.sorted { $0.count > $1.count }.joined(separator: "|")))\b"#
    )

    private static func pointerWord(in reason: String) -> String? {
        let range = NSRange(location: 0, length: reason.utf16.count)
        var best = pointerTerms.endIndex
        pointerIntent.enumerateMatches(in: reason, range: range) { match, _, stop in
            guard let match else { return }
            let word = (reason as NSString).substring(with: match.range)
            if let index = pointerTerms.firstIndex(of: word), index < best {
                best = index
                if index == 0 { stop.pointee = true }
            }
        }
        return best == pointerTerms.endIndex ? nil : pointerTerms[best]
    }

    // Look ahead for flags and shell pipelines so the confirmation never echoes URLs or arguments.
    private static let destructiveCommand: NSRegularExpression = IntentRegex.compile(
        #"""
        \b(?:
            rm\s+(?:-[a-z]+\h+)*?-(?:-(?:recursive|force)|(?=[a-z]*[rf])[a-z]+)\b
          | sudo(?=\s) | mkfs\b | dd\s+if= | shutdown\b | reboot\b
          | diskutil\s+erase
          | git\s+(?:
                push\b(?=[^\r\n;&|]*?\h(?:--force|-f)\b)
              | reset\s+--hard\b
              | clean\b(?=[^\r\n;&|]*?\h(?:--force|-[diqx]*f[dfiqx]*)\b)
            )
          | (?:chmod|chown)\s+-r\b
          | (?:curl|wget)\b(?=[^\r\n;|]*\|\h*(?:sudo\h+)?(?:/(?:usr/)?bin/)?(?:ba|z)?sh\b)
          | killall\b | p?kill\s+-9\b
          | drop\s+(?:table|database)\b | truncate\s+table\b
          | terraform\s+destroy\b | kubectl\s+delete\b | docker\s+system\s+prune\b
          | csrutil\b | nvram\b | launchctl\s+unload\b | defaults\s+delete\b
        )
        """#,
        options: .allowCommentsAndWhitespace
    )

    private static let draftHoldOrAmbiguous: NSRegularExpression = IntentRegex.compile(
        #"""
        \b(?:
            draft|borrador|prepare|prepara|redacta|dicta|dictate
          | (?:only|just)\s+(?:type|write) | solo\s+(?:escribe|dicta|pon)
          | (?:don't|dont|do\s+not)\s+send | no\s+(?:lo\s+|la\s+)?(?:envies|mandes)
          | without\s+sending | sin\s+enviar | before\s+sending | antes\s+de\s+enviar
          | for\s+review | para\s+revisar | let\s+me\s+review
          | someone|anybody|anyone|whichever|whatever\s+chat|which\s+chat|not\s+sure|maybe|perhaps|might
          | alguien|algun\s+chat|cualquier\s+chat|a\s+cual\s+chat|no\s+se\s+(?:a\s+quien|si\s+enviar)|quizas|tal\s+vez
        )\b
        """#, options: .allowCommentsAndWhitespace
    )

    private static let highImpactSend: NSRegularExpression = IntentRegex.compile(
        #"""
        \b(?:
            delete|remove|erase|trash|uninstall|format|eliminar|borrar
          | pay|payment|payments|purchase|checkout|buy|transfer|wire|invoice
          | pagar|pago|pagos|comprar|compra|transferir|transferencia|factura|dinero|dolares|euros|usd
          | password|token|secret|api\s*key|credential|contrasena|clave
          | broadcast|all\s+channels|publish\s+publicly|publicar|a\s+todos|masivo|tweet|post\s+publicly
        )\b
        """#, options: .allowCommentsAndWhitespace
    )

    private static let broadcastMention: NSRegularExpression = IntentRegex.compile(#"(?:^|\s)@(?:everyone|channel|here)\b"#)

    private static let explicitSend: NSRegularExpression = IntentRegex.compile(
        #"""
        \b(?:
            send|submit|dispatch|(?:hit|press)\s+(?:enter|return)
          | manda|mandar|mandalo|mandala|envia|enviar|envialo|enviala
          | (?:dale|presiona|pulsa)\s+(?:a\s+)?(?:enviar|enter)
        )\b
        """#, options: .allowCommentsAndWhitespace
    )

    private static let alwaysConfirmBundles: Set<String> = ["com.apple.systempreferences", "com.apple.mail"]

    private static func matches(_ regex: NSRegularExpression, in text: String) -> Bool {
        regex.firstMatch(in: text, options: [], range: NSRange(location: 0, length: text.utf16.count)) != nil
    }

    private static func foldedSendText(_ text: String, trim: Bool = false) -> String {
        // Only ASCII has equal UTF-8 and UTF-16 lengths. Word boundaries already handle
        // ASCII whitespace, so avoid Foundation trimming and folding on this path.
        if text.utf8.count == text.utf16.count { return text.lowercased() }
        let raw = trim ? text.trimmingCharacters(in: .whitespacesAndNewlines) : text
        return raw.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
    }

    private func isForbiddenAppName(_ name: String) -> Bool {
        guard !name.isEmpty else { return false }
        let lower = name.lowercased()
        if forbiddenBundleIDsLowercased.contains(lower) { return true }
        // Authy is the shortest protected name.
        return lower.utf8.count >= 5 && Self.matches(Self.credentialAppName, in: lower)
    }

    static func isMutating(_ kind: DesktopActionKind) -> Bool {
        switch kind {
        case .move, .scroll, .wait, .annotate, .clearAnnotations, .systemNotify, .finish:
            return false
        case .click, .doubleClick, .rightClick, .drag, .drawPath, .typeText, .pressKey, .openApp, .focusApp:
            return true
        }
    }

    // InputController accepts inline chords as well as separate modifier names.
    private static func keyChord(_ action: DesktopAction) -> (key: String, modifiers: Set<String>) {
        var key = (action.key ?? "").lowercased()
        var modifiers = Set((action.modifiers ?? []).map { $0.lowercased() })
        if key.utf8.contains(UInt8(ascii: "+")) {
            let parts = key.split(separator: "+", omittingEmptySubsequences: false)
            modifiers.formUnion(parts.dropLast().map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            key = String(parts.last ?? "")
        }
        key.removeAll { $0.isWhitespace || $0 == "-" || $0 == "_" }
        return (key, modifiers)
    }

    public init(
        forbiddenBundleIDs: Set<String> = [
            "com.apple.keychainaccess",
            "com.apple.Passwords",
            "com.apple.SecurityAgent",
            "com.apple.CoreAuthUI",
            "com.apple.LocalAuthentication.UIAgent",
            "com.apple.authorizationhost",
            "org.keepassxc.keepassxc",
            "com.1password.1password",
            "com.agilebits.onepassword7",
            "com.bitwarden.desktop",
            "com.dashlane.Dashlane",
            "com.lastpass.LastPass",
            "in.sinew.Enpass-Desktop",
            "com.nordpass.macos",
            "com.roboform.mac",
            "com.authy.desktop",
            "com.yubico.yubioath",
            "com.hicknhacksoftware.MacPass",
            "ch.proton.pass",
            "me.proton.pass.electron"
        ],
        consequentialBundleIDs: Set<String> = [
            "com.apple.systempreferences",
            "com.apple.mail",
            "com.apple.MobileSMS",
            "com.tinyspeck.slackmacgap",
            "com.hnc.Discord"
        ],
        requireConfirmationForConsequential: Bool = true,
        mode: SafetyMode = .balanced
    ) {
        self.forbiddenBundleIDs = forbiddenBundleIDs
        self.forbiddenBundleIDsLowercased = Set(forbiddenBundleIDs.map { $0.lowercased() })
        self.consequentialBundleIDs = consequentialBundleIDs
        self.consequentialBundleIDsLowercased = Set(consequentialBundleIDs.map { $0.lowercased() })
        self.requireConfirmationForConsequential = requireConfirmationForConsequential
        self.mode = mode
    }

    public func assess(
        action: DesktopAction,
        targetApp: String,
        bundleID: String,
        userInstruction: String = "",
        windowTitle: String = ""
    ) -> SafetyAssessment {
        let lowerBundleID = bundleID.lowercased()
        if (!lowerBundleID.isEmpty && forbiddenBundleIDsLowercased.contains(lowerBundleID))
            || isForbiddenAppName(targetApp) {
            return SafetyAssessment(
                tier: .forbidden,
                reason: "Control of credential/security app (\(targetApp)) is blocked by safety policy."
            )
        }
        if (action.kind == .openApp || action.kind == .focusApp),
           let app = action.appName, isForbiddenAppName(app) {
            return SafetyAssessment(tier: .forbidden, reason: "Opening credential manager (\(app.lowercased())) is blocked.")
        }
        if mode == .observeOnly && Self.isMutating(action.kind) {
            return SafetyAssessment(
                tier: .forbidden,
                reason: "Observe-only mode is active; desktop input and app switching are disabled."
            )
        }

        func strictTerminalRisk() -> SafetyAssessment? {
            guard mode == .strict,
                  Self.terminalBundleIDsLowercased.contains(lowerBundleID)
                    || DesktopRequest.isTerminalApp(appName: targetApp, bundleID: bundleID) else { return nil }
            return SafetyAssessment(tier: .consequential, reason: "Input in a terminal may execute commands.")
        }

        // Only fold and inspect the instruction for actions that could qualify for this exception.
        func routineSendAuthorized() -> Bool {
            mode == .balanced && Self.isExplicitRoutineSendAuthorized(
                userInstruction: userInstruction,
                actionReason: action.reason,
                targetApp: targetApp,
                bundleID: bundleID,
                windowTitle: windowTitle
            )
        }

        switch action.kind {
        case .move, .scroll, .wait, .annotate, .clearAnnotations, .systemNotify, .finish:
            return SafetyAssessment(tier: .safe, reason: "Non-mutating observation, notification, or visual action.")

        case .openApp, .focusApp:
            return SafetyAssessment(tier: .reversible, reason: "Switching or opening an application.")

        case .pressKey:
            let (key, mods) = Self.keyChord(action)
            if mods.contains("cmd") || mods.contains("command") || mods.contains("meta") || mods.contains("super") {
                if (key == "esc" || key == "escape"),
                   mods.contains("opt") || mods.contains("option") || mods.contains("alt") {
                    return SafetyAssessment(tier: .consequential, reason: "Command+Option+Escape opens Force Quit.")
                }
                if key == "backspace" || key == "delete" || key == "back" || key == "del" {
                    if mods.contains("shift") {
                        return SafetyAssessment(tier: .consequential, reason: "Command+Shift+Delete can empty the Trash.")
                    }
                    return SafetyAssessment(tier: .consequential, reason: "Command+Delete can move files to Trash.")
                }
                if key == "q" {
                    return SafetyAssessment(tier: .consequential, reason: "Command+Q quits an application.")
                }
                if mode == .strict && key == "w" {
                    return SafetyAssessment(tier: .consequential, reason: "Command+W can close a tab or window.")
                }
            }
            if let risk = strictTerminalRisk() { return risk }
            if (key == "return" || key == "enter" || key == "kpenter") && consequentialBundleIDsLowercased.contains(lowerBundleID) {
                if routineSendAuthorized() {
                    return SafetyAssessment(tier: .reversible, reason: "Explicit routine send in active chat (\(targetApp)).")
                }
                return SafetyAssessment(tier: .consequential, reason: "Pressing Return in \(targetApp) may send a message or commit a setting.")
            }
            return SafetyAssessment(tier: .reversible, reason: "Standard keyboard shortcut or key press.")

        case .typeText:
            let text = (action.text ?? "").lowercased()
            let range = Self.destructiveCommand.rangeOfFirstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count))
            if range.location != NSNotFound {
                let token = (text as NSString).substring(with: range)
                return SafetyAssessment(tier: .consequential, reason: "Text contains potentially destructive command '\(token)'.")
            }
            if let risk = strictTerminalRisk() { return risk }
            // Swift treats CRLF as one Character. Both CRLF and LF dispatch Return when typed.
            if consequentialBundleIDsLowercased.contains(lowerBundleID) && text.utf8.contains(UInt8(ascii: "\n")) {
                if routineSendAuthorized() {
                    return SafetyAssessment(tier: .reversible, reason: "Explicit routine send in active chat (\(targetApp)).")
                }
                return SafetyAssessment(tier: .consequential, reason: "Typing newline in \(targetApp) may send a message.")
            }
            return SafetyAssessment(tier: .reversible, reason: "Typing text into focused field.")

        case .click, .doubleClick, .rightClick, .drag, .drawPath:
            if action.isFileDrop {
                let sensitive = (action.filePaths ?? []).compactMap { path in
                    FileDrop.sensitivityReason(for: path).map { (path, $0) }
                }
                if let first = sensitive.first {
                    let subject = sensitive.count == 1
                        ? "Dropping \(first.0)"
                        : "Dropping \(sensitive.count) sensitive files (\(sensitive.map(\.0).joined(separator: ", ")))"
                    return SafetyAssessment(tier: .consequential, reason: "\(subject) could share private data: \(first.1).")
                }
                if mode == .strict {
                    return SafetyAssessment(tier: .consequential, reason: "Dropping files may share their contents.")
                }
            }
            if let risk = strictTerminalRisk() { return risk }
            let lowerReason = action.reason.lowercased()
            if let word = Self.pointerWord(in: lowerReason) {
                if (word == "send" || word == "enviar") && routineSendAuthorized() {
                    return SafetyAssessment(tier: .reversible, reason: "Explicit routine send requested by user.")
                }
                return SafetyAssessment(tier: .consequential, reason: "Action involves consequential intent ('\(word)').")
            }
            if consequentialBundleIDsLowercased.contains(lowerBundleID) {
                if (lowerReason.contains("send") || lowerReason.contains("submit") || lowerReason.contains("enviar")) && routineSendAuthorized() {
                    return SafetyAssessment(tier: .reversible, reason: "Explicit routine send in active chat (\(targetApp)).")
                }
                return SafetyAssessment(tier: .consequential, reason: "Click inside sensitive/communication app (\(targetApp)).")
            }
            return SafetyAssessment(tier: .reversible, reason: "Pointer interaction in \(targetApp.isEmpty ? "current window" : targetApp).")
        }
    }

    /// Returns true ONLY when the user explicitly asked to send/submit a routine, low-risk message or prompt
    /// in a clearly targeted active chat (never for drafts/dictation, ambiguous targets, email, system settings,
    /// broadcasts, financial, or destructive actions).
    public static func isExplicitRoutineSendAuthorized(
        userInstruction: String,
        actionReason: String,
        targetApp: String,
        bundleID: String,
        windowTitle: String
    ) -> Bool {
        guard !userInstruction.isEmpty else { return false }
        // System Settings and Mail remain consequential even when sending/committing.
        if alwaysConfirmBundles.contains(bundleID.lowercased()) { return false }
        // Require a clear active destination context.
        guard !targetApp.isEmpty || !windowTitle.isEmpty else { return false }

        let folded = foldedSendText(userInstruction, trim: true)
        guard matches(explicitSend, in: folded),
              !matches(draftHoldOrAmbiguous, in: folded) else { return false }

        // Block high-impact, broadcast, financial, credential, or destructive sends.
        let combined = folded + " " + foldedSendText(actionReason)
        return !matches(highImpactSend, in: combined)
            && (!combined.utf8.contains(UInt8(ascii: "@")) || !matches(broadcastMention, in: combined))
    }
}

/// Tracks every held modifier, key, and mouse button so interruption or error never leaves stuck input state.
public actor InputStateLedger {
    private var heldKeys: Set<String> = []
    private var heldModifiers: Set<String> = []
    private var heldMouseButtons: Set<String> = []

    public init() {}

    public func markKeyDown(_ key: String) {
        heldKeys.insert(key)
    }

    public func markKeyUp(_ key: String) {
        heldKeys.remove(key)
    }

    public func markModifierDown(_ modifier: String) {
        heldModifiers.insert(modifier)
    }

    public func markModifierUp(_ modifier: String) {
        heldModifiers.remove(modifier)
    }

    public func markMouseDown(_ button: String) {
        heldMouseButtons.insert(button)
    }

    public func markMouseUp(_ button: String) {
        heldMouseButtons.remove(button)
    }

    public struct ReleasePlan: Sendable, Equatable {
        public let keysToRelease: [String]
        public let modifiersToRelease: [String]
        public let mouseButtonsToRelease: [String]

        public var isEmpty: Bool {
            keysToRelease.isEmpty && modifiersToRelease.isEmpty && mouseButtonsToRelease.isEmpty
        }
    }

    /// Consumes and clears all held state, returning the exact inputs that must be released.
    public func drainReleasePlan() -> ReleasePlan {
        let plan = ReleasePlan(
            keysToRelease: heldKeys.sorted(),
            modifiersToRelease: heldModifiers.sorted(),
            mouseButtonsToRelease: heldMouseButtons.sorted()
        )
        heldKeys.removeAll()
        heldModifiers.removeAll()
        heldMouseButtons.removeAll()
        return plan
    }

    public func hasHeldInputs() -> Bool {
        !heldKeys.isEmpty || !heldModifiers.isEmpty || !heldMouseButtons.isEmpty
    }
}

public enum ConfirmationReplyIntent: Sendable, Equatable {
    case approve
    case deny
    case ambiguous
    case newInstruction
}

private enum ReplyText {
    private static let trimSet = CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines)
    private static let whitespace: NSRegularExpression = IntentRegex.compile(#"\s+"#)

    static func normalized(_ raw: String) -> String {
        var folded = raw.utf8.count == raw.utf16.count
            ? raw.lowercased()
            : raw.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
                .replacingOccurrences(of: "’", with: "'")
        if folded.utf8.contains(UInt8(ascii: "-")) {
            folded = folded.replacingOccurrences(of: "-", with: " ")
        }
        return trimAndCollapseWhitespace(folded)
    }

    static func trimAndCollapseWhitespace(_ raw: String) -> String {
        let text = raw.trimmingCharacters(in: trimSet)
        return whitespace.stringByReplacingMatches(
            in: text, options: [], range: NSRange(location: 0, length: text.utf16.count), withTemplate: " "
        )
    }
}

/// Zero-token, sub-millisecond bilingual (English + Spanish + colloquial) confirmation classifier.
/// Understands natural approval and denial phrases ("yes", "go ahead", "do it", "sounds good",
/// "sure thing", "send it", "dale hazlo", "si", "hagale de una", "envialo", "not yet", "mejor no",
/// "wait a second") without spending tokens or adding model latency.
/// Safety rules:
/// 1. Negation, hesitation, or redirect ("not yet", "wait", "instead") ALWAYS blocks approval.
/// 2. Any unknown task word ("yes open Spotify") returns `.newInstruction` instead of falsely approving.
public enum ConfirmationIntentClassifier {
    private static let accentedVowel: NSRegularExpression = IntentRegex.compile("[áéíóúüÁÉÍÓÚÜ]")

    private static let benignNoIdioms: [(phrase: String, regex: NSRegularExpression)] = [
        "no hay problema", "no pasa nada", "no te preocupes",
        "no problem", "not a problem", "no worries", "no issue", "no sweat"
    ].map { ($0, phrasePattern([$0])) }

    private static let ambiguousPhrases: NSRegularExpression = phrasePattern([
        // English
        "not sure", "i am not sure", "im not sure", "i'm not sure",
        "i don't know", "i dont know", "don't know", "dont know", "idk",
        "maybe", "perhaps", "i guess", "guess so", "might be", "depends",
        "not really sure", "hard to say", "let me think", "what do you think",
        // Spanish
        "no se", "ni idea", "no estoy seguro", "no estoy segura",
        "quizas", "quiza", "tal vez", "talvez", "puede ser", "a lo mejor",
        "depende", "a ver", "supongo", "mas o menos", "de pronto", "quien sabe"
    ])

    private static let ambiguousTokens: Set<String> = [
        "maybe", "perhaps", "depends", "idk", "hmm", "hm", "uh", "um", "umm", "eh", "ehh", "mmm", "huh", "what",
        "quizas", "quiza", "depende", "supongo", "que", "como", "em"
    ]

    private static let denyPhrases: NSRegularExpression = phrasePattern([
        // English
        "hold on", "hold up", "hang on", "wait a second", "wait a sec", "wait a moment",
        "never mind", "nevermind", "do not", "dont", "don't", "not yet", "not now",
        "better not", "rather not", "actually no", "no thanks", "no thank you",
        "stop it", "forget it", "forget that", "scratch that", "leave it", "skip it",
        "cancel that", "cancel it", "abort it", "back off", "call it off", "dont do it",
        "don't do it", "dont send", "don't send", "dont delete", "don't delete",
        // Spanish
        "mejor no", "ni se te ocurra", "no gracias", "no confirmo", "no permitir", "no permitas",
        "no lo hagas", "no hagas eso", "no envies", "no mandes", "no borres", "no elimines",
        "no compres", "no pagues", "no quiero", "todavia no", "aun no", "ahora no",
        "un segundo", "un momento", "dejalo asi", "dejemolo asi", "salta eso", "olvidalo"
    ])

    private static let denyTokens: Set<String> = [
        // English
        "no", "not", "nope", "nah", "nada", "never", "negative", "dont", "don't",
        "cancel", "canceled", "cancelled", "abort", "deny", "decline", "reject", "refuse",
        "stop", "wait", "pause", "hold", "hang", "scratch", "forget", "skip",
        // Spanish
        "nunca", "jamas", "negativo", "cancelar", "cancela", "cancelado", "cancelalo",
        "abortar", "aborta", "denegar", "deniega", "rechazar", "rechaza",
        "para", "parar", "detente", "detener", "frena",
        "espera", "esperate", "aguanta", "quieta", "quieto",
        "olvida", "olvidalo", "deja", "dejalo", "todavia", "aun"
    ]

    private static let redirectTokens: Set<String> = [
        "instead", "rather", "actually", "vez", "cambio", "diferente", "different", "other", "otra", "otro"
    ]

    private static let approvePhrases: [String] = [
        // English
        "go ahead", "go for it", "go on", "keep going", "carry on", "move forward",
        "do it", "just do it", "do that", "make it happen", "let's do it", "lets do it",
        "let's go", "lets go", "send it", "ship it", "run it", "execute it", "click it",
        "press it", "tap it", "push it", "submit it", "post it", "delete it", "remove it",
        "trash it", "buy it", "pay it", "pay for it", "save it", "close it", "allow it",
        "grant it", "accept it", "confirm it", "approve it", "hit it", "fire away",
        "full send", "pull the trigger", "all right", "all good", "sounds good", "looks good",
        "good to go", "you're good", "youre good", "you are good", "that's fine", "thats fine",
        "it's fine", "its fine", "fine by me", "works for me", "sure thing", "for sure",
        "of course", "yes please", "please do", "uh huh", "mmm hmm", "mhm", "copy that",
        "confirm action", "confirm the action", "i approve", "i confirm", "i allow", "i accept", "i agree",
        // Spanish + LatAm colloquial
        "de una", "con toda", "sin miedo", "por supuesto", "esta bien", "de acuerdo",
        "todo bien", "confirmo la accion", "confirmar la accion", "si confirmo",
        "dale hazlo", "si dale", "dale ya", "hazlo ya", "hazlo pues", "si hazlo",
        "claro que si", "obvio que si", "hacele pues", "hagale pues", "hagale de una",
        "dale de una", "metele", "si porfa", "si por favor", "vamos con eso"
    ]

    private static let approvalPattern: NSRegularExpression = phrasePattern(approvePhrases)
    // Overlapping approvals ("do it", "let's do it") can account for different unknown words.
    private static let approvals: [(tokens: Set<String>, regex: NSRegularExpression)] = approvePhrases.map {
        (Set($0.split(separator: " ").map(String.init)), phrasePattern([$0]))
    }

    private static let approveTokens: Set<String> = [
        // English
        "yes", "yeah", "yep", "yup", "yea", "ya", "sure", "certainly", "definitely",
        "absolutely", "totally", "indeed", "positively", "affirmative", "roger",
        "confirm", "confirmed", "approve", "approved", "allow", "allowed", "grant",
        "accept", "accepted", "agree", "proceed", "continue", "go", "ahead", "forward",
        "alright", "aight", "fine", "good", "great", "perfect", "cool", "bet", "copy",
        "ok", "okay", "okey", "oki", "k", "mhm",
        "fire", "send", "ship", "delete", "remove", "trash", "click", "press", "tap",
        "push", "hit", "run", "execute", "submit", "post", "buy", "pay", "save", "close",
        // Spanish + LatAm colloquial
        "si", "dale", "hazlo", "hacelo", "hacele", "hagale", "va", "vamos", "venga",
        "claro", "obvio", "seguro", "listo", "hecho", "adelante", "sigue", "continua",
        "procede", "proceder", "confirmo", "confirmar", "confirma", "confirmado",
        "acepto", "aceptar", "acepta", "autorizo", "autorizar", "autoriza",
        "permitir", "permito", "permite", "apruebo", "aprobar", "aprueba",
        "efectivamente", "correcto", "exacto", "perfecto", "genial", "bien", "bueno",
        "vale", "aja", "sip", "simon", "jalo",
        "ejecuta", "ejecutalo", "envia", "envialo", "enviala", "manda", "mandalo",
        "publica", "publicalo", "borra", "borralo", "elimina", "eliminalo",
        "hunde", "hundelo", "presiona", "presionalo", "pica", "picalo",
        "aprieta", "aprietalo", "clica", "clicalo", "toca", "tocalo",
        "paga", "pagalo", "compra", "compralo", "guarda", "guardalo",
        "cierra", "cierralo", "sube", "subelo", "metele"
    ]

    private static let neutralFillers: Set<String> = [
        // English
        "i", "i'm", "im", "you", "you're", "youre", "we", "let's", "lets", "it", "it's", "its",
        "that", "that's", "thats", "this", "the", "a", "an", "my", "your", "me",
        "in", "on", "to", "for", "of", "by", "with", "and", "or", "is", "are", "be",
        "do", "make", "happen", "thing", "sounds", "looks", "works", "away", "full", "all", "course",
        "now", "already", "just", "right", "please", "pls", "man", "dude", "bro",
        "hey", "um", "action", "button", "message", "email", "mail", "file", "item",
        // Spanish
        "el", "la", "los", "las", "lo", "un", "una", "eso", "esa", "esto", "esta",
        "en", "al", "del", "para", "sobre", "a", "y", "e", "o", "que", "de", "con",
        "accion", "boton", "mensaje", "correo", "archivo",
        "por", "favor", "porfa", "pues", "entonces", "ahi", "aqui", "ahora",
        "vez", "todo", "toda", "mi", "tu", "parcero", "amigo", "oye", "ey", "eh", "em"
    ]

    public static func classify(
        _ rawText: String,
        pending: PendingConfirmation? = nil
    ) -> ConfirmationReplyIntent {
        var text = ReplyText.normalized(rawText)

        guard !text.isEmpty else { return .newInstruction }

        // Handle benign "no problem" idioms before checking standalone negation tokens.
        var hadBenignNoIdiom = false
        for (idiom, regex) in benignNoIdioms where containsPhrase(text, regex) {
            hadBenignNoIdiom = true
            text = ReplyText.trimAndCollapseWhitespace(text.replacingOccurrences(of: idiom, with: " "))
        }
        if hadBenignNoIdiom && text.isEmpty {
            return .approve
        }

        let tokens = text
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" })
            .map(String.init)
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return hadBenignNoIdiom ? .approve : .newInstruction }

        // 1. Ambiguity check first for phrases containing "no"/"not" that express uncertainty ("not sure", "no sé", "maybe", "quizás")
        // so Cloudglide asks for clarification without executing or silently discarding.
        if tokens.count <= 6 {
            if containsPhrase(text, ambiguousPhrases) {
                return .ambiguous
            }
            if tokens.contains(where: { ambiguousTokens.contains($0) }),
               !tokens.contains(where: { denyTokens.contains($0) }),
               !tokens.contains(where: { approveTokens.contains($0) }),
               !containsPhrase(text, approvalPattern) {
                return .ambiguous
            }
        }

        // 2. Safety first: explicit denial, negation, or hesitation ALWAYS wins over approval.
        if tokens.contains(where: { denyTokens.contains($0) }) || containsPhrase(text, denyPhrases) {
            return .deny
        }

        // Redirect words ("instead", "rather", "en vez") indicate a different request, never blind approval.
        if tokens.contains(where: { redirectTokens.contains($0) }) {
            return .newInstruction
        }

        // 3. A compact approval must account for every unknown word in a single matched phrase.
        if tokens.count <= 9 {
            let unknown = unknownTaskTokens(in: tokens, pending: pending)
            if unknown.isEmpty && tokens.contains(where: { approveTokens.contains($0) }) {
                return .approve
            }
            if containsPhrase(text, approvalPattern) {
                if unknown.isEmpty { return .approve }
                for (words, regex) in approvals where unknown.allSatisfy(words.contains) && containsPhrase(text, regex) {
                    return .approve
                }
            }
        }

        // Short filler-only utterances (e.g. "pues", "well", "eso") without any clear task or decision -> ambiguous.
        if tokens.count <= 3 && tokens.allSatisfy({ neutralFillers.contains($0) || ambiguousTokens.contains($0) }) {
            return .ambiguous
        }

        return .newInstruction
    }

    /// Lightweight language detector for selecting Spanish vs English confirmation prompts.
    public static func looksSpanish(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return Locale.preferredLanguages.first?.lowercased().hasPrefix("es") == true
        }
        if trimmed.contains("¿") || trimmed.contains("¡") || trimmed.contains("ñ") || trimmed.contains("Ñ")
            || IntentRegex.matches(accentedVowel, in: trimmed) {
            return true
        }
        let lower = " " + trimmed.lowercased() + " "
        let spanishMarkers = [
            " por favor ", " dale ", " hazlo ", " abre ", " cierra ", " escribe ", " dibuja ",
            " envia ", " borra ", " elimina ", " busca ", " sube ", " quita ", " quiero ",
            " puedes ", " dime ", " donde ", " esta ", " este ", " esto ", " para ", " con ",
            " que ", " como ", " una ", " unos ", " pero ", " mejor ", " tambien ", " quizas ",
            " tal vez ", " no se ", " si "
        ]
        var esHits = 0
        for marker in spanishMarkers where lower.contains(marker) { esHits += 1 }
        let englishMarkers = [
            " please ", " open ", " close ", " click ", " type ", " draw ", " send ", " delete ",
            " search ", " upload ", " remove ", " want ", " can you ", " tell me ", " where ",
            " the ", " this ", " that ", " with ", " what ", " how ", " yes ", " maybe "
        ]
        var enHits = 0
        for marker in englishMarkers where lower.contains(marker) { enHits += 1 }
        if esHits != enHits { return esHits > enHits }
        return Locale.preferredLanguages.first?.lowercased().hasPrefix("es") == true
    }

    /// Localized, natural confirmation voice prompt (never forces exact magic words).
    public static func confirmationPromptHint(spanish: Bool, needsClarification: Bool = false) -> String {
        if needsClarification {
            return spanish ? "No quedó claro. ¿Continuar? Sí o no" : "Not clear. Continue? Yes or no"
        }
        return spanish ? "¿Continuar? Sí o no" : "Continue? Yes or no"
    }

    private static func unknownTaskTokens(in tokens: [String], pending: PendingConfirmation?) -> [String] {
        let context: String? = pending.map {
            "\($0.action.reason) \($0.riskReason) \($0.targetApp)"
                .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        }
        return tokens.filter { token in
            if approveTokens.contains(token) || neutralFillers.contains(token) { return false }
            if let context, token.count >= 3, context.contains(token) { return false }
            return true
        }
    }

    private static func phrasePattern(_ phrases: [String]) -> NSRegularExpression {
        let alternatives = phrases.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
        return IntentRegex.compile(#"(?:^|\b)(?:\#(alternatives))(?:$|\b)"#)
    }

    private static func containsPhrase(_ text: String, _ regex: NSRegularExpression) -> Bool {
        IntentRegex.matches(regex, in: text)
    }
}

/// Zero-token, sub-millisecond bilingual (English + Spanish) classifier for turning off voice listening mode
/// ("turn off", "shut down", "stop listening", "go to sleep", "mute yourself", "exit voice mode",
/// "apagate", "quita el modo de voz", "duermete", "deja de escuchar").
/// Strictly avoids false positives on external targets ("turn off the Mac", "mute YouTube",
/// "close Chrome", "stop music", "apaga la luz") and bare "mute"/"stop" so those still work as normal commands.
public enum VoiceSleepClassifier {
    private static let externalTargets: Set<String> = [
        // Devices & system
        "mac", "macbook", "computer", "laptop", "pc", "computador", "computadora", "equipo",
        "system", "sistema", "screen", "display", "monitor", "pantalla", "wifi", "bluetooth",
        "light", "lights", "luz", "luces", "tv", "tele", "alarm", "timer",
        // Media & volume
        "music", "musica", "song", "track", "cancion", "video", "movie", "sound", "sonido",
        "volume", "volumen", "speaker", "speakers", "recording", "grabacion",
        // Apps, browser & meetings
        "spotify", "youtube", "netflix", "chrome", "safari", "browser", "discord", "slack",
        "whatsapp", "zoom", "meet", "teams", "call", "meeting", "llamada",
        "window", "ventana", "tab", "tabs", "pestana", "app", "application", "aplicacion",
        "notification", "notifications", "notificaciones"
    ]

    private static let sleepPhrasesByFirstWord: [String: [[String]]] = Dictionary(grouping: [
        // English
        "turn off", "turn yourself off", "turn off voice", "turn off voice mode",
        "turn off the voice", "turn off mic", "turn off the mic", "turn off microphone",
        "turn off the microphone", "turn mic off", "turn voice off",
        "shut off", "shut down", "shut up", "power off", "power down",
        "stop listening", "quit listening", "don't listen", "dont listen", "stop hearing me",
        "pause listening", "pause voice", "pause voice mode",
        "end session", "end voice", "end voice mode", "close session", "close voice",
        "close mic", "close the mic", "close microphone", "close the microphone",
        "exit voice", "exit voice mode", "leave voice mode", "disable voice",
        "disable voice mode", "disable mic", "disable the mic", "disable microphone",
        "deactivate voice", "deactivate yourself", "mic off", "voice off",
        "go to sleep", "sleep mode", "go idle", "stand down", "standby", "stand by",
        "take a break", "dismiss yourself", "go away",
        "mute yourself", "mute mic", "mute the mic", "mute microphone", "mute the microphone",
        "mute voice", "mute cloudglide",
        "good bye", "goodbye", "bye bye", "see ya", "see you later",
        "i'm done", "im done", "we're done", "were done", "all done",
        "that's all", "thats all", "that's it", "thats it", "nothing else",
        // Spanish
        "apagate", "apagate ya", "apagate porfa", "apagate por favor",
        "apaga el microfono", "apagar el microfono", "apaga el micro", "apagar el micro",
        "apaga la voz", "apagar la voz", "apaga el modo voz", "apaga el modo de voz",
        "quita la voz", "quitar la voz", "quita el micro", "quita el microfono",
        "quita el modo voz", "quita el modo de voz", "quitar el modo voz", "quitar el modo de voz",
        "sal del modo voz", "salir del modo voz", "sal del modo de voz", "salir del modo de voz",
        "desactiva la voz", "desactivar la voz", "desactiva el micro", "desactiva el microfono",
        "desactivate", "cierra el micro", "cierra el microfono",
        "deja de escuchar", "dejar de escuchar", "para de escuchar", "parar de escuchar",
        "no escuches", "no escuches mas", "ya no escuches", "pausa la voz", "pausar la voz",
        "termina la sesion", "terminar sesion", "terminar la sesion",
        "finaliza la sesion", "finalizar sesion", "finalizar la sesion",
        "duermete", "vete a dormir", "a dormir", "modo silencio", "silenciate", "callate",
        "ya estuvo", "ya termine", "ya acabe", "eso es todo", "nada mas", "descansa",
        "hasta luego", "nos vemos"
    ].map { $0.split(separator: " ").map(String.init) }, by: { $0[0] })

    // Strictly unambiguous 1-word self-dismissal commands (intentionally excludes bare "mute" and "stop"
    // so "mute" can mute media and "stop" can cancel an action without killing the mic unexpectedly).
    private static let standaloneSleepTokens: Set<String> = [
        // English
        "deactivate", "standby", "dismiss", "sleep", "goodbye", "bye",
        // Spanish
        "apagate", "desactivate", "duermete", "silenciate", "callate",
        "descansa", "chau", "chao", "adios"
    ]

    private static let sleepVerbs: Set<String> = [
        // English
        "turn", "shut", "power", "stop", "quit", "pause", "end", "disable", "deactivate",
        "exit", "leave", "mute", "close", "dismiss", "sleep", "kill",
        // Spanish
        "apaga", "apagar", "apagate", "quita", "quitar", "desactiva", "desactivar", "desactivate",
        "cierra", "cerrar", "para", "parar", "deten", "detente", "detener", "deja", "dejar",
        "pausa", "pausar", "termina", "terminar", "finaliza", "finalizar",
        "silencia", "silenciar", "silenciate", "sal", "salir"
    ]

    private static let selfVoiceTargets: Set<String> = [
        // English
        "voice", "mic", "microphone", "listening", "listen", "hearing", "session",
        "assistant", "cloudglide", "mode", "off", "down", "yourself", "idle",
        // Spanish
        "voz", "micro", "microfono", "escucha", "escuchar", "escuchando", "sesion",
        "asistente", "modo", "silencio"
    ]

    private static let fillerTokens: Set<String> = [
        // English
        "ok", "okay", "alright", "thanks", "thank", "you", "please", "pls", "now", "right",
        "just", "for", "the", "this", "that", "my", "your", "hey", "go", "to", "me", "more", "no",
        "cloudglide", "assistant",
        // Spanish
        "ya", "ahora", "por", "favor", "porfa", "el", "la", "los", "las", "de", "del",
        "al", "tu", "mi", "te", "se", "oye", "ey", "eh", "bueno", "pues",
        "vale", "listo", "gracias", "mas", "basta", "hoy"
    ]

    public static func shouldStopVoiceSession(_ rawText: String) -> Bool {
        let text = ReplyText.normalized(rawText)

        guard !text.isEmpty else { return false }

        let tokens = text
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" })
            .map(String.init)
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty, tokens.count <= 8 else { return false }

        // Never intercept commands aimed at an external app, device, media, or meeting.
        if tokens.contains(where: { externalTargets.contains($0) }) {
            return false
        }

        // 1. Direct phrase match (exact or wrapped in conversational fillers like "okay thanks, turn off now").
        for index in tokens.indices {
            guard let phrases = sleepPhrasesByFirstWord[tokens[index]] else { continue }
            for phrase in phrases where tokens.count <= phrase.count + 4 && tokens[index...].starts(with: phrase) {
                if tokens.allSatisfy({ phrase.contains($0) || fillerTokens.contains($0) }) { return true }
            }
        }

        // 2. Unambiguous single-concept self-dismissal ("apagate ya", "okay goodbye", "sleep now").
        let nonFillers = tokens.filter { !fillerTokens.contains($0) }
        if nonFillers.count == 1, let only = nonFillers.first, standaloneSleepTokens.contains(only) {
            return true
        }

        // 3. Combinatorial sleep verb + self/voice target ("turn off the mic please", "quita el modo de voz ya").
        let hasVerb = tokens.contains(where: { sleepVerbs.contains($0) })
        let hasSelfTarget = tokens.contains(where: { selfVoiceTargets.contains($0) })
        if hasVerb && hasSelfTarget {
            let unknown = tokens.filter { !sleepVerbs.contains($0) && !selfVoiceTargets.contains($0) && !fillerTokens.contains($0) }
            if unknown.isEmpty { return true }
        }

        return false
    }
}
