import Foundation
import Observation
#if canImport(AppKit)
import AppKit
#endif

/// Owns app-level state: providers, projects, current selection.
@MainActor
@Observable
public final class AppStore {
    public var projects: [Project] = []
    public var providers: [ProviderRecord] = []
    public var selectedProjectId: UUID?
    public var sidebarMode: SidebarMode = .singleProject {
        didSet {
            guard oldValue != sidebarMode else { return }
            UserDefaults.standard.set(sidebarMode.rawValue, forKey: Self.sidebarModeDefaultsKey)
        }
    }
    public static let sidebarModeDefaultsKey = "MultiharnessSidebarMode"
    public var playCompletionSound: Bool = true {
        didSet {
            guard oldValue != playCompletionSound else { return }
            UserDefaults.standard.set(playCompletionSound, forKey: Self.playCompletionSoundDefaultsKey)
        }
    }
    public static let playCompletionSoundDefaultsKey = "MultiharnessPlayCompletionSound"
    /// Opt-out: when on (default), the Mac reads the worktree-root
    /// CLAUDE.md (falling back to AGENTS.md) before every agent.create
    /// and ships its contents to the sidecar as an `<agent_context>`
    /// block. File edits take effect on next session creation; no live
    /// re-read mid-conversation.
    public var autoLoadAgentContext: Bool = true {
        didSet {
            guard oldValue != autoLoadAgentContext else { return }
            UserDefaults.standard.set(autoLoadAgentContext, forKey: Self.autoLoadAgentContextDefaultsKey)
        }
    }
    public static let autoLoadAgentContextDefaultsKey = "MultiharnessAutoLoadAgentContext"
    public static let anthropicConsoleProviderName = "Claude (API Usage Billing)"
    public var sidecarStatus: SidecarManager.Status = .stopped
    public var lastError: String?
    /// Increments every time the sidecar (re)binds. Views observe this to
    /// re-run their per-workspace `agent.create` after a sidecar restart.
    public var sidecarBindingVersion: Int = 0
    /// Number of in-flight relay requests from remote clients (iOS). When
    /// non-zero the Mac UI surfaces a small "iPhone activity" indicator so
    /// the user knows to glance over in case a TCC dialog needs approval.
    public var remoteActivityCount: Int = 0
    /// True while an Anthropic OAuth login is in flight.
    public var anthropicLoginInProgress: Bool = false
    public var anthropicLoginError: String?
    /// True while a ChatGPT (OpenAI Codex) OAuth login is in flight.
    public var openaiLoginInProgress: Bool = false
    public var openaiLoginError: String?
    /// True while an Anthropic Console (API Usage Billing) login is in flight.
    public var anthropicConsoleLoginInProgress: Bool = false
    public var anthropicConsoleLoginError: String?
    /// True while a GitHub Copilot OAuth login is in flight.
    public var githubCopilotLoginInProgress: Bool = false
    public var githubCopilotLoginError: String?
    /// Copilot device-flow user code shown to the user alongside the
    /// GitHub verification URL. Cleared when the flow completes (either
    /// success or error). Distinct from the URL because Copilot's flow
    /// requires the user to type this code into GitHub's page — unlike
    /// Anthropic/OpenAI's PKCE flows where the callback happens
    /// automatically. Non-nil ⇔ Copilot login is mid-flight AND has
    /// reached the device-verification stage.
    public var githubCopilotUserCode: String?
    /// The GitHub verification URL surfaced during device flow (usually
    /// `https://github.com/login/device`). Presented alongside the user
    /// code so the user can visit it manually if the auto-open failed.
    public var githubCopilotVerificationURL: String?

    private let env: AppEnvironment
    public var appEnv: AppEnvironment { env }

    /// Convenience: pull every workspace across every project from SQLite.
    /// Used at boot / sidecar-rebind to bootstrap sessions remotely.
    public func persistenceWorkspaces() throws -> [Workspace] {
        try env.persistence.listWorkspaces(projectId: nil)
    }

