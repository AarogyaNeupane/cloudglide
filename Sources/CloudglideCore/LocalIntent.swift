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

    public static func parse(_ input: String) -> Self? {
        guard let text = normalizedEligibleText(input) else { return nil }

        let lower = text.lowercased()
        if ["señala el cursor", "dónde está el cursor", "donde esta el cursor", "where is my cursor", "muestra el cursor"].contains(lower) {
            return .locatePointer
        }
        if ["comprobar permisos", "comprueba los permisos", "check permissions"].contains(lower) {
            return .inspectDesktop
        }

        if let youtubeIntent = parseYouTube(text) {
            return .youtube(youtubeIntent.query)
        }

        // If the utterance mentions YouTube but did not match a safe YouTube open/search intent
        // (for example "abre YouTube Studio", "abre YouTube en Safari", or a multi-step task),
        // never fall through to generic app launch.
        if text.range(of: youtubeTokenPattern, options: [.regularExpression, .caseInsensitive]) != nil {
            return nil
        }

        if let head = capturePrefix(#"^"# + genericLaunchVerbPattern + #"\s+"#, in: text) {
            let name = String(text.dropFirst(head.count)).trimmingCharacters(in: .whitespaces)
            if name.range(of: #"^[\p{L}\p{N}][\p{L}\p{N}\p{M} +_\-.'’&]{0,127}$"#, options: .regularExpression) != nil,
               !name.contains(".."),
               !name.contains("&&") {
                let normalized = name.lowercased().replacingOccurrences(of: " ", with: "")
                switch normalized {
                case "spotify", "espotify", "spotifai", "espotifai": return .launch("Spotify")
                case "youtube", "yutub", "yutube", "youtobe": return .youtube("")
                case "chatgpt": return .launch("ChatGPT")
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

    private static func normalizedEligibleText(_ input: String) -> String? {
        guard !input.isEmpty, input.count < 256, !input.contains(where: \.isNewline) else { return nil }

        let text = normalizeUtterance(input)
        guard !text.isEmpty, text.count < 256 else { return nil }

        // Never capture negated, conditional, or deferred instructions as immediate local intents.
        if text.range(
            of: #"(?i)^(?:no|nunca|jam[aá]s|si|cuando|luego|despu[eé]s|m[aá]s\s+tarde|antes|don['’]t|do\s+not|never|if|when|then|later|after|before)\s+"#,
            options: .regularExpression
        ) != nil {
            return nil
        }
        return text
    }

    private static func normalizeUtterance(_ input: String) -> String {
        var text = input.trimmingCharacters(in: outerTrimSet)
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        // Strip repeated spoken wake words, greetings, and polite wrappers.
        text = text.replacingOccurrences(
            of: #"(?i)^(?:(?:hey|ey|oye|eh|mira|hola|buenas|cloudglide|por\s+favor|porfa|please|disculpa|perdona|a\s+ver|bueno|vale|ok|okay)[,¿¡!?\s]+)+"#,
            with: "",
            options: .regularExpression
        )
        text = text.replacingOccurrences(
            of: #"(?i)[,\s]+(?:por\s+favor|porfa|please)$"#,
            with: "",
            options: .regularExpression
        )
        text = text.trimmingCharacters(in: outerTrimSet)
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return text
    }

    private static func capturePrefix(_ pattern: String, in text: String) -> String? {
        guard let match = text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) else { return nil }
        return String(text[match])
    }

    private static func isPlaybackVerbPrefix(_ prefix: String) -> Bool {
        prefix.range(
            of: #"\b(?:"# + playbackVerbCorePattern + #")\b"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    private static func parseYouTube(_ text: String) -> ParsedYouTubeIntent? {
        // Shape 1: "busca en YouTube <query>" / "búscame en YouTube: <query>" / "ponme en YouTube <query>"
        if let head = capturePrefix(#"^"# + searchYouTubeVerbPattern + #"\s+(?:en|on)\s+"# + youtubeTargetPattern, in: text) {
            let tail = String(text.dropFirst(head.count))
                .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ":,")))
            guard let query = validatedYouTubeQuery(tail) else { return nil }
            return ParsedYouTubeIntent(query: query, requiresVisualContinuation: isPlaybackVerbPrefix(head))
        }

        // Shape 2: "abre YouTube [en el navegador] [y busca/pon <query>]"
        if let head = capturePrefix(#"^"# + openYouTubeVerbPattern + #"\s+"# + youtubeTargetPattern, in: text) {
            var tail = String(text.dropFirst(head.count)).trimmingCharacters(in: .whitespaces)
            if tail.isEmpty {
                return ParsedYouTubeIntent(query: "", requiresVisualContinuation: false)
            }
            if tail.range(of: #"^(?i)"# + browserGenericPhrasePattern + #"$"#, options: .regularExpression) != nil {
                return ParsedYouTubeIntent(query: "", requiresVisualContinuation: false)
            }
            if let genericBrowser = capturePrefix(#"^"# + browserGenericPhrasePattern + #"\b"#, in: tail) {
                tail = String(tail.dropFirst(genericBrowser.count)).trimmingCharacters(in: .whitespaces)
                if tail.isEmpty {
                    return ParsedYouTubeIntent(query: "", requiresVisualContinuation: false)
                }
            }

            let searchClausePattern = #"^(?:(?:,\s*)?(?:(?:y|and|para)\s+)|,\s*)?(?:(?:me\s+)?(?:puedes|podr[ií]as)\s+)?(?:"# + clauseOpenVerbCorePattern + #"|"# + explicitSearchVerbCorePattern + #"|"# + playbackVerbCorePattern + #")\s+"#
            guard let prefix = tail.range(of: searchClausePattern, options: [.regularExpression, .caseInsensitive]) else {
                return nil
            }
            let clausePrefix = String(tail[prefix])
            let usedOpenVerb = clausePrefix.lowercased().range(of: #"\b(?:"# + clauseOpenVerbCorePattern + #")\b"#, options: .regularExpression) != nil
            let rawQuery = String(tail[prefix.upperBound...])
            guard let query = validatedYouTubeQuery(rawQuery, disallowAppName: usedOpenVerb) else { return nil }
            return ParsedYouTubeIntent(query: query, requiresVisualContinuation: isPlaybackVerbPrefix(clausePrefix))
        }

        // Shape 3: "busca <query> en YouTube" / "ponme <query> en YouTube"
        if let start = capturePrefix(#"^"# + searchYouTubeVerbPattern + #"\s+"#, in: text),
           let endRange = text.range(
               of: #"\s+(?:en|on)\s+"# + youtubeTargetPattern + #"(?:\s+"# + browserGenericPhrasePattern + #")?$"#,
               options: [.regularExpression, .caseInsensitive]
           ),
           start.count < text.distance(from: text.startIndex, to: endRange.lowerBound) {
            let queryStart = text.index(text.startIndex, offsetBy: start.count)
            let rawQuery = String(text[queryStart..<endRange.lowerBound])
            guard let query = validatedYouTubeQuery(rawQuery) else { return nil }
            return ParsedYouTubeIntent(query: query, requiresVisualContinuation: isPlaybackVerbPrefix(start))
        }

        return nil
    }

    private static func validatedYouTubeQuery(_ raw: String, disallowAppName: Bool = false) -> String? {
        var query = raw.trimmingCharacters(in: outerTrimSet)
        query = query.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        query = query.replacingOccurrences(
            of: #"(?i)[,\s]+(?:por\s+favor|porfa)$"#,
            with: "",
            options: .regularExpression
        ).trimmingCharacters(in: outerTrimSet)

        guard !query.isEmpty, query.count <= 160 else { return nil }
        guard query.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }

        // Reject shell/command injection tokens (keep single "&" and "+" for queries like "R&B" or "a+b & c").
        if query.range(of: #"(?:;|&&|\|\||\||`|\$|[\r\n<>])"#, options: .regularExpression) != nil {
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
        let browserTargetPattern = #"en\s+(?:safari|chrome|google\s+chrome|firefox|brave|arc|edge|opera|vivaldi|zen|aside|helium|inc[oó]gnito|modo\s+inc[oó]gnito|ventana\s+privada|otra\s+ventana|una\s+ventana\s+nueva|otra\s+pesta[ñn]a)"#
        if lower.range(of: #"(?:^|\s)"# + browserTargetPattern + #"(?:\s|$)"#, options: .regularExpression) != nil {
            return nil
        }

        // Reject multi-step or non-search follow-up instructions embedded in the query.
        if lower.range(
            of: #"(?:,|\s+y)\s+(?:luego|despu[eé]s|entonces)\s+"#,
            options: .regularExpression
        ) != nil {
            return nil
        }
        let leadingCommandPattern = #"^(?:reproduce|reproducir|dale\s+play|haz\s+clic|clickea|clica|pulsa|presiona|suscr[ií]be(?:te)?|dale\s+(?:like|me\s+gusta)|sube\s+(?:el\s+volumen|un\s+v[ií]deo)|baja\s+el\s+volumen|copia\s+el\s+enlace|cambia\s+de\s+cuenta|inicia\s+sesi[oó]n|cierra\s+sesi[oó]n)\b"#
        if lower.range(of: leadingCommandPattern, options: .regularExpression) != nil {
            return nil
        }
        let secondaryActionPattern = #"(?:,|\s+y)\s+(?:(?:luego|despu[eé]s|entonces|ahora)\s+)?(?:reproduce|reproducir|dale\s+play|pon(?:lo|la|me)?\s+(?:el\s+primer|en\s+pantalla)|abre\s+(?:el\s+primer|la\s+primera|el\s+segundo|el\s+tercer|el\s+v[ií]deo|spotify|safari|chrome|firefox|notas|slack|correo|mail|terminal|finder|ajustes)|haz\s+clic|clickea|clica|pulsa|presiona|escribe|suscr[ií]be(?:te)?|dale\s+(?:like|me\s+gusta)|comenta|descarga|sube\s+(?:el\s+volumen|un\s+v[ií]deo)|baja\s+el\s+volumen|silencia|pausa|cierra|minimiza|copia\s+el\s+enlace|env[ií]a|manda|comparte|cambia\s+de\s+cuenta|inicia\s+sesi[oó]n|cierra\s+sesi[oó]n)\b"#
        if lower.range(of: secondaryActionPattern, options: .regularExpression) != nil {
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
