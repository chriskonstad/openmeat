import Foundation
import Security
import ThermoWorksCloud

/// What we persist to resume a session without asking for the password again.
struct StoredSession: Codable, Equatable {
    var credentials: AuthCredentials
    var project: ThermoWorksProject
}

/// What we persist for the official Integrations API key login.
struct StoredAPIKeySession: Codable, Equatable {
    var apiKey: String
    var baseURL: URL
    var account: APIKeyAccount
}

protocol CredentialStoring: Sendable {
    func load() -> StoredSession?
    func save(_ session: StoredSession)
    func clear()
    func loadAPIKey() -> StoredAPIKeySession?
    func saveAPIKey(_ session: StoredAPIKeySession)
    func clearAPIKey()
}

/// Keychain-backed (generic password, this device only).
struct KeychainCredentialStore: CredentialStoring {
    var service = "org.openmeat.OpenMEAT.thermoworks"
    var account = "session"
    var apiKeyAccount = "apiKey"

    private func query(account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private func loadValue<T: Decodable>(account: String, as type: T.Type) -> T? {
        var q = query(account: account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private func saveValue<T: Encodable>(_ value: T, account: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        let query = query(account: account)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        if SecItemUpdate(query as CFDictionary, attributes as CFDictionary) == errSecItemNotFound {
            SecItemAdd(query.merging(attributes) { $1 } as CFDictionary, nil)
        }
    }

    private func clearValue(account: String) {
        SecItemDelete(query(account: account) as CFDictionary)
    }

    func load() -> StoredSession? { loadValue(account: account, as: StoredSession.self) }
    func save(_ session: StoredSession) { saveValue(session, account: account) }
    func clear() { clearValue(account: account) }

    func loadAPIKey() -> StoredAPIKeySession? { loadValue(account: apiKeyAccount, as: StoredAPIKeySession.self) }
    func saveAPIKey(_ session: StoredAPIKeySession) { saveValue(session, account: apiKeyAccount) }
    func clearAPIKey() { clearValue(account: apiKeyAccount) }
}

final class InMemoryCredentialStore: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var session: StoredSession?
    private var apiKeySession: StoredAPIKeySession?

    init(_ session: StoredSession? = nil) { self.session = session }

    func load() -> StoredSession? { lock.withLock { session } }
    func save(_ session: StoredSession) { lock.withLock { self.session = session } }
    func clear() { lock.withLock { session = nil } }

    func loadAPIKey() -> StoredAPIKeySession? { lock.withLock { apiKeySession } }
    func saveAPIKey(_ session: StoredAPIKeySession) { lock.withLock { self.apiKeySession = session } }
    func clearAPIKey() { lock.withLock { apiKeySession = nil } }
}
