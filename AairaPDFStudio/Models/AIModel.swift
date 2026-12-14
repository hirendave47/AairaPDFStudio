import Foundation

struct AIModel: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let ownedBy: String?
    let modelType: String?
    let maxModelLen: Int?

    var displayName: String { id }
    var isVisionCapable: Bool {
        guard let type = modelType?.lowercased() else { return false }
        return type.contains("vlm") || type.contains("vision") || type.contains("image")
    }
    var contextLabel: String {
        guard let length = maxModelLen, length > 0 else { return "context unknown" }
        if length >= 1000 { return "\(length / 1024)k context" }
        return "\(length) context"
    }
}

struct AIConfig: Codable, Equatable, Sendable {
    var baseURLString: String = "http://127.0.0.1:8000/v1"
    var reasoningModel: String = "unsloth_Qwen4-35B-A3B-UD-MLX-4bit"
    var visionModel: String = ""
    var apiKey: String = ""
    var contextLength: Int = 32768
    var temperature: Double = 0.15
    var maxTokens: Int = 4096
    var timeout: Double = 180
    var streamingEnabled: Bool = false
    var useStructuredOutput: Bool = true

    var baseURL: URL? {
        URL(string: baseURLString.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

struct ChatMessage: Codable, Sendable {
    let role: String
    let content: String

    static func system(_ text: String) -> ChatMessage { .init(role: "system", content: text) }
    static func user(_ text: String) -> ChatMessage { .init(role: "user", content: text) }
    static func assistant(_ text: String) -> ChatMessage { .init(role: "assistant", content: text) }
}

struct ChatUsage: Codable, Sendable {
    let promptTokens: Int?
    let completionTokens: Int?
    let totalTokens: Int?
}

struct ChatResult: Sendable {
    let content: String
    let model: String
    let usage: ChatUsage?
    let duration: Double
    let usedStructuredOutput: Bool
}
