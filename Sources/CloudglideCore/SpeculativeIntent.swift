import Foundation

/// What a partial transcript most likely asks for. Only targets whose preparation can be hidden
/// or undone are modeled; anything else is left to the normal model turn.
public enum SpeculativeTarget: Hashable, Sendable {
    case application(name: String)
    case website(name: String, host: String)
    case webSearch

    public var key: String {
        switch self {
        case .application(let name): return "app:" + DesktopRequest.fold(name)
        case .website(_, let host): return "web:" + host
        case .webSearch: return "web:www.google.com"
        }
    }

    public var host: String? {
        switch self {
        case .application: return nil
        case .website(_, let host): return host
        case .webSearch: return "www.google.com"
        }
    }
}

public enum SpeculativeVerb: String, Sendable {
    case open
    case upload
    case search
    case play
    case compose
}

public struct SpeculativePrediction: Equatable, Sendable {
    public let target: SpeculativeTarget
    public let verb: SpeculativeVerb?
    /// Confidence for this transcript alone, before stability across partials is considered.
    public let confidence: Double
    /// True when the target sits at the end of the transcript and could still grow
    /// ("YouTube" becoming "YouTube Studio", "Google" becoming "Google Drive").
    public let targetMayGrow: Bool
}

/// Lexical, allocation-light intent guesser for partial transcripts. It never executes anything:
/// its output only feeds `SpeculationController`, which limits itself to hidden preparation.
public struct SpeculativeIntentPredictor: Sendable {
    public struct Site: Sendable {
        public let aliases: [[String]]
        public let name: String
        public let host: String
        public init(name: String, host: String, aliases: [String]) {
            self.name = name
            self.host = host
            self.aliases = aliases.map { DesktopRequest.tokens($0) }
        }
    }

    public struct App: Sendable {
        public let aliases: [[String]]
        public let name: String
        public init(name: String, aliases: [String]) {
            self.name = name
            self.aliases = (aliases + [name]).map { DesktopRequest.tokens($0) }
        }
    }

    public static let defaultSites: [Site] = [
        Site(name: "YouTube Studio", host: "studio.youtube.com", aliases: ["youtube studio", "yutub studio", "you tube studio", "estudio de youtube"]),
        Site(name: "YouTube Music", host: "music.youtube.com", aliases: ["youtube music", "yutub music"]),
        Site(name: "YouTube", host: "www.youtube.com", aliases: ["youtube", "yutub", "you tube", "yutube"]),
        Site(name: "Gmail", host: "mail.google.com", aliases: ["gmail", "g mail", "correo de google"]),
        Site(name: "Google Drive", host: "drive.google.com", aliases: ["google drive", "drive de google"]),
        Site(name: "Google Docs", host: "docs.google.com", aliases: ["google docs", "documentos de google"]),
        Site(name: "Google Calendar", host: "calendar.google.com", aliases: ["google calendar", "calendario de google"]),
        Site(name: "GitHub", host: "github.com", aliases: ["github", "git hub", "git hab", "github com"]),
        Site(name: "WhatsApp Web", host: "web.whatsapp.com", aliases: ["whatsapp web"]),
        Site(name: "Netflix", host: "www.netflix.com", aliases: ["netflix"]),
        Site(name: "Instagram", host: "www.instagram.com", aliases: ["instagram"]),
        Site(name: "LinkedIn", host: "www.linkedin.com", aliases: ["linkedin", "linked in"]),
        Site(name: "Linear", host: "linear.app", aliases: ["linear", "linear app"]),
        Site(name: "Notion", host: "www.notion.so", aliases: ["notion", "notion app", "nocion"]),
        Site(name: "Google", host: "www.google.com", aliases: ["google"])
    ]

