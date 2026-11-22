import AppKit
import Foundation

/// `FENRIR_SELFTEST=t031`: opens a file tab, edits it, and saves with real
/// Cmd+S and Ctrl+S key events sent through NSApp. Checks the disk, the dirty mark, and that the terminal's
@MainActor
enum SaveShortcutSelfTest {
    private static var failed = 0

    private static func check(_ name: String, _ ok: Bool, _ detail: String = "") {
        if !ok { failed += 1 }
        SelfTest.log("\(ok ? "PASS" : "FAIL") \(name) \(detail)")
    }

    private static func textView(in v: NSView?) -> NSTextView? {
        guard let v else { return nil }
        if let t = v as? NSTextView { return t }
        for s in v.subviews { if let t = textView(in: s) { return t } }
        return nil
    }

    /// A real key press: goes through NSApp.sendEvent, so the main menu's key equivalents see it first.
    private static func press(_ flags: NSEvent.ModifierFlags, in w: NSWindow) {
        for t in [NSEvent.EventType.keyDown, .keyUp] {
            if let e = NSEvent.keyEvent(with: t, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: w.windowNumber, context: nil, characters: flags.contains(.control) ? "\u{13}" : "s",
                                        charactersIgnoringModifiers: "s", isARepeat: false, keyCode: 1) { NSApp.sendEvent(e) }
        }
    }

    private static func edit(_ add: String) async {
        let tv = textView(in: NSApp.windows.first { $0.isVisible }?.contentView)
        tv?.window?.makeFirstResponder(tv)
        tv?.setSelectedRange(NSRange(location: (tv?.string as NSString?)?.length ?? 0, length: 0))
        tv?.insertText(add, replacementRange: NSRange(location: NSNotFound, length: 0))
        await SelfTest.pause(0.5)
    }

    private static func round(_ model: AppModel, label: String, doc: FileDoc?, w: NSWindow, session: Int64,
                              read: () -> String, base: String) async {
        var content = base
        for (name, flags) in [("Cmd+S", NSEvent.ModifierFlags.command), ("Ctrl+S", .control)] {
            let add = "// \(label) \(name)\n"
            content += add
            await edit(add)
            check("\(label) \(name): typing marks the tab unsaved", doc?.dirty == true)
            let before = SelfTest.dump(model, session)
            press(flags, in: w)
            for _ in 0..<30 where doc?.dirty == true { await SelfTest.pause(0.3) }
            let disk = read()
            check("\(label) \(name): file on disk has the edit, dirty mark clears", disk == content && doc?.dirty == false,
                  "disk=\(disk.utf8.count)B want=\(content.utf8.count)B err=\(doc?.saveError ?? "none")")
            check("\(label) \(name): terminal received nothing", SelfTest.dump(model, session) == before)
        }
    }

    static func run(_ model: AppModel) async {
        let root = SelfTest.tempDir("fenrir-t031")
        let file = root + "/note.swift"
        let original = "// start\n"
        try? original.write(toFile: file, atomically: true, encoding: .utf8)
        model.showSidebar = true
        model.add(name: "t031", path: root, host: nil)
        await SelfTest.pause(2)
        guard let w = NSApp.windows.first(where: { $0.isVisible }), let session = model.sessions.first else { return SelfTest.log("FAIL no window or session") }

        model.openFile(path: file, host: nil)
        await SelfTest.pause(1)
        await round(model, label: "local", doc: model.shownDoc, w: w, session: session.id,
                    read: { (try? String(contentsOfFile: file, encoding: .utf8)) ?? "" }, base: original)

        SelfTest.log(failed == 0 ? "ALL PASS" : "FAILED \(failed)")
    }
}
