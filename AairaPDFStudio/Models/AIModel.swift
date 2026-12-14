import Foundation

struct AIModel: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let ownedBy: String?
    let modelType: String?
    let maxModelLen: Int?

    enum CodingKeys: String, CodingKey {
        case id
        case ownedBy = "owned_by"
        case modelType = "model_type"
        case maxModelLen = "max_model_len"
    }

    var displayName: String { id }

    var isVisionCapable: Bool {
        let type = modelType?.lowercased() ?? ""
        if type.contains("vlm") || type.contains("vision") || type.contains("image") || type.contains("multimodal") {
            return true
        }
        // Fallback hint only when the server omits model_type metadata.
        if type.isEmpty {
            let loweredID = id.lowercased()
            return loweredID.contains("-vl") || loweredID.contains("_vl") || loweredID.contains("vision")
        }
        return false
    }

    var contextLabel: String {
        guard let length = maxModelLen, length > 0 else { return "context unknown" }
        if length >= 1024 { return "\(length / 1024)k context" }
        return "\(length) context"
    }
}

struct AIConfig: Codable, Equatable, Sendable {
    var baseURLString: String = "http://127.0.0.1:8000/v1"
    var reasoningModel: String = ""
    var visionModel: String = ""
    var apiKey: String = ""

    enum CodingKeys: String, CodingKey {
        case baseURLString, reasoningModel, visionModel, apiKey
    }

    init(baseURLString: String = "http://127.0.0.1:8000/v1",
         reasoningModel: String = "",
         visionModel: String = "",
         apiKey: String = "") {
        self.baseURLString = baseURLString
        self.reasoningModel = reasoningModel
        self.visionModel = visionModel
        self.apiKey = apiKey
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        baseURLString = (try? c.decode(String.self, forKey: .baseURLString)) ?? "http://127.0.0.1:8000/v1"
        reasoningModel = (try? c.decode(String.self, forKey: .reasoningModel)) ?? ""
        visionModel = (try? c.decode(String.self, forKey: .visionModel)) ?? ""
        apiKey = (try? c.decode(String.self, forKey: .apiKey)) ?? ""
    }

    var baseURL: URL? {
        URL(string: baseURLString.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

struct ChatMessage: Codable, Sendable {
    let role: String
    let content: String
    let imageDataURLs: [String]

    init(role: String, content: String, imageDataURLs: [String] = []) {
        self.role = role
        self.content = content
        self.imageDataURLs = imageDataURLs
    }

    static func system(_ text: String) -> ChatMessage { .init(role: "system", content: text) }
    static func user(_ text: String, images: [String] = []) -> ChatMessage {
        .init(role: "user", content: text, imageDataURLs: images)
    }
    static func assistant(_ text: String) -> ChatMessage { .init(role: "assistant", content: text) }

    var hasImages: Bool { !imageDataURLs.isEmpty }

    func toAPIDictionary() -> [String: Any] {
        guard !imageDataURLs.isEmpty else {
            return ["role": role, "content": content]
        }
        var parts: [[String: Any]] = [["type": "text", "text": content]]
        for url in imageDataURLs {
            parts.append(["type": "image_url", "image_url": ["url": url]])
        }
        return ["role": role, "content": parts]
    }
}

struct ChatUsage: Codable, Equatable, Sendable {
    let promptTokens: Int?
    let completionTokens: Int?
    let totalTokens: Int?

    enum CodingKeys: String, CodingKey {
        case promptTokens = "prompt_tokens"
        case completionTokens = "completion_tokens"
        case totalTokens = "total_tokens"
    }
}

struct ChatResult: Sendable {
    let content: String
    let model: String
    let usage: ChatUsage?
    let duration: Double
    let usedStructuredOutput: Bool
    let finishReason: String?

    init(content: String,
         model: String,
         usage: ChatUsage?,
         duration: Double,
         usedStructuredOutput: Bool,
         finishReason: String? = nil) {
        self.content = content
        self.model = model
        self.usage = usage
        self.duration = duration
        self.usedStructuredOutput = usedStructuredOutput
        self.finishReason = finishReason
    }
}
