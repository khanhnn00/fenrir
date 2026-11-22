import Foundation

/// Earlier versions had two built-in meeting sources with an endpoint in UserDefaults and a key in the Keychain.
/// On first launch each configured one becomes a connector with the same id (so its stored meetings keep their source),
/// and its key moves to the connector's Keychain entry.
enum LegacyMigration {
    private static let done = "connectorsMigrated"
    private static let sources: [(id: String, endpointKey: String, fallback: String)] = [
        ("novis", "novisEndpoint", ""),
        ("xanima", "xanimaEndpoint", ""),
    ]

    static func run(core: FenrirCore, defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: done) else { return }
        var failed = false
        for s in sources {
            let oldService = "app.fenrir.\(s.id)"
            guard let token = ConnectorKeys.read(service: oldService) else { continue }
            let endpoint = (defaults.string(forKey: s.endpointKey) ?? s.fallback).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !endpoint.isEmpty else { continue }
            do {
                _ = try core.adoptLegacyConnector(id: s.id, endpoint: endpoint)
                ConnectorKeys.setToken(token, for: s.id)
                ConnectorKeys.write(nil, service: oldService)
                defaults.removeObject(forKey: s.endpointKey)
            } catch { failed = true }
        }
        if !failed { defaults.set(true, forKey: done) }
    }
}
