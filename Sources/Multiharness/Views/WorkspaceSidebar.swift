import SwiftUI
import MultiharnessClient
import MultiharnessCore

struct WorkspaceSidebar: View {
    @Bindable var workspaceStore: WorkspaceStore
    @Bindable var agentRegistry: AgentRegistryStore
    @Binding var selection: UUID?

    @State private var renameTarget: Workspace?

    var body: some View {
        List(selection: $selection) {
            ForEach(workspaceStore.grouped(), id: \.0) { (state, items) in
                Section {
                    ForEach(items) { ws in
                        WorkspaceRow(
                            ws: ws,
                            isStreaming: agentRegistry.stores[ws.id]?.isStreaming ?? false,
                            isUnseen: workspaceStore.unseen(ws),
                            isSelected: selection == ws.id
                        )
                        .tag(ws.id as UUID?)
                        .contextMenu { workspaceContextMenu(ws) }
                    }
                } header: {
                    MHSectionHeader(state.label)
                }
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .background(MHTheme.panel)
        .sheet(item: $renameTarget) { ws in
            RenameWorkspaceSheet(
                workspaceStore: workspaceStore,
                workspace: ws,
                isPresented: Binding(
                    get: { renameTarget != nil },
                    set: { if !$0 { renameTarget = nil } }
                )
            )
        }
    }

    @ViewBuilder
    private func workspaceContextMenu(_ ws: Workspace) -> some View {
        Button("Rename…") { renameTarget = ws }
        Divider()
        ForEach(LifecycleState.allCases, id: \.self) { other in
            Button(other.label) {
                workspaceStore.setLifecycle(ws, other)
            }
            .disabled(other == ws.lifecycleState)
        }
        Divider()
        Button("Archive (keep worktree)") {
            workspaceStore.archive(ws, removeWorktree: false)
        }
        Button("Archive + remove worktree", role: .destructive) {
            workspaceStore.archive(ws, removeWorktree: true)
        }
    }
}

struct RenameWorkspaceSheet: View {
    @Bindable var workspaceStore: WorkspaceStore
    let workspace: Workspace
    @Binding var isPresented: Bool

    @State private var draft: String
    @State private var error: String?
    @State private var inFlight: Bool = false

    init(
        workspaceStore: WorkspaceStore,
        workspace: Workspace,
        isPresented: Binding<Bool>
    ) {
        self.workspaceStore = workspaceStore
        self.workspace = workspace
        self._isPresented = isPresented
        self._draft = State(initialValue: workspace.name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Rename workspace").font(.title2).bold()
            Text("Branch and worktree path stay the same — only the display name changes.")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("Workspace name", text: $draft)
                .textFieldStyle(.roundedBorder)
                .onSubmit { commit() }
            if let err = error {
                Text(err).font(.caption).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel") { isPresented = false }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { commit() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isValid || inFlight)
            }
        }
        .padding(24)
        .frame(width: 420)
        .sheetEntry()
    }

    private var trimmed: String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isValid: Bool {
        let t = trimmed
        return !t.isEmpty && t.count <= 80 && t != workspace.name
    }

    private func commit() {
        guard isValid, !inFlight else { return }
        inFlight = true
        let snapshot = workspace
        let newName = trimmed
        Task { @MainActor in
            defer { inFlight = false }
            do {
                try await workspaceStore.requestRename(snapshot, to: newName)
                isPresented = false
            } catch {
                self.error = String(describing: error)
            }
        }
    }
}

struct WorkspaceRow: View {
    let ws: Workspace
    var showLifecycleDot: Bool = false
    var isStreaming: Bool = false
    var isUnseen: Bool = false
    /// True when this row is the selected item in the enclosing `List`.
    /// Suppresses the hover fill so it doesn't stack on top of the
    /// system-painted selection background.
    var isSelected: Bool = false

    /// Active/streaming rows get the violet gradient card from the
    /// redesign; everything else stays quiet until hovered or selected.
    private var isProminent: Bool { isSelected || isStreaming }

    var body: some View {
        HStack(alignment: .center, spacing: 7) {
            if isStreaming {
                MHGlowDot(color: MHTheme.accent, active: true)
            } else if showLifecycleDot {
                Circle()
                    .fill(Self.color(for: ws.lifecycleState))
                    .frame(width: 6, height: 6)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(ws.name)
                    .font(MHTheme.mono(12, isProminent ? .semibold : .regular))
                    .foregroundStyle(isProminent ? MHTheme.accentActiveTitle : MHTheme.textSecondary)
                Text(ws.branchName)
                    .font(MHTheme.mono(10))
                    .foregroundStyle(
                        isProminent ? MHTheme.accentBright.opacity(0.55) : MHTheme.textDim
                    )
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if isUnseen && !isStreaming {
                Circle()
                    .fill(MHTheme.accent)
                    .frame(width: 7, height: 7)
                    .shadow(color: MHTheme.accent.opacity(0.7), radius: 4)
                    .accessibilityLabel("Unseen response")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background {
            if isProminent {
                RoundedRectangle(cornerRadius: 8)
                    .fill(
                        LinearGradient(
                            colors: [MHTheme.accent.opacity(0.16), MHTheme.accent.opacity(0.06)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(MHTheme.accent.opacity(0.35), lineWidth: 1)
                    )
                    .shadow(color: MHTheme.accent.opacity(0.18), radius: 10)
            }
        }
        .contentShape(Rectangle())
        .hoverableRow(strong: true, selected: isProminent)
    }

    static func color(for state: LifecycleState) -> Color {
        switch state {
        case .inProgress: return MHTheme.accent
        case .inReview: return MHTheme.amber
        case .done: return MHTheme.green
        case .backlog: return MHTheme.textDim
        case .cancelled: return MHTheme.red.opacity(0.6)
        }
    }
}

/// Sidebar mode that lists every project as a collapsible disclosure
/// group. Each project header has a quick-create "+" and a filter toggle
/// for grouping by lifecycle status. Defaults to a flat list per project,
/// sorted by recency, with a small lifecycle dot prepended to each row.
struct AllProjectsSidebar: View {
    @Bindable var appStore: AppStore
    @Bindable var workspaceStore: WorkspaceStore
    @Bindable var agentRegistry: AgentRegistryStore
    @Binding var selection: UUID?
    let branchListService: BranchListService
    /// Called when the user taps "+" on a project header.
    var onQuickCreate: (Project) -> Void

    @State private var pendingReconcileProject: Project? = nil
    /// Hosted on the stable List parent (not inside a ForEach child)
    /// so the sheet survives `appStore.projects` mutations — e.g.
    /// saving the default base branch from inside the sheet itself.
    /// When the sheet lived on ProjectDisclosure, the array mutation
    /// re-identified ForEach children and SwiftUI/NavigationSplitView
    /// dismissed-and-re-presented the sheet on a loop.
    @State private var pendingProjectSettings: Project? = nil

    var body: some View {
        List(selection: $selection) {
            ForEach(appStore.projects) { project in
                ProjectDisclosure(
                    project: project,
                    appStore: appStore,
                    workspaceStore: workspaceStore,
                    agentRegistry: agentRegistry,
                    branchListService: branchListService,
                    selection: $selection,
                    onQuickCreate: { onQuickCreate(project) },
                    onReconcile: { pendingReconcileProject = project },
                    onOpenSettings: { pendingProjectSettings = project }
                )
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .background(MHTheme.panel)
        .sheet(item: $pendingReconcileProject) { proj in
            ReconcileSheet(
                appStore: appStore,
                workspaceStore: workspaceStore,
                project: proj,
                isPresented: Binding(
                    get: { pendingReconcileProject != nil },
                    set: { if !$0 { pendingReconcileProject = nil } }
                )
            )
        }
        .sheet(item: $pendingProjectSettings) { proj in
            ProjectSettingsSheet(
                project: proj,
                appStore: appStore,
                branchListService: branchListService,
                onClose: { pendingProjectSettings = nil }
            )
        }
    }
}

private struct ProjectDisclosure: View {
    let project: Project
    @Bindable var appStore: AppStore
    @Bindable var workspaceStore: WorkspaceStore
    let agentRegistry: AgentRegistryStore
    let branchListService: BranchListService
    @Binding var selection: UUID?
    let onQuickCreate: () -> Void
    let onReconcile: () -> Void
    /// Bubble settings-open up to the stable parent so the sheet
    /// doesn't live inside this ForEach child (see AllProjectsSidebar
    /// for the bug this avoids).
    let onOpenSettings: () -> Void

    @State private var isExpanded: Bool
    @State private var groupByStatus: Bool
    @State private var renameTarget: Workspace?

    init(
        project: Project,
        appStore: AppStore,
        workspaceStore: WorkspaceStore,
        agentRegistry: AgentRegistryStore,
        branchListService: BranchListService,
        selection: Binding<UUID?>,
        onQuickCreate: @escaping () -> Void,
        onReconcile: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void
    ) {
        self.project = project
        self.appStore = appStore
        self.workspaceStore = workspaceStore
        self.agentRegistry = agentRegistry
        self.branchListService = branchListService
        self._selection = selection
        self.onQuickCreate = onQuickCreate
        self.onReconcile = onReconcile
        self.onOpenSettings = onOpenSettings
        let expandedKey = Self.expandedKey(project.id)
        let groupKey = Self.groupKey(project.id)
        let defaults = UserDefaults.standard
        let initialExpanded = defaults.object(forKey: expandedKey) as? Bool ?? true
        let initialGroup = defaults.object(forKey: groupKey) as? Bool ?? false
        self._isExpanded = State(initialValue: initialExpanded)
        self._groupByStatus = State(initialValue: initialGroup)
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            content
        } label: {
            header
        }
        .onChange(of: isExpanded) { _, new in
            UserDefaults.standard.set(new, forKey: Self.expandedKey(project.id))
        }
        .onChange(of: groupByStatus) { _, new in
            UserDefaults.standard.set(new, forKey: Self.groupKey(project.id))
        }
        .sheet(item: $renameTarget) { ws in
            RenameWorkspaceSheet(
                workspaceStore: workspaceStore,
                workspace: ws,
                isPresented: Binding(
                    get: { renameTarget != nil },
                    set: { if !$0 { renameTarget = nil } }
                )
            )
        }
    }

    @ViewBuilder
    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "square.grid.2x2")
                .foregroundStyle(MHTheme.accent)
                .font(.caption)
            Text(project.name)
                .font(MHTheme.mono(12, .semibold))
                .foregroundStyle(MHTheme.textStrong)
            Spacer()
            Menu {
                Toggle("Group by status", isOn: $groupByStatus)
                Divider()
                Button("Project settings…") { onOpenSettings() }
            } label: {
                Image(systemName: "line.3.horizontal.decrease")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            Button(action: onReconcile) {
                Image(systemName: "arrow.triangle.merge")
                    .font(.caption)
            }
            .buttonStyle(.multiharnessIcon)
            .disabled(!hasEligibleWorkspaces)
            .help("Reconcile workspaces")
            Button(action: onQuickCreate) {
                Image(systemName: "plus")
                    .font(.caption)
            }
            .buttonStyle(.multiharnessIcon)
            .help("Quick-create workspace from \(project.defaultBaseBranch)")
        }
    }

    private var hasEligibleWorkspaces: Bool {
        workspaceStore.workspaces.contains { ws in
            ws.projectId == project.id
                && ws.archivedAt == nil
                && (ws.lifecycleState == .done || ws.lifecycleState == .inReview)
        }
    }

    @ViewBuilder
    private var content: some View {
        let items = workspaceStore.workspaces(for: project.id)
        if items.isEmpty {
            Text("No workspaces yet")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.vertical, 2)
        } else if groupByStatus {
            ForEach(workspaceStore.grouped(projectId: project.id), id: \.0) { (state, items) in
                Section {
                    ForEach(items) { ws in
                        WorkspaceRow(
                            ws: ws,
                            isStreaming: agentRegistry.stores[ws.id]?.isStreaming ?? false,
                            isUnseen: workspaceStore.unseen(ws),
                            isSelected: selection == ws.id
                        )
                        .tag(ws.id as UUID?)
                        .contextMenu { workspaceContextMenu(ws) }
                    }
                } header: {
                    MHSectionHeader(state.label)
                }
            }
        } else {
            ForEach(items) { ws in
                WorkspaceRow(
                    ws: ws,
                    showLifecycleDot: true,
                    isStreaming: agentRegistry.stores[ws.id]?.isStreaming ?? false,
                    isUnseen: workspaceStore.unseen(ws),
                    isSelected: selection == ws.id
                )
                .tag(ws.id as UUID?)
                .contextMenu { workspaceContextMenu(ws) }
            }
        }
    }

    @ViewBuilder
    private func workspaceContextMenu(_ ws: Workspace) -> some View {
        Button("Rename…") { renameTarget = ws }
        Divider()
        ForEach(LifecycleState.allCases, id: \.self) { other in
            Button(other.label) {
                workspaceStore.setLifecycle(ws, other)
            }
            .disabled(other == ws.lifecycleState)
        }
        Divider()
        Button("Archive (keep worktree)") {
            workspaceStore.archive(ws, removeWorktree: false)
        }
        Button("Archive + remove worktree", role: .destructive) {
            workspaceStore.archive(ws, removeWorktree: true)
        }
    }

    static func expandedKey(_ id: UUID) -> String {
        "MultiharnessProjectExpanded.\(id.uuidString)"
    }

    static func groupKey(_ id: UUID) -> String {
        "MultiharnessProjectGroupByStatus.\(id.uuidString)"
    }
}
