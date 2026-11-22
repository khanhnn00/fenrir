import SwiftUI

@MainActor
final class MeetingsModel: ObservableObject {
    enum Scope: String, CaseIterable { case unassigned = "Unassigned", assigned = "Assigned" }
    @Published var scope = Scope.unassigned
    @Published private(set) var meetings: [Meeting] = []
    @Published var selectedID: Int64?
    @Published private(set) var minutes: String?
    @Published private(set) var busy = false
    @Published private(set) var loadingMinutes = false
    @Published var status: String?
    @Published var failure: String?
    private let app: AppModel

    init(app: AppModel) { self.app = app; reload() }

    var selected: Meeting? { meetings.first { $0.id == selectedID } }

    func reload() {
        let core = app.core
        switch scope {
        case .unassigned:
            meetings = (try? core.listMeetings(projectId: nil)) ?? []
        case .assigned:
            meetings = app.projects.flatMap { (try? core.listMeetings(projectId: $0.id)) ?? [] }.sorted { $0.heldAt > $1.heldAt }
        }
        if !meetings.contains(where: { $0.id == selectedID }) { selectedID = meetings.first?.id }
        app.refreshMeetingCount()
        loadMinutes()
    }

    /// Pulls from every connected source; a failing source does not stop the others.
    func fetch() {
        let sources = app.connectors.filter { !(ConnectorKeys.token($0.id) ?? "").isEmpty }
        guard !sources.isEmpty else { return }
        let core = app.core
        busy = true; failure = nil; status = nil
        Task {
            var parts: [String] = [], errors: [String] = []
            for c in sources {
                let (id, token) = (c.id, ConnectorKeys.token(c.id) ?? "")
                do {
                    let r = try await Task.detached { try core.fetchMeetings(connectorId: id, token: token) }.value
                    parts.append("\(c.label): \(r.total) meetings, \(r.newCount) new")
                } catch { errors.append("\(c.label): \(error)") }
            }
            status = parts.joined(separator: " · ")
            failure = errors.isEmpty ? nil : errors.joined(separator: " · ")
            busy = false
            reload()
        }
    }

    func loadMinutes() {
        minutes = nil
        guard let m = selected, let token = ConnectorKeys.token(m.source) else { return }
        let (core, id) = (app.core, m.id)
        loadingMinutes = true
        Task {
            let text = try? await Task.detached { try core.meetingMinutes(id: id, token: token) }.value
            if selectedID == id { minutes = text ?? ""; loadingMinutes = false }
        }
    }

    func assign(to project: Project) {
        guard let m = selected, let token = ConnectorKeys.token(m.source) else { return }
        let core = app.core
        busy = true; failure = nil
        Task {
            do {
                let path = try await Task.detached { try core.assignMeeting(id: m.id, projectId: project.id, token: token) }.value
                status = "Saved to \(project.host.map { "\($0):" } ?? "")\(path.abbreviatingHome)"
            } catch { failure = "\(error)" }
            busy = false
            reload()
        }
    }
}

struct MeetingsView: View {
    @EnvironmentObject var app: AppModel
    @StateObject private var model: MeetingsModel