    public static let defaultApps: [App] = [
        App(name: "Calculator", aliases: ["calculadora"]),
        App(name: "Chess", aliases: ["ajedrez"]),
        App(name: "Notes", aliases: ["notas"]),
        App(name: "Safari", aliases: []),
        App(name: "Spotify", aliases: ["espotify", "spotifai", "espotifai"]),
        App(name: "Finder", aliases: ["archivos", "explorador de archivos"]),
        App(name: "Mail", aliases: ["correo", "apple mail"]),
        App(name: "Calendar", aliases: ["calendario", "apple calendar", "ical"]),
        App(name: "Messages", aliases: ["mensajes", "imessage", "i message", "apple messages"]),
        App(name: "TextEdit", aliases: ["text edit", "editor de texto"]),
        App(name: "Preview", aliases: ["vista previa"]),
        App(name: "System Settings", aliases: ["ajustes", "ajustes del sistema", "configuracion", "settings"]),
        App(name: "Photos", aliases: ["fotos"]),
        App(name: "Maps", aliases: ["mapas"]),
        App(name: "Slack", aliases: []),
        App(name: "Discord", aliases: []),
        App(name: "Zoom", aliases: []),
        App(name: "Xcode", aliases: ["x code"]),
        App(name: "Google Chrome", aliases: ["chrome"]),
        App(name: "Ghostty", aliases: ["ghosty", "ghost ti", "ghost tee", "gosty", "gostty"]),
        App(name: "Terminal", aliases: ["consola", "linea de comandos", "command line", "apple terminal"]),
        App(name: "iTerm", aliases: ["iterm2", "iterm 2", "i term"]),
        App(name: "Cursor", aliases: []),
        App(name: "Visual Studio Code", aliases: ["vs code", "vscode", "v s code"]),
        App(name: "Antigravity", aliases: ["anti gravity", "antigravedad", "anti gravedad", "agy"]),
        App(name: "Arc", aliases: ["arc browser"]),
        App(name: "Codex", aliases: ["openai codex", "codex app", "code x"]),
        App(name: "ChatGPT", aliases: ["chat gpt", "chat g p t", "chatgpt desktop", "chatgpt app"]),
        App(name: "Claude", aliases: ["claude desktop", "claude app", "claud"]),
        App(name: "Figma", aliases: ["figma desktop", "figma app"]),
        App(name: "WhatsApp", aliases: ["whats app", "wasap"])
    ]

    private static let verbs: [String: SpeculativeVerb] = [
        "abre": .open, "abreme": .open, "abrir": .open, "abrirme": .open, "abrame": .open, "abra": .open, "abras": .open,
        "lanza": .open, "inicia": .open, "entra": .open, "ve": .open, "vete": .open, "llevame": .open, "muestrame": .open,
        "open": .open, "launch": .open, "start": .open, "go": .open,
        "sube": .upload, "subir": .upload, "subeme": .upload, "subelo": .upload, "subela": .upload, "publica": .upload,
        "publicar": .upload, "upload": .upload, "publish": .upload, "post": .upload,
        "busca": .search, "buscame": .search, "buscar": .search, "busques": .search, "googlea": .search,
        "search": .search, "find": .search, "look": .search,
        "pon": .play, "ponme": .play, "reproduce": .play, "play": .play,
        "escribe": .compose, "redacta": .compose, "manda": .compose, "envia": .compose, "responde": .compose,
        "write": .compose, "send": .compose, "compose": .compose, "reply": .compose
    ]

