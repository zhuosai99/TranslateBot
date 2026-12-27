import Foundation

public enum EnglishTextFilter {
    public static let minLength = 2
    public static let maxLength = 4000

    private static let zeroWidthScalars: Set<Unicode.Scalar> = [
        "\u{200B}", // Zero-width space
        "\u{200C}", // Zero-width non-joiner
        "\u{200D}", // Zero-width joiner
        "\u{2060}", // Word joiner
        "\u{FEFF}", // Byte order mark / zero-width no-break space
        "\u{00AD}"  // Soft hyphen
    ]

    private static let urlRegex = try! NSRegularExpression(
        pattern: #"^(?:(?:https?|ftp|file|ssh|ws|wss|mailto|tel|x-apple\.[a-z0-9._-]+)://\S+|www\.[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+(?:/\S*)?|[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.(?:com|org|net|io|dev|ai|app|gov|edu|co|cn|uk|de|jp|me|gg|xyz|tv|info|sh|rs|py)(?::\d+)?(?:/\S*)?)$"#,
        options: [.caseInsensitive]
    )

    private static let emailRegex = try! NSRegularExpression(
        pattern: #"^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$"#,
        options: []
    )

    private static let unixPathRegex = try! NSRegularExpression(
        pattern: #"^(?:/|~/|\./|\.\./)\S+$"#,
        options: []
    )

    private static let windowsPathRegex = try! NSRegularExpression(
        pattern: #"^[A-Za-z]:\\\S+$"#,
        options: []
    )

    private static let uuidRegex = try! NSRegularExpression(
        pattern: #"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"#,
        options: []
    )

    private static let hexPrefixRegex = try! NSRegularExpression(
        pattern: #"^0[xX][0-9a-fA-F_]+$"#,
        options: []
    )

    private static let hexOrShaRegex = try! NSRegularExpression(
        pattern: #"^[0-9a-fA-F-]{8,}$"#,
        options: []
    )

    private static let shortShaWithDigitRegex = try! NSRegularExpression(
        pattern: #"^(?=.*[0-9])[0-9a-fA-F]{7,}$"#,
        options: []
    )

    private static let isoDateOrTimestampRegex = try! NSRegularExpression(
        pattern: #"^\d{4}[-/]\d{1,2}[-/]\d{1,2}(?:[T\s]\d{1,2}:\d{2}(?::\d{2}(?:\.\d+)?)?(?:Z|[+-]\d{2}:?\d{2})?)?$"#,
        options: [.caseInsensitive]
    )

    private static let timeWithMeridiemRegex = try! NSRegularExpression(
        pattern: #"^\d{1,2}:\d{2}(?::\d{2})?(?:\s?(?:AM|PM|UTC|GMT|PST|PDT|EST|EDT|CST))?$"#,
        options: [.caseInsensitive]
    )

    private static let ipv4Regex = try! NSRegularExpression(
        pattern: #"^\d{1,3}(?:\.\d{1,3}){3}(?::\d+)?(?:/\d{1,2})?$"#,
        options: []
    )

    private static let ipv6Regex = try! NSRegularExpression(
        pattern: #"^(?:[0-9a-fA-F]{0,4}:){2,7}[0-9a-fA-F]{0,4}$"#,
        options: []
    )

    private static let semverRegex = try! NSRegularExpression(
        pattern: #"^[vV]?\d+\.\d+(?:\.\d+)?(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$"#,
        options: []
    )

    private static let singleEnglishWordRegex = try! NSRegularExpression(
        pattern: #"^[A-Za-z][A-Za-z'-]{1,39}$"#,
        options: []
    )

    private static let internalCamelCaseRegex = try! NSRegularExpression(
        pattern: #"^[a-z]+[A-Z]"#,
        options: []
    )

    private static let asciiWordRegex = try! NSRegularExpression(
        pattern: #"[A-Za-z]{2,}"#,
        options: []
    )

    private static let quoteColonPairRegex = try! NSRegularExpression(
        pattern: #"["'][A-Za-z0-9_.-]+["']\s*:"#,
        options: []
    )

    private static let codePunctuationSet: Set<Character> = [
        "{", "}", ";", "<", ">", "=", "[", "]", "\\", "|", "&", "^", "~", "`"
    ]

    private static let codeOperators: [String] = [
        "===", "!==", "=>", "->", "::", "&&", "||", "/*", "*/", "+=", "-=", "*=", "/=", "==", "!="
    ]

