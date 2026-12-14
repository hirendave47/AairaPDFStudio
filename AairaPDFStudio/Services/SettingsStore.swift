import Foundation
import Security

struct KeychainStore {
    static let service = "studio.aaira.pdfstudio"

    static func set(_ value: String, account: String) {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        guard !value.isEmpty else { return }
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(attributes as CFDictionary, nil)
    }

    static func get(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

@MainActor
final class SettingsStore: ObservableObject {
    @Published var settings: AppSettings {
        didSet {
            AppLogger.storeDocumentText = settings.storeDocumentTextInLogs
            persist()
        }
    }

    private let defaultsKey = "aaira.settings.v1"
    private let apiKeyAccount = "omlx.api-key"

    init() {
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) {
            var loaded = decoded
            loaded.ai.apiKey = KeychainStore.get(account: apiKeyAccount) ?? ""
            settings = loaded
        } else {
            var fresh = AppSettings()
            fresh.ai.apiKey = KeychainStore.get(account: apiKeyAccount) ?? ""
            settings = fresh
        }
        AppLogger.storeDocumentText = settings.storeDocumentTextInLogs
    }

    func persist() {
        var sanitized = settings
        sanitized.ai.apiKey = ""
        if let data = try? JSONEncoder().encode(sanitized) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
        KeychainStore.set(settings.ai.apiKey, account: apiKeyAccount)
    }

    func update(_ mutate: (inout AppSettings) -> Void) {
        var copy = settings
        mutate(&copy)
        settings = copy
    }
}