    private static let greetingLead: Set<String> = [
        "hey", "ey", "oye", "eh", "hola", "cloudglide", "porfa", "please", "ok", "okay", "bueno", "vale", "mira"
    ]
    private static let questionLead: Set<String> = [
        "que", "como", "cual", "cuales", "cuanto", "cuantos", "cuanta", "cuantas", "quien", "quienes", "donde", "por",
        "esta", "estan", "estaba", "hay", "tiene", "tienes", "tengo", "sabes", "sabe",
        "dime", "decirme", "explica", "explicame", "describe", "describeme", "funciona", "sirve",
        "what", "whats", "how", "hows", "which", "why", "whys", "who", "whos", "where", "wheres",
        "is", "are", "was", "were", "am", "does", "do", "did", "has", "have",
        "should", "shall", "can", "could", "would", "will", "tell", "explain", "wonder"
    ]
    private static let statusCheckLead: Set<String> = [
        "check", "verify", "confirm", "inspect", "see",
        "comprueba", "comprobar", "verifica", "verificar", "revisa", "revisar",
        "checa", "checar", "chequea", "chequear", "ver", "fijate"
    ]
    private static let statusCheckPredicates: Set<String> = [
        "if", "whether", "si", "is", "are", "was", "were", "esta", "estan", "estaba", "hay",
        "open", "opened", "abierto", "abierta", "abiertos", "abiertas",
        "closed", "cerrado", "cerrada", "running", "corriendo",
        "status", "estado", "installed", "instalado", "instalada",
        "loading", "cargando", "working", "funciona", "what", "whats", "que"
    ]
    private static let adjectivalOpenPredecessors: Set<String> = [
        "is", "are", "was", "were", "be", "been", "still", "already", "not", "esta", "estan", "estaba"
    ]
    private static let deferredLead: Set<String> = [
        "no", "nunca", "jamas", "si", "cuando", "luego", "despues", "dont", "don", "never", "if", "whether", "when", "later", "after", "before"
    ]
    private static let correctionMarkers = Dictionary(grouping: [
        ["no", "mejor"], ["mejor"], ["espera"], ["perdon"], ["en", "realidad"], ["actually"], ["instead"], ["wait"], ["sorry"], ["no", "no"]
    ], by: { $0[0] })
    private static let abandonMarkers = Dictionary(grouping: [
        ["never", "mind"], ["nevermind"], ["olvidalo"], ["olvida", "eso"], ["dejalo"], ["cancela"], ["cancel"], ["forget", "it"]
    ], by: { $0[0] })
    private static let phraseStops: Set<String> = [
        "y", "and", "then", "luego", "para", "to", "en", "in", "with", "con", "que", "that", "por", "on", "a", "al"
    ]
    private static let articles: Set<String> = [
        "el", "la", "los", "las", "un", "una", "the", "mi", "my", "app", "aplicacion", "programa", "de"
    ]

    public let sites: [Site]
    public let apps: [App]

    private struct IndexedAlias<Target: Sendable>: Sendable {
        let target: Target
        let tokens: [String]
        let hasLongerOtherTarget: Bool
    }

    private typealias IndexedSiteAlias = IndexedAlias<Site>
    private typealias IndexedAppAlias = IndexedAlias<App>
    private let siteAliases: [String: [IndexedSiteAlias]]
    private let appAliases: [String: [IndexedAppAlias]]

    public init(sites: [Site] = SpeculativeIntentPredictor.defaultSites, apps: [App] = SpeculativeIntentPredictor.defaultApps) {
        self.sites = sites
        self.apps = apps
        siteAliases = Self.indexAliases(sites, aliases: \.aliases, identity: \.host)
        appAliases = Self.indexAliases(apps, aliases: \.aliases, identity: \.name)
    }

    private static func indexAliases<Target: Sendable>(
        _ targets: [Target], aliases: (Target) -> [[String]], identity: (Target) -> String
    ) -> [String: [IndexedAlias<Target>]] {
        var groups: [String: [(target: Target, tokens: [String])]] = [:]
        for target in targets {
            for alias in aliases(target) {
                guard let first = alias.first else { continue }
                groups[first, default: []].append((target, alias))
            }
        }
        return groups.mapValues { group in
            group.map { entry in
                // A longer spelling for the same target would prepare exactly the same lookup.
                let grows = group.contains { other in
                    other.tokens.count > entry.tokens.count &&
                        identity(other.target) != identity(entry.target) &&
                        other.tokens.starts(with: entry.tokens)
                }
                return IndexedAlias(target: entry.target, tokens: entry.tokens, hasLongerOtherTarget: grows)
            }
        }
    }

