import Foundation
import Security

struct ProxyKeychain {
    var service = "net.local.sidecar-windows.proxy"

    func read(_ id: String) throws -> ProxyCredentials? {
        var search = query(id)
        search[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw failure() }
        return try JSONDecoder().decode(ProxyCredentials.self, from: data)
    }

    func set(_ credentials: ProxyCredentials, for id: String) throws {
        let key = query(id)
        let data = try JSONEncoder().encode(credentials)
        let values = [kSecValueData as String: data]
        var status = SecItemUpdate(key as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(key.merging(values) { current, _ in current } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw failure() }
    }

    func remove(_ id: String) throws {
        let status = SecItemDelete(query(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw failure() }
    }

    private func query(_ id: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: id]
    }

    private func failure() -> LauncherError {
        LauncherError(message: localized("keychain.error"))
    }
}
