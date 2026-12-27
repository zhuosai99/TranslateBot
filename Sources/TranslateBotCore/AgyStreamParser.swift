import Foundation

public enum AgyStreamEvent: Sendable, Equatable {
    case initialized(model: String?, conversationID: String?)
    case delta(String)
    case completed(text: String, durationSeconds: Double?)
    case failed(message: String, durationSeconds: Double?)
    case ignored
}

public enum AgyStreamParser {
    private static let glogLineRegex = try! NSRegularExpression(
        pattern: #"^(?:[IWEF]\d{4}\s+\d{2}:\d{2}:\d{2}|ERROR:\s+logging before)"#,
        options: []
    )

    public static func buildPrompt(text: String, targetLanguage: String = "Simplified Chinese") -> String {
        let target = targetLanguage == "Simplified Chinese" ? "Simplified Chinese" : targetLanguage
        return """
        Translate to \(target) only. Fix broken line wraps, preserve lists/paragraphs, no preamble/quotes/fences.
        <source_text>
        \(text)
        </source_text>
        """
    }

    /// Encodes a single NDJSON user turn line for `agy --input-format stream-json`.
    /// Verified schema: `{"event":"user","message":{"content":"<prompt>"}}`
    public static func encodeUserMessageLine(prompt: String) throws -> Data {
        let payload: [String: Any] = [
            "event": "user",
            "message": [
                "content": prompt
            ]
        ]
        var data = try JSONSerialization.data(withJSONObject: payload, options: [])
        data.append(0x0A) // '\n'
        return data
    }

    public static func parseLine(_ rawLine: String) -> AgyStreamEvent {
        let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .ignored
        }

        if trimmed.hasPrefix("{"),
           let data = trimmed.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            return parseJSON(json)
        }

        // Ignore noisy glog lines if they ever appear on stdout
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        if glogLineRegex.firstMatch(in: trimmed, options: [], range: range) != nil {
            return .ignored
        }

        // Resilient plain-text fallback
        return .delta(line)
    }

    public static func sanitizeOutput(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        // Strip accidental single wrapping markdown fence if present
        if text.hasPrefix("```") && text.hasSuffix("```") {
            let lines = text.components(separatedBy: "\n")
            if lines.count >= 2 {
                let inner = lines.dropFirst().dropLast().joined(separator: "\n")
                text = inner.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        // Strip accidental wrapping <translation> tags if present
        if text.hasPrefix("<translation>") && text.hasSuffix("</translation>") {
            text = String(text.dropFirst("<translation>".count).dropLast("</translation>".count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return text
    }

    private static func parseJSON(_ json: [String: Any]) -> AgyStreamEvent {
        let eventName = (json["event"] as? String)?.lowercased()
            ?? (json["type"] as? String)?.lowercased()
            ?? ""

        switch eventName {
        case "init":
            let payload = (json["init"] as? [String: Any]) ?? json
            let model = payload["model"] as? String
            let conversationID = (json["conversation_id"] as? String) ?? (payload["conversation_id"] as? String)
            return .initialized(model: model, conversationID: conversationID)

        case "step_update":
            let payload = (json["step_update"] as? [String: Any]) ?? json
            if let stepType = (payload["step_type"] as? String)?.lowercased(),
               stepType != "agent_response"
            {
                return .ignored
            }
            if let delta = extractDelta(from: payload), !delta.isEmpty {
                return .delta(delta)
            }
            return .ignored

        case "result":
            let payload = (json["result"] as? [String: Any]) ?? json
            let duration = extractDouble(payload["duration_seconds"]) ?? extractDouble(json["duration_seconds"])
            let status = (payload["status"] as? String)?.uppercased()

            if let errorMessage = extractErrorMessage(from: payload) ?? extractErrorMessage(from: json) {
                return .failed(message: errorMessage, durationSeconds: duration)
            }

            if let status, status != "SUCCESS" && status != "OK" {
                return .failed(message: "翻译失败（状态：\(status)）", durationSeconds: duration)
            }

            let response = (payload["response"] as? String)
                ?? (payload["text"] as? String)
                ?? (payload["output"] as? String)
                ?? ""
            return .completed(text: response, durationSeconds: duration)

        case "error":
            let message = extractErrorMessage(from: json) ?? "agy CLI 返回错误"
            let duration = extractDouble(json["duration_seconds"])
            return .failed(message: message, durationSeconds: duration)

        default:
            // Defensively check for direct delta/response/error fields
            if let errorMessage = extractErrorMessage(from: json) {
                return .failed(message: errorMessage, durationSeconds: extractDouble(json["duration_seconds"]))
            }
            if let delta = extractDelta(from: json), !delta.isEmpty {
                return .delta(delta)
            }
            return .ignored
        }
    }

    private static func extractDelta(from dict: [String: Any]) -> String? {
        if let textDelta = dict["text_delta"] as? String {
            return textDelta
        }
        if let delta = dict["delta"] as? String {
            return delta
        }
        if let text = dict["text"] as? String {
            return text
        }
        return nil
    }

    private static func extractErrorMessage(from dict: [String: Any]) -> String? {
        if let errorString = dict["error"] as? String {
            let trimmed = errorString.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        if let errorObject = dict["error"] as? [String: Any] {
            if let msg = errorObject["message"] as? String, !msg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return msg.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let detail = errorObject["error"] as? String, !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return detail.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if let errorMessage = dict["error_message"] as? String {
            let trimmed = errorMessage.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    private static func extractDouble(_ value: Any?) -> Double? {
        if let d = value as? Double {
            return d
        }
        if let n = value as? NSNumber {
            return n.doubleValue
        }
        return nil
    }
}

public struct AgyStreamAccumulator: Sendable {
    public private(set) var sawStructuredEvent = false
    public private(set) var structuredText = ""
    public private(set) var plainTextLines: [String] = []
    public private(set) var terminalEvent: AgyStreamEvent?

    public init() {}

    public mutating func ingestLine(_ rawLine: String) -> AgyStreamEvent {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        let isJSONLine = trimmed.hasPrefix("{")
        let event = AgyStreamParser.parseLine(rawLine)

        switch event {
        case .initialized:
            sawStructuredEvent = true
        case .delta(let text):
            if isJSONLine {
                sawStructuredEvent = true
                structuredText += text
            } else {
                plainTextLines.append(text)
            }
        case .completed, .failed:
            sawStructuredEvent = true
            terminalEvent = event
        case .ignored:
            break
        }
        return event
    }

    public func fallbackText() -> String {
        if sawStructuredEvent && !structuredText.isEmpty {
            return AgyStreamParser.sanitizeOutput(structuredText)
        }
        return AgyStreamParser.sanitizeOutput(plainTextLines.joined(separator: "\n"))
    }
}