    /// Tell the sidecar about every non-archived workspace so any client
    /// (Mac UI, iOS companion, future tooling) can call agent.prompt without
    /// first opening the workspace in the Mac UI. Idempotent — sessions that
    /// already exist surface "already exists" errors which we ignore.
    public func bootstrapAllSessions(workspaces: [Workspace]) async {
        for ws in workspaces where ws.archivedAt == nil {
            do {
                try await createAgentSession(for: ws)
            } catch AgentSessionError.controlClientUnavailable,
                    AgentSessionError.providerNotFound,
                    AgentSessionError.projectNotFound {
                continue  // bootstrap skips silently like before
            } catch {
                FileHandle.standardError.write(
                    "[bootstrap] agent.create for \(ws.name) failed: \(error)\n".data(using: .utf8) ?? Data()
                )
            }
        }
    }

    /// Create an agent session in the sidecar for the given workspace.
    /// Swallows "already exists" (idempotent). Throws `AgentSessionError` for
    /// missing pre-conditions and re-throws other `ControlError`s so callers
    /// can surface them to the user.
    @MainActor
    public func createAgentSession(for workspace: Workspace) async throws {
        guard let client = env.control else {
            throw AgentSessionError.controlClientUnavailable
        }
        guard let provider = providers.first(where: { $0.id == workspace.providerId }) else {
            throw AgentSessionError.providerNotFound
        }
        guard let project = projects.first(where: { $0.id == workspace.projectId }) else {
            throw AgentSessionError.projectNotFound
        }
        let cfg = providerConfig(provider: provider, modelId: workspace.modelId)
        let mode = workspace.effectiveBuildMode(in: project)
        // Auto-QA wiring: tell the sidecar to append the QA-ready
        // sentinel instruction to the build system prompt when the
        // workspace has QA enabled AND a QA model is resolvable from
        // workspace+project. The Mac watches for the token on
        // `agent_end` and fires `runQA` automatically.
        // Live-read CLAUDE.md (or AGENTS.md) from the worktree root if the
        // user hasn't opted out. Done on every agent.create so file edits
        // take effect on the next session — no SQLite caching.
        let agentContext: String
        if autoLoadAgentContext,
           let loaded = AgentContextLoader.load(worktreePath: workspace.worktreePath) {
            agentContext = loaded
        } else {
            agentContext = ""
        }
        let params: [String: Any] = [
            "workspaceId": workspace.id.uuidString,
            "projectId": project.id.uuidString,
            "worktreePath": workspace.worktreePath,
            "buildMode": mode.rawValue,
            "providerConfig": cfg,
            "nameSource": workspace.nameSource.rawValue,
            "projectContext": project.contextInstructions,
            "workspaceContext": workspace.contextInstructions,
            "agentContext": agentContext,
            // Orientation fields the sidecar slots into a
            // <workspace_orientation> block at the top of the system
            // prompt so the agent doesn't ask "which project / repo?"
            // after every first message.
            "projectName": project.name,
            "branchName": workspace.branchName,
            "baseBranch": workspace.baseBranch,
            "qaSentinelEnabled": Self.qaSentinelEnabledForCreate(
                workspace: workspace, project: project
            ),
        ]
        do {
            _ = try await client.call(method: "agent.create", params: params)
        } catch let e as ControlError {
            if case .remote(_, let msg) = e, msg.contains("already exists") {
                return  // benign — both callers treat this as success
            }
            throw e
        }
    }

