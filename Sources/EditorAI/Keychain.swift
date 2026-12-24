import Foundation
import Security

/// API keys live in the macOS Keychain, never in project files or preferences.
public enum Keychain {
    private static func query(_ p: Provider) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "AIFirstEditor", kSecAttrAccount: p.rawValue]
    }
    public static func read(_ p: Provider) -> String? {
        var q = query(p); q[kSecReturnData] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(decoding: d, as: UTF8.self)
    }
    @discardableResult public static func write(_ p: Provider, _ key: String?) -> Bool {
        SecItemDelete(query(p) as CFDictionary)
        guard let key, !key.isEmpty else { return true }
        var q = query(p); q[kSecValueData] = Data(key.utf8)
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }
}