    public static func cleanInput(_ raw: String) -> String {
        let normalizedLineEndings = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        var filteredScalars = String.UnicodeScalarView()
        filteredScalars.reserveCapacity(normalizedLineEndings.unicodeScalars.count)
        for scalar in normalizedLineEndings.unicodeScalars where !zeroWidthScalars.contains(scalar) {
            filteredScalars.append(scalar)
        }
        return String(filteredScalars).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func evaluate(_ raw: String) -> GuardDecision {
        let cleaned = cleanInput(raw)
        if cleaned.isEmpty {
            return .reject(reason: "empty")
        }
        if cleaned.count < minLength {
            return .reject(reason: "too_short")
        }
        if cleaned.count > maxLength {
            return .reject(reason: "too_long")
        }

        // Reject structured non-prose tokens (URLs, emails, paths, hashes, dates, IPs, semver)
        if matches(urlRegex, cleaned) {
            return .reject(reason: "url")
        }
        if matches(emailRegex, cleaned) {
            return .reject(reason: "email")
        }
        if matches(unixPathRegex, cleaned) || matches(windowsPathRegex, cleaned) {
            return .reject(reason: "file_path")
        }
        if matches(uuidRegex, cleaned) || matches(hexPrefixRegex, cleaned)
            || matches(hexOrShaRegex, cleaned) || matches(shortShaWithDigitRegex, cleaned)
        {
            return .reject(reason: "hex_or_hash")
        }
        if matches(isoDateOrTimestampRegex, cleaned) || matches(timeWithMeridiemRegex, cleaned) {
            return .reject(reason: "date_or_time")
        }
        if matches(ipv4Regex, cleaned) || matches(ipv6Regex, cleaned) {
            return .reject(reason: "ip_address")
        }
        if matches(semverRegex, cleaned) {
            return .reject(reason: "semver")
        }

        // Unicode letter composition analysis
        var asciiLatinCount = 0
        var allLetterCount = 0
        for scalar in cleaned.unicodeScalars {
            if (scalar.value >= 65 && scalar.value <= 90) || (scalar.value >= 97 && scalar.value <= 122) {
                asciiLatinCount += 1
                allLetterCount += 1
            } else if CharacterSet.letters.contains(scalar) {
                allLetterCount += 1
            }
        }

        if asciiLatinCount < 2 {
            return .reject(reason: "insufficient_latin_letters")
        }
        if allLetterCount == 0 || (Double(asciiLatinCount) / Double(allLetterCount)) < 0.60 {
            return .reject(reason: "non_english_dominant")
        }
        if !matches(asciiWordRegex, cleaned) {
            return .reject(reason: "no_english_word")
        }

        let isSingleToken = cleaned.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
        if isSingleToken {
            if !matches(singleEnglishWordRegex, cleaned) {
                return .reject(reason: "invalid_single_token")
            }
            if matches(internalCamelCaseRegex, cleaned) {
                return .reject(reason: "camel_case_identifier")
            }
            if cleaned.hasSuffix("-") || cleaned.contains("--") {
                return .reject(reason: "invalid_single_token")
            }
            return .allow(cleanedText: cleaned)
        }

        // Multi-word input: reject dense code blocks
        if looksLikeCodeBlock(cleaned) {
            return .reject(reason: "code_block")
        }

        return .allow(cleanedText: cleaned)
    }

    private static func looksLikeCodeBlock(_ text: String) -> Bool {
        var nonWhitespaceCount = 0
        var codeCharCount = 0
        var hasOpenBrace = false
        var hasCloseBrace = false
        var hasSemicolon = false

        for ch in text {
            if ch.isWhitespace || ch.isNewline {
                continue
            }
            nonWhitespaceCount += 1
            if codePunctuationSet.contains(ch) {
                codeCharCount += 1
            }
            if ch == "{" { hasOpenBrace = true }
            if ch == "}" { hasCloseBrace = true }
            if ch == ";" { hasSemicolon = true }
        }

        guard nonWhitespaceCount > 0 else { return false }

        var codeOpCount = 0
        for op in codeOperators {
            codeOpCount += countOccurrences(of: op, in: text)
        }

        let codeDensity = Double(codeCharCount) / Double(nonWhitespaceCount)
        if codeCharCount >= 3 && codeDensity >= 0.08 {
            return true
        }
        if codeOpCount >= 2 && codeCharCount >= 3 {
            return true
        }

        let hasBraces = hasOpenBrace && hasCloseBrace
        let quoteColonPairs = numberOfMatches(quoteColonPairRegex, in: text)
        if hasBraces && (hasSemicolon || codeOpCount >= 1 || quoteColonPairs >= 2) {
            return true
        }

        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if lines.count >= 2 {
            let codeEndingLines = lines.filter { line in
                line.hasSuffix(";") || line.hasSuffix("{") || line.hasSuffix("}")
            }.count
            if codeEndingLines >= 2 && Double(codeEndingLines) / Double(lines.count) >= 0.5 {
                return true
            }
        }

        return false
    }

    private static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }

    private static func numberOfMatches(_ regex: NSRegularExpression, in text: String) -> Int {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.numberOfMatches(in: text, options: [], range: range)
    }

    private static func countOccurrences(of needle: String, in haystack: String) -> Int {
        var count = 0
        var searchStart = haystack.startIndex
        while searchStart < haystack.endIndex,
              let range = haystack.range(of: needle, range: searchStart..<haystack.endIndex)
        {
            count += 1
            searchStart = range.upperBound
        }
        return count
    }
}
