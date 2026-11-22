import AppKit
import SwiftUI
import Foundation

/// `FENRIR_SELFTEST=connectors`: starts `scripts/mcp-stub.cjs` (a local two-level MCP server), adds it as a connector
/// through the same editor Settings uses (URL + key, Test, preview), saves it, then fetches, previews a meeting and
/// assigns it to a project. Needs FENRIR_REPO (this checkout) and FENRIR_SHOTS_DIR; the Keychain entry it makes is removed at the end.
@MainActor
enum ConnectorsSelfTest {
    static func run(_ model: AppModel) async {
        let env = ProcessInfo.processInfo.environment
        let dir = env["FENRIR_SHOTS_DIR"] ?? NSTemporaryDirectory() + "fenrir-shots"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let repo = env["FENRIR_REPO"] ?? FileManager.default.currentDirectoryPath
        let (port, key) = ("18931", "selftest-key")
        let stub = Process()
        stub.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        stub.arguments = ["node", repo + "/scripts/mcp-stub.cjs", port, key]
        stub.standardError = FileHandle.nullDevice
        do { try stub.run() } catch { SelfTest.log("FAIL cannot start the stub: \(error)"); return }
        defer { stub.terminate() }
        await SelfTest.pause(1)

        var draft = ConnectorDraft()
        draft.label = "Team notes"; draft.endpoint = "http://127.0.0.1:\(port)/mcp"; draft.token = key
        let shot = await capture(model, draft: draft, name: dir + "/settings-connectors-test.png")
        SelfTest.log("\(shot.ok ? "PASS" : "FAIL") editor drawn")

        // What the editor's Test does, through the same core calls.
        let core = model.core
        let det = try? core.detectConnector(endpoint: draft.endpoint, token: key)
        let m = det?.mapping
        SelfTest.log("\((det?.detected ?? false) && m?.scopeTool == "list_projects" && m?.listTool == "recent_meetings" && m?.contentTool == "meeting_minutes" ? "PASS" : "FAIL") detected tools=\(m?.listTool ?? "-") scope=\(m?.scopeTool ?? "-") content=\(m?.contentTool ?? "-")")
        let items = (try? core.previewConnector(endpoint: draft.endpoint, token: key, label: draft.label, mapping: m!)) ?? []
        SelfTest.log("\(items.count == 3 ? "PASS" : "FAIL") preview \(items.map { "\($0.scope)/\($0.title)" })")

        draft.mapping = m!
        guard let saved = try? core.saveConnector(connector: Connector(id: "", label: draft.label, endpoint: draft.endpoint, mapping: draft.mapping, problem: nil)) else {
            SelfTest.log("FAIL save"); return
        }
        ConnectorKeys.setToken(key, for: saved.id)
        model.reloadConnectors()
        SelfTest.log("\(model.connectors.count == 1 ? "PASS" : "FAIL") saved id=\(saved.id)")

        let r = try? core.fetchMeetings(connectorId: saved.id, token: key)
        SelfTest.log("\(r?.total == 3 && r?.newCount == 3 ? "PASS" : "FAIL") fetch total=\(Int(r?.total ?? 0)) new=\(Int(r?.newCount ?? 0))")
        let list = (try? core.listMeetings(projectId: nil)) ?? []
        let minutes = list.first.flatMap { try? core.meetingMinutes(id: $0.id, token: key) } ?? ""
        SelfTest.log("\(minutes.contains("decided") ? "PASS" : "FAIL") minutes fetched")

        let proj = SelfTest.tempDir("fenrir-connectors-project")
        model.add(name: "connectors-target", path: proj, host: nil)
        if let p = model.projects.first(where: { $0.name == "connectors-target" }), let first = list.first,
           let path = try? core.assignMeeting(id: first.id, projectId: p.id, token: key) {
            let doc = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
            SelfTest.log("\(path.hasPrefix(proj + "/.harness/meetings/") && doc.contains("decided") ? "PASS" : "FAIL") assigned -> \(path)")
        } else { SelfTest.log("FAIL assign") }

        model.showMeetings = true
        await SelfTest.pause(2)
        Screenshots.snapshot(dir + "/meetings-connector.png")
        _ = await capture(model, draft: ConnectorDraft(saved), name: dir + "/settings-connectors-saved.png", auto: false)
        let home = env["FENRIR_HOME"] ?? ""
        let leaked = ConnectorKeys.keychainRead(service: ConnectorKeys.service(saved.id)) != nil
        let flag = UserDefaults.standard.object(forKey: LegacyMigration.doneKey(home: home)) != nil
        let ran = LegacyMigration.run(core: core, home: home)
        SelfTest.log("\(!leaked && !flag && !ran && UserDefaults.standard.object(forKey: LegacyMigration.doneKey(home: home)) == nil ? "PASS" : "FAIL") selftest left the real Keychain and UserDefaults untouched (keychain leak=\(leaked), flag set=\(flag), migration ran=\(ran))")
        SelfTest.log("done")
    }

    /// The Connectors section in its own window (auto-running Test), saved as a PNG.
    private static func capture(_ model: AppModel, draft: ConnectorDraft, name: String, auto: Bool = true) async -> (ok: Bool, Void) {
        let size = CGSize(width: 520, height: 700)
        let view = Form {
            if auto {
                Section("Connectors") { ConnectorEditor(core: model.core, draft: draft, autoTest: true) {} }
            } else {
                ConnectorsSection(core: model.core)
            }
        }.formStyle(.grouped).environmentObject(model).frame(width: size.width).background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: view)
        let win = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        win.contentView = host
        win.setFrameOrigin(NSPoint(x: -4000, y: 0))
        win.orderFront(nil)
        await SelfTest.pause(auto ? 4 : 1.5)
        host.layoutSubtreeIfNeeded()
        win.setContentSize(CGSize(width: size.width, height: min(host.fittingSize.height, 900)))
        host.layoutSubtreeIfNeeded()
        defer { win.orderOut(nil) }
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return (false, ()) }
        host.cacheDisplay(in: host.bounds, to: rep)
        let ok = (try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: name))) != nil
        return (ok, ())
    }
}