    public func predict(_ transcript: String) -> SpeculativePrediction? {
        guard transcript.utf8.count <= 280 || transcript.count <= 280 else { return nil }
        let tokens = DesktopRequest.tokens(transcript)
        guard !tokens.isEmpty else { return nil }
        if Self.containsAbandonMarker(in: tokens) { return nil }
        let clauseRange = Self.lastClauseRange(in: tokens)
        let range = Self.dropLeadRange(in: tokens, range: clauseRange)
        guard range.lowerBound < range.upperBound else { return nil }
        let first = tokens[range.lowerBound]
        if Self.deferredLead.contains(first) || Self.questionLead.contains(first) { return nil }
        if Self.statusCheckLead.contains(first), Self.isStatusCheckClause(tokens, range: range) { return nil }

        let verbIndex = Self.firstVerbIndex(in: tokens, range: range)
        if let verbIndex,
           tokens[verbIndex] == "open",
           verbIndex > range.lowerBound,
           Self.adjectivalOpenPredecessors.contains(tokens[verbIndex - 1]) {
            return nil
        }
        let verb = verbIndex.map { Self.verbs[tokens[$0]]! }
        if verb == nil {
            if Self.hasQuestionMark(transcript) || Self.containsStatusPredicate(in: tokens, range: range) {
                return nil
            }
        }
        let positions = (verbIndex.map { $0 + 1 } ?? range.lowerBound)..<range.upperBound

        if let (alias, start) = match(siteAliases, in: tokens, at: positions) {
            // Preserve site priority for distinct targets, but let a longer open
            // target at the same position win ("Google Chrome" over "Google").
            if verb == .open,
               let (app, _) = match(appAliases, in: tokens, at: start..<(start + 1)),
               app.tokens.count > alias.tokens.count {
                return make(.application(name: app.target.name), verb: verb, endsAt: start + app.tokens.count,
                            count: range.upperBound, grows: app.hasLongerOtherTarget)
            }
            let site = alias.target
            let target: SpeculativeTarget = site.host == "www.google.com" && verb == .search
                ? .webSearch : .website(name: site.name, host: site.host)
            return make(target, verb: verb, endsAt: start + alias.tokens.count, count: range.upperBound, grows: alias.hasLongerOtherTarget)
        }
        if verb == .search {
            return SpeculativePrediction(target: .webSearch, verb: verb, confidence: 0.5, targetMayGrow: false)
        }
        if let (app, start) = match(appAliases, in: tokens, at: positions) {
            return make(.application(name: app.target.name), verb: verb, endsAt: start + app.tokens.count,
                        count: range.upperBound, grows: app.hasLongerOtherTarget)
        }
        guard let verbIndex, verb == .open else { return nil }
        var phrase: [String] = []
        phrase.reserveCapacity(3)
        for index in (verbIndex + 1)..<range.upperBound {
            let token = tokens[index]
            if Self.phraseStops.contains(token) && !phrase.isEmpty { break }
            if phrase.isEmpty && (Self.articles.contains(token) || Self.phraseStops.contains(token)) { continue }
            phrase.append(token)
            if phrase.count == 3 { break }
        }
        guard !phrase.isEmpty else { return nil }
        let grows = verbIndex + 1 + phrase.count >= range.upperBound
        return make(.application(name: phrase.joined(separator: " ")), verb: verb, endsAt: range.upperBound, count: range.upperBound, grows: grows, base: 0.5)
    }

    @inline(__always)
    private static func firstVerbIndex(in tokens: [String], range: Range<Int>) -> Int? {
        for index in range where verbs[tokens[index]] != nil {
            return index
        }
        return nil
    }

    @inline(__always)
    private static func hasQuestionMark(_ text: String) -> Bool {
        var prev: UInt8 = 0
        for byte in text.utf8 {
            if byte == UInt8(ascii: "?") { return true }
            if prev == 0xC2 && byte == 0xBF { return true } // '¿'
            prev = byte
        }
        return false
    }

    @inline(__always)
    private static func containsStatusPredicate(in tokens: [String], range: Range<Int>) -> Bool {
        for index in range where statusCheckPredicates.contains(tokens[index]) {
            return true
        }
        return false
    }

