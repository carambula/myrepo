import Foundation

/// Turns a podcast episode description into plain text for display.
///
/// Feeds deliver descriptions as HTML, as entity-escaped HTML, or as plain text
/// that an earlier conversion left with stray entities and runs of blank lines.
enum PodcastDescriptionText {
    static func plainText(from raw: String) -> String {
        var text = raw
        if !containsTag(text), containsEscapedTag(text) {
            text = decodingEntities(text)
        }
        if containsTag(text) {
            text = removingMarkup(text)
        }
        return normalizingWhitespace(decodingEntities(text))
    }

    // MARK: - Markup

    /// A tag name must directly follow `<`, so "a < b", "<3" and "<name@example.com>" are left alone.
    private static let tagPattern = #"</?[a-zA-Z][a-zA-Z0-9]*(?:\s[^<>]*)?/?>"#

    private static let escapedTagPattern =
        #"(?i)&lt;/?(?:p|br|a|b|i|u|em|strong|div|span|ul|ol|li|h[1-6]|blockquote|img)(?:\s|/|&gt;)"#

    private static func containsTag(_ text: String) -> Bool {
        text.range(of: tagPattern, options: .regularExpression) != nil
    }

    private static func containsEscapedTag(_ text: String) -> Bool {
        text.range(of: escapedTagPattern, options: .regularExpression) != nil
    }

    private static func removingMarkup(_ html: String) -> String {
        var text = html
        let replacements: [(pattern: String, replacement: String)] = [
            (#"(?s)<!--.*?-->"#, ""),
            (#"(?is)<(script|style)\b[^>]*>.*?</\1\s*>"#, ""),
            // Line breaks in HTML source are only whitespace; the tags decide where lines end.
            (#"\s+"#, " "),
            (#"(?i)</?(?:p|h[1-6]|blockquote|ul|ol|table)(?:\s[^<>]*)?>"#, "\n\n"),
            (#"(?i)<br(?:\s[^<>]*)?/?>|</(?:div|li|tr)\s*>"#, "\n"),
            (tagPattern, "")
        ]
        for (pattern, replacement) in replacements {
            text = text.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        return text
    }

    // MARK: - Entities

    private static let namedEntities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
        "ndash": "\u{2013}", "mdash": "\u{2014}", "hellip": "\u{2026}",
        "lsquo": "\u{2018}", "rsquo": "\u{2019}", "ldquo": "\u{201C}", "rdquo": "\u{201D}",
        "copy": "\u{00A9}", "reg": "\u{00AE}", "trade": "\u{2122}"
    ]

    private static let entityRegex = try? NSRegularExpression(
        pattern: #"&(#[0-9]{1,7}|#[xX][0-9a-fA-F]{1,6}|[a-zA-Z][a-zA-Z0-9]{1,10});"#
    )

    /// One pass, so "&amp;lt;" becomes "&lt;" rather than "<".
    private static func decodingEntities(_ text: String) -> String {
        guard text.contains("&"), let entityRegex else { return text }
        let source = text as NSString
        var result = ""
        var cursor = 0
        for match in entityRegex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            let body = source.substring(with: match.range(at: 1))
            guard let decoded = decodedEntity(body) else { continue }
            result += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            result += decoded
            cursor = match.range.location + match.range.length
        }
        result += source.substring(from: cursor)
        return result
    }

    private static func decodedEntity(_ body: String) -> String? {
        guard body.hasPrefix("#") else { return namedEntities[body] }
        let digits = body.dropFirst()
        let codePoint = digits.hasPrefix("x") || digits.hasPrefix("X")
            ? UInt32(digits.dropFirst(), radix: 16)
            : UInt32(digits, radix: 10)
        guard let codePoint, let scalar = Unicode.Scalar(codePoint) else { return nil }
        let isControl = codePoint < 0x20 && !["\t", "\n", "\r"].contains(scalar)
        return isControl ? nil : String(scalar)
    }

    // MARK: - Whitespace

    /// Trims every line, collapses repeated spaces, and keeps at most one blank line between paragraphs.
    private static func normalizingWhitespace(_ text: String) -> String {
        let lines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .components(separatedBy: "\n")

        var output: [String] = []
        var pendingBlankLine = false
        for line in lines {
            let trimmed = line
                .replacingOccurrences(of: #"[ \t]{2,}"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                pendingBlankLine = !output.isEmpty
                continue
            }
            if pendingBlankLine {
                output.append("")
                pendingBlankLine = false
            }
            output.append(trimmed)
        }
        return output.joined(separator: "\n")
    }
}
