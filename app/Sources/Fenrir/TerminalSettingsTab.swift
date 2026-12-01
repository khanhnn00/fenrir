import AppKit
import SwiftUI

/// Loads available skills (Claude Code & Antigravity) for the open project.
@MainActor
final class TerminalSettingsModel: ObservableObject {
    @Published private(set) var skills: [SkillInfo] = []
    @Published private(set) var loading = false
    @Published var filter = ""

    private let core: FenrirCore
    private let project: Project

    init(core: FenrirCore, project: Project) {
        self.core = core
        self.project = project
    }

    var claudeSkills: [SkillInfo] { filtered(skills.filter { $0.agent == .claude }) }
    var agySkills: [SkillInfo] { filtered(skills.filter { $0.agent == .agy }) }

    private func filtered(_ list: [SkillInfo]) -> [SkillInfo] {
        let q = filter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return list }
        return list.filter { $0.name.lowercased().contains(q) || $0.description.lowercased().contains(q) }
    }

    func reload() {
        loading = true
        let core = self.core
        let host = project.host
        let path = project.path
        Task {
            let loaded = (try? await Task.detached { try core.listSkills(host: host, projectPath: path) }.value) ?? []
            skills = loaded
            loading = false
        }
    }
}

/// Right-panel "Settings" tab for the currently open terminal:
/// shows active terminal/agent info and available skills split cleanly between Claude Code and Antigravity.
struct TerminalSettingsTab: View {
    let project: Project
    @ObservedObject var session: SessionItem
    @StateObject private var model: TerminalSettingsModel
    @EnvironmentObject var app: AppModel
    @State private var claudeExpanded = true
    @State private var agyExpanded = true

    init(project: Project, session: SessionItem, core: FenrirCore) {
        self.project = project
        self.session = session
        _model = StateObject(wrappedValue: TerminalSettingsModel(core: core, project: project))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                sessionHeader
                skillsSection
            }
            .padding(14)
        }
        .onAppear { model.reload() }
        .onChange(of: session.id) { _, _ in model.reload() }
    }

    // MARK: Terminal Header
    private var sessionHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Label("TERMINAL", systemImage: "terminal")
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary).tracking(0.6)
                Spacer(minLength: 0)
                Button { model.reload() } label: {
                    Image(systemName: "arrow.clockwise").font(.system(size: 11))
                }
                .buttonStyle(.plain).foregroundStyle(.secondary).help("Refresh skills")
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Circle().fill(session.activeState.color).frame(width: 7, height: 7)
                    Text(session.activeTerminalTitle).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                    Spacer(minLength: 4)
                    agentBadge
                }
                HStack(spacing: 6) {
                    Text(session.activeState.label).font(.system(size: 11)).foregroundStyle(.secondary)
                    if let sid = session.activeConversationID, !sid.isEmpty {
                        Text("·").foregroundStyle(.tertiary)
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(sid, forType: .string)
                        } label: {
                            HStack(spacing: 3) {
                                Text(String(sid.prefix(12))).font(.system(size: 10.5, design: .monospaced))
                                Image(systemName: "doc.on.doc").font(.system(size: 9))
                            }
                            .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain).help("Copy conversation ID: \(sid)")
                    }
                    Spacer(minLength: 0)
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.045)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.07), lineWidth: 1))
        }
    }

    private var agentBadge: some View {
        let (label, color): (String, Color) = {
            guard session.activeHeardFromHook || session.activeConversationID != nil else { return ("Shell", .secondary) }
            switch session.activeAgentKind {
            case .claude: return ("Claude Code", Color.orange)
            case .agy: return ("Antigravity", Color.blue)
            }
        }()
        return Text(label)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.13)))
    }

    // MARK: Skills Section (Claude vs Antigravity separated)
    private var skillsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Label("AVAILABLE SKILLS", systemImage: "sparkles")
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary).tracking(0.6)
                Spacer(minLength: 0)
                if model.loading { ProgressView().controlSize(.mini) }
            }
            if model.skills.count > 4 {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").font(.system(size: 10.5)).foregroundStyle(.secondary)
                    TextField("Filter skills…", text: $model.filter).textFieldStyle(.plain).font(.system(size: 11.5))
                    if !model.filter.isEmpty {
                        Button { model.filter = "" } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 10.5)).foregroundStyle(.secondary) }
                            .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
            }
            skillGroup(
                title: "Claude Code",
                tint: .orange,
                skills: model.claudeSkills,
                emptyText: "No skills in .claude/skills or ~/.claude/skills.",
                expanded: $claudeExpanded
            )
            skillGroup(
                title: "Antigravity",
                tint: .blue,
                skills: model.agySkills,
                emptyText: "No skills in .agents/skills or ~/.gemini/config/skills.",
                expanded: $agyExpanded
            )
        }
    }

    private func skillGroup(title: String, tint: Color, skills: [SkillInfo], emptyText: String, expanded: Binding<Bool>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { expanded.wrappedValue.toggle() } label: {
                HStack(spacing: 6) {
                    Circle().fill(tint).frame(width: 6, height: 6)
                    Text(title).font(.system(size: 12, weight: .semibold))
                    Text("\(skills.count)")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                        .rotationEffect(.degrees(expanded.wrappedValue ? 0 : -90))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded.wrappedValue {
                if skills.isEmpty {
                    Text(emptyText).font(.system(size: 11)).foregroundStyle(.secondary).padding(.leading, 12)
                } else {
                    VStack(spacing: 6) {
                        ForEach(skills, id: \.path) { skill in
                            SkillRow(skill: skill, onOpen: {
                                app.openFile(path: skill.path, host: project.host)
                            }, onInsert: {
                                app.insertIntoActiveTerminal("/\(skill.name) ")
                            })
                        }
                    }
                }
            }
        }
    }
}

private struct SkillRow: View {
    let skill: SkillInfo
    let onOpen: () -> Void
    let onInsert: () -> Void
    @State private var hover = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(skill.name).font(.system(size: 12, weight: .medium, design: .monospaced)).lineLimit(1)
                Text(skill.scope == "project" ? "Project" : "Global")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(skill.scope == "project" ? Color.accentColor : .secondary)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Capsule().fill(skill.scope == "project" ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.06)))
                Spacer(minLength: 4)
                if hover {
                    Button(action: onInsert) {
                        Text("/").font(.system(size: 10.5, weight: .bold, design: .monospaced))
                            .frame(width: 18, height: 18)
                            .background(RoundedRectangle(cornerRadius: 4).fill(Color.accentColor.opacity(0.14)))
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .help("Insert /\(skill.name) into active terminal")
                }
            }
            if !skill.description.isEmpty {
                Text(skill.description).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(hover ? Color.primary.opacity(0.07) : Color.primary.opacity(0.04)))
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
        .onHover { hover = $0 }
        .help("Click to open \(skill.path)")
    }
}
