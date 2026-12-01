import AppKit
import Quartz
import SwiftUI

/// NSTextView in a scroll view that keeps `doc.text` in sync and highlights after edits.
struct CodeEditor: NSViewRepresentable {
    @ObservedObject var doc: FileDoc

    final class Coordinator: NSObject, NSTextViewDelegate {
        let doc: FileDoc
        var pending: DispatchWorkItem?
        init(_ doc: FileDoc) { self.doc = doc }
        var ext: String { (doc.path as NSString).pathExtension.lowercased() }

        func textDidChange(_ n: Notification) {
            guard let tv = n.object as? NSTextView else { return }
            doc.text = tv.string
            pending?.cancel()
            let w = DispatchWorkItem { [weak tv, ext] in if let st = tv?.textStorage { Syntax.apply(to: st, ext: ext) } }
            pending = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: w)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(doc) }

    func makeNSView(context: Context) -> NSScrollView {
        let sv = NSScrollView()
        sv.hasVerticalScroller = true
        sv.drawsBackground = true
        sv.backgroundColor = .white
        let tv = EditorTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
        tv.minSize = NSSize(width: 0, height: 0)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.textContainer?.containerSize = NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude)
        sv.documentView = tv
        sv.hasVerticalRuler = true
        sv.rulersVisible = true
        sv.verticalRulerView = LineNumberRuler(scrollView: sv, textView: tv)
        tv.delegate = context.coordinator
        tv.isRichText = false
        tv.allowsUndo = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.usesFindBar = true
        tv.backgroundColor = .white
        tv.insertionPointColor = .black
        tv.textContainerInset = NSSize(width: 10, height: 10)
        tv.typingAttributes = [.font: Syntax.font, .foregroundColor: Syntax.base]
        tv.string = doc.text
        Syntax.apply(to: tv.textStorage!, ext: context.coordinator.ext)
        DispatchQueue.main.async { tv.window?.makeFirstResponder(tv) }
        return sv
    }

    func updateNSView(_ sv: NSScrollView, context: Context) {
        guard let tv = sv.documentView as? NSTextView, tv.string != doc.text else { return }
        let sel = tv.selectedRange()
        tv.string = doc.text
        Syntax.apply(to: tv.textStorage!, ext: context.coordinator.ext)
        tv.setSelectedRange(NSRange(location: min(sel.location, (doc.text as NSString).length), length: 0))
    }
}

struct QuickLookPane: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> QLPreviewView {
        let v = QLPreviewView(frame: .zero, style: .normal)!
        v.previewItem = url as NSURL
        return v
    }
    func updateNSView(_ v: QLPreviewView, context: Context) {
        if (v.previewItem as? NSURL) as URL? != url { v.previewItem = url as NSURL }
    }
}

/// What the main area shows when a file tab is selected.
struct FileView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var doc: FileDoc

    var body: some View {
        VStack(spacing: 0) {
            if doc.changedOnDisk {
                banner("This file changed on disk.", action: "Reload") { doc.reload() }
            }
            if let e = doc.saveError {
                banner("Save failed: \(e)", action: "Dismiss") { doc.saveError = nil }
            }
            switch doc.kind {
            case .text: CodeEditor(doc: doc).id(doc.id)
            case .preview: QuickLookPane(url: doc.localURL).id(doc.id)
            }
        }
        .background(Color.white)
    }

    private func banner(_ text: String, action: String, _ run: @escaping () -> Void) -> some View {
        HStack(spacing: Space.s) {
            Text(text).font(.system(size: 12)).lineLimit(1)
            Spacer(minLength: 0)
            Button(action, action: run).controlSize(.small)
        }
        .padding(.horizontal, Space.m).padding(.vertical, 6)
        .background(Theme.needsInput.opacity(0.18))
    }
}

