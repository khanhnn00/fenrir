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

    static func run(_ model: AppModel) async {
        let shots = ProcessInfo.processInfo.environment["FENRIR_SHOTS_DIR"] ?? NSTemporaryDirectory() + "fenrir-shots"
        try? FileManager.default.createDirectory(atPath: shots, withIntermediateDirectories: true)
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
