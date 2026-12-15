import Foundation

public enum MusicRequest: Equatable, Sendable {
    case search(String, play: Bool)
    case pause, resume

    private static let outerTrimSet = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: ".!?¿¡,;:"))

    private static let spotifyTokenPattern = #"\b(?:e?spoti(?:fy|fai|fi))\b"#
    private static let spotifyTargetPattern = #"(?:(?:mi|el|my|the)\s+|la\s+app\s+(?:de\s+)?)?Spotify\b"#
    private static let politeModalPrefix = #"(?:(?:me\s+)?(?:puedes|podr[ií]as|pod[eé]s)\s+|(?:quiero|quisiera|necesito|me\s+gustar[ií]a)\s+(?:que\s+(?:me\s+)?)?|(?:hazme\s+el\s+favor\s+de|te\s+importa)\s+|(?:can|could|would)\s+you\s+(?:please\s+)?|i\s+(?:want|would\s+like|need)\s+to\s+)"#

    private static let otherPlatformPattern = #"\b(?:you\s*tube|yutub|yutube|youtobe|apple\s+music|soundcloud|tidal|deezer|amazon\s+music|safari|chrome|google\s+chrome|firefox|brave|arc|navegador)\b"#

    private static let queryConnectors: Set<String> = [
        "de", "del", "por", "by", "con", "y", "e", "and", "with", "feat", "ft", "featuring", "x", "vs"
    ]

    private static let ambiguousQueries: Set<String> = [
        "eso", "esto", "aquello", "algo", "lo mismo", "lo de antes", "lo anterior",
        "otra", "otra cancion", "la siguiente", "la anterior", "esta cancion", "esa cancion",
        "la cancion", "una cancion", "la musica", "musica", "spotify",
        "la app", "app", "la aplicacion", "aplicacion",
        "mi biblioteca", "tu biblioteca", "biblioteca", "library",
        "mis me gusta", "canciones que te gustan", "liked songs",
        "configuracion", "ajustes", "settings", "inicio", "home",
        "that", "this", "it", "something", "the song", "a song", "music"
    ]

    private static let heavyDerivativeTerms: Set<String> = [
        "karaoke", "tribute", "tributo", "instrumental", "cover", "8d",
        "lullaby", "ringtone", "nightcore", "parody", "parodia"
    ]

    private static let mildDerivativeTerms: Set<String> = [
        "remix", "live", "vivo", "directo", "slowed", "sped", "reverb",
        "acoustic", "acustico", "acustica", "mashup", "demo", "edit", "unplugged"
    ]

    public static func parse(_ input: String) -> Self? {
        guard !input.isEmpty, input.count <= 240 else { return nil }
        guard !input.contains(where: { $0.isNewline || ($0.isASCII && ($0.asciiValue ?? 0) < 32) }) else {
            return nil
        }

        var text = input.trimmingCharacters(in: outerTrimSet)
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        guard !text.isEmpty else { return nil }

        func replace(_ regex: String, _ value: String = "") {
            text = text.replacingOccurrences(of: regex, with: value, options: [.caseInsensitive, .regularExpression])
        }

        // Strip spoken wake words, greetings, and polite tails.
        replace(#"^(?:(?:hey|ey|oye|eh|mira|hola|buenas|hi|hello|cloudglide|please|por\s+favor|porfa|disculpa|perdona|excuse\s+me|sorry|a\s+ver|bueno|vale|ok|okay)[,¿¡!?\s]+)+"#)
        replace(#"[,\s]+(?:por\s+favor|porfa|please)$"#)
        text = text.trimmingCharacters(in: outerTrimSet)
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        guard !text.isEmpty else { return nil }

        // Reject negated, conditional, or deferred utterances.
        if text.range(
            of: #"(?i)^(?:no|don'?t|do\s+not|never|nunca|jam[aá]s|if|when|later|after|before|si|cuando|luego|despu[eé]s|m[aá]s\s+tarde|antes)\s+"#,
            options: .regularExpression
        ) != nil {
            return nil
        }

        // Reject requests explicitly targeting another media platform or browser.
        if text.range(of: otherPlatformPattern, options: [.regularExpression, .caseInsensitive]) != nil {
            return nil
        }

        // Normalize spoken Spotify variants.
        replace(spotifyTokenPattern, "Spotify")

        // Reject multi-step follow-up instructions.
        if text.range(
            of: #"(?i)(?:,|\s+y)\s+(?:(?:luego|despu[eé]s|entonces)\s+)?(?:cierra|minimiza|sube\s+el\s+volumen|baja\s+el\s+volumen|silencia|apaga|abre\s+(?:notas|slack|correo|mail|terminal|finder|ajustes))\b"#,
            options: .regularExpression
        ) != nil {
            return nil
        }
        if text.range(of: #"(?i)(?:,|\s+y)\s+(?:luego|despu[eé]s|entonces)\s+|(?:,|\s+and)\s+(?:then|after|afterwards)\s+"#, options: .regularExpression) != nil {
            return nil
        }

        let hasApp = text.contains("Spotify")

        // A bare request to launch Spotify ("abre Spotify", "abre la app de Spotify") belongs to LocalIntent.launch.
        if text.range(
            of: #"^(?:"# + politeModalPrefix + #")?(?:abre|[aá]breme|abreme|abrir|inicia|lanza|open|launch)\s+"# + spotifyTargetPattern + #"$"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil {
            return nil
        }

        // Strip leading open-Spotify or in-Spotify clause so pause/resume/play all work uniformly.
        replace(#"^(?:"# + politeModalPrefix + #")?(?:abre|[aá]breme|abreme|abrir|inicia|lanza|open|launch)\s+"# + spotifyTargetPattern + #"(?:[,:\s]+(?:(?:y|and|para)\s+)?)"#)
        replace(#"^(?:en|on|in)\s+"# + spotifyTargetPattern + #"[,:\s]+"#)
        text = text.trimmingCharacters(in: outerTrimSet)
        guard !text.isEmpty else { return nil }

        // Check pause / resume commands (with or without polite modal prefix).
        if let playbackCommand = parsePlaybackCommand(text, hadSpotifyPrefix: hasApp) {
            return playbackCommand
        }

        // Strip trailing Spotify target (e.g. "on Spotify", "en Spotify").
        replace(#"\s+(?:en|on|in|por|de)\s+"# + spotifyTargetPattern + #"$"#)
        text = text.trimmingCharacters(in: outerTrimSet)
        guard !text.isEmpty else { return nil }

        // Match leading action verb (longest variants first so "ponme a sonar" beats "ponme").
        let verbPattern = #"^(?:"# + politeModalPrefix + #")?(?:ponme\s+a\s+sonar|pon\s+a\s+sonar|poner\s+a\s+sonar|quiero\s+escuchar|me\s+gustar[ií]a\s+escuchar|reprod[uú]ceme|reproduceme|reproduce|reproducir|reproduzcas|ponme|ponerme|poner|pongas|pon|escuchar|escucha|b[uú]scame|buscame|busca|buscar|busques|search\s+for|search|play|abre|[aá]breme|abreme|abrir)\s+"#
        guard let verb = text.range(of: verbPattern, options: [.regularExpression, .caseInsensitive]) else {
            return nil
        }

        let action = String(text[verb]).folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        let isSearchOnly = action.range(of: #"\b(?:busc|search)"#, options: .regularExpression) != nil
        let mentionsMusicNoun = text.range(
            of: #"\b(?:canci[oó]n|canciones|tema|pista|m[uú]sica|song|track)\b"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
        guard hasApp || mentionsMusicNoun else { return nil }

        text.removeSubrange(verb)

        // Strip inline "on Spotify" / "en Spotify" right after the verb.
        replace(#"^(?:en|on|in)\s+"# + spotifyTargetPattern + #"[,:\s]+"#)
        // Strip filler nouns like "the song", "a track by", "la canción", "música de".
        replace(#"^(?:a\s+sonar\s+|a\s+reproducir\s+)?(?:(?:una|la|esta|el|este|a|the|this)\s+)?(?:canci[oó]n|tema|pista|m[uú]sica|song|track)(?:\s+(?:de|llamada|titulada|by|called))?\s+"#)
        replace(#"^(?:algo\s+de)\s+"#)
        // Strip trailing Spotify again if it was followed by punctuation/spaces.
        replace(#"\s+(?:en|on|in|por|de)\s+"# + spotifyTargetPattern + #"$"#)
        replace(#"[,\s]+(?:por\s+favor|porfa|please)$"#)

        text = cleanQuery(text)
        guard !text.isEmpty, text.count <= 150 else { return nil }
        guard text != "Spotify", !text.contains("Spotify") else { return nil }
        guard !text.contains("://"),
              text.range(of: #"(?:;|&&|\|\||\||`|\$|<|>)"#, options: .regularExpression) == nil else {
            return nil
        }
        guard text.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }

        let foldedQuery = fold(text)
        guard !ambiguousQueries.contains(foldedQuery) else { return nil }

        return .search(text, play: !isSearchOnly)
    }

    public static func terms(_ text: String) -> [String] {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
    }

    public static func matches(query: String, title: String, artists: [String]) -> Bool {
        let requested = significantTokens(from: query)
        guard !requested.isEmpty else { return false }

        let candidate = buildCandidateIndex(title: title, artists: artists)
        guard !candidate.allTokens.isEmpty else { return false }

        var idx = 0
        while idx < requested.count {
            let token = requested[idx]
            if candidate.allTokens.contains(token) {
                idx += 1
                continue
            }
            // Handle STT splitting one word into two ("pro venza" -> "provenza").
            if idx + 1 < requested.count {
                let merged = token + requested[idx + 1]
                if candidate.allTokens.contains(merged) || (merged.count >= 4 && candidate.joinedAll.contains(merged)) {
                    idx += 2
                    continue
                }
            }
            // Handle STT merging words ("karolg" vs "karol g", "coldplay" vs "cold play").
            if token.count >= 4 && candidate.joinedAll.contains(token) {
                idx += 1
                continue
            }
            return false
        }
        return true
    }

    public static func matchScore(query: String, title: String, artists: [String]) -> Int {
        guard matches(query: query, title: title, artists: artists) else { return 0 }

        let requested = significantTokens(from: query)
        let candidate = buildCandidateIndex(title: title, artists: artists)
        let titleCollapsed = collapsedTokens(title)
        let queryCollapsed = collapsedTokens(query)
        let requestedSet = Set(requested)

        var score = 100

        if let (titleHint, artistHint) = splitTitleAndArtistHint(query) {
            let titleHintTokens = significantTokens(from: titleHint)
            let artistHintTokens = significantTokens(from: artistHint)

            if !titleHintTokens.isEmpty && titleHintTokens.allSatisfy({ candidate.titleTokens.contains($0) }) {
                score += 60
            }
            if !titleHintTokens.isEmpty && collapsedTokens(titleHint) == titleCollapsed {
                score += 80
            }
            if !artistHintTokens.isEmpty && artistHintTokens.allSatisfy({ candidate.artistTokens.contains($0) }) {
                score += 60
            }
        } else {
            if !queryCollapsed.isEmpty && queryCollapsed == titleCollapsed {
                score += 80
            }
            let titleHits = requested.filter { candidate.titleTokens.contains($0) }.count
            let artistHits = requested.filter { candidate.artistTokens.contains($0) }.count
            score += min(60, titleHits * 15) + min(40, artistHits * 10)
        }

        let candidateExtraTokens = candidate.allTokens.subtracting(requestedSet)
        if !candidateExtraTokens.isDisjoint(with: heavyDerivativeTerms) {
            score -= 70
        }
        if !candidateExtraTokens.isDisjoint(with: mildDerivativeTerms) {
            score -= 25
        }

        let extraTitleWords = max(0, titleCollapsed.count - requested.count)
        score -= min(20, extraTitleWords * 3)

        return max(1, score)
    }

    // MARK: - Helpers

    private static func parsePlaybackCommand(_ text: String, hadSpotifyPrefix: Bool) -> Self? {
        var normalized = text.replacingOccurrences(
            of: #"^(?:"# + politeModalPrefix + #")"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        normalized = normalized.replacingOccurrences(
            of: #"\s+(?:en|on|in|de)\s+"# + spotifyTargetPattern + #"$"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        normalized = fold(normalized)

        let pauseWithTarget: Set<String> = [
            "pausa spotify", "pausar spotify", "pausa la musica", "pausar la musica",
            "pausa musica", "pausa la cancion", "pausar la cancion", "pausa la reproduccion",
            "pausar la reproduccion", "pon en pausa spotify", "pon en pausa la musica",
            "pon en pausa la cancion", "pon pausa a la musica", "pon pausa en spotify",
            "para la musica", "parar la musica", "para spotify", "parar spotify",
            "deten la musica", "detener la musica", "deten la cancion", "deten spotify",
            "pause spotify", "pause music", "pause the music", "pause the song", "pause playback"
        ]
        if pauseWithTarget.contains(normalized) {
            return .pause
        }
        if hadSpotifyPrefix && [
            "pausa", "pausar", "pause", "pon pausa", "pon en pausa", "para", "deten"
        ].contains(normalized) {
            return .pause
        }

        let resumeWithTarget: Set<String> = [
            "reanuda spotify", "reanudar spotify", "reanuda la musica", "reanudar la musica",
            "reanuda la cancion", "reanudar la cancion", "reanuda la reproduccion",
            "continua la musica", "continuar la musica", "continua la cancion",
            "continua la reproduccion", "continua spotify", "sigue la musica",
            "sigue con la musica", "quita la pausa de la musica", "quita la pausa de spotify",
            "quita la pausa a la musica", "play spotify",
            "resume spotify", "resume music", "resume the music", "resume playback",
            "unpause spotify", "unpause music", "unpause the music"
        ]
        if resumeWithTarget.contains(normalized) {
            return .resume
        }
        if hadSpotifyPrefix && [
            "reanuda", "reanudar", "continua", "continuar", "sigue", "sigue reproduciendo",
            "quita la pausa", "quitar la pausa", "dale play", "dale a play", "pon play",
            "play", "resume", "unpause"
        ].contains(normalized) {
            return .resume
        }

        return nil
    }

    private static func cleanQuery(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ":,")))
        // Unwrap matching outer quotation marks without harming apostrophes or balanced parentheses.
        let quotePairs: [(Character, Character)] = [("\"", "\""), ("«", "»"), ("\u{201C}", "\u{201D}"), ("'", "'")]
        for (open, close) in quotePairs {
            if text.count >= 2 && text.first == open && text.last == close {
                text = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
            }
        }
        // Strip wrapping double/guillemet quotation marks around titles like "PROVENZA" de Karol G.
        text = text.replacingOccurrences(of: "[\"«»\u{201C}\u{201D}]", with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return text.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ":,")))
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func collapsedTokens(_ text: String) -> [String] {
        let stripped = text
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "\u{2019}", with: "")
        return terms(stripped)
    }

    private static func significantTokens(from query: String) -> [String] {
        let tokens = collapsedTokens(query)
        let filtered = tokens.filter { !queryConnectors.contains($0) }
        return filtered.isEmpty ? tokens : filtered
    }

    private static func splitTitleAndArtistHint(_ query: String) -> (String, String)? {
        guard let regex = try? NSRegularExpression(pattern: #"\s+(?:de|por|by)\s+"#, options: .caseInsensitive) else {
            return nil
        }
        let nsRange = NSRange(query.startIndex..<query.endIndex, in: query)
        let matches = regex.matches(in: query, options: [], range: nsRange)
        guard let last = matches.last, let range = Range(last.range, in: query) else {
            return nil
        }
        let titlePart = String(query[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
        let artistPart = String(query[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        guard !titlePart.isEmpty, !artistPart.isEmpty else { return nil }
        return (titlePart, artistPart)
    }

    private struct CandidateIndex {
        let titleTokens: Set<String>
        let artistTokens: Set<String>
        let allTokens: Set<String>
        let joinedAll: String
    }

    private static func buildCandidateIndex(title: String, artists: [String]) -> CandidateIndex {
        let rawTitle = terms(title)
        let collapsedTitle = collapsedTokens(title)
        var titleSet = Set(rawTitle + collapsedTitle)
        addAdjacentPairs(from: rawTitle, into: &titleSet)

        var artistSet: Set<String> = []
        var artistCollapsedAll: [String] = []
        for artist in artists {
            let raw = terms(artist)
            let collapsed = collapsedTokens(artist)
            artistSet.formUnion(raw)
            artistSet.formUnion(collapsed)
            addAdjacentPairs(from: raw, into: &artistSet)
            artistCollapsedAll.append(contentsOf: collapsed)
        }

        let allTokens = titleSet.union(artistSet)
        let joinedAll = (collapsedTitle + artistCollapsedAll).joined()
        return CandidateIndex(titleTokens: titleSet, artistTokens: artistSet, allTokens: allTokens, joinedAll: joinedAll)
    }

    private static func addAdjacentPairs(from tokens: [String], into set: inout Set<String>) {
        guard tokens.count >= 2 else { return }
        for i in 0..<(tokens.count - 1) {
            set.insert(tokens[i] + tokens[i + 1])
        }
    }
}