    @inline(__always)
    private static func isStatusCheckClause(_ tokens: [String], range: Range<Int>) -> Bool {
        let next = range.lowerBound + 1
        guard next < range.upperBound else { return true }
        let after = tokens[next]
        if questionLead.contains(after) || deferredLead.contains(after) || statusCheckPredicates.contains(after) {
            return true
        }
        for index in next..<range.upperBound where statusCheckPredicates.contains(tokens[index]) {
            return true
        }
        return false
    }

    private func make(_ target: SpeculativeTarget, verb: SpeculativeVerb?, endsAt: Int, count: Int, grows: Bool, base: Double = 0.62) -> SpeculativePrediction {
        var confidence = verb == nil ? 0.35 : base
        let mayGrow = grows && endsAt >= count
        if mayGrow { confidence *= 0.65 }
        return SpeculativePrediction(target: target, verb: verb, confidence: confidence, targetMayGrow: mayGrow)
    }

    // Scanning left-to-right and replacing only on a longer match keeps the earliest tie.
    private func match<Target: Sendable>(
        _ aliases: [String: [IndexedAlias<Target>]], in tokens: [String], at positions: Range<Int>
    ) -> (IndexedAlias<Target>, Int)? {
        var best: IndexedAlias<Target>?
        var bestStart = 0
        for index in positions {
            guard let candidates = aliases[tokens[index]] else { continue }
            for candidate in candidates {
                if let best, candidate.tokens.count <= best.tokens.count { continue }
                guard Self.matches(candidate.tokens, in: tokens, at: index) else { continue }
                best = candidate
                bestStart = index
            }
        }
        guard let best else { return nil }
        return (best, bestStart)
    }

    private static func matches(_ alias: [String], in tokens: [String], at index: Int) -> Bool {
        guard !alias.isEmpty, index >= 0, alias.count <= tokens.count - index else { return false }
        for offset in alias.indices {
            if alias[offset] != tokens[index + offset] { return false }
        }
        return true
    }

    private static func containsAbandonMarker(in tokens: [String]) -> Bool {
        for index in tokens.indices {
            guard let markers = abandonMarkers[tokens[index]] else { continue }
            for marker in markers where matches(marker, in: tokens, at: index) {
                return true
            }
        }
        return false
    }

    /// The slice after the last self-correction ("abre YouTube, no, mejor Spotify"), ignoring
    /// a trailing marker such as "instead" that leaves nothing after it.
    private static func lastClauseRange(in tokens: [String]) -> Range<Int> {
        var previous = 0..<0
        var start = 0
        var index = 0
        while index < tokens.count {
            var length = 0
            if let markers = correctionMarkers[tokens[index]] {
                for marker in markers where marker.count > length && matches(marker, in: tokens, at: index) {
                    length = marker.count
                }
            }
            if length == 0 {
                index += 1
            } else {
                if start < index { previous = start..<index }
                index += length
                start = index
            }
        }
        if start == 0 { return 0..<tokens.count }
        return start < tokens.count ? start..<tokens.count : previous
    }

    private static func dropLeadRange(in tokens: [String], range: Range<Int>) -> Range<Int> {
        var index = range.lowerBound
        let end = range.upperBound
        while index < end {
            let word = tokens[index]
            if verbs[word] != nil { break }
            if greetingLead.contains(word) {
                index += 1
                continue
            }
            if word == "por", index + 1 < end, tokens[index + 1] == "favor" {
                index += 2
                continue
            }
            if word == "puedes" || word == "podrias" || word == "podes" {
                index += 1
                if index < end && tokens[index] == "me" { index += 1 }
                continue
            }
            if word == "quiero" || word == "quisiera" || word == "necesito" {
                index += 1
                if index < end && tokens[index] == "que" { index += 1 }
                if index < end && tokens[index] == "me" { index += 1 }
                continue
            }
            if word == "me", index + 1 < end {
                let next = tokens[index + 1]
                if verbs[next] != nil || next == "puedes" || next == "podrias" || next == "podes" {
                    index += 1
                    continue
                }
            }
            if (word == "can" || word == "could" || word == "would"),
               index + 1 < end, tokens[index + 1] == "you" {
                index += 2
                if index < end && tokens[index] == "please" { index += 1 }
                continue
            }
            if word == "i", index + 1 < end, (tokens[index + 1] == "want" || tokens[index + 1] == "need") {
                index += 2
                if index < end && tokens[index] == "to" { index += 1 }
                continue
            }
            break
        }
        return index..<end
    }
}

