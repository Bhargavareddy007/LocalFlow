import Foundation

/// Local, rule-based cleanup: filler words, personal dictionary, spoken commands, spacing.
enum TextCleaner {
    private static let fillerPattern = try! NSRegularExpression(
        pattern: #"(?i)(?<![\w'])(?:um+|uh+|uhm+|umm+|erm+|hmm+|mm+|ah+|eh+)(?![\w'])[,.]?\s*"#)

    private static let commandPatterns: [(NSRegularExpression, String)] = [
        (try! NSRegularExpression(pattern: #"(?i)[,.]?\s*\bnew paragraph\b[,.]?\s*"#), "\n\n"),
        (try! NSRegularExpression(pattern: #"(?i)[,.]?\s*\bnew line\b[,.]?\s*"#), "\n"),
    ]

    static func clean(_ raw: String, removeFillers: Bool) -> String {
        var text = raw.replacingOccurrences(of: "\u{00A0}", with: " ")
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)

        if removeFillers {
            let r = NSRange(text.startIndex..., in: text)
            text = fillerPattern.stringByReplacingMatches(in: text, range: r, withTemplate: "")
        }

        for (regex, replacement) in commandPatterns {
            let r = NSRange(text.startIndex..., in: text)
            text = regex.stringByReplacingMatches(in: text, range: r, withTemplate: replacement)
        }

        text = PersonalDictionary.apply(to: text)

        // Tidy punctuation spacing left behind by removals.
        text = text.replacingOccurrences(of: #"\s+([,.!?;:])"#, with: "$1", options: .regularExpression)
        text = text.replacingOccurrences(of: #"([,.!?;:]){2,}"#, with: "$1", options: .regularExpression)
        text = text.replacingOccurrences(of: #"[ \t]{2,}"#, with: " ", options: .regularExpression)
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)

        return capitalizeSentences(text)
    }

    /// Characters that don't belong in typed words: control and invisible format characters (Unicode Cc
    /// and Cf) and every kind of line break, including U+2028, U+2029 and NEL, which many editors show as
    /// a new line.
    static let unsafeCharacters = CharacterSet.controlCharacters.union(.newlines)

    /// A rewrite of `original` is typed as it is, so it may not bring in anything the dictation didn't
    /// have: no unsafe characters except plain line breaks, and no more of those than the original.
    static func safeRewrite(_ rewrite: String, of original: String) -> Bool {
        func lineBreaks(_ s: String) -> Int { s.unicodeScalars.filter { $0 == "\n" }.count }
        return rewrite.unicodeScalars.allSatisfy { $0 == "\n" || !unsafeCharacters.contains($0) }
            && lineBreaks(rewrite) <= lineBreaks(original)
    }

    // MARK: - Alphabets

    /// Any Greek letter: Greek and Coptic (U+0370–U+03FF) or Greek Extended (U+1F00–U+1FFF). Polish wording
    /// is for English only, so a dictation with any Greek in it, mixed Greek and English included, is typed
    /// exactly as recognized.
    static func containsGreek(_ s: String) -> Bool {
        s.unicodeScalars.contains { (0x0370...0x03FF).contains($0.value) || (0x1F00...0x1FFF).contains($0.value) }
    }

    /// Blocks whose letters are Latin or Greek (accented and extended forms, ligatures, fullwidth and
    /// mathematical letters, letter-like symbols).
    private static let latinOrGreekLetters: [ClosedRange<UInt32>] = [
        0x0000...0x02FF,     // Basic Latin, Latin-1, Latin Extended-A and -B, IPA, modifier letters
        0x0370...0x03FF,     // Greek and Coptic
        0x1D00...0x1DBF,     // phonetic extensions
        0x1E00...0x1FFF,     // Latin Extended Additional, Greek Extended
        0x2070...0x209F,     // superscript and subscript letters
        0x2100...0x214F,     // letter-like symbols
        0x2C60...0x2C7F,     // Latin Extended-C
        0xA720...0xA7FF,     // Latin Extended-D
        0xAB30...0xAB6F,     // Latin Extended-E
        0xFB00...0xFB06,     // Latin ligatures
        0xFF21...0xFF3A, 0xFF41...0xFF5A,   // fullwidth Latin
        0x1D400...0x1D7FF,   // mathematical letters
    ]

    /// A letter from an alphabet other than Latin or Greek (Cyrillic, for example). Digits, punctuation,
    /// symbols, emoji and combining accents are not letters, so they never count.
    static func hasLettersOutsideLatinAndGreek(_ s: String) -> Bool {
        s.unicodeScalars.contains { scalar in
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter:
                return !latinOrGreekLetters.contains { $0.contains(scalar.value) }
            default:
                return false
            }
        }
    }

    /// Parakeet sometimes answers quiet or mumbled speech in another alphabet (mostly Cyrillic). Its results
    /// are typed only if every letter is Latin or Greek. Whisper is never held back: it's the engine for
    /// Telugu, Hindi and the other languages Parakeet doesn't cover.
    static func wrongAlphabet(_ raw: String, engine: Engine) -> Bool {
        engine == .parakeet && hasLettersOutsideLatinAndGreek(raw)
    }

    private static func capitalizeSentences(_ s: String) -> String {
        guard !s.isEmpty else { return s }
        var out = ""
        var capitalizeNext = true
        for ch in s {
            if capitalizeNext, ch.isLetter {
                out.append(contentsOf: String(ch).uppercased())
                capitalizeNext = false
            } else {
                out.append(ch)
            }
            if ch == "." || ch == "!" || ch == "?" || ch == "\n" { capitalizeNext = true }
            else if ch.isLetter || ch.isNumber { capitalizeNext = false }
        }
        return out
    }
}

/// `~/Library/Application Support/LocalFlow/dictionary.json`
/// {"replacements": {"wisper": "Wispr", "jay son": "JSON"}}
enum PersonalDictionary {
    private static var cache: [(NSRegularExpression, String)] = []
    private static var loadedAt: Date?
    private static var lastIgnored = 0

    static func ensureFileExists() {
        let url = Settings.dictionaryURL
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        let sample = """
        {
          "_comment": "Spoken form (left) is replaced by the written form (right). Case-insensitive, whole words.",
          "replacements": {
            "wisper flow": "Wispr Flow",
            "local flow": "LocalFlow"
          }
        }
        """
        try? sample.data(using: .utf8)?.write(to: url)
    }

    /// Longest spoken or written form accepted, in characters.
    static let maxLength = 100

    /// A replacement is typed into whatever app has focus, so it must be a plain word or phrase: no line
    /// breaks, tabs or other control or invisible format characters (a line break could run a command in a
    /// terminal), and nothing long.
    static func acceptable(_ s: String) -> Bool {
        s.count <= maxLength && s.unicodeScalars.allSatisfy { !TextCleaner.unsafeCharacters.contains($0) }
    }

    static func reload() {
        cache = []
        loadedAt = Date()
        guard let data = try? Data(contentsOf: Settings.dictionaryURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let all = json["replacements"] as? [String: String] else { return }
        // The written form may be empty (to drop a word); the spoken form may not.
        let map = all.filter { !$0.key.isEmpty && acceptable($0.key) && acceptable($0.value) }
        let ignored = all.count - map.count
        if ignored != lastIgnored, ignored > 0 {
            Log.info("dictionary: ignored \(ignored) replacement(s) with line breaks, control characters or over \(maxLength) characters")
        }
        lastIgnored = ignored
        for (spoken, written) in map.sorted(by: { $0.key.count > $1.key.count }) {
            let pattern = "(?i)(?<![\\w])" + NSRegularExpression.escapedPattern(for: spoken) + "(?![\\w])"
            if let re = try? NSRegularExpression(pattern: pattern) {
                cache.append((re, NSRegularExpression.escapedTemplate(for: written)))
            }
        }
    }

    static func apply(to text: String) -> String {
        if let t = loadedAt, Date().timeIntervalSince(t) > 5 { reload() }
        if loadedAt == nil { reload() }
        var out = text
        for (re, template) in cache {
            let r = NSRange(out.startIndex..., in: out)
            out = re.stringByReplacingMatches(in: out, range: r, withTemplate: template)
        }
        return out
    }
}
