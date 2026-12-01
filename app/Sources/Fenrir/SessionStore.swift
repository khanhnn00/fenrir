import Foundation

/// One extra terminal opened inside a session via ⌘T, persisted in `sessions.json`.
struct SavedExtraTerminal: Codable {
    var index: Int
    var ordinal: Int
    var claudeSession: String?
    var claudeCwd: String?
    var resumeClaude: Bool
    var tmux: String?
    var scrollback: String
    var agentKind: String?
    var transcriptPath: String?

    var resolvedAgentKind: AgentKind { agentKind == "agy" ? .agy : .claude }
}

/// One session as written to `$FENRIR_HOME/sessions.json`.
struct SavedSession: Codable {
    var projectID: Int64
    var ordinal: Int
    /// Last agent conversation seen in this session's primary terminal through the hooks, and the cwd it ran in.
    var claudeSession: String?
    var claudeCwd: String?
    /// True when the agent TUI was active at the last snapshot, so relaunch resumes it.
    var resumeClaude: Bool
    /// Remote only: the tmux session the user had attached in this terminal; relaunch attaches it again.
    var tmux: String?
    var scrollback: String
    /// Name shown on the row; absent in files written before sessions could be renamed.
    var title: String?
    /// Agent that owns this session's primary terminal ("claude" or "agy"); absent in files written before agy support.
    var agentKind: String?
    /// Main conversation transcript path reported by hooks, when available.
    var transcriptPath: String?
    /// Extra terminals opened beside the primary terminal via ⌘T, with full scrollback and resume state.
    var extraTerminals: [SavedExtraTerminal]?

    var resolvedAgentKind: AgentKind { agentKind == "agy" ? .agy : .claude }
}

/// One window tab: the machine it is bound to (`host` nil = Local) or the landing zone, and the
/// index into `sessions` of its selected session.
struct SavedTab: Codable {
    var host: String?
    var landing: Bool
    var selected: Int?
}

struct SavedState: Codable {
    var sessions: [SavedSession]
    var selected: Int?
    /// Absent in files written before tabs existed.
    var tabs: [SavedTab]?
    var activeTab: Int?
}

/// Atomic JSON file holding every open session, rewritten periodically and on quit.
struct SessionStore {
    let url: URL

    init(dataDir: String) { url = URL(fileURLWithPath: dataDir).appendingPathComponent("sessions.json") }

    func load() -> SavedState? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(SavedState.self, from: data)
    }

    func save(_ state: SavedState) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// Command typed into the restored shell to bring the agent conversation back.
    static func resumeCommand(agent: AgentKind = .claude, session: String?, cwd: String?) -> String? {
        func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let cd = cwd.map { "cd \(q($0)) && " } ?? ""
        switch agent {
        case .claude:
            guard let session, !session.isEmpty else { return nil }
            return "\(cd)claude --resume \(q(session))\n"
        case .agy:
            if let session, !session.isEmpty {
                return "\(cd)agy --conversation \(q(session))\n"
            }
            return "\(cd)agy --continue\n"
        }
    }
}
