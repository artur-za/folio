import Foundation
import Observation
import Security

protocol AIKeyVault: Sendable {
    func read() async throws -> String?
    func write(_ value: String) async throws
    func remove() async throws
}

/// Use the login keychain: Folio's standalone, ad-hoc-signed macOS build has no keychain access group.
actor AIKeychain: AIKeyVault {
    private let service: String
    init(service: String = "studio.folio.references.openai") { self.service = service }

    private var item: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "api-key"]
    }

    func read() throws -> String? {
        var query = item
        query[kSecMatchLimit] = kSecMatchLimitOne
        query[kSecReturnData] = true
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw ConnectionError.keychain(status) }
        guard let data = value as? Data, let key = String(data: data, encoding: .utf8), !key.isEmpty else {
            throw ConnectionError.missingKey
        }
        return key
    }

    func write(_ value: String) throws {
        let data = Data(value.utf8)
        let updates: [CFString: Any] = [kSecValueData: data]
        var status = SecItemUpdate(item as CFDictionary, updates as CFDictionary)
        if status == errSecItemNotFound {
            var attributes = item
            attributes[kSecValueData] = data
            attributes[kSecAttrLabel] = "Folio · OpenAI API"
            status = SecItemAdd(attributes as CFDictionary, nil)
            if status == errSecDuplicateItem { status = SecItemUpdate(item as CFDictionary, updates as CFDictionary) }
        }
        guard status == errSecSuccess else { throw ConnectionError.keychain(status) }
    }

    func remove() throws {
        let status = SecItemDelete(item as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw ConnectionError.keychain(status) }
    }
}

enum ConnectionError: LocalizedError {
    case missingKey, invalidKey, missingModel, unavailableModel([String]), busy, keychain(OSStatus)
    var errorDescription: String? {
        switch self {
        case .missingKey: "Введите API-ключ OpenAI."
        case .invalidKey: "Внутри API-ключа обнаружены пробелы или переносы строк."
        case .missingModel: "Укажите API ID модели."
        case .unavailableModel: "Указанный API ID отсутствует в списке моделей этого ключа. Выберите доступную модель."
        case .busy: "Folio сохраняет настройки подключения."
        case .keychain(let status): "Не удалось получить доступ к Связке ключей macOS (\(status))."
        }
    }
}

@MainActor @Observable
final class AIConnection {
    static let modelPreference = "openai.model"
    static let preferredModel = "gpt-6.1-terra"
    private static let revisionPreference = "openai.connectionRevision"
    private(set) var isConfigured: Bool
    private(set) var model: String
    private(set) var connectionRevision = 0
    private(set) var isSaving = false
    @ObservationIgnored var onConfigurationChange: (() -> Void)?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let vault: any AIKeyVault
    @ObservationIgnored private let client: any FolioAIClient
    @ObservationIgnored private var cachedKey: String?
    @ObservationIgnored private var updatingVault = false

    init(defaults: UserDefaults = .standard, client: any FolioAIClient = OpenAIClient(), vault: any AIKeyVault = AIKeychain()) {
        self.defaults = defaults
        self.vault = vault
        self.client = client
        let selection = defaults.string(forKey: Self.modelPreference) ?? ""
        isConfigured = !selection.isEmpty
        model = selection.isEmpty ? Self.preferredModel : selection
        connectionRevision = defaults.integer(forKey: Self.revisionPreference)
    }

    func credentials() async throws -> (key: String, model: String) {
        guard !updatingVault else { throw ConnectionError.busy }
        guard isConfigured else { throw ConnectionError.missingKey }
        if let cachedKey { return (cachedKey, model) }
        let revision = connectionRevision
        guard let key = try await vault.read() else { throw ConnectionError.missingKey }
        guard revision == connectionRevision, !updatingVault else { throw CancellationError() }
        cachedKey = key
        return (key, model)
    }

    private func resolvedKey(_ input: String) async throws -> String {
        let key = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty { return try await credentials().key }
        guard !key.contains(where: \.isWhitespace) else { throw ConnectionError.invalidKey }
        return key
    }

    func availableModels(key: String) async throws -> [String] {
        let value = try await resolvedKey(key)
        return try await client.models(key: value).sorted()
    }

    func connect(key input: String, model selection: String) async throws {
        guard !isSaving else { throw ConnectionError.busy }
        let selected = selection.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !selected.isEmpty else { throw ConnectionError.missingModel }
        isSaving = true
        defer { isSaving = false }
        let key = try await resolvedKey(input)
        let available = try await client.models(key: key)
        try Task.checkCancellation()
        guard available.contains(selected) else { throw ConnectionError.unavailableModel(available.sorted()) }
        if isConfigured, model == selected, key == cachedKey { return }
        try await changeCredentials { try await self.vault.write(key) }
        cachedKey = key
        model = selected
        defaults.set(selected, forKey: Self.modelPreference)
        isConfigured = true
        onConfigurationChange?()
    }

    func disconnect() async throws {
        guard !isSaving else { throw ConnectionError.busy }
        isSaving = true
        defer { isSaving = false }
        try await changeCredentials { try await self.vault.remove() }
        cachedKey = nil
        defaults.removeObject(forKey: Self.modelPreference)
        isConfigured = false
        model = Self.preferredModel
        onConfigurationChange?()
    }

    private func changeCredentials(_ change: () async throws -> Void) async throws {
        // Invalidate persisted jobs before replacing the secret, including across an interrupted launch.
        let next = connectionRevision &+ 1
        updatingVault = true
        defer { updatingVault = false }
        defaults.set(next, forKey: Self.revisionPreference)
        do {
            try await change()
            connectionRevision = next
        } catch {
            defaults.set(connectionRevision, forKey: Self.revisionPreference)
            throw error
        }
    }
}