// MARK: - Preparation

/// Preparation that leaves the screen, focus and running processes unchanged.
public enum PrewarmAction: Hashable, Sendable {
    case resolveApplication(String)
    case resolveHost(String)

    public var label: String {
        switch self {
        case .resolveApplication(let name): return "resolve-app:\(name)"
        case .resolveHost(let host): return "dns:\(host)"
        }
    }
}

public struct SpeculationPolicy: Sendable {
    public var threshold: Double
    public var maxActionsPerUtterance: Int

    public init(threshold: Double = 0.5, maxActionsPerUtterance: Int = 6) {
        self.threshold = threshold
        self.maxActionsPerUtterance = maxActionsPerUtterance
    }

    public func plan(for target: SpeculativeTarget, confidence: Double) -> PrewarmAction? {
        guard confidence >= threshold else { return nil }
        switch target {
        case .application(let name): return .resolveApplication(name)
        case .website, .webSearch: return target.host.map(PrewarmAction.resolveHost)
        }
    }
}

/// Side effects the controller may request. Implementations must not change anything the user
/// can see or interact with: no windows, no focus changes, no launched processes.
public protocol SpeculationEffects: Sendable {
    func resolveApplication(_ name: String) async -> Bool
    func resolveHost(_ host: String) async -> Bool
}

public enum SpeculationVerdict: Equatable, Sendable {
    /// No preparation was dispatched for this utterance.
    case idle
    /// The final transcript asks for the prepared target.
    case hit(SpeculativeTarget)
    /// Preparation was dispatched only for targets the final transcript does not ask for.
    case miss(predicted: [SpeculativeTarget], final: SpeculativeTarget?)
}

public struct SpeculationLedger: Equatable, Sendable {
    public var utterances = 0
    public var partialsObserved = 0
    public var actionsDispatched = 0
    public var hits = 0
    public var misses = 0
    public var idle = 0
    public var wastedActions = 0
    public var predictorMicros: Double = 0
    public init() {}
}

