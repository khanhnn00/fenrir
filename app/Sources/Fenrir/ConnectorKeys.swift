import Foundation
import Security

/// API key of one connector, kept in the macOS Keychain under `app.fenrir.connector.<id>`.
enum ConnectorKeys {
    private static let account = "api-key"

    static func service(_ id: String) -> String { "app.fenrir.connector.\(id)" }

    static func token(_ id: String) -> String? { read(service: service(id)) }

    static func setToken(_ value: String?, for id: String) { write(value, service: service(id)) }

    static func read(service: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func write(_ value: String?, service: String) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                   kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else { return }
        var add = base
        add[kSecValueData as String] = Data(v.utf8)
        SecItemAdd(add as CFDictionary, nil)
    }
}

/// `"\(error)"` shows the message, not `Network("…")`.
extension FenrirError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .Invalid(let m), .Db(let m), .Session(let m), .Network(let m): return m
        }
    }
}
