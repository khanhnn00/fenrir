import AppKit
import SwiftUI

/// `<repo>/.harness/HANDOFF.md` plus the meetings assigned to this project.
@MainActor
final class ContextModel: ObservableObject {
    @Published private(set) var handoff: String?
    @Published private(set) var meetings: [Meeting] = []
    private let core: FenrirCore
    private let project: Project
    private var watcher: FSWatcher?
    private var poll: Task<Void, Never>?

    init(core: FenrirCore, project: Project) {
        self.core = core
        self.project = project
        reload()
        if project.host == nil {
            let harness = project.path + "/.harness"
            watcher = FSWatcher(path: FileManager.default.fileExists(atPath: harness) ? harness : project.path) { [weak self] in self?.reload() }
        } else {
            poll = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 10_000_000_000)
                    self?.reload()
                }
            }
        }
    }

    deinit { poll?.cancel() }

    func reload() {
        meetings = (try? core.listMeetings(projectId: project.id)) ?? []
        guard let host = project.host else {
            handoff = try? String(contentsOfFile: project.path + "/.harness/HANDOFF.md", encoding: .utf8)
            return
        }
        let (core, path) = (core, project.path + "/.harness/HANDOFF.md")
        Task {
            handoff = try? await Task.detached { try core.readRemoteFile(host: host, path: path, maxBytes: 300_000) }.value
        }
    }

    /// Opens an assigned meeting file; remote ones are downloaded first.
    func open(_ m: Meeting) {
        guard let f = m.filePath else { return }
        guard let host = project.host else { NSWorkspace.shared.open(URL(fileURLWithPath: f)); return }
        let dir = NSTemporaryDirectory() + "fenrir-remote/\(host)"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let local = dir + "/" + (f as NSString).lastPathComponent
        let core = core
        Task {
            try? await Task.detached { try core.downloadRemoteFile(host: host, path: f, localPath: local, maxBytes: 5_000_000) }.value
            NSWorkspace.shared.open(URL(fileURLWithPath: local))
        }
    }
}

struct ContextTab: View {
    @StateObject private var model: ContextModel
    @EnvironmentObject var app: AppModel

    init(project: Project, core: FenrirCore) {
        _model = StateObject(wrappedValue: ContextModel(core: core, project: project))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                section("Handoff", icon: "doc.text") {
                    if let h = model.handoff, !h.isEmpty {
                        MarkdownView(text: h)
                    } else {
                        note("No .harness/HANDOFF.md in this project yet.")
                    }
                }
                section("Meetings", icon: "person.2.wave.2") {
                    if model.meetings.isEmpty {
                        note("No meetings assigned. Assign one from Meetings in the sidebar.")
                    }
                    ForEach(model.meetings, id: \.id) { m in
                        Button { model.open(m) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(m.title).font(.system(size: 12, weight: .medium)).lineLimit(2)
                                Text(String(m.heldAt.prefix(10))).font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
                        }.buttonStyle(.plain)
                    }
                }
            }
            .padding(14)
        }
        .onAppear { model.reload() }
    }

    private func section<C: View>(_ title: String, icon: String, @ViewBuilder content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title.uppercased(), systemImage: icon).font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary).tracking(0.6)
            content()
        }
    }

    private func note(_ s: String) -> some View {
        Text(s).font(.system(size: 11)).foregroundStyle(.secondary)
    }
}
