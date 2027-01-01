import Foundation

/// Derives a clean, human-readable title for an HTML page card without touching or fetching the file on disk.
nonisolated enum PageCardTitle {
    private static let exactWords: [String: String] = [
        "ios": "iOS",
        "ipad": "iPad",
        "ipados": "iPadOS",
        "iphone": "iPhone",
        "macos": "macOS",
    ]
    /// Ordered longest-first so "iPadOS" matches before "iPad".
    private static let brandPrefixes: [String] = ["iPadOS", "iPhone", "macOS", "iPad", "iOS"]
    private static let acronyms: Set<String> = [
        "api", "pdf", "kpi", "sql", "url", "json", "html", "css",
        "csv", "svg", "ocr", "hq", "otp", "2fa", "ui", "ux", "id", "pr", "ci",
        "ai", "cpu", "gpt", "gpu", "llm", "mcp",
    ]

    /// Holds a date together while the name is split at its hyphens.
    private static let dateMark = "\u{1}"

    static func displayName(file: String, title: String? = nil) -> String {
        let leaf = (file as NSString).lastPathComponent
        var stem = leaf.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = stem.lowercased()
        if lower.hasSuffix(".html") {
            stem = String(stem.dropLast(5))
        } else if lower.hasSuffix(".htm") {
            stem = String(stem.dropLast(4))
        }

        // Collapse internal newlines/tabs and cap length before accepting an HTML <title>.
        let collapsedTitle = (title ?? "")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        let normalizedTitle = collapsedTitle.count > 120
            ? String(collapsedTitle.prefix(120)).trimmingCharacters(in: .whitespaces)
            : collapsedTitle
        let isRawStemEcho = normalizedTitle.caseInsensitiveCompare(stem) == .orderedSame &&
            (normalizedTitle.contains("-") || normalizedTitle.contains("_") || normalizedTitle == normalizedTitle.lowercased())
        if !normalizedTitle.isEmpty,
           normalizedTitle.caseInsensitiveCompare(file) != .orderedSame,
           normalizedTitle.caseInsensitiveCompare(leaf) != .orderedSame,
           !isRawStemEcho {
            return normalizedTitle
        }

        guard !stem.isEmpty else { return leaf.isEmpty ? file : leaf }
        // A date keeps its hyphens: "2026-12-31-report.html" is "2026-12-31 Report".
        let day = "(?<![0-9])((?:19|20)[0-9]{2})[-_](0[1-9]|1[0-2])[-_](0[1-9]|[12][0-9]|3[01])(?![0-9])"
        let month = "(?<![0-9])((?:19|20)[0-9]{2})[-_](0[1-9]|1[0-2])(?![0-9\u{1}])"
        let dated = stem.replacingOccurrences(of: day, with: "$1\(dateMark)$2\(dateMark)$3", options: .regularExpression)
            .replacingOccurrences(of: month, with: "$1\(dateMark)$2", options: .regularExpression)
        let rawChunks = dated.split { $0 == "-" || $0 == "_" || $0.isWhitespace }.map(String.init)
        let tokens = rawChunks.flatMap(splitCamelCase)
        guard !tokens.isEmpty else { return leaf.isEmpty ? file : leaf }
        return tokens.map(formatToken).joined(separator: " ").replacingOccurrences(of: dateMark, with: "-")
    }

    private static func splitCamelCase(_ chunk: String) -> [String] {
        guard !chunk.isEmpty else { return [] }
        if exactWords[chunk.lowercased()] != nil { return [chunk] }
        for brand in brandPrefixes where chunk.hasPrefix(brand) {
            let rest = chunk.dropFirst(brand.count)
            if let next = rest.first, !next.isLowercase {
                return [brand] + splitCamelCase(String(rest))
            }
        }
        var spaced = ""
        spaced.reserveCapacity(chunk.count + 4)
        let chars = Array(chunk)
        for i in chars.indices {
            let c = chars[i]
            if i > 0 {
                let prev = chars[i - 1]
                let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
                if (prev.isLowercase && c.isUppercase) ||
                    (prev.isNumber && c.isUppercase && next?.isLowercase == true) ||
                    (prev.isUppercase && c.isUppercase && next?.isLowercase == true) {
                    spaced.append(" ")
                }
            }
            spaced.append(c)
        }
        return spaced.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// Capitals in the file's name stay: "GPT5" is a name, not a shout.
    private static func formatToken(_ token: String) -> String {
        let key = token.lowercased()
        if let exact = exactWords[key] { return exact }
        let word = key.prefix { !$0.isNumber }
        if acronyms.contains(key) || (acronyms.contains(String(word)) && key.dropFirst(word.count).allSatisfy(\.isNumber)) {
            return key.uppercased()
        }
        return token.prefix(1).uppercased() + token.dropFirst()
    }
}
