import AppKit
import SwiftTerm
import SwiftUI

/// Pins each terminal to the bottom edge at a whole number of rows, so the sub-row remainder
/// (up to one cell height) sits above the first row instead of as a band under the status line.
final class TerminalHost: NSView {
    /// Files dropped on the shown terminal (images from a browser are saved to a file first).
    var onDrop: (([URL], TerminalView) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        autoresizesSubviews = false
        registerForDraggedTypes([.fileURL, .png, .tiff])
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { shownTerminal == nil ? [] : .copy }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let view = shownTerminal else { return false }
        let pb = sender.draggingPasteboard
        var urls = (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        if urls.isEmpty, let image = NSImage(pasteboard: pb), let tiff = image.tiffRepresentation,
           let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            let dir = URL(fileURLWithPath: NSHomeDirectory() + "/.fenrir/drops")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("drop-\(Int(Date().timeIntervalSince1970 * 1000)).png")
            if (try? png.write(to: file)) != nil { urls = [file] }
        }
        guard !urls.isEmpty else { return false }
        onDrop?(urls, view)
        window?.makeFirstResponder(view)
        return true
    }

    private var shownTerminal: TerminalView? { subviews.compactMap { $0 as? TerminalView }.first { !$0.isHidden } }
    required init?(coder: NSCoder) { fatalError() }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        fitTerminals()
    }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        fitTerminals()
    }

    func fitTerminals() {
        for case let v as TerminalView in subviews {
            let rows = max(v.getTerminal().rows, 1)
            let cellH = v.getOptimalFrameSize().height / CGFloat(rows)
            let h = cellH > 0 ? max(cellH, floor(bounds.height / cellH) * cellH) : bounds.height
            let f = NSRect(x: 0, y: 0, width: bounds.width, height: h)
            if v.frame != f { v.frame = f }
        }
    }
}

/// Hosts every session's TerminalView as a permanent subview and only toggles visibility,
/// so switching never detaches (and thereby resizes/clears) a terminal.
struct TerminalStack: NSViewRepresentable {
    @EnvironmentObject var model: AppModel

    /// Remembers what the terminal was last given focus for, so later SwiftUI updates do not take it back.
    final class Coordinator { var focusedFor: Int64? }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let host = TerminalHost()
        let model = self.model
        host.onDrop = { urls, view in model.drop(urls, into: view) }
        return host
    }

    func updateNSView(_ container: NSView, context: Context) {
        let all = model.sessions.flatMap { s in s.allTerminals.map { (id: $0.id, view: $0.term.view) } }
        let selectedTerminalID = model.selectedSession?.activeTerminal.id
        let dark = model.isDark
        let coordinator = context.coordinator
        DispatchQueue.main.async {
            container.layer?.backgroundColor = nil
            for t in all {
                if t.view.superview !== container {
                    container.addSubview(t.view)
                }
                t.view.isHidden = t.id != selectedTerminalID
            }
            for sub in container.subviews where !all.contains(where: { $0.view === sub }) {
                sub.removeFromSuperview()
            }
            _ = dark
            // Focus follows a change of the shown terminal only; every other update (poller ticks, typing in
            // the Find field) must leave the first responder alone or it steals the field's keystrokes.
            let showing = model.showMeetings || model.showSftp || model.shownFileID != nil ? nil : selectedTerminalID
            if let t = all.first(where: { $0.id == showing }), coordinator.focusedFor != showing {
                container.window?.makeFirstResponder(t.view)
            }
            coordinator.focusedFor = showing
        }
    }
}