/// Turns streaming partial transcripts into bounded preparation.
/// No method awaits an effect, so the committed path keeps its latency. Utterance identifiers
/// must increase; an utterance stops accepting partials once it is finalized or cancelled, so
/// messages delivered out of order cannot start work for a closed or superseded utterance.
public actor SpeculationController {
    public struct Dispatch: Equatable, Sendable {
        public let action: PrewarmAction
        public let target: SpeculativeTarget
        public let confidence: Double
    }

    private let predictor: SpeculativeIntentPredictor
    private let policy: SpeculationPolicy
    private let effects: any SpeculationEffects

    private var utterance: UInt64 = 0
    private var highestClosed: UInt64 = 0
    private var isOpen = false
    private var lastKey: String?
    private var stable = 0
    private var dispatched: Set<PrewarmAction> = []
    private var dispatchedTargets: [String: SpeculativeTarget] = [:]
    private var actionsPerTarget: [String: Int] = [:]
    private var nextEffectID: UInt64 = 0
    private var pendingEffects: [UInt64: (key: String, task: Task<Void, Never>)] = [:]
    public private(set) var ledger = SpeculationLedger()

    public init(predictor: SpeculativeIntentPredictor = SpeculativeIntentPredictor(), policy: SpeculationPolicy = SpeculationPolicy(), effects: any SpeculationEffects) {
        self.predictor = predictor
        self.policy = policy
        self.effects = effects
    }

    /// Opens a new utterance. Identifiers at or below the current or any closed one are ignored,
    /// including one whose `finalize` or `cancel` arrived before its `beginUtterance`.
    public func beginUtterance(_ id: UInt64) {
        guard id > utterance, id > highestClosed else { return }
        closeCurrent(keeping: nil)
        utterance = id
        isOpen = true
        ledger.utterances += 1
    }

    @discardableResult
    public func observePartial(_ text: String, utterance id: UInt64) -> [Dispatch] {
        guard isOpen, id == utterance else { return [] }
        ledger.partialsObserved += 1
        let start = MonotonicClock.nowMs()
        let prediction = predictor.predict(text)
        ledger.predictorMicros += (MonotonicClock.nowMs() - start) * 1_000
        guard let prediction else {
            lastKey = nil
            stable = 0
            return []
        }
        let key = prediction.target.key
        stable = key == lastKey ? stable + 1 : 1
        lastKey = key
        let confidence = min(0.98, prediction.confidence + 0.2 * Double(min(stable - 1, 2)))
        guard let action = policy.plan(for: prediction.target, confidence: confidence),
              !dispatched.contains(action),
              dispatched.count < policy.maxActionsPerUtterance else {
            return []
        }
        dispatched.insert(action)
        dispatchedTargets[key] = prediction.target
        actionsPerTarget[key, default: 0] += 1
        ledger.actionsDispatched += 1
        run(action, key: key)
        return [Dispatch(action: action, target: prediction.target, confidence: confidence)]
    }

    /// Closes the utterance and classifies what was prepared against the final transcript.
    public func finalize(_ text: String, utterance id: UInt64) -> SpeculationVerdict {
        guard isOpen, id == utterance else {
            highestClosed = max(highestClosed, id)
            return .idle
        }
        let final = predictor.predict(text)?.target
        let finalKey = final?.key
        defer { closeCurrent(keeping: finalKey) }
        guard !dispatchedTargets.isEmpty else {
            ledger.idle += 1
            return .idle
        }
        let hitTarget = finalKey.flatMap { dispatchedTargets[$0] }
        let wrong = dispatchedTargets.filter { $0.key != finalKey }
        ledger.wastedActions += wrong.keys.reduce(0) { $0 + (actionsPerTarget[$1] ?? 0) }
        dispatchedTargets.removeAll()
        actionsPerTarget.removeAll()
        if let hitTarget {
            ledger.hits += 1
            return .hit(hitTarget)
        }
        ledger.misses += 1
        return .miss(predicted: Array(wrong.values), final: final)
    }

    /// A decode failure, an abandoned decode or a stopped session: close the utterance without a
    /// verdict and cancel its lookups that have not started. A closed utterance is left alone.
    public func cancel(utterance id: UInt64) {
        guard id == utterance, isOpen else {
            highestClosed = max(highestClosed, id)
            return
        }
        closeCurrent(keeping: nil)
    }

    /// Effects still running. Completed effects are released as soon as they finish.
    public var pendingEffectCount: Int { pendingEffects.count }

    /// Waits for effects that are still running. Benchmarks and tests only.
    public func drain() async {
        while let (_, entry) = pendingEffects.first {
            await entry.task.value
        }
    }

    private func run(_ action: PrewarmAction, key: String) {
        let effects = effects
        nextEffectID &+= 1
        let id = nextEffectID
        pendingEffects[id] = (key, Task(priority: .utility) { [weak self] in
            switch action {
            case .resolveApplication(let name): _ = await effects.resolveApplication(name)
            case .resolveHost(let host): _ = await effects.resolveHost(host)
            }
            await self?.effectFinished(id)
        })
    }

    private func effectFinished(_ id: UInt64) {
        pendingEffects[id] = nil
    }

    /// Cancels lookups for every target except `keeping`. Lookups already issued complete.
    private func closeCurrent(keeping key: String?) {
        if !dispatchedTargets.isEmpty {
            ledger.wastedActions += actionsPerTarget.values.reduce(0, +)
        }
        for (_, entry) in pendingEffects where entry.key != key {
            entry.task.cancel()
        }
        if isOpen { highestClosed = max(highestClosed, utterance) }
        isOpen = false
        lastKey = nil
        stable = 0
        dispatched.removeAll()
        dispatchedTargets.removeAll()
        actionsPerTarget.removeAll()
    }
}
