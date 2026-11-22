import SwiftUI

/// Settings → Connectors: MCP servers that deliver meetings. Add one with a URL and a key; Test works out how to read it.
struct ConnectorsSection: View {
    @EnvironmentObject var app: AppModel
    let core: FenrirCore
    @State private var editing: ConnectorDraft?

    var body: some View {
        Section("Connectors") {
            if app.connectors.isEmpty && editing == nil {
                Text("Add an MCP server that holds your meeting notes. Fenrir reads its list and content and puts what you assign into the project's .harness/meetings/.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            ForEach(app.connectors, id: \.id) { c in
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(c.label).fontWeight(.medium)
                        Text(c.endpoint).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                    if let p = c.problem {
                        Label(p, systemImage: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(.red).lineLimit(2)
                    } else if (ConnectorKeys.token(c.id) ?? "").isEmpty {
                        Label("no key", systemImage: "key.slash").font(.system(size: 11)).foregroundStyle(Theme.needsInput)
                    }
                    Button("Edit") { editing = ConnectorDraft(c) }
                    Button("Remove") { remove(c) }
                }
            }
            if let d = editing {
                ConnectorEditor(core: core, draft: d) { editing = nil }.id(d.id)
            } else {
                Button { editing = ConnectorDraft() } label: { Label("Add connector", systemImage: "plus") }
            }
        }
    }

    private func remove(_ c: Connector) {
        try? core.deleteConnector(id: c.id)
        ConnectorKeys.setToken(nil, for: c.id)
        if editing?.id == c.id { editing = nil }
        app.reloadConnectors()
    }
}

struct ConnectorDraft: Equatable {
    var id = ""
    var label = ""
    var endpoint = ""
    var token = ""
    var mapping = Mapping(mode: "", scopeTool: "", scopeArg: "", listTool: "", limitArg: "", contentTool: "", contentArg: "")

    init() {}
    init(_ c: Connector) { id = c.id; label = c.label; endpoint = c.endpoint; mapping = c.mapping; token = ConnectorKeys.token(c.id) ?? "" }

    /// Enough is filled in to fetch.
    var usable: Bool {
        !label.trimmingCharacters(in: .whitespaces).isEmpty && !endpoint.trimmingCharacters(in: .whitespaces).isEmpty
            && !token.trimmingCharacters(in: .whitespaces).isEmpty
            && (mapping.mode == "resources" || (mapping.mode == "tools" && !mapping.listTool.isEmpty && !mapping.contentTool.isEmpty && !mapping.contentArg.isEmpty))
    }
}

struct ConnectorEditor: View {
    @EnvironmentObject var app: AppModel
    let core: FenrirCore
    @State var draft: ConnectorDraft
    let onDone: () -> Void
    var autoTest = false
    @State private var busy = false
    @State private var result: (ok: Bool, text: String)?
    @State private var preview: [PreviewItem] = []
    @State private var tools: [String] = []
    @State private var showMapping = false

    init(core: FenrirCore, draft: ConnectorDraft, autoTest: Bool = false, onDone: @escaping () -> Void) {
        self.core = core; self._draft = State(initialValue: draft); self.onDone = onDone; self.autoTest = autoTest
        self._showMapping = State(initialValue: !draft.id.isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Name", text: $draft.label, prompt: Text("Team notes"))
            TextField("MCP URL", text: $draft.endpoint, prompt: Text("https://example.com/mcp"))
            SecureField("API key", text: $draft.token)
            HStack {
                Button("Test") { test() }.disabled(busy || draft.endpoint.isEmpty || draft.token.isEmpty)
                Button("Save") { save() }.disabled(busy || !draft.usable)
                Button("Cancel") { onDone() }
                if busy { ProgressView().controlSize(.small) }
                if let r = result {
                    Label(r.text, systemImage: r.ok ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .foregroundStyle(r.ok ? Theme.idle : .red).font(.system(size: 12)).lineLimit(3)
                }
            }
            if !preview.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("PREVIEW").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary).tracking(0.6)
                    ForEach(Array(preview.enumerated()), id: \.offset) { _, p in
                        HStack(spacing: 6) {
                            Text(String(p.heldAt.prefix(10))).foregroundStyle(.secondary)
                            Text(p.title).lineLimit(1)
                            Text(p.scope).foregroundStyle(.secondary).lineLimit(1)
                        }.font(.system(size: 12))
                    }
                }
            }
            DisclosureGroup("Mapping", isExpanded: $showMapping) { mappingEditor }
            Text("The key is stored in the macOS Keychain.").font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .task { if autoTest { test() } }
    }

    @ViewBuilder private var mappingEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Read via", selection: $draft.mapping.mode) {
                Text("Not set").tag("")
                Text("MCP resources").tag("resources")
                Text("MCP tools").tag("tools")
            }
            if draft.mapping.mode == "tools" {
                TextField("List tool", text: $draft.mapping.listTool)
                TextField("Scope tool (optional)", text: $draft.mapping.scopeTool, prompt: Text("lists projects or workspaces"))
                TextField("Scope argument", text: $draft.mapping.scopeArg, prompt: Text("argument of the list tool that takes the scope id"))
                TextField("Limit argument (optional)", text: $draft.mapping.limitArg)
                TextField("Content tool", text: $draft.mapping.contentTool)
                TextField("Content argument", text: $draft.mapping.contentArg, prompt: Text("argument that takes the item id"))
                if !tools.isEmpty {
                    Text("Tools on the server: \(tools.joined(separator: ", "))").font(.system(size: 11)).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            Button("Preview this mapping") { previewMapping() }.disabled(busy || !draft.usable)
        }
    }

    private func test() {
        let (core, e, t, label) = (core, draft.endpoint, draft.token, draft.label.isEmpty ? "Connector" : draft.label)
        busy = true; result = nil; preview = []
        Task {
            do {
                let (d, items) = try await Task.detached { () -> (Detection, [PreviewItem]) in
                    let d = try core.detectConnector(endpoint: e, token: t)
                    return (d, d.detected ? try core.previewConnector(endpoint: e, token: t, label: label, mapping: d.mapping) : [])
                }.value
                tools = d.tools
                if d.detected {
                    draft.mapping = d.mapping
                    preview = items
                    result = (true, items.isEmpty ? "Connected, nothing listed yet" : "Connected via \(d.mapping.mode == "resources" ? "resources" : "tools")")
                } else {
                    draft.mapping.mode = "tools"; showMapping = true
                    result = (false, "Connected, but could not tell how to read it. Fill in the mapping below.")
                }
            } catch { result = (false, "\(error)") }
            busy = false
        }
    }

    private func previewMapping() {
        let (core, e, t, label, m) = (core, draft.endpoint, draft.token, draft.label.isEmpty ? "Connector" : draft.label, draft.mapping)
        busy = true; result = nil; preview = []
        Task {
            do {
                let items = try await Task.detached { try core.previewConnector(endpoint: e, token: t, label: label, mapping: m) }.value
                preview = items
                result = (true, items.isEmpty ? "Works, nothing listed yet" : "\(items.count) item\(items.count == 1 ? "" : "s") previewed")
            } catch { result = (false, "\(error)") }
            busy = false
        }
    }

    private func save() {
        do {
            let c = try core.saveConnector(connector: Connector(id: draft.id, label: draft.label, endpoint: draft.endpoint, mapping: draft.mapping, problem: nil))
            ConnectorKeys.setToken(draft.token, for: c.id)
            app.reloadConnectors()
            onDone()
        } catch { result = (false, "\(error)") }
    }
}
