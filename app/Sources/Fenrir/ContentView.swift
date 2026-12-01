import SwiftUI

/// Left sidebar (machine header, meetings, session cards) | main area (tab bar over terminal and right panel).
struct ContentView: View {
    @EnvironmentObject var model: AppModel

    private var sidebarShown: Bool { model.showSidebar && model.activeMachine != nil }

    var body: some View {
        VStack(spacing: 0) {
            // The top bar's leading region keeps the sidebar width on every tab, landing included.
            TabBar(sidebarShown: model.showSidebar)
            HStack(spacing: 0) {
                if sidebarShown {
                    SidebarView().frame(width: model.sidebarWidth)
                        .overlay(alignment: .trailing) { SidebarResizeHandle() }
                    Divider()
                } else if model.activeMachine != nil {
                    SidebarRail()
                    Divider()
                }
                // The machine view stays mounted behind the landing zone so terminals are never detached.
                ZStack {
                    MachineView()
                    if model.activeMachine == nil { LandingView() }
                }
                .background(Color(nsColor: .windowBackgroundColor))
            }
        }
        .ignoresSafeArea(edges: .top)
        .navigationTitle(title)
        .animation(.easeInOut(duration: 0.18), value: sidebarShown)
        .sheet(isPresented: $model.showQuickSwitcher) { QuickSwitcher() }
        .sheet(isPresented: $model.showAddProject) { AddProjectSheet() }
        .alert("Error", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK") {}
        } message: { Text(model.errorMessage ?? "") }
    }

    private var title: String {
        if model.activeMachine == nil { return "Fenrir" }
        return model.showSftp ? "SFTP" : model.showMeetings ? "Meetings" : model.activeProject?.name ?? model.activeMachine?.name ?? "Fenrir"
    }
}

/// The active tab's machine: terminal in the middle, files and context on the right.
struct MachineView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                if !model.showMeetings && !model.showSftp && (!model.activeFiles.isEmpty || (model.selectedSession?.extraTerminals.isEmpty == false)) {
                    FileStrip()
                }
                ZStack {
                    TerminalStack().opacity(model.showMeetings || model.showSftp || model.shownDoc != nil || model.selectedSession == nil ? 0 : 1)
                    if let s = model.selectedSession, s.host != nil, !model.showMeetings, !model.showSftp, model.shownDoc == nil {
                        ReconnectOverlay(item: s)
                    }
                    if model.showSftp {
                        SftpView(sftp: model.sftp)
                    } else if model.showMeetings {
                        MeetingsView(app: model)
                    } else if let d = model.shownDoc {
                        FileView(doc: d)
                    } else if model.selectedSession == nil {
                        EmptyState(icon: "terminal", title: "Select a project",
                                   detail: "Each project keeps its own terminal sessions running while you switch.")
                    }
                }
            }
            if model.showPanel && !model.showMeetings && !model.showSftp {
                Divider()
                RightPanel()
            }
        }
    }
}

/// Drag strip on the sidebar's right edge; the top bar follows because both read `sidebarWidth`.
struct SidebarResizeHandle: View {
    @EnvironmentObject var model: AppModel
    @State private var startWidth: CGFloat?

    var body: some View {
        Color.clear.frame(width: 7).contentShape(Rectangle())
            .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { v in
                    let start = startWidth ?? model.sidebarWidth
                    startWidth = start
                    model.sidebarWidth = min(max(start + v.translation.width, AppModel.sidebarRange.lowerBound), AppModel.sidebarRange.upperBound)
                }
                .onEnded { _ in startWidth = nil })
    }
}

/// Shown over a remote terminal while its ssh link is down: a pulsing pill at the top and a light veil.
struct ReconnectOverlay: View {
    @ObservedObject var item: SessionItem
    @State private var pulse = false

    var body: some View {
        if item.state == .reconnecting {
            ZStack(alignment: .top) {
                Color.primary.opacity(0.05)
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Reconnecting to \(item.host ?? "host")").font(.system(size: 12, weight: .semibold))
                    if item.reconnectAttempt > 1 {
                        Text("Attempt \(item.reconnectAttempt)").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background(Capsule().fill(.regularMaterial))
                .overlay(Capsule().strokeBorder(Theme.needsInput.opacity(pulse ? 0.9 : 0.25), lineWidth: 1.5))
                .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
                .padding(.top, 12)
            }
            .allowsHitTesting(false)
            .transition(.opacity)
            .onAppear { withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { pulse = true } }
        }
    }
}
