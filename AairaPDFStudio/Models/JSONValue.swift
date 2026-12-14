import Foundation

/// A JSON value usable for dynamic payloads (engine requests, plan parameters).
enum JSONValue: Codable, Equatable, Sendable {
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
        if let value = try? container.decode(Int.self) {
            self = .single(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([Int].self) {
            self = .list(value)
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
        case .string(let value): return value == "all" ? "All pages" : value
        case .list(let values): return "Pages " + values.map(String.init).joined(separator: ", ")
        }
    }

    /// Resolves the selection against a page count, clamping nothing.
    func pageNumbers(pageCount: Int) -> [Int] {
        switch self {
        case .single(let value):
            return (1...max(1, pageCount)).contains(value) ? [value] : []
        case .list(let values):
            return values.filter { (1...max(1, pageCount)).contains($0) }
        case .string(let text):
            let trimmed = text.trimmingCharacters(in: .whitespaces).lowercased()
            if trimmed.isEmpty || trimmed == "all" {
                return Array(1...max(1, pageCount))
            }
            if trimmed == "odd" { return (1...max(1, pageCount)).filter { $0 % 2 == 1 } }
            if trimmed == "even" { return (1...max(1, pageCount)).filter { $0 % 2 == 0 } }
            var pages: [Int] = []
            for chunk in trimmed.replacingOccurrences(of: " ", with: "").split(separator: ",") {
                let parts = chunk.split(separator: "-")
                if parts.count == 2, let start = Int(parts[0]), let end = Int(parts[1]), start <= end {
                    pages.append(contentsOf: start...end)
                } else if let number = Int(chunk) {
                    pages.append(number)
                }
            }
            let valid = Set(1...max(1, pageCount))
            return pages.filter { valid.contains($0) }
        }
    }
}
