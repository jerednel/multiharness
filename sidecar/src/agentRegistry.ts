import { join } from "node:path";
import { AgentSession, type EventSink, type RequestRename } from "./agentSession.js";
import type { ProviderConfig } from "./providers.js";
import { getGitHubCopilotBaseUrlFromStore, type OAuthStore } from "./oauthStore.js";
import type { BuildMode } from "./prompts.js";
import type { NameSource } from "./agentSession.js";

export type CreateOptions = {
  workspaceId: string;
  projectId: string;
  worktreePath: string;
  buildMode: BuildMode;
  providerConfig: ProviderConfig;
  /// Whether the workspace is still wearing its random adjective-noun name
  /// (eligible for AI rename on first prompt) or has a deliberate name.
  /// Defaults to "named" when omitted so callers that don't set it can't
  /// accidentally trigger an AI rename.
  nameSource?: NameSource;
  projectContext?: string;
  workspaceContext?: string;
  /// Worktree-root CLAUDE.md (or AGENTS.md) contents, loaded by the Mac
  /// when the global auto-load setting is on. Passed straight through to
  /// AgentSession; the sidecar never reads the file itself.
  agentContext?: string;
  /// Human-readable orientation, plumbed through to the AgentSession's
  /// system prompt. All optional for backwards compat — when missing
  /// the orientation block falls back to "Working directory: <path>".
  projectName?: string;
  branchName?: string;
  baseBranch?: string;
  /// When true, append the QA-ready sentinel instruction to the build
  /// system prompt so the primary agent emits the `<<MULTIHARNESS_QA_READY>>`
  /// token when it considers a feature done. The Mac watches for it on
  /// `agent_end` to auto-trigger a QA review.
  qaSentinelEnabled?: boolean;
};

export class AgentRegistry {
  private readonly sessions = new Map<string, AgentSession>();

  constructor(
    private readonly dataDir: string,
    private readonly sink: EventSink,
    private readonly oauthStore?: OAuthStore,
    private readonly requestRename?: RequestRename,
  ) {}

  async create(opts: CreateOptions): Promise<void> {
    if (this.sessions.has(opts.workspaceId)) {
      throw new Error(`session for workspace ${opts.workspaceId} already exists`);
    }
    const jsonlPath = join(
      this.dataDir,
      "workspaces",
      opts.workspaceId,
      "messages.jsonl",
    );
    // Copilot's per-tenant API host is embedded in the token's proxy-ep
    // claim, so we can't know it until we've resolved a live token. Do
    // it once here — pi-ai's registry ships the individual host as a
    // placeholder, but Business/Enterprise tenants live elsewhere and
    // requests to the wrong host 404 rather than proxying. Fatal-on-missing
    // means "user selected a Copilot model but never signed in", which
    // should surface as an obvious error rather than the request 404-ing
    // out of pi-ai's transport layer later.
    let copilotBaseUrl: string | undefined;
    if (opts.providerConfig.kind === "github-copilot") {
      if (!this.oauthStore) {
        throw new Error("github-copilot requires oauthStore");
      }
      copilotBaseUrl = await getGitHubCopilotBaseUrlFromStore(this.oauthStore);
      if (!copilotBaseUrl) {
        throw new Error(
          "not logged in to GitHub Copilot — sign in via Settings › Providers first",
        );
      }
    }
    const session = new AgentSession({
      workspaceId: opts.workspaceId,
      projectId: opts.projectId,
      worktreePath: opts.worktreePath,
      buildMode: opts.buildMode,
      providerConfig: opts.providerConfig,
      jsonlPath,
      sink: this.sink,
      oauthStore: this.oauthStore,
      nameSource: opts.nameSource ?? "named",
      requestRename: this.requestRename,
      projectContext: opts.projectContext,
      workspaceContext: opts.workspaceContext,
      agentContext: opts.agentContext,
      projectName: opts.projectName,
      branchName: opts.branchName,
      baseBranch: opts.baseBranch,
      qaSentinelEnabled: opts.qaSentinelEnabled,
      copilotBaseUrl,
    });
    this.sessions.set(opts.workspaceId, session);
  }

  get(workspaceId: string): AgentSession {
    const s = this.sessions.get(workspaceId);
    if (!s) throw new Error(`no session for workspace ${workspaceId}`);
    return s;
  }

  has(workspaceId: string): boolean {
    return this.sessions.has(workspaceId);
  }

  list(): string[] {
    return [...this.sessions.keys()];
  }

  /** Push a new workspace context to a single session if present. No-op
   *  when no session exists (the next agent.create will pick up the new
   *  value from the persisted DB). */
  applyWorkspaceContext(workspaceId: string, text: string): void {
    this.sessions.get(workspaceId)?.setWorkspaceContext(text);
  }

  /** Push a new project context to every session whose projectId matches. */
  applyProjectContext(projectId: string, text: string): void {
    for (const s of this.sessions.values()) {
      if (s.projectId === projectId) {
        s.setProjectContext(text);
      }
    }
  }

  async dispose(workspaceId: string): Promise<void> {
    const s = this.sessions.get(workspaceId);
    if (!s) return;
    await s.dispose();
    this.sessions.delete(workspaceId);
  }

  async disposeAll(): Promise<void> {
    for (const id of [...this.sessions.keys()]) await this.dispose(id);
  }

  /** Push a synthetic error event through the sink so the UI can stop showing
   *  "Streaming…" forever when a prompt fails before any agent_end fires. */
  emitError(workspaceId: string, message: string): void {
    this.sink(workspaceId, {
      type: "agent_error",
      message,
    } as unknown as Parameters<EventSink>[1]);
    // Also synthesize agent_end so the UI's isStreaming flag clears.
    this.sink(workspaceId, {
      type: "agent_end",
      messages: [],
    } as unknown as Parameters<EventSink>[1]);
  }
}