    init(app: AppModel) { _model = StateObject(wrappedValue: MeetingsModel(app: app)) }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if !hasKeyedConnector {
                connectState
            } else if model.meetings.isEmpty && !model.busy {
                EmptyState(icon: "tray", title: model.scope == .unassigned ? "Inbox is empty" : "Nothing assigned yet",
                           detail: model.scope == .unassigned ? "Press Fetch to pull new meetings from your connectors." : "Assigned meetings appear here.")
            } else {
                HStack(spacing: 0) {
                    list.frame(width: 300)
                    Divider()
                    preview
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .onChange(of: model.scope) { _ in model.reload() }
        .onChange(of: model.selectedID) { _ in model.loadMinutes() }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text("Meetings").font(.system(size: 15, weight: .semibold))
            Picker("", selection: $model.scope) {
                ForEach(MeetingsModel.Scope.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden().frame(width: 190)
            Spacer()
            if let f = model.failure {
                Label(f, systemImage: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(.red).lineLimit(1)
            } else if let s = model.status {
                Text(s).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            if model.busy { ProgressView().controlSize(.small) }
            Button { model.fetch() } label: { Label("Fetch", systemImage: "arrow.clockwise") }
                .disabled(model.busy || !hasKeyedConnector)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    private var hasKeyedConnector: Bool {
        app.connectors.contains { !(ConnectorKeys.token($0.id) ?? "").isEmpty }
    }

    /// Nothing connected yet.
    private var connectState: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "key.horizontal").font(.system(size: 28)).foregroundStyle(.tertiary)
            Text("Connect a meeting source").font(.system(size: 13, weight: .medium))
            Text("Add an MCP server (URL and API key) in Settings. Keys stay in the macOS Keychain.")
                .font(.system(size: 11)).foregroundStyle(.secondary)
            SettingsLink { Text("Add a connector") }.controlSize(.regular)
            Spacer()
        }.frame(maxWidth: .infinity)
    }

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 4) {
                ForEach(app.connectors.filter { (ConnectorKeys.token($0.id) ?? "").isEmpty }, id: \.id) { c in
                    HStack(spacing: 6) {
                        Image(systemName: "key.horizontal")
                        Text("\(c.label) has no key")
                        Spacer()
                        SettingsLink { Text("Add key") }.controlSize(.small)
                    }.font(.system(size: 11)).foregroundStyle(.secondary).padding(8)
                }
                ForEach(sourceGroups, id: \.0) { source, items in
                    if sourceGroups.count > 1 {
                        Text(sourceTitle(source).uppercased()).font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                            .tracking(0.6).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 6).padding(.top, 8)
                    }
                    ForEach(items, id: \.id) { m in
                    Button { model.selectedID = m.id } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(m.title).font(.system(size: 12.5, weight: .medium)).lineLimit(2).multilineTextAlignment(.leading)
                            HStack(spacing: 6) {
                                Text(String(m.heldAt.prefix(10)))
                                Text("·"); Text(m.sourceProject).lineLimit(1)
                                if !m.hasMinutes { Text("no minutes").foregroundStyle(Theme.needsInput) }
                            }.font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 8).fill(m.id == model.selectedID ? Color.accentColor.opacity(0.14) : .clear))
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    }
                }
            }.padding(8)
        }
    }

    /// Meetings grouped by connector, in connector order; sources whose connector was removed come last.
    private var sourceGroups: [(String, [Meeting])] {
        let known = app.connectors.map(\.id)
        let extra = Set(model.meetings.map(\.source)).subtracting(known).sorted()
        return (known + extra).compactMap { src in
            let items = model.meetings.filter { $0.source == src }
            return items.isEmpty ? nil : (src, items)
        }
    }

    private func sourceTitle(_ source: String) -> String {
        app.connectors.first { $0.id == source }?.label ?? source
    }

    @ViewBuilder private var preview: some View {
        if let m = model.selected {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(m.title).font(.system(size: 14, weight: .semibold))
                        Text("\(String(m.heldAt.prefix(10))) · \(m.sourceProject)").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    assignControl(m)
                }.padding(14)
                Divider()
                ScrollView {
                    if model.loadingMinutes {
                        ProgressView().controlSize(.small).padding(30).frame(maxWidth: .infinity)
                    } else if let t = model.minutes, !t.isEmpty {
                        MarkdownView(text: t).padding(16)
                    } else {
                        EmptyState(icon: "text.badge.xmark", title: "No minutes yet", detail: "The connector returned no content for this meeting.")
                    }
                }
            }
        } else {
            EmptyState(icon: "text.alignleft", title: "Select a meeting", detail: "Preview its minutes and assign it to a project.")
        }
    }

    @ViewBuilder private func assignControl(_ m: Meeting) -> some View {
        if let pid = m.projectId, let p = app.projects.first(where: { $0.id == pid }) {
            Label(p.name, systemImage: "checkmark.circle.fill").foregroundStyle(Theme.idle).font(.system(size: 12))
        } else {
            Menu {
                ForEach(app.machines, id: \.id) { machine in
                    let projects = app.projects(on: machine)
                    if !projects.isEmpty {
                        Section(machine.name) {
                            ForEach(projects, id: \.id) { p in Button(p.name) { model.assign(to: p) } }
                        }
                    }
                }
            } label: { Label("Assign to project", systemImage: "folder.badge.plus") }
                .menuStyle(.borderedButton).fixedSize().disabled(model.busy || app.projects.isEmpty)
        }
    }
}
