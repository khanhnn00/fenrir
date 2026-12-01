import AppKit
import Foundation

/// Row frames (window coordinates, top-left origin) published by the project card for selftests.
@MainActor
enum SessionRowFrames { static var frames: [Int64: CGRect] = [:] }

/// `FENRIR_SELFTEST=t032`: clicks every session row of a project card through the window (real mouseDown/mouseUp)
/// while two sessions are Working with subagent rows and keep getting hook events. Every click must switch to
/// the row's session, whatever its state.
@MainActor
enum SessionClickSelfTest {
    private static var failed = 0

    private static func check(_ name: String, _ ok: Bool, _ detail: String = "") {
        if !ok { failed += 1 }
        SelfTest.log("\(ok ? "PASS" : "FAIL") \(name) \(detail)")
    }

    static func run(_ model: AppModel) async {
        model.showSidebar = true
        model.showPanel = false
        model.add(name: "clickp", path: SelfTest.tempDir("fenrir-t032"), host: nil)
        let p = model.projects.first { $0.name == "clickp" }!
        model.open(project: p)
        await SelfTest.pause(1.5)
        model.newSession(in: p)
        model.newSession(in: p)
        await SelfTest.pause(1.5)
        let ns = model.sessions(of: p)
        guard ns.count == 3, let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }), let content = w.contentView else {
            return SelfTest.log("FAIL setup")
        }
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        func ev(_ kind: EventKind, _ s: SessionItem, id: String? = nil, agents: [AgentInfo]? = nil, title: String? = nil) {
            model.handle(HookEvent(agent: .claude, kind: kind, cwd: p.path, claudeSession: "seed-\(s.id)", fenrirSession: s.id, projectId: p.id, message: nil,
                                   tsMs: Int64(Date().timeIntervalSince1970 * 1000), agentId: id, agentType: id == nil ? nil : "worker", agents: agents, title: title, prompt: nil, ordinal: nil, tmuxSession: nil, transcriptPath: nil, fullyIdle: nil, terminationReason: nil))
        }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let scan = [AgentInfo(id: "a1", desc: "sleep probe", mtime: now)]
        ev(.working, ns[0], title: "First one")
        ev(.working, ns[2], title: "Third one")
        ev(.subagentStart, ns[0], id: "a1", agents: scan)
        ev(.subagentStart, ns[2], id: "a1", agents: scan)
        // Keep the busy sessions changing while the clicks happen.
        let busy = Task { @MainActor in
            while !Task.isCancelled {
                for s in [ns[0], ns[2]] { ev(.working, s); s.touch() }
                await SelfTest.pause(0.03)
            }
        }
        defer { busy.cancel() }
        model.select(sessionID: ns[0].id)
        await SelfTest.pause(1)

        /// A human click: the pointer arrives, rests, presses, slips a pixel or two, and lets go after ~100 ms.
        /// A human click at `spot` (offset from the row's left/top, or from its right/bottom when negative):
        /// the pointer arrives, presses, slips a pixel, and lets go.
        func click(_ f: CGRect, _ spot: (dx: CGFloat, dy: CGFloat)) async {
            let x = spot.dx >= 0 ? f.minX + spot.dx : f.maxX + spot.dx
            let y = spot.dy >= 0 ? f.minY + spot.dy : f.maxY + spot.dy
            let pt = NSPoint(x: x, y: content.bounds.height - y)
            func send(_ t: NSEvent.EventType, _ p: NSPoint) {
                if let e = NSEvent.mouseEvent(with: t, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) { NSApp.sendEvent(e) }
            }
            send(.mouseMoved, pt); await SelfTest.pause(0.05)
            send(.leftMouseDown, pt); await SelfTest.pause(0.1)
            let slip = NSPoint(x: pt.x + 1, y: pt.y)
            send(.leftMouseDragged, slip); await SelfTest.pause(0.05)
            send(.leftMouseUp, slip)
        }
        // Title, each padding edge of the row, the time label, and the subagent child row below the title.
        let spots: [(dx: CGFloat, dy: CGFloat)] = [(40, 14), (2, 2), (-2, 2), (3, 14), (-3, 14), (-30, 14), (40, -8)]
        let order = [1, 2, 0, 2, 1, 0]
        var lost = 0
        var total = 0
        for spot in spots {
            for idx in order {
                let target = ns[idx]
                guard let f = SessionRowFrames.frames[target.id] else { check("row \(target.displayTitle) frame known", false); break }
                // The child-row spot only exists on rows that show subagents.
                if spot.dy == -8 && target.agents.isEmpty { continue }
                total += 1
                await click(f, spot)
                await SelfTest.pause(0.2)
                if model.selectedSessionID != target.id { lost += 1; SelfTest.log("click on '\(target.displayTitle)' (\(target.state.label)) at \(spot) left selection on \(model.selectedSession?.displayTitle ?? "none")") }
            }
        }
        check("every click switched the session", lost == 0, "lost \(lost) of \(total)")
        SelfTest.log(failed == 0 ? "ALL PASS" : "\(failed) FAILED")
    }
}