    /// QA auto-trigger is wired up only when QA is enabled for the
    /// workspace AND a QA provider+model is actually resolvable. Sending
    /// the sentinel addendum when no QA model is configured would just
    /// produce a sentinel token in the transcript with nothing to do
    /// when it appears.
    public static func qaSentinelEnabledForCreate(workspace: Workspace, project: Project) -> Bool {
        guard workspace.effectiveQaEnabled(in: project) else { return false }
        let (providerId, modelId) = workspace.qaPopoverInitialSelection(in: project)
        guard providerId != nil else { return false }
        let trimmed = (modelId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty
    }

    @MainActor
    public func setProjectDefaultBuildMode(projectId: UUID, mode: BuildMode) throws {
        guard let idx = projects.firstIndex(where: { $0.id == projectId }) else { return }
        var updated = projects[idx]
        updated.defaultBuildMode = mode
        try env.persistence.upsertProject(updated)
        projects[idx] = updated
    }

    /// Persist the project-level "default QA on/off for new workspaces"
    /// toggle. Doesn't touch existing workspaces' overrides — only
    /// workspaces with `qaEnabled == nil` will pick up the new value.
    @MainActor
    public func setProjectDefaultQaEnabled(projectId: UUID, enabled: Bool) throws {
        guard let idx = projects.firstIndex(where: { $0.id == projectId }) else { return }
        var updated = projects[idx]
        updated.defaultQaEnabled = enabled
        try env.persistence.upsertProject(updated)
        projects[idx] = updated
    }

    /// Persist the project-level default QA provider/model pair. Both
    /// fields move together — passing nil for either clears both, since
    /// a provider without a model isn't usable. Model picks survive the
    /// `defaultQaEnabled` toggle (spec §2): a project can stage a model
    /// without enabling QA broadly.
    @MainActor
    public func setProjectDefaultQaModel(
        projectId: UUID,
        providerId: UUID?,
        modelId: String?
    ) throws {
        guard let idx = projects.firstIndex(where: { $0.id == projectId }) else { return }
        var updated = projects[idx]
        let trimmedModel = modelId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let pid = providerId, let mid = trimmedModel, !mid.isEmpty {
            updated.defaultQaProviderId = pid
            updated.defaultQaModelId = mid
        } else {
            updated.defaultQaProviderId = nil
            updated.defaultQaModelId = nil
        }
        try env.persistence.upsertProject(updated)
        projects[idx] = updated
    }

    /// Persist the project-level default for the QA auto-apply loop.
    /// Same semantics as `setProjectDefaultQaEnabled`: only workspaces
    /// with `qaAutoApply == nil` inherit the new value.
    @MainActor
    public func setProjectDefaultQaAutoApply(projectId: UUID, enabled: Bool) throws {
        guard let idx = projects.firstIndex(where: { $0.id == projectId }) else { return }
        var updated = projects[idx]
        updated.defaultQaAutoApply = enabled
        try env.persistence.upsertProject(updated)
        projects[idx] = updated
    }

    @MainActor
    public func setProjectDefaultBaseBranch(projectId: UUID, value: String) throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw RemoteError.bad("defaultBaseBranch cannot be empty")
        }
        guard let idx = projects.firstIndex(where: { $0.id == projectId }) else { return }
        var updated = projects[idx]
        updated.defaultBaseBranch = trimmed
        try env.persistence.upsertProject(updated)
        projects[idx] = updated
    }

    /// Persist a new workspace-level context override, mirror it into the
    /// in-memory `WorkspaceStore`, and push it to the live agent session if
    /// one is running. Safe to call when no session is live — the next
    /// `agent.create` will read the fresh value from SQLite.
    @MainActor
    public func setWorkspaceContext(
        workspaceStore: WorkspaceStore,
        workspaceId: UUID,
        text: String
    ) async throws {
        guard let idx = workspaceStore.workspaces.firstIndex(where: { $0.id == workspaceId }) else { return }
        var updated = workspaceStore.workspaces[idx]
        updated.contextInstructions = text
        try env.persistence.upsertWorkspace(updated)
        workspaceStore.workspaces[idx] = updated
        if let client = env.control {
            _ = try? await client.call(
                method: "agent.applyWorkspaceContext",
                params: [
                    "workspaceId": workspaceId.uuidString,
                    "contextInstructions": text,
                ]
            )
        }
    }

    /// Change a workspace's provider and/or model. Persists the new
    /// values, kills the current sidecar session (the agent's model is
    /// baked in at construction), and recreates the session with the
    /// new config. The persisted JSONL history is untouched — past
    /// turns still render in the UI — but the new session starts with a
    /// fresh inference buffer.
    @MainActor
    public func changeWorkspaceProviderAndModel(
        workspaceStore: WorkspaceStore,
        workspace: Workspace,
        providerId: UUID,
        modelId: String
    ) async throws {
        if workspace.providerId == providerId && workspace.modelId == modelId {
            return
        }
        guard let idx = workspaceStore.workspaces.firstIndex(where: { $0.id == workspace.id }) else {
            return
        }
        var updated = workspaceStore.workspaces[idx]
        updated.providerId = providerId
        updated.modelId = modelId
        try env.persistence.upsertWorkspace(updated)
        workspaceStore.workspaces[idx] = updated

        if let client = env.control {
            _ = try? await client.call(
                method: "agent.dispose",
                params: ["workspaceId": workspace.id.uuidString]
            )
        }
        try await createAgentSession(for: updated)
    }

    /// Fire-and-forget QA review for `workspace`. Constructs the first
    /// message Mac-side (diff vs base + last user + last assistant turn,
    /// truncated to ~50 KB) and calls `qa.run` on the sidecar. The
    /// sidecar streams events; the workspace's `AgentStore` picks them
    /// up via the existing event subscription path.
    ///
    /// Throws when the provider/model can't be resolved or the control
    /// client isn't connected. Per-turn agent failures during the QA
    /// run surface as `agent_error`/`agent_end` events through the
    /// existing path — they don't throw out of this call.
    @MainActor
    public func runQA(
        workspace: Workspace,
        providerId: UUID,
        modelId: String,
        turns: [ConversationTurn]
    ) async throws {
        guard let client = env.control else {
            throw AgentSessionError.controlClientUnavailable
        }
        guard let provider = providers.first(where: { $0.id == providerId }) else {
            throw AgentSessionError.providerNotFound
        }
        let trimmedModel = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else {
            throw AgentSessionError.providerNotFound
        }
        let cfg = providerConfig(provider: provider, modelId: trimmedModel)
        // Building the first message shells out to `git diff` against the
        // base branch, which can be slow (and produce many MB of output).
        // Run it off the main actor so the UI stays responsive.
        let worktree = env.worktree
        let worktreePath = workspace.worktreePath
        let branchName = workspace.branchName
        let baseBranch = workspace.baseBranch
        let firstMessage = await Task.detached(priority: .userInitiated) {
            QaFirstMessageBuilder.build(
                worktree: worktree,
                worktreePath: worktreePath,
                branchName: branchName,
                baseBranch: baseBranch,
                turns: turns
            )
        }.value
        let project = projects.first(where: { $0.id == workspace.projectId })
        var params: [String: Any] = [
            "workspaceId": workspace.id.uuidString,
            "firstMessage": firstMessage,
            "providerConfig": cfg,
            "branchName": workspace.branchName,
            "baseBranch": workspace.baseBranch,
        ]
        if let projectName = project?.name {
            params["projectName"] = projectName
        }
        _ = try await client.call(method: "qa.run", params: params)
    }

    /// Persist a new project-level context override and push it to every
    /// live agent session inside that project.
    @MainActor
    public func setProjectContext(projectId: UUID, text: String) async throws {
        guard let idx = projects.firstIndex(where: { $0.id == projectId }) else { return }
        var updated = projects[idx]
        updated.contextInstructions = text
        try env.persistence.upsertProject(updated)
        projects[idx] = updated
        if let client = env.control {
            _ = try? await client.call(
                method: "agent.applyProjectContext",
                params: [
                    "projectId": projectId.uuidString,
                    "contextInstructions": text,
                ]
            )
        }
    }

    public init(env: AppEnvironment) {
        self.env = env
        if let raw = UserDefaults.standard.string(forKey: Self.sidebarModeDefaultsKey),
           let mode = SidebarMode(rawValue: raw) {
            self.sidebarMode = mode
        }
        // Default true when never written; false only if the user explicitly toggled off.
        if UserDefaults.standard.object(forKey: Self.playCompletionSoundDefaultsKey) != nil {
            self.playCompletionSound = UserDefaults.standard.bool(forKey: Self.playCompletionSoundDefaultsKey)
        }
        if UserDefaults.standard.object(forKey: Self.autoLoadAgentContextDefaultsKey) != nil {
            self.autoLoadAgentContext = UserDefaults.standard.bool(forKey: Self.autoLoadAgentContextDefaultsKey)
        }
        // Sync current status — sidecar.start() may have already fired before
        // this store was constructed, in which case the callback below would
        // never see the .running transition.
        self.sidecarStatus = env.sidecar.status
        env.sidecar.onStatusChange = { [weak self] s in
            Task { @MainActor in self?.sidecarStatus = s }
        }
    }

    public var selectedProject: Project? {
        guard let id = selectedProjectId else { return nil }
        return projects.first(where: { $0.id == id })
    }

    public func load() {
        do {
            self.projects = try env.persistence.listProjects()
            self.providers = try env.persistence.listProviders()
            // Reactivate persisted security-scoped bookmarks so subprocesses
            // (git, file reads) stop re-prompting for Documents/Desktop access.
            for proj in projects {
                if let bm = proj.repoBookmark {
                    _ = BookmarkScope.shared.resolve(id: proj.id, bookmark: bm)
                }
            }
            if selectedProjectId == nil {
                selectedProjectId = projects.first?.id
            }
        } catch {
            lastError = String(describing: error)
        }
    }

    /// Add a project from a URL the user just picked via NSOpenPanel — this is
    /// the moment to capture a security-scoped bookmark while the implicit
    /// grant is still active.
    public func addProject(name: String, repoURL: URL, defaultBaseBranch: String) {
        var bookmark: Data?
        do {
            bookmark = try BookmarkScope.makeBookmark(for: repoURL)
        } catch {
            // If bookmarking fails (e.g. URL is no longer accessible), fall
            // through and persist with no bookmark — we'll re-prompt later.
            FileHandle.standardError.write(
                "[app] bookmark for \(repoURL.path) failed: \(error)\n".data(using: .utf8) ?? Data()
            )
        }
        let p = Project(
            name: name,
            slug: slugify(name),
            repoPath: repoURL.path,
            defaultBaseBranch: defaultBaseBranch.isEmpty ? "main" : defaultBaseBranch,
            repoBookmark: bookmark
        )
        do {
            try env.persistence.upsertProject(p)
            projects.append(p)
            if let bm = bookmark {
                _ = BookmarkScope.shared.resolve(id: p.id, bookmark: bm)
            }
            if selectedProjectId == nil { selectedProjectId = p.id }
        } catch {
            lastError = String(describing: error)
        }
    }

    public func removeProject(_ project: Project) {
        do {
            BookmarkScope.shared.release(id: project.id)
            try env.persistence.deleteProject(id: project.id)
            projects.removeAll { $0.id == project.id }
            if selectedProjectId == project.id {
                selectedProjectId = projects.first?.id
            }
        } catch {
            lastError = String(describing: error)
        }
    }

    public func addProvider(
        name: String,
        kind: ProviderKind,
        piProvider: String?,
        baseUrl: String?,
        defaultModelId: String?,
        apiKey: String?
    ) {
        let keychainAccount: String?
        if let k = apiKey, !k.isEmpty {
            keychainAccount = "\(name)-\(UUID().uuidString.prefix(8))"
        } else {
            keychainAccount = nil
        }
        let rec = ProviderRecord(
            name: name,
            kind: kind,
            piProvider: piProvider,
            baseUrl: baseUrl,
            defaultModelId: defaultModelId,
            keychainAccount: keychainAccount
        )
        do {
            if let acct = keychainAccount, let key = apiKey, !key.isEmpty {
                try env.keychain.setKey(key, account: acct)
            }
            try env.persistence.upsertProvider(rec)
            providers.append(rec)
        } catch {
            lastError = String(describing: error)
        }
    }

    public func setProviderDefaultModel(_ provider: ProviderRecord, modelId: String) {
        guard let idx = providers.firstIndex(where: { $0.id == provider.id }) else { return }
        var updated = providers[idx]
        updated.defaultModelId = modelId.isEmpty ? nil : modelId
        do {
            try env.persistence.upsertProvider(updated)
            providers[idx] = updated
        } catch {
            lastError = String(describing: error)
        }
    }

    public func removeProvider(_ provider: ProviderRecord) {
        do {
            if let acct = provider.keychainAccount {
                try? env.keychain.deleteKey(account: acct)
            }
            try env.persistence.deleteProvider(id: provider.id)
            providers.removeAll { $0.id == provider.id }
        } catch {
            lastError = String(describing: error)
        }
    }

    /// Return the in-memory api key for a provider (resolves keychain) or nil if no account stored.
    public func apiKey(for provider: ProviderRecord) -> String? {
        guard let acct = provider.keychainAccount else { return nil }
        return try? env.keychain.getKey(account: acct)
    }

    /// Discovered model from the sidecar's `models.list` RPC.
    public struct DiscoveredModel: Identifiable, Hashable, Sendable {
        public let id: String
        public let name: String?
        public let contextWindow: Int?
        public let source: String
    }

    /// Fetch the available models for a provider via the sidecar's `models.list`.
    public func listModels(for provider: ProviderRecord) async throws -> [DiscoveredModel] {
        guard let client = env.control else {
            throw NSError(domain: "AppStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "control client not connected"])
        }
        // Build a wire config; modelId isn't used by listModels but is required by the type.
        let cfg = providerConfig(provider: provider, modelId: provider.defaultModelId ?? "unspecified")
        let result = try await client.call(method: "models.list", params: ["providerConfig": cfg]) as? [String: Any]
        let arr = result?["models"] as? [[String: Any]] ?? []
        return arr.compactMap { dict in
            guard let id = dict["id"] as? String, !id.isEmpty else { return nil }
            return DiscoveredModel(
                id: id,
                name: dict["name"] as? String,
                contextWindow: (dict["contextWindow"] as? Int) ?? (dict["contextWindow"] as? Double).map(Int.init),
                source: (dict["source"] as? String) ?? "remote"
            )
        }
    }

    /// Build the wire-level provider config the sidecar expects.
    public func providerConfig(provider: ProviderRecord, modelId: String) -> [String: Any] {
        switch provider.kind {
        case .piKnown:
            var cfg: [String: Any] = [
                "kind": "pi-known",
                "provider": provider.piProvider ?? "",
                "modelId": modelId,
            ]
            if let key = apiKey(for: provider) { cfg["apiKey"] = key }
            if provider.name == Self.anthropicConsoleProviderName {
                cfg["consoleMint"] = true
            }
            return cfg
        case .openaiCompatible:
            var cfg: [String: Any] = [
                "kind": "openai-compatible",
                "modelId": modelId,
                "baseUrl": provider.baseUrl ?? "",
            ]
            if let key = apiKey(for: provider) { cfg["apiKey"] = key }
            return cfg
        case .anthropic:
            var cfg: [String: Any] = [
                "kind": "anthropic",
                "modelId": modelId,
                "apiKey": apiKey(for: provider) ?? "",
            ]
            if let url = provider.baseUrl { cfg["baseUrl"] = url }
            return cfg
        case .anthropicOauth:
            return [
                "kind": "anthropic-oauth",
                "modelId": modelId,
            ]
        case .openaiCodexOauth:
            return [
                "kind": "openai-codex-oauth",
                "modelId": modelId,
            ]
        case .githubCopilot:
            return [
                "kind": "github-copilot",
                "modelId": modelId,
            ]
        }
    }

    // MARK: - Anthropic OAuth

    /// Kick off the Anthropic OAuth flow. The sidecar opens a local
    /// callback server, surfaces the auth URL via an `anthropic_auth_url`
    /// event, and resolves when login completes. On success we add a
    /// ProviderRecord with kind .anthropicOauth so the user can pick it
    /// when creating workspaces.
    public func signInWithAnthropic() async {
        guard let client = env.control else {
            anthropicLoginError = "control client not connected"
            return
        }
        anthropicLoginInProgress = true
        anthropicLoginError = nil
        defer { anthropicLoginInProgress = false }
        do {
            _ = try await client.call(method: "auth.anthropic.start", params: [:])
            // On success, add a provider record (idempotent — skip if one
            // already exists with kind anthropicOauth).
            if !providers.contains(where: { $0.kind == .anthropicOauth }) {
                addProvider(
                    name: "Claude (OAuth)",
                    kind: .anthropicOauth,
                    piProvider: "anthropic",
                    baseUrl: nil,
                    defaultModelId: nil,
                    apiKey: nil
                )
            }
        } catch {
            anthropicLoginError = String(describing: error)
        }
    }

    /// Called by the registry when an `anthropic_auth_url` event arrives.
    public func openAnthropicAuthURL(_ url: String) {
        openExternalURL(url)
    }

    /// Same flow as signInWithAnthropic but for ChatGPT (OpenAI Codex).
    public func signInWithChatGPT() async {
        guard let client = env.control else {
            openaiLoginError = "control client not connected"
            return
        }
        openaiLoginInProgress = true
        openaiLoginError = nil
        defer { openaiLoginInProgress = false }
        do {
            _ = try await client.call(method: "auth.openai.start", params: [:])
            if !providers.contains(where: { $0.kind == .openaiCodexOauth }) {
                addProvider(
                    name: "ChatGPT (OAuth)",
                    kind: .openaiCodexOauth,
                    piProvider: "openai-codex",
                    baseUrl: nil,
                    defaultModelId: nil,
                    apiKey: nil
                )
            }
        } catch {
            openaiLoginError = String(describing: error)
        }
    }

    /// Kick off the GitHub Copilot OAuth device flow. Unlike Anthropic
    /// Pro/Max and ChatGPT (both PKCE-with-local-callback), Copilot is
    /// a device-code flow: the sidecar surfaces a URL + short user code
    /// via `github_copilot_auth_url`, the user visits the URL and types
    /// the code into GitHub's device page, and pi-ai polls GitHub until
    /// the code is confirmed. `enterpriseDomain` is empty for github.com
    /// or `company.ghe.com` for GitHub Enterprise Server tenants. The
    /// call blocks until login completes (or errors) — can take minutes
    /// while waiting for the user, so callers should not `await` on the
    /// main actor; wrap in a `Task { … }` and let the UI observe the
    /// `githubCopilotLoginInProgress` flag.
    public func signInWithGitHubCopilot(enterpriseDomain: String = "") async {
        guard let client = env.control else {
            githubCopilotLoginError = "control client not connected"
            return
        }
        githubCopilotLoginInProgress = true
        githubCopilotLoginError = nil
        githubCopilotUserCode = nil
        githubCopilotVerificationURL = nil
        defer {
            githubCopilotLoginInProgress = false
            githubCopilotUserCode = nil
            githubCopilotVerificationURL = nil
        }
        do {
            _ = try await client.call(
                method: "auth.githubCopilot.start",
                params: ["enterpriseDomain": enterpriseDomain]
            )
            if !providers.contains(where: { $0.kind == .githubCopilot }) {
                addProvider(
                    name: "GitHub Copilot",
                    kind: .githubCopilot,
                    piProvider: "github-copilot",
                    baseUrl: nil,
                    defaultModelId: nil,
                    apiKey: nil
                )
            }
        } catch {
            githubCopilotLoginError = String(describing: error)
        }
    }

    /// Called by the registry when a `github_copilot_auth_url` event
    /// arrives. Stashes the user code + verification URL for the UI to
    /// render and opens the URL in the user's browser (GitHub's device
    /// page is designed to receive the code interactively, but we open
    /// it too so the user doesn't have to click Copy-then-Paste from a
    /// second surface). Distinct from `openAnthropicAuthURL` because
    /// Anthropic's PKCE flow encodes the code in the URL and doesn't
    /// need a separately-rendered secret.
    public func handleGitHubCopilotAuthURL(_ url: String, userCode: String?) {
        githubCopilotVerificationURL = url
        githubCopilotUserCode = userCode
        openExternalURL(url)
    }

    /// Kick off the Anthropic Console OAuth flow. Unlike Pro/Max, the
    /// sidecar mints a real Console API key (sk-ant-api03-…) and returns
    /// it; we stash the key in Keychain and register a normal pi-known
    /// anthropic provider. Subsequent calls bill as API usage on the
    /// user's Console org.
    public func signInWithAnthropicConsole() async {
        guard let client = env.control else {
            anthropicConsoleLoginError = "control client not connected"
            return
        }
        anthropicConsoleLoginInProgress = true
        anthropicConsoleLoginError = nil
        defer { anthropicConsoleLoginInProgress = false }
        do {
            let result = try await client.call(
                method: "auth.anthropic.console.start",
                params: [:]
            )
            guard
                let dict = result as? [String: Any],
                let apiKey = dict["apiKey"] as? String,
                apiKey.hasPrefix("sk-ant-api")
            else {
                anthropicConsoleLoginError = "sidecar returned an unexpected payload: \(String(describing: result))"
                return
            }
            let countBefore = providers.count
            addProvider(
                name: Self.anthropicConsoleProviderName,
                kind: .piKnown,
                piProvider: "anthropic",
                baseUrl: nil,
                defaultModelId: nil,
                apiKey: apiKey
            )
            if providers.count == countBefore {
                anthropicConsoleLoginError =
                    "minted API key, but failed to save provider locally: \(lastError ?? "unknown error"). Revoke the orphaned key in console.anthropic.com and retry."
            }
        } catch {
            anthropicConsoleLoginError = String(describing: error)
        }
    }

    public func openOpenAIAuthURL(_ url: String) {
        openExternalURL(url)
    }

    private func openExternalURL(_ url: String) {
        if let u = URL(string: url) {
            #if canImport(AppKit)
            NSWorkspace.shared.open(u)
            #endif
        }
    }

    // MARK: - Global default provider+model

    /// Reads the global fallback (provider, model) pair used by quick-create
    /// when the project's previous workspace, project defaults, and provider
    /// default have all whiffed. Returns nil if either key is absent or the
    /// stored provider id is malformed.
    public func getGlobalDefault() -> (providerId: UUID, modelId: String)? {
        do {
            guard
                let providerStr = try env.persistence.getSetting("default_provider_id"),
                let providerId = UUID(uuidString: providerStr),
                let modelId = try env.persistence.getSetting("default_model_id"),
                !modelId.isEmpty
            else { return nil }
            return (providerId, modelId)
        } catch {
            return nil
        }
    }

    /// Persist or clear the global default. Pass nil for either to clear both
    /// — we only treat the pair as meaningful, never half-set.
    public func setGlobalDefault(providerId: UUID?, modelId: String?) throws {
        if let pid = providerId, let mid = modelId, !mid.isEmpty {
            try env.persistence.setSetting("default_provider_id", value: pid.uuidString)
            try env.persistence.setSetting("default_model_id", value: mid)
        } else {
            // Settings has no DELETE; writing "" signals "absent" —
            // getGlobalDefault treats a non-UUID provider string and an
            // empty model string as nil.
            try env.persistence.setSetting("default_provider_id", value: "")
            try env.persistence.setSetting("default_model_id", value: "")
        }
    }

    // MARK: - Projects root

    private static let projectsRootSettingKey = "projects_root"

    private static var defaultProjectsRoot: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop/Multiharness").path
    }

    public var projectsRoot: String {
        (try? env.persistence.getSetting(Self.projectsRootSettingKey))
            ?? Self.defaultProjectsRoot
    }

    public func setProjectsRoot(_ path: String) throws {
        try env.persistence.setSetting(Self.projectsRootSettingKey, value: path)
    }

    /// Create a brand-new project by making a folder and initialising a git
    /// repo in it. Returns the new project.
    @discardableResult
    public func createEmptyProject(
        name: String,
        defaultBaseBranch: String
    ) throws -> Project {
        let root = (projectsRoot as NSString).standardizingPath
        let slug = slugify(name)
        let folder = (root as NSString).appendingPathComponent(slug)
        let fm = FileManager.default
        try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let branch = defaultBaseBranch.isEmpty ? "main" : defaultBaseBranch
        try shell("git", "-C", folder, "init")
        try shell("git", "-C", folder, "config", "user.name", "Multiharness")
        try shell("git", "-C", folder, "config", "user.email", "multiharness@local")
        try shell("git", "-C", folder, "checkout", "--orphan", branch)
        try shell("git", "-C", folder, "commit", "--allow-empty", "-m", "Initial commit")
        let p = Project(
            name: name,
            slug: slug,
            repoPath: folder,
            defaultBaseBranch: defaultBaseBranch.isEmpty ? "main" : defaultBaseBranch,
            repoBookmark: nil
        )
        try env.persistence.upsertProject(p)
        projects.append(p)
        if selectedProjectId == nil { selectedProjectId = p.id }
        return p
    }

    @discardableResult
    private func shell(_ tool: String, _ args: String...) throws -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = [tool] + args
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        proc.waitUntilExit()
        return proc.terminationStatus == 0
    }
}

// MARK: - AgentSessionError

public enum AgentSessionError: Error, CustomStringConvertible {
    case controlClientUnavailable
    case providerNotFound
    case projectNotFound

    public var description: String {
        switch self {
        case .controlClientUnavailable: return "control client not connected"
        case .providerNotFound: return "provider not found"
        case .projectNotFound: return "project not found"
        }
    }
}
