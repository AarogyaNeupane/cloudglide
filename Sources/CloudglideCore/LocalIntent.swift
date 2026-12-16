import Foundation

/// Only explicit, single-purpose requests. Never pass free text to a shell.
public enum LocalIntent: Equatable, Sendable {
    case launch(String)
    case youtube(String)
    case locatePointer
    case inspectDesktop

    private struct ParsedYouTubeIntent {
        let query: String
        let requiresVisualContinuation: Bool
    }

    private static let outerTrimSet = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: ".!?¿¡,"))

    private static let youtubeTokenPattern = #"(?:you\s*tube|yutub|yutube|youtobe)"#
    private static let youtubeTargetPattern = #"(?:(?:(?:mi|el)\s+)|(?:la\s+(?:p[aá]gina|web|app)(?:\s+de)?\s+))?"# + youtubeTokenPattern + #"\b"#

    private static let politeModalOpenPrefix = #"(?:(?:me\s+)?(?:puedes|podr[ií]as|pod[eé]s)\s+|(?:quiero|quisiera|necesito|me\s+gustar[ií]a)\s+(?:que\s+(?:me\s+)?)?|(?:hazme\s+el\s+favor\s+de|te\s+importa)\s+)"#
    private static let englishPoliteOpenPrefix = #"(?:(?:can|could|would)\s+you\s+|i\s+(?:want|need)\s+to\s+)"#
    private static let genericLaunchVerbPattern = #"(?:(?:"# + politeModalOpenPrefix + #")?(?:[aá]breme|abreme|[aá]brame|abrame|abra|abre|abras|abrir(?:me)?|me\s+abres|me\s+abrir[ií]as|in[ií]ciame|inicia|iniciar|l[aá]nzame|lanza|lanzar)|(?:"# + englishPoliteOpenPrefix + #")?(?:open|launch|start))"#
    private static let openYouTubeVerbPattern = #"(?:"# + politeModalOpenPrefix + #")?(?:[aá]breme|abreme|[aá]brame|abrame|abra|abre|abras|abrir(?:me)?|me\s+abres|me\s+abrir[ií]as|inicia|lanza|ponme|pon|poner(?:me)?|pongas|entra\s+(?:a|en)|entrar\s+(?:a|en)|ve\s+a|vete\s+a|ir\s+a|ll[eé]vame\s+a|llevar(?:me)?\s+a|m[eé]tete\s+(?:a|en)|meter(?:me|te)?\s+(?:a|en)|open|launch)"#
    private static let explicitSearchVerbCorePattern = #"b[uú]scame|buscame|b[uú]squeme|busqueme|buscarme|buscar|busques|busque|busca|me\s+buscas|search\s+for|search|find"#
    private static let playbackVerbCorePattern = #"p[oó]ngame|pongame|ponerme|poner|ponme|pongas|ponga|pon|me\s+pondr[ií]as|me\s+pones|play"#
    private static let clauseOpenVerbCorePattern = #"[aá]breme|abreme|abrir|abre|open"#
    private static let searchYouTubeVerbPattern = #"(?:"# + politeModalOpenPrefix + #")?(?:"# + explicitSearchVerbCorePattern + #"|"# + playbackVerbCorePattern + #")"#
    private static let browserGenericPhrasePattern = #"en\s+(?:el|mi)\s+navegador"#

    private static let ambiguousQueries: Set<String> = [
        "eso", "esto", "aquello", "algo", "lo mismo", "lo de antes", "lo anterior",
        "ese video", "ese vídeo", "este video", "este vídeo", "el video", "el vídeo",
        "un video", "un vídeo", "ese canal", "este canal", "el canal", "mi canal",
        "el enlace", "ese enlace", "este enlace", "el link", "ese link",
        "mis videos", "mis vídeos", "mis suscripciones", "mi historial",
        "mis notificaciones", "mis listas", "mis playlists",
        "el primer video", "el primer vídeo", "el último video", "el ultimo video",
        "el último vídeo", "el ultimo vídeo",
        "that", "this", "it", "something",
        "a video", "the video", "this video", "that video",
        "the first video", "the last video", "the latest video"
    ]

    private static let otherDesktopApps: Set<String> = [
        "spotify", "safari", "chrome", "google chrome", "firefox", "brave", "arc",
        "edge", "opera", "vivaldi", "zen", "aside", "helium", "finder", "notas",
        "notes", "calculadora", "calculator", "calendario", "calendar", "slack",
        "discord", "whatsapp", "terminal", "ajustes", "configuración", "configuracion",
        "correo", "mail", "mensajes", "messages", "música", "musica", "music",
        "chatgpt", "zoom", "vscode", "cursor", "xcode"
    ]

    private static let locatePointerPhrases: Set<String> = ["señala el cursor", "dónde está el cursor", "donde esta el cursor", "where is my cursor", "muestra el cursor"]
    private static let inspectDesktopPhrases: Set<String> = ["comprobar permisos", "comprueba los permisos", "check permissions"]
    private static let queryTrimSet = CharacterSet.whitespaces.union(CharacterSet(charactersIn: ":,"))

    private static let youtubeTokenRegex: NSRegularExpression = IntentRegex.compile(youtubeTokenPattern, options: .caseInsensitive)
    private static let genericLaunchRegex: NSRegularExpression = IntentRegex.compile(#"^"# + genericLaunchVerbPattern + #"\s+"#, options: .caseInsensitive)
    // Allow decomposed letters, but not combining marks attached to separators.
    private static let appNameRegex: NSRegularExpression = IntentRegex.compile(#"^[\p{L}\p{N}](?:[\p{L}\p{N}\p{M}]|[ +_\-.'’&](?!\p{M})){0,127}$"#)

    private static let politePrefixStarters: Set<String> = [
        "hey", "ey", "oye", "eh", "mira", "hola", "buenas", "cloudglide",
        "por", "porfa", "please", "disculpa", "perdona", "a", "bueno", "vale", "ok", "okay"
    ]
    private static let negatedOrDeferredStarters: Set<String> = [
        "no", "nunca", "jamas", "si", "cuando", "luego", "despues", "mas", "antes",
        "don", "dont", "do", "never", "if", "when", "then", "later", "after", "before"
    ]
    private static let genericLaunchStarters: Set<String> = [
        "me", "puedes", "podrias", "podes", "quiero", "quisiera", "necesito",
        "hazme", "te", "can", "could", "would", "i",
        "abreme", "abrame", "abra", "abre", "abras", "abrir", "abrirme",
        "iniciame", "inicia", "iniciar", "lanzame", "lanza", "lanzar",
        "open", "launch", "start"
    ]

    public static func parse(_ input: String) -> Self? {
        guard let text = normalizedEligibleText(input) else { return nil }

        let lower = text.lowercased()
        if locatePointerPhrases.contains(lower) {
            return .locatePointer
        }
        if inspectDesktopPhrases.contains(lower) {
            return .inspectDesktop
        }

        let mentionsYouTube = lower.contains("tub") || lower.contains("tob")
        if mentionsYouTube {
            if let youtubeIntent = parseYouTube(text) {
                return .youtube(youtubeIntent.query)
            }

            // If the utterance mentions YouTube but did not match a safe YouTube open/search intent
            // (for example "abre YouTube Studio", "abre YouTube en Safari", or a multi-step task),
            // never fall through to generic app launch.
            if IntentRegex.matches(youtubeTokenRegex, in: text) {
                return nil
            }
        }

        if let first = DesktopRequest.firstFoldedWord(in: text),
           genericLaunchStarters.contains(first),
           let head = IntentRegex.firstRange(genericLaunchRegex, in: text) {
            let name = String(text.dropFirst(text[head].count)).trimmingCharacters(in: .whitespaces)
            if IntentRegex.matches(appNameRegex, in: name),
               !name.contains(".."),
               !name.contains("&&") {
                let normalized = name.lowercased().replacingOccurrences(of: " ", with: "")
                switch normalized {
                case "spotify", "espotify", "spotifai", "espotifai": return .launch("Spotify")
                case "youtube", "yutub", "yutube", "youtobe": return .youtube("")
                case "chatgpt": return .launch("ChatGPT")
                case "codex": return .launch("Codex")
                case "ghosty", "ghostty": return .launch("Ghostty")
                case "antigravity": return .launch("Antigravity")
                default: return .launch(name)
                }
            }
        }
        return nil
    }

    public func requiresVisualContinuation(for instruction: String) -> Bool {
        guard case .youtube(let query) = self else { return false }
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        guard let text = Self.normalizedEligibleText(instruction),
              let parsed = Self.parseYouTube(text) else {
            return false
        }
        return parsed.requiresVisualContinuation && !parsed.query.isEmpty
    }

    private static let negatedOrDeferredRegex: NSRegularExpression = IntentRegex.compile(#"(?i)^(?:no|nunca|jam[aá]s|si|cuando|luego|despu[eé]s|m[aá]s\s+tarde|antes|don['’]t|do\s+not|never|if|when|then|later|after|before)\s+"#)
    private static let whitespaceRegex: NSRegularExpression = IntentRegex.compile(#"\s+"#)
    private static let politePrefixRegex: NSRegularExpression = IntentRegex.compile(#"(?i)^(?:(?:hey|ey|oye|eh|mira|hola|buenas|cloudglide|por\s+favor|porfa|please|disculpa|perdona|a\s+ver|bueno|vale|ok|okay)[,¿¡!?\s]+)+"#)
    private static let trailingPoliteRegex: NSRegularExpression = IntentRegex.compile(#"(?i)[,\s]+(?:por\s+favor|porfa|please)$"#)

    private static func normalizedEligibleText(_ input: String) -> String? {
        guard !input.isEmpty, input.utf8.count < 1024, input.count < 256, !input.contains(where: \.isNewline) else { return nil }

        let text = normalizeUtterance(input)
        guard !text.isEmpty, text.count < 256 else { return nil }

        // Never capture negated, conditional, or deferred instructions as immediate local intents.
        if let first = DesktopRequest.firstFoldedWord(in: text),
           negatedOrDeferredStarters.contains(first),
           IntentRegex.matches(negatedOrDeferredRegex, in: text) {
            return nil
        }
        return text
    }

    private static func normalizeUtterance(_ input: String) -> String {
        var text = input.trimmingCharacters(in: outerTrimSet)
        if DesktopRequest.needsWhitespaceCollapse(text) {
            text = IntentRegex.replacing(whitespaceRegex, in: text, with: " ")
        }
        // Strip repeated spoken wake words, greetings, and polite wrappers.
        if let first = DesktopRequest.firstFoldedWord(in: text), politePrefixStarters.contains(first) {
            text = IntentRegex.replacing(politePrefixRegex, in: text, with: "")
        }
        if DesktopRequest.hasTrailingPoliteWord(text) {
            text = IntentRegex.replacing(trailingPoliteRegex, in: text, with: "")
        }
        text = text.trimmingCharacters(in: outerTrimSet)
        if DesktopRequest.needsWhitespaceCollapse(text) {
            text = IntentRegex.replacing(whitespaceRegex, in: text, with: " ")
        }
        return text
    }

    private static let playbackVerbRegex: NSRegularExpression = IntentRegex.compile(#"\b(?:"# + playbackVerbCorePattern + #")\b"#, options: .caseInsensitive)
    private static let searchYouTubeRegex: NSRegularExpression = IntentRegex.compile(#"^"# + searchYouTubeVerbPattern + #"\s+(?:en|on)\s+"# + youtubeTargetPattern, options: .caseInsensitive)
    private static let openYouTubeRegex: NSRegularExpression = IntentRegex.compile(#"^"# + openYouTubeVerbPattern + #"\s+"# + youtubeTargetPattern, options: .caseInsensitive)
    private static let genericBrowserRegex: NSRegularExpression = IntentRegex.compile(#"^(?i)"# + browserGenericPhrasePattern + #"$"#)
    private static let genericBrowserPrefixRegex: NSRegularExpression = IntentRegex.compile(#"^"# + browserGenericPhrasePattern + #"\b"#, options: .caseInsensitive)
    private static let searchClauseRegex: NSRegularExpression = IntentRegex.compile(#"^(?:(?:,\s*)?(?:(?:y|and|para)\s+)|,\s*)?(?:(?:me\s+)?(?:puedes|podr[ií]as)\s+)?(?:"# + clauseOpenVerbCorePattern + #"|"# + explicitSearchVerbCorePattern + #"|"# + playbackVerbCorePattern + #")\s+"#, options: .caseInsensitive)
    private static let clauseOpenVerbRegex: NSRegularExpression = IntentRegex.compile(#"\b(?:"# + clauseOpenVerbCorePattern + #")\b"#)
    private static let searchVerbRegex: NSRegularExpression = IntentRegex.compile(#"^"# + searchYouTubeVerbPattern + #"\s+"#, options: .caseInsensitive)
    private static let youtubeSuffixRegex: NSRegularExpression = IntentRegex.compile(#"\s+(?:en|on)\s+"# + youtubeTargetPattern + #"(?:\s+"# + browserGenericPhrasePattern + #")?$"#, options: .caseInsensitive)

    private static func isPlaybackVerbPrefix(_ prefix: String) -> Bool {
        IntentRegex.matches(playbackVerbRegex, in: prefix)
    }

    private static func parseYouTube(_ text: String) -> ParsedYouTubeIntent? {
        // Shape 1: "busca en YouTube <query>" / "búscame en YouTube: <query>" / "ponme en YouTube <query>"
        if let head = IntentRegex.firstRange(searchYouTubeRegex, in: text) {
            let tail = String(text.dropFirst(text[head].count))
                .trimmingCharacters(in: queryTrimSet)
            guard let query = validatedYouTubeQuery(tail) else { return nil }
            return ParsedYouTubeIntent(query: query, requiresVisualContinuation: isPlaybackVerbPrefix(String(text[head])))
        }

        // Shape 2: "abre YouTube [en el navegador] [y busca/pon <query>]"
        if let head = IntentRegex.firstRange(openYouTubeRegex, in: text) {
            var tail = String(text.dropFirst(text[head].count)).trimmingCharacters(in: .whitespaces)
            if tail.isEmpty {
                return ParsedYouTubeIntent(query: "", requiresVisualContinuation: false)
            }
            if IntentRegex.matches(genericBrowserRegex, in: tail) {
                return ParsedYouTubeIntent(query: "", requiresVisualContinuation: false)
            }
            if let genericBrowser = IntentRegex.firstRange(genericBrowserPrefixRegex, in: tail) {
                tail = String(tail.dropFirst(tail[genericBrowser].count)).trimmingCharacters(in: .whitespaces)
                if tail.isEmpty {
                    return ParsedYouTubeIntent(query: "", requiresVisualContinuation: false)
                }
            }

            guard let prefix = IntentRegex.firstRange(searchClauseRegex, in: tail) else {
                return nil
            }
            let clausePrefix = String(tail[prefix])
            let usedOpenVerb = IntentRegex.matches(clauseOpenVerbRegex, in: clausePrefix.lowercased())
            let rawQuery = String(tail[prefix.upperBound...])
            guard let query = validatedYouTubeQuery(rawQuery, disallowAppName: usedOpenVerb) else { return nil }
            return ParsedYouTubeIntent(query: query, requiresVisualContinuation: isPlaybackVerbPrefix(clausePrefix))
        }

        // Shape 3: "busca <query> en YouTube" / "ponme <query> en YouTube"
        if let start = IntentRegex.firstRange(searchVerbRegex, in: text),
           let endRange = IntentRegex.firstRange(youtubeSuffixRegex, in: text),
           text[start].count < text.distance(from: text.startIndex, to: endRange.lowerBound) {
            let queryStart = text.index(text.startIndex, offsetBy: text[start].count)
            let rawQuery = String(text[queryStart..<endRange.lowerBound])
            guard let query = validatedYouTubeQuery(rawQuery) else { return nil }
            return ParsedYouTubeIntent(query: query, requiresVisualContinuation: isPlaybackVerbPrefix(String(text[start])))
        }

        return nil
    }

    private static let trailingQueryPoliteRegex: NSRegularExpression = IntentRegex.compile(#"(?i)[,\s]+(?:por\s+favor|porfa)$"#)
    private static let unsafeQueryRegex: NSRegularExpression = IntentRegex.compile(#"(?:;|&&|\|\||\||`|\$|[\r\n<>])"#)
    private static let browserTargetRegex: NSRegularExpression = IntentRegex.compile(#"(?:^|\s)"# + #"en\s+(?:safari|chrome|google\s+chrome|firefox|brave|arc|edge|opera|vivaldi|zen|aside|helium|inc[oó]gnito|modo\s+inc[oó]gnito|ventana\s+privada|otra\s+ventana|una\s+ventana\s+nueva|otra\s+pesta[ñn]a)"# + #"(?:\s|$)"#)
    private static let followUpRegex: NSRegularExpression = IntentRegex.compile(#"(?:,|\s+y)\s+(?:luego|despu[eé]s|entonces)\s+"#)
    private static let leadingCommandRegex: NSRegularExpression = IntentRegex.compile(#"^(?:reproduce|reproducir|dale\s+play|haz\s+clic|clickea|clica|pulsa|presiona|suscr[ií]be(?:te)?|dale\s+(?:like|me\s+gusta)|sube\s+(?:el\s+volumen|un\s+v[ií]deo)|baja\s+el\s+volumen|copia\s+el\s+enlace|cambia\s+de\s+cuenta|inicia\s+sesi[oó]n|cierra\s+sesi[oó]n)\b"#)
    private static let secondaryActionRegex: NSRegularExpression = IntentRegex.compile(#"(?:,|\s+y)\s+(?:(?:luego|despu[eé]s|entonces|ahora)\s+)?(?:reproduce|reproducir|dale\s+play|pon(?:lo|la|me)?\s+(?:el\s+primer|en\s+pantalla)|abre\s+(?:el\s+primer|la\s+primera|el\s+segundo|el\s+tercer|el\s+v[ií]deo|spotify|safari|chrome|firefox|notas|slack|correo|mail|terminal|finder|ajustes)|haz\s+clic|clickea|clica|pulsa|presiona|escribe|suscr[ií]be(?:te)?|dale\s+(?:like|me\s+gusta)|comenta|descarga|sube\s+(?:el\s+volumen|un\s+v[ií]deo)|baja\s+el\s+volumen|silencia|pausa|cierra|minimiza|copia\s+el\s+enlace|env[ií]a|manda|comparte|cambia\s+de\s+cuenta|inicia\s+sesi[oó]n|cierra\s+sesi[oó]n)\b"#)

    private static func validatedYouTubeQuery(_ raw: String, disallowAppName: Bool = false) -> String? {
        var query = raw.trimmingCharacters(in: outerTrimSet)
        query = IntentRegex.replacing(whitespaceRegex, in: query, with: " ")
        query = IntentRegex.replacing(trailingQueryPoliteRegex, in: query, with: "").trimmingCharacters(in: outerTrimSet)

        guard !query.isEmpty, query.count <= 160 else { return nil }
        guard query.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }

        // Reject shell/command injection tokens (keep single "&" and "+" for queries like "R&B" or "a+b & c").
        if IntentRegex.matches(unsafeQueryRegex, in: query) {
            return nil
        }

        let lower = query.lowercased()
        if ambiguousQueries.contains(lower) {
            return nil
        }
        if disallowAppName && otherDesktopApps.contains(lower) {
            return nil
        }

        // Reject requests specifying a particular browser, private window, or new window/tab mode.
        if IntentRegex.matches(browserTargetRegex, in: lower) {
            return nil
        }

        // Reject multi-step or non-search follow-up instructions embedded in the query.
        if IntentRegex.matches(followUpRegex, in: lower) {
            return nil
        }
        if IntentRegex.matches(leadingCommandRegex, in: lower) {
            return nil
        }
        if IntentRegex.matches(secondaryActionRegex, in: lower) {
            return nil
        }

        return query
    }

    public static func youtubeURL(query: String) -> URL {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var components = URLComponents()
        components.scheme = "https"
        components.host = "www.youtube.com"
        if !trimmed.isEmpty {
            components.path = "/results"
            components.queryItems = [URLQueryItem(name: "search_query", value: trimmed)]
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        return components.url!
    }
}