/// The strip above the main area: the session's terminal tab(s), a "+" button for ⌘T, plus one chip per open file.
struct FileStrip: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: Space.xs) {
            if let s = model.selectedSession {
                SessionTerminalChips(session: s)
            } else {
                TerminalChip(title: "Terminal", active: model.shownFileID == nil, closable: false, onSelect: { model.showTerminal() }, onClose: {})
            }
            ForEach(model.activeFiles) { d in
                FileChip(doc: d, active: model.shownFileID == d.id)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Space.s).frame(height: 30)
        .overlay(alignment: .bottom) { Divider() }
    }
}

private struct SessionTerminalChips: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var session: SessionItem
    @State private var plusHover = false

    var body: some View {
        TerminalChip(
            title: "Terminal",
            active: model.shownFileID == nil && session.activeTerminalID == session.id,
            closable: false,
            dotColor: session.heardFromHook || session.primaryState != .idle ? session.primaryState.color : nil,
            onSelect: { model.selectTerminal(session.id, in: session) },
            onClose: {}
        )
        ForEach(session.extraTerminals) { extra in
            ExtraTerminalChip(
                extra: extra,
                active: model.shownFileID == nil && session.activeTerminalID == extra.id,
                onSelect: { model.selectTerminal(extra.id, in: session) },
                onClose: { model.requestCloseTerminal(extra.id, in: session) }
            )
        }
        Button { model.newTerminal(in: session) } label: {
            Image(systemName: "plus").font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.primary.opacity(0.65))
                .frame(width: 22, height: 22)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(plusHover ? Color.primary.opacity(0.08) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { plusHover = $0 }.help("New terminal in this session, ⌘T")
    }
}

private struct ExtraTerminalChip: View {
    @ObservedObject var extra: ExtraTerminal
    let active: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    var body: some View {
        TerminalChip(
            title: extra.title,
            active: active,
            closable: true,
            dotColor: extra.heardFromHook || extra.state != .idle ? extra.state.color : nil,
            onSelect: onSelect,
            onClose: onClose
        )
    }
}

private struct TerminalChip: View {
    let title: String
    let active: Bool
    let closable: Bool
    var dotColor: Color? = nil
    let onSelect: () -> Void
    let onClose: () -> Void
    @State private var hover = false

    var body: some View {
        HStack(spacing: 5) {
            if let dotColor {
                Circle().fill(dotColor).frame(width: 6, height: 6)
            } else {
                Image(systemName: "terminal").font(.system(size: 11))
            }
            Text(title).font(.system(size: 12, weight: active ? .semibold : .regular)).lineLimit(1)
            if closable {
                Button(action: onClose) { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)) }
                    .buttonStyle(.plain).opacity(hover || active ? 0.7 : 0).frame(width: 14, height: 14)
                    .help("Close terminal, ⌘W")
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(active ? Color.accentColor.opacity(0.14) : hover ? Color.primary.opacity(0.07) : .clear))
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover { hover = $0 }
    }
}

private struct FileChip: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var doc: FileDoc
    let active: Bool
    @State private var hover = false

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: doc.kind == .text ? "doc.text" : "eye").font(.system(size: 11))
            Text(doc.name).font(.system(size: 12, weight: active ? .semibold : .regular)).lineLimit(1)
            Spacer(minLength: 8)
            ZStack {
                if doc.dirty && !hover { Circle().fill(Color.primary.opacity(0.6)).frame(width: 7, height: 7) }
                Button { model.requestClose(file: doc) } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)) }
                    .buttonStyle(.plain).opacity(hover || (active && !doc.dirty) ? 0.7 : 0)
            }
            .frame(width: 14, height: 14)
        }
        .padding(.horizontal, 10).padding(.vertical, 3).frame(minWidth: 110, maxWidth: 220)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(active ? Color.accentColor.opacity(0.14) : hover ? Color.primary.opacity(0.07) : .clear))
        .contentShape(Rectangle())
        .onTapGesture { model.show(file: doc) }
        .onHover { hover = $0 }
        .help(doc.host.map { "\($0):\(doc.path)" } ?? doc.path)
    }
}
