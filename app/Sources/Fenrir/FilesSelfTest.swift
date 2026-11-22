import AppKit
import Foundation

/// `FENRIR_SELFTEST=files`: files and folders created behind the app's back show up in the Files tree
/// (on their own and after Refresh), the tree can be pointed at another folder, and Back returns to the workdir.
/// Needs FENRIR_SHOTS_DIR for the screenshots.
@MainActor
enum FilesSelfTest {
    private static var failures = 0

    private static func check(_ label: String, _ ok: Bool, _ detail: String = "") {
        if !ok { failures += 1 }
        SelfTest.log("\(ok ? "PASS" : "FAIL") \(label) \(detail)")
    }

    private static func make(_ path: String, dir: Bool = false) {
        if dir { try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true) }
        else { FileManager.default.createFile(atPath: path, contents: Data("x".utf8)) }
    }

    /// Runs `cmd` on the host over a plain ssh, the way an agent in its terminal would; nothing in the app is told.
    private static func ssh(_ host: String, _ cmd: String) async -> Bool {
        await Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            p.arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=20", host, cmd]
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { return false }
            p.waitUntilExit()
            return p.terminationStatus == 0
        }.value
    }

    /// Same checks on a machine project: a throwaway `fenrir-t030-<ts>` folder under the host's home.
    private static func remote(_ model: AppModel, host: String, shots: String) async {
        let core = model.core
        guard let home = try? core.remoteHome(host: host) else { return SelfTest.log("FAIL cannot reach \(host)") }
        let work = home + "/fenrir-t030-\(Int(Date().timeIntervalSince1970))", other = work + "-other"
        defer { for d in [work, other] { try? core.sftpDelete(host: host, path: d) } }
        guard await ssh(host, "mkdir -p '\(work)/sub' '\(work)/d1/x' '\(work)/d2/x' '\(work)/d3/x' '\(work)/d4/x' '\(work)/d5/x' '\(other)/otherdir' && touch '\(work)/seed.txt' '\(work)/sub/inner.txt' '\(other)/elsewhere.md'") else { return SelfTest.log("FAIL cannot create throwaway folder") }
        model.add(name: "remote-workdir", path: work, host: host)
        model.panelTab = .files
        await SelfTest.pause(4)
        guard let tree = FilesModel.latest else { return SelfTest.log("FAIL no files tree on screen") }
        check("remote initial tree", tree.rowNames == ["d1", "d2", "d3", "d4", "d5", "sub", "seed.txt"], "\(tree.rowNames)")
        // Several open folders make a listing several ssh calls long.
        for n in ["sub", "d1", "d2", "d3", "d4", "d5"] {
            if let e = tree.rows.first(where: { $0.entry.name == n })?.entry { tree.toggle(e) }
        }
        await SelfTest.pause(5)
        check("remote folder opens", tree.rowNames.contains("inner.txt"), "\(tree.rowNames)")

        _ = await ssh(host, "touch '\(work)/agent-new.txt' '\(work)/sub/agent-in-open.txt'; mkdir '\(work)/agent-dir'")
        await SelfTest.pause(8)
        check("remote: new file, folder and file in open folder appear on their own", ["agent-new.txt", "agent-dir", "agent-in-open.txt"].allSatisfy(tree.rowNames.contains), "\(tree.rowNames)")
        _ = await ssh(host, "touch '\(work)/agent-second.txt' '\(work)/sub/agent-late.txt'")
        tree.reload()
        await SelfTest.pause(5)
        check("remote: refresh lists files created since", tree.rowNames.contains("agent-second.txt") && tree.rowNames.contains("agent-late.txt"), "\(tree.rowNames)")
        Screenshots.snapshot(shots + "/files-remote-agent-created.png")

        // Refresh pressed while a listing is still running, after the agent wrote: seconds until it shows.
        var waits: [Double] = []
        for i in 1...4 {
            tree.reload()
            _ = await ssh(host, "touch '\(work)/during-listing-\(i).txt'")
            tree.reload()
            let t0 = Date()
            while !tree.rowNames.contains("during-listing-\(i).txt") && Date().timeIntervalSince(t0) < 20 { await SelfTest.pause(0.1) }
            waits.append((Date().timeIntervalSince(t0) * 10).rounded() / 10)
            await SelfTest.pause(1)
        }
        check("remote: refresh during a running listing shows the file within 8 s", waits.allSatisfy { $0 < 8 }, "seconds after Refresh: \(waits)")

        // An agent removes a folder that is open in the tree and adds a file next to it.
        _ = await ssh(host, "mv '\(work)/sub' '\(work)/sub-moved'; touch '\(work)/after-move.txt'")
        tree.reload()
        await SelfTest.pause(5)
        check("remote: tree follows a folder removed while open", tree.rowNames.contains("after-move.txt") && tree.rowNames.contains("sub-moved") && !tree.rowNames.contains("inner.txt"), "\(tree.rowNames) failure=\(tree.failure ?? "-")")

        await tree.browse(to: other)
        await SelfTest.pause(4)
        check("remote: browsing shows the other folder", tree.root == other && tree.rowNames == ["otherdir", "elsewhere.md"], "\(tree.root) \(tree.rowNames)")
        Screenshots.snapshot(shots + "/files-remote-browsing-other.png")
        await tree.browse(to: other + "/elsewhere.md")
        check("remote: a file is refused and the tree stays", tree.root == other && tree.failure != nil, "\(tree.failure ?? "")")
        tree.goHome()
        await SelfTest.pause(4)
        check("remote: back shows the session workdir with the new files", tree.root == work && !tree.browsing && tree.rowNames.contains("agent-second.txt"), "\(tree.rowNames)")
        Screenshots.snapshot(shots + "/files-remote-back-home.png")
        SelfTest.log(failures == 0 ? "ALL PASS" : "\(failures) FAILED")
    }

    static func run(_ model: AppModel) async {
        let shots = ProcessInfo.processInfo.environment["FENRIR_SHOTS_DIR"] ?? NSTemporaryDirectory() + "fenrir-shots"
        try? FileManager.default.createDirectory(atPath: shots, withIntermediateDirectories: true)
        if let host = ProcessInfo.processInfo.environment["FENRIR_MACHINE_HOST"] { return await remote(model, host: host, shots: shots) }
        let work = SelfTest.tempDir("fenrir-files-work-\(getpid())"), other = SelfTest.tempDir("fenrir-files-other-\(getpid())")
        make(work + "/seed.txt"); make(work + "/sub", dir: true); make(work + "/sub/inner.txt")
        make(other + "/elsewhere.md"); make(other + "/otherdir", dir: true)
        model.showPanel = true
        model.add(name: "workdir", path: work, host: nil)
        model.panelTab = .files
        await SelfTest.pause(2)
        guard let tree = FilesModel.latest else { return SelfTest.log("FAIL no files tree on screen") }
        check("initial tree", tree.rowNames == ["sub", "seed.txt"], "\(tree.rowNames)")

        // An agent creating things: nothing in the app is touched.
        make(work + "/agent-new.txt"); make(work + "/agent-dir", dir: true)
        await SelfTest.pause(2)
        check("new file and folder appear on their own", tree.rowNames.contains("agent-new.txt") && tree.rowNames.contains("agent-dir"), "\(tree.rowNames)")
        make(work + "/agent-second.txt")
        make(work + "/agent-dir/child.txt")
        tree.reload()
        check("refresh lists a file created since", tree.rowNames.contains("agent-second.txt"), "\(tree.rowNames)")
        Screenshots.snapshot(shots + "/files-agent-created.png")

        // Inside a git repo, in a folder that is open.
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["-C", work, "init", "-q"]
        try? git.run(); git.waitUntilExit()
        if let sub = tree.rows.first(where: { $0.entry.name == "sub" })?.entry { tree.toggle(sub) }
        await SelfTest.pause(1)
        make(work + "/sub/agent-in-open-folder.txt"); make(work + "/sub/newdir", dir: true)
        await SelfTest.pause(2)
        check("new items in an open folder of a git repo appear on their own", tree.rowNames.contains("agent-in-open-folder.txt") && tree.rowNames.contains("newdir"), "\(tree.rowNames)")
        make(work + "/sub/agent-late.txt")
        tree.reload()
        check("refresh lists it too", tree.rowNames.contains("agent-late.txt"), "\(tree.rowNames)")

        // Browse to another folder.
        await tree.browse(to: other)
        check("browsing shows the other folder", tree.rowNames == ["otherdir", "elsewhere.md"] && tree.browsing, "\(tree.rowNames)")
        make(other + "/made-while-browsing.txt")
        await SelfTest.pause(2)
        check("browsed folder is watched", tree.rowNames.contains("made-while-browsing.txt"), "\(tree.rowNames)")
        Screenshots.snapshot(shots + "/files-browsing-other.png")
        await tree.browse(to: work + "/seed.txt")
        check("a file is refused and the tree stays", tree.root == other && tree.failure != nil, "\(tree.failure ?? "")")
        await tree.browse(to: "otherdir")
        check("relative path resolves below the shown folder", tree.root == other + "/otherdir")
        tree.goUp()
        await SelfTest.pause(0.5)
        check("up returns to the parent", tree.root == other, tree.root)

        // Back to the session workdir.
        tree.goHome()
        await SelfTest.pause(1)
        check("back shows the session workdir with the new files", tree.root == work && !tree.browsing && tree.rowNames.contains("agent-second.txt"), "\(tree.rowNames)")
        Screenshots.snapshot(shots + "/files-back-home.png")
        SelfTest.log(failures == 0 ? "ALL PASS" : "\(failures) FAILED")
    }
}
