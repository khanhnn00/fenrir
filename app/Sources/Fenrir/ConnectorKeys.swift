import Foundation
import Security

/// API key of one connector, kept in the macOS Keychain under `app.fenrir.connector.<id>`.
/// Selftest runs (`FENRIR_SELFTEST` set) keep keys in memory so they never touch the real Keychain.
enum ConnectorKeys {
    private static let account = "api-key"
    static let isolated = ProcessInfo.processInfo.environment["FENRIR_SELFTEST"] != nil
    nonisolated(unsafe) private static var memory: [String: String] = [:]

    static func service(_ id: String) -> String { "app.fenrir.connector.\(id)" }

    static func token(_ id: String) -> String? { read(service: service(id)) }

    /// False when the key could not be stored (checked by reading it back).
    @discardableResult
    static func setToken(_ value: String?, for id: String) -> Bool { write(value, service: service(id)) }

    static func read(service: String) -> String? {
        if isolated { return memory[service] }
        return keychainRead(service: service)
    }

    /// The real Keychain regardless of selftest mode; for checks that nothing leaked into it.
    static func keychainRead(service: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    /// Stores (or, for nil/empty, removes) the key and confirms by reading it back.
    @discardableResult
    static func write(_ value: String?, service: String) -> Bool {
        let v = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        if isolated { memory[service] = (v?.isEmpty ?? true) ? nil : v; return true }
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                   kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        guard let v, !v.isEmpty else { return true }
        var add = base
        add[kSecValueData as String] = Data(v.utf8)
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess && keychainRead(service: service) == v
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
