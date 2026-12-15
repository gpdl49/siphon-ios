import Foundation
import Security

protocol TokenStoring: Sendable {
    func load() -> TokenSet?
    func save(_ tokens: TokenSet)
    func delete()
}

/// Stores the token set as one generic-password item.
///
/// No `kSecAttrAccessGroup` is passed: the app and the extension both list
/// `$(AppIdentifierPrefix)<prefix>.siphon.shared` as their only (hence first)
/// `keychain-access-groups` entry, which makes it the default group for new
/// items and lets both targets read and write the same item. Unsigned
/// simulator builds without entitlements simply use the app's own keychain.
struct KeychainTokenStore: TokenStoring {
    var service = "xyz.vidur.siphon.oidc"
    var account = "tokens"

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    func load() -> TokenSet? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(TokenSet.self, from: data)
    }

    func save(_ tokens: TokenSet) {
        guard let data = try? JSONEncoder().encode(tokens) else { return }
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            // Readable by the extension and background sessions while locked
            // after the first unlock; never synced or backed up off-device.
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            let query = baseQuery.merging(attributes) { _, new in new }
            SecItemAdd(query as CFDictionary, nil)
        }
    }

    func delete() {
        SecItemDelete(baseQuery as CFDictionary)
    }
}

/// For tests and previews.
final class InMemoryTokenStore: TokenStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: TokenSet?

    init(_ tokens: TokenSet? = nil) { self.tokens = tokens }

    func load() -> TokenSet? { lock.withLock { tokens } }
    func save(_ tokens: TokenSet) { lock.withLock { self.tokens = tokens } }
    func delete() { lock.withLock { tokens = nil } }
}
