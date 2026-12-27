import Foundation

public enum TextFormatter {
    private static let blankLineSplitRegex = try! NSRegularExpression(
        pattern: #"\n[ \t]*\n+"#,
        options: []
    )

    private static let listLineStartRegex = try! NSRegularExpression(
        pattern: #"^(?:(?:\d+[.、)）])|(?:[（(]\d+[)）])|(?:[一二三四五六七八九十]+[、.])|(?:[-•*▪◦]\s+))"#,
        options: []
    )

    private static let gluedListMarkerRegex = try! NSRegularExpression(
        pattern: #"(?:^|(?<=[\s。！？：；.!?:;]))(\d+)([.、])(?=\s*\S)"#,
        options: []
    )

    private static let multiSpaceRegex = try! NSRegularExpression(
        pattern: #"[ \t]{2,}"#,
        options: []
    )

    private static let cjkPunctuationSet: Set<Unicode.Scalar> = [
        "，", "。", "、", "；", "：", "！", "？",
        "（", "）", "《", "》", "“", "”", "‘", "’",
        "「", "」", "『", "』", "【", "】", "—", "…"
    ]

    public static func formatParagraphs(_ raw: String) -> [String] {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{00AD}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !normalized.isEmpty else {
            return []
        }

        let rawBlocks = splitByBlankLines(normalized)
        var paragraphs: [String] = []

        for block in rawBlocks {
            let mergedLines = mergeSingleLineBreaks(in: block)
            for paragraph in mergedLines {
                let splitItems = splitGluedNumberedItems(in: paragraph)
                for item in splitItems {
                    let cleaned = collapseSpaces(item).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty {
                        paragraphs.append(cleaned)
                    }
                }
            }
        }

        return paragraphs
    }

    public static func cleanForCopy(_ raw: String) -> String {
        formatParagraphs(raw).joined(separator: "\n\n")
    }

    private static func splitByBlankLines(_ text: String) -> [String] {
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = blankLineSplitRegex.matches(in: text, options: [], range: fullRange)
        guard !matches.isEmpty else {
            return [text]
        }

        var blocks: [String] = []
        var currentStart = text.startIndex
        for match in matches {
            guard let swiftRange = Range(match.range, in: text) else { continue }
            let segment = String(text[currentStart..<swiftRange.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !segment.isEmpty {
                blocks.append(segment)
            }
            currentStart = swiftRange.upperBound
        }
        let trailing = String(text[currentStart..<text.endIndex])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !trailing.isEmpty {
            blocks.append(trailing)
        }
        return blocks
    }

    private static func mergeSingleLineBreaks(in block: String) -> [String] {
        let lines = block
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        guard !lines.isEmpty else { return [] }

        var result: [String] = []
        for line in lines {
            if result.isEmpty {
                result.append(line)
                continue
            }

            if startsWithListMarker(line) {
                result.append(line)
            } else {
                let lastIndex = result.count - 1
                result[lastIndex] = joinWrappedLines(result[lastIndex], line)
            }
        }
        return result
    }

    private static func startsWithListMarker(_ line: String) -> Bool {
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        guard let match = listLineStartRegex.firstMatch(in: line, options: [], range: range),
              let swiftRange = Range(match.range, in: line)
        else {
            return false
        }
        let matchedPrefix = String(line[swiftRange])
        // Avoid treating decimals like "3.14 is pi" as a list item: require whitespace after '.'
        if matchedPrefix.hasSuffix(".") {
            let afterIndex = swiftRange.upperBound
            guard afterIndex < line.endIndex, line[afterIndex].isWhitespace else {
                return false
            }
        }
        return true
    }

    private static func joinWrappedLines(_ previous: String, _ next: String) -> String {
        guard let prevScalar = previous.unicodeScalars.last,
              let nextScalar = next.unicodeScalars.first
        else {
            return previous + next
        }

        if isCJKOrCJKPunct(prevScalar) && isCJKOrCJKPunct(nextScalar) {
            return previous + next
        }
        if cjkPunctuationSet.contains(prevScalar) || cjkPunctuationSet.contains(nextScalar) {
            return previous + next
        }
        return previous + " " + next
    }

    private static func isCJKOrCJKPunct(_ scalar: Unicode.Scalar) -> Bool {
        if cjkPunctuationSet.contains(scalar) {
            return true
        }
        switch scalar.value {
        case 0x3400...0x4DBF,
             0x4E00...0x9FFF,
             0xF900...0xFAFF,
             0x3040...0x309F,
             0x30A0...0x30FF,
             0xAC00...0xD7AF,
             0x20000...0x2A6DF:
            return true
        default:
            return false
        }
    }

    private struct NumberedMarker {
        let number: Int
        let delimiter: String
        let start: String.Index
    }

    private static func splitGluedNumberedItems(in paragraph: String) -> [String] {
        let fullRange = NSRange(paragraph.startIndex..<paragraph.endIndex, in: paragraph)
        let matches = gluedListMarkerRegex.matches(in: paragraph, options: [], range: fullRange)
        guard !matches.isEmpty else {
            return [paragraph]
        }

        var candidates: [NumberedMarker] = []
        for match in matches {
            guard match.numberOfRanges >= 3,
                  let wholeRange = Range(match.range, in: paragraph),
                  let numRange = Range(match.range(at: 1), in: paragraph),
                  let delimRange = Range(match.range(at: 2), in: paragraph),
                  let number = Int(paragraph[numRange])
            else {
                continue
            }

            let delimiter = String(paragraph[delimRange])
            // For dot delimiter, require whitespace immediately after '.' so decimals/versions never split
            if delimiter == "." {
                let afterDot = delimRange.upperBound
                guard afterDot < paragraph.endIndex, paragraph[afterDot].isWhitespace else {
                    continue
                }
            }

            candidates.append(NumberedMarker(number: number, delimiter: delimiter, start: wholeRange.lowerBound))
        }

        guard candidates.count >= 2 else {
            return [paragraph]
        }

        // Find the longest valid monotonic list sequence (e.g. 1, 2, 3...) sharing a delimiter
        var splitPoints: [String.Index] = []
        for delimiter in [".", "、"] {
            let matching = candidates.filter { $0.delimiter == delimiter }
            guard matching.count >= 2 else { continue }

            var sequence: [NumberedMarker] = []
            for marker in matching {
                if let last = sequence.last {
                    if marker.number == last.number + 1 {
                        sequence.append(marker)
                    } else if sequence.count == 1 && marker.number == 1 {
                        sequence = [marker]
                    }
                } else {
                    sequence.append(marker)
                }
            }

            if sequence.count >= 2 && sequence.count > splitPoints.count {
                splitPoints = sequence.map(\.start)
            }
        }

        guard splitPoints.count >= 2 else {
            return [paragraph]
        }

        var segments: [String] = []
        let firstSplit = splitPoints[0]
        if firstSplit > paragraph.startIndex {
            let intro = String(paragraph[paragraph.startIndex..<firstSplit])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !intro.isEmpty {
                segments.append(intro)
            }
        }

        for idx in 0..<splitPoints.count {
            let start = splitPoints[idx]
            let end = (idx + 1 < splitPoints.count) ? splitPoints[idx + 1] : paragraph.endIndex
            let item = String(paragraph[start..<end])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !item.isEmpty {
                segments.append(item)
            }
        }

        return segments
    }

    private static func collapseSpaces(_ text: String) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return multiSpaceRegex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: " ")
    }
}
