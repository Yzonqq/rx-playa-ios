import Foundation
import Security

enum Keychain {
    private static func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: Bundle.main.bundleIdentifier ?? "com.rentalx.playa.ios",
         kSecAttrAccount as String: key]
    }

    static func read(_ key: String) -> String? {
        var request = query(key)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func write(_ value: String?, for key: String) throws {
        let request = query(key)
        let status: OSStatus
        if let value, !value.isEmpty {
            let values: [String: Any] = [
                kSecValueData as String: Data(value.utf8),
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            ]
            let updated = SecItemUpdate(request as CFDictionary, values as CFDictionary)
            status = updated == errSecItemNotFound
                ? SecItemAdd(request.merging(values) { _, rhs in rhs } as CFDictionary, nil)
                : updated
        } else {
            status = SecItemDelete(request as CFDictionary)
            if status == errSecItemNotFound { return }
        }
        guard status == errSecSuccess else {
            throw RXError.message("Не удалось обновить Связку ключей (\(status)).")
        }
    }
}

