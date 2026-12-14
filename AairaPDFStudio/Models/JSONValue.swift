import Foundation

/// A JSON value usable for dynamic payloads (engine requests, plan parameters, form values).
enum JSONValue: Codable, Equatable, Hashable, Sendable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case object([String: JSONValue])
    case array([JSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container,
                                                   debugDescription: "Unsupported JSON value")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var displayString: String {
        switch self {
        case .string(let value): return value
        case .int(let value): return String(value)
        case .double(let value): return String(value)
        case .bool(let value): return value ? "true" : "false"
        case .null: return ""
        case .array(let values): return values.map(\.displayString).joined(separator: ", ")
        case .object(let dict): return "\(dict.count) field(s)"
        }
    }

    var intValue: Int? {
        switch self {
        case .int(let value): return value
        case .double(let value): return Int(value)
        case .string(let value): return Int(value)
        default: return nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case .double(let value): return value
        case .int(let value): return Double(value)
        case .string(let value): return Double(value)
        default: return nil
        }
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    subscript(key: String) -> JSONValue? {
        objectValue?[key]
    }

    static func from(_ value: Any) -> JSONValue {
        switch value {
        case let value as String: return .string(value)
        case let value as Bool: return .bool(value)
        case let value as Int: return .int(value)
        case let value as Double: return .double(value)
        case let value as [Any]: return .array(value.map { JSONValue.from($0) })
        case let value as [String: Any]:
            return .object(value.mapValues { JSONValue.from($0) })
        default: return .null
        }
    }

    var rawObject: Any {
        switch self {
        case .string(let value): return value
        case .int(let value): return value
        case .double(let value): return value
        case .bool(let value): return value
        case .object(let value): return value.mapValues { $0.rawObject }
        case .array(let value): return value.map { $0.rawObject }
        case .null: return NSNull()
        }
    }
}

/// A page selection that may be an int, a range string, or an array of ints.
enum PageSpec: Codable, Equatable, Hashable, Sendable {
    case single(Int)
    case string(String)
    case list([Int])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if (try? container.decode(Bool.self)) != nil {
            throw DecodingError.dataCorruptedError(in: container,
                                                   debugDescription: "Unsupported boolean page spec")
        } else if let value = try? container.decode(Int.self) {
            self = .single(value)
        } else if let value = try? container.decode(Double.self), value.isFinite, value.rounded() == value {
            self = .single(Int(value))
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([Int].self) {
            self = .list(value)
        } else if let rawList = try? container.decode([JSONValue].self) {
            var ints: [Int] = []
            ints.reserveCapacity(rawList.count)
            for item in rawList {
                switch item {
                case .int(let n):
                    ints.append(n)
                case .double(let d) where d.isFinite && d.rounded() == d:
                    ints.append(Int(d))
                case .string(let s):
                    let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let n = Int(trimmed) {
                        ints.append(n)
                    } else if let d = Double(trimmed), d.isFinite, d.rounded() == d {
                        ints.append(Int(d))
                    } else {
                        throw DecodingError.dataCorruptedError(in: container,
                                                               debugDescription: "Unsupported page spec element “\(s)”")
                    }
                default:
                    throw DecodingError.dataCorruptedError(in: container,
                                                           debugDescription: "Unsupported page spec element")
                }
            }
            self = .list(ints)
        } else {
            throw DecodingError.dataCorruptedError(in: container,
                                                   debugDescription: "Unsupported page spec")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .single(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .list(let value): try container.encode(value)
        }
    }

    var displayLabel: String {
        switch self {
        case .single(let value): return "Page \(value)"
        case .string(let value): return value.lowercased() == "all" ? "All pages" : value
        case .list(let values): return "Pages " + values.map(String.init).joined(separator: ", ")
        }
    }

    var editableText: String {
        switch self {
        case .single(let value): return String(value)
        case .string(let value): return value
        case .list(let values): return values.map(String.init).joined(separator: ", ")
        }
    }

    static func fromUserInput(_ raw: String) -> PageSpec? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let number = Int(trimmed) {
            return .single(number)
        }
        return .string(trimmed)
    }

    /// Parses requested numbers alongside any out-of-range or malformed entries.
    func resolve(pageCount: Int) -> (valid: [Int], outOfRange: [Int], malformed: [String]) {
        guard pageCount > 0 else { return ([], [], ["empty document"]) }
        let bounds = 1...pageCount
        var valid: [Int] = []
        var outOfRange: [Int] = []
        var malformed: [String] = []
        var seen = Set<Int>()

        func accept(_ number: Int) {
            if bounds.contains(number) {
                if seen.insert(number).inserted { valid.append(number) }
            } else if !outOfRange.contains(number) {
                outOfRange.append(number)
            }
        }

        switch self {
        case .single(let value):
            accept(value)
        case .list(let values):
            if values.isEmpty { malformed.append("empty list") }
            for value in values { accept(value) }
        case .string(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmed.isEmpty || trimmed == "all" {
                return (Array(bounds), [], [])
            }
            if trimmed == "odd" { return (Array(bounds).filter { $0 % 2 == 1 }, [], []) }
            if trimmed == "even" { return (Array(bounds).filter { $0 % 2 == 0 }, [], []) }
            for chunk in trimmed.replacingOccurrences(of: " ", with: "").split(separator: ",") {
                if chunk.contains("-") {
                    let parts = chunk.split(separator: "-", omittingEmptySubsequences: false)
                    if parts.count == 2, let start = Int(parts[0]), let end = Int(parts[1]), start <= end {
                        for number in start...end { accept(number) }
                    } else {
                        malformed.append(String(chunk))
                    }
                } else if let number = Int(chunk) {
                    accept(number)
                } else {
                    malformed.append(String(chunk))
                }
            }
        }
        return (valid.sorted(), outOfRange.sorted(), malformed)
    }

    /// Resolves only the valid 1-based page numbers without silently expanding invalid values.
    func pageNumbers(pageCount: Int) -> [Int] {
        resolve(pageCount: pageCount).valid
    }
}

/// String- and escape-aware extraction and lightweight syntax recovery for JSON returned by local LLMs.
enum JSONExtraction {
    private static let closedReasoningPatterns: [String] = [
        #"(?is)<think\b[^>]*>.*?</think>"#,
        #"(?is)<thought\b[^>]*>.*?</thought>"#,
        #"(?is)<thinking\b[^>]*>.*?</thinking>"#,
        #"(?is)<\|thought\|>.*?<\|/thought\|>"#,
        #"(?is)<\|channel\|>\s*analysis\s*<\|message\|>.*?(?:<\|end\|>|<\|start\|>assistant<\|channel\|>\s*final\s*<\|message\|>)"#
    ]

    private static let unclosedReasoningMarkers: [String] = [
        "<think", "<thought", "<thinking", "<|thought|"
    ]

    /// Removes reasoning/thought tags emitted inline by reasoning models.
    static func stripReasoningTags(_ text: String) -> String {
        var result = normalizePrefixCharacters(text)
        for pattern in closedReasoningPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(result.startIndex..<result.endIndex, in: result)
                result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "\n")
            }
        }
        let lowered = result.lowercased()
        for marker in unclosedReasoningMarkers {
            if let range = lowered.range(of: marker) {
                result = String(result[..<range.lowerBound])
                break
            }
        }
        return result
            .replacingOccurrences(of: "<|channel|>final<|message|>", with: "")
            .replacingOccurrences(of: "<|return|>", with: "")
            .replacingOccurrences(of: "<|end|>", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Returns candidate balanced JSON object/array strings ordered from highest priority (last
    /// fenced block / last top-level value outside reasoning tags) to lowest.
    static func candidateStrings(from raw: String, includeReasoningFallback: Bool = false) -> [String] {
        let stripped = stripReasoningTags(raw)
        var ordered: [String] = []
        var seen = Set<String>()

        func appendUnique(_ value: String) {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return }
            ordered.append(trimmed)
        }

        // Prefer content inside explicit markdown code fences (last block first).
        for block in fencedCodeBlocks(in: stripped).reversed() {
            let balanced = balancedJSONValues(in: block)
            if balanced.isEmpty {
                appendUnique(block)
            } else {
                for item in balanced.reversed() { appendUnique(item) }
            }
        }

        // Then scan top-level balanced JSON objects/arrays in the stripped response (last first).
        for item in balancedJSONValues(in: stripped).reversed() {
            appendUnique(item)
        }

        if includeReasoningFallback {
            let full = normalizePrefixCharacters(raw)
            if full != stripped {
                for block in fencedCodeBlocks(in: full).reversed() {
                    for item in balancedJSONValues(in: block).reversed() {
                        appendUnique(item)
                    }
                }
                for item in balancedJSONValues(in: full).reversed() {
                    appendUnique(item)
                }
            }
        }

        return ordered
    }

    /// Parses a JSON snippet directly, falling back to trailing-comma removal and escaping raw
    /// control characters inside string literals when strict parsing fails.
    static func parseJSONData(_ candidate: String) -> (object: Any, data: Data)? {
        if let rawData = candidate.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: rawData, options: []),
           object is [String: Any] || object is [Any] {
            return (object, rawData)
        }
        let repaired = repairJSONSyntax(candidate)
        if repaired != candidate,
           let repairedData = repaired.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: repairedData, options: []),
           object is [String: Any] || object is [Any] {
            return (object, repairedData)
        }
        return nil
    }

    /// Returns the preferred balanced JSON object string in `text` (string- and escape-aware).
    static func preferredJSONObject(in text: String, requirePlanKey: Bool = false) -> String? {
        let candidates = candidateStrings(from: text, includeReasoningFallback: true)
        var fallbackObject: String?
        let planKeys = ["operations", "plan", "modification_plan", "modificationPlan"]
        for candidate in candidates {
            guard candidate.hasPrefix("{"), let parsed = parseJSONData(candidate),
                  let dict = parsed.object as? [String: Any] else { continue }
            if planKeys.contains(where: { dict[$0] != nil }) {
                return String(data: parsed.data, encoding: .utf8) ?? candidate
            }
            if !requirePlanKey && fallbackObject == nil && !dict.isEmpty {
                fallbackObject = String(data: parsed.data, encoding: .utf8) ?? candidate
            }
        }
        return fallbackObject
    }

    /// Returns the last balanced JSON object in `text`, tolerating braces inside string literals.
    static func lastJSONObject(in text: String) -> String? {
        if let parsed = preferredJSONObject(in: text, requirePlanKey: false) {
            return parsed
        }
        let normalized = normalizePrefixCharacters(text)
        for item in balancedJSONValues(in: normalized).reversed() where item.hasPrefix("{") && item.contains(":") {
            return item
        }
        return nil
    }

    /// Returns the best candidate JSON string for display or single-shot extraction.
    static func extractPrimaryJSON(from content: String) -> String {
        let candidates = candidateStrings(from: content, includeReasoningFallback: false)
        let planKeys = ["operations", "plan", "modification_plan", "modificationPlan"]
        var firstValid: String?
        for candidate in candidates {
            if let parsed = parseJSONData(candidate) {
                let text = String(data: parsed.data, encoding: .utf8) ?? candidate
                if let dict = parsed.object as? [String: Any],
                   planKeys.contains(where: { dict[$0] != nil }) || dict["type"] is String {
                    return text
                }
                if firstValid == nil {
                    firstValid = text
                }
            }
        }
        if let firstValid { return firstValid }
        if let firstBalanced = candidates.first { return repairJSONSyntax(firstBalanced) }
        let stripped = stripReasoningTags(content)
        return stripped.isEmpty ? normalizePrefixCharacters(content) : stripped
    }

    /// Scans `text` for top-level balanced `{...}` and `[...]` segments while honoring JSON quotes
    /// and backslash escapes.
    static func balancedJSONValues(in text: String) -> [String] {
        let scalars = Array(text.unicodeScalars)
        var results: [String] = []
        var stack: [UnicodeScalar] = []
        var startIndex: Int?
        var inString = false
        var escaped = false

        for i in scalars.indices {
            let scalar = scalars[i]
            if inString {
                if escaped {
                    escaped = false
                } else if scalar == "\\" {
                    escaped = true
                } else if scalar == "\"" {
                    inString = false
                }
                continue
            }

            if scalar == "\"" {
                if startIndex != nil {
                    inString = true
                }
                continue
            }

            if scalar == "{" || scalar == "[" {
                if stack.isEmpty {
                    startIndex = i
                }
                stack.append(scalar)
            } else if scalar == "}" || scalar == "]" {
                guard let opener = stack.last else { continue }
                let matches = (opener == "{" && scalar == "}") || (opener == "[" && scalar == "]")
                if matches {
                    stack.removeLast()
                    if stack.isEmpty, let start = startIndex {
                        let slice = String(String.UnicodeScalarView(scalars[start...i]))
                        results.append(slice)
                        startIndex = nil
                    }
                } else {
                    stack.removeAll()
                    startIndex = nil
                }
            }
        }
        return results
    }

    /// Removes trailing commas before `}` / `]` outside strings and escapes raw control characters
    /// (newlines, carriage returns, tabs) embedded inside quoted JSON strings.
    static func repairJSONSyntax(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        var output = String.UnicodeScalarView()
        output.reserveCapacity(scalars.count)
        var inString = false
        var escaped = false

        for i in scalars.indices {
            let scalar = scalars[i]
            if inString {
                if escaped {
                    output.append(scalar)
                    escaped = false
                } else if scalar == "\\" {
                    output.append(scalar)
                    escaped = true
                } else if scalar == "\"" {
                    output.append(scalar)
                    inString = false
                } else if scalar == "\n" {
                    output.append("\\")
                    output.append("n")
                } else if scalar == "\r" {
                    output.append("\\")
                    output.append("r")
                } else if scalar == "\t" {
                    output.append("\\")
                    output.append("t")
                } else {
                    output.append(scalar)
                }
                continue
            }

            if scalar == "\"" {
                inString = true
                output.append(scalar)
            } else if scalar == "," {
                var lookahead = i + 1
                while lookahead < scalars.count,
                      scalars[lookahead] == " " || scalars[lookahead] == "\t"
                        || scalars[lookahead] == "\n" || scalars[lookahead] == "\r" {
                    lookahead += 1
                }
                if lookahead < scalars.count,
                   scalars[lookahead] == "}" || scalars[lookahead] == "]" {
                    continue
                }
                output.append(scalar)
            } else {
                output.append(scalar)
            }
        }
        return String(output)
    }

    private static func fencedCodeBlocks(in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"(?s)```[^\n`]*\r?\n(.*?)```"#) else {
            return []
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard let bodyRange = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[bodyRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private static func normalizePrefixCharacters(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{FEFF}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
