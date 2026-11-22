import Foundation

/// Earlier versions had two built-in meeting sources with an endpoint in UserDefaults and a key in the Keychain.
/// On first launch of a data directory each configured one becomes a connector with the same id (so its stored meetings
/// keep their source), and its key moves to the connector's Keychain entry. The old key is deleted only after the
/// new one reads back correctly. Selftest runs never migrate: they use a temporary home but would touch the real Keychain.
enum LegacyMigration {
    private static let sources: [(id: String, endpointKey: String, fallback: String)] = [
        ("novis", "novisEndpoint", ""),
        ("xanima", "xanimaEndpoint", ""),
    ]

    /// Per data directory, so a flag set while another home was in use does not count for this one.
    static func doneKey(home: String) -> String { "connectorsMigrated:\(home)" }

    @discardableResult
    static func run(core: FenrirCore, home: String, defaults: UserDefaults = .standard) -> Bool {
        guard !ConnectorKeys.isolated, !defaults.bool(forKey: doneKey(home: home)) else { return false }
        var failed = false
        for s in sources {
            let oldService = "app.fenrir.\(s.id)"
            let token = ConnectorKeys.read(service: oldService)
            var endpoint = (defaults.string(forKey: s.endpointKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if endpoint.isEmpty, token != nil { endpoint = s.fallback }
            guard !endpoint.isEmpty else { continue }
            do {
                _ = try core.adoptLegacyConnector(id: s.id, endpoint: endpoint)
            } catch { failed = true; continue }
            if let token {
                guard ConnectorKeys.setToken(token, for: s.id) else { failed = true; continue }
                ConnectorKeys.write(nil, service: oldService)
            }
            defaults.removeObject(forKey: s.endpointKey)
        }
        if !failed { defaults.set(true, forKey: doneKey(home: home)) }
        return !failed
    }
}
