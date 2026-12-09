import Foundation
import GWCore
import Security

/// API keys, one per server host, so a key saved for one server is never sent to another.
public protocol APIKeyStore: Sendable {
    func key(for host: String) throws -> String?
    /// Whether a key is saved, without reading it.
    func hasKey(for host: String) throws -> Bool
    func save(_ key: String, for host: String) throws
    func delete(for host: String) throws
    /// Deletes the key of every server, as Reset does.
    func deleteAll() throws
}

public enum APIKeyStoreError: LocalizedError, Equatable {
    case status(OSStatus)
    case unexpectedValue

    public var errorDescription: String? {
        switch self {
        case .status(let status):
            "The keychain returned an error: \(SecCopyErrorMessageString(status, nil) as String? ?? "code \(status)")"
        case .unexpectedValue: "The API key in the keychain is not readable."
        }
    }
}

/// Generic passwords in the login keychain, like the database key (`KeychainKeyStore`): never in the
/// preferences file, and readable without a prompt only by this app.
public struct KeychainAPIKeyStore: APIKeyStore {
    public static let defaultService = AppPaths.bundleID + ".api-key"

    let service: String

    public init(service: String = Self.defaultService) {
        self.service = service
    }

    private func query(for host: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: host]
    }

    public func key(for host: String) throws -> String? {
        var query = query(for: host)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data, let key = String(data: data, encoding: .utf8) else { throw APIKeyStoreError.unexpectedValue }
            return key
        case errSecItemNotFound:
            return nil
        default:
            throw APIKeyStoreError.status(status)
        }
    }

    public func hasKey(for host: String) throws -> Bool {
        var query = query(for: host)
        query[kSecMatchLimit] = kSecMatchLimitOne
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        switch status {
        case errSecSuccess: return true
        case errSecItemNotFound: return false
        default: throw APIKeyStoreError.status(status)
        }
    }

    public func save(_ key: String, for host: String) throws {
        let data = Data(key.utf8)
        let update = SecItemUpdate(query(for: host) as CFDictionary, [kSecValueData: data] as CFDictionary)
        switch update {
        case errSecSuccess:
            return
        case errSecItemNotFound:
            var item = query(for: host)
            item[kSecValueData] = data
            item[kSecAttrLabel] = "Ghostwriter API key (\(host))"
            let status = SecItemAdd(item as CFDictionary, nil)
            guard status == errSecSuccess else { throw APIKeyStoreError.status(status) }
        default:
            throw APIKeyStoreError.status(update)
        }
    }

    public func delete(for host: String) throws {
        let status = SecItemDelete(query(for: host) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw APIKeyStoreError.status(status) }
    }

    public func deleteAll() throws {
        let query = [kSecClass: kSecClassGenericPassword, kSecAttrService: service] as CFDictionary
        // The login keychain can delete one matching item per call.
        while true {
            let status = SecItemDelete(query)
            if status == errSecItemNotFound { return }
            guard status == errSecSuccess else { throw APIKeyStoreError.status(status) }
        }
    }
}
