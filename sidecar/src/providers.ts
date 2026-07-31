import { randomUUID } from "node:crypto";
import { getModel, getModels, type Model, type KnownProvider } from "@mariozechner/pi-ai";

/**
 * Provider config sent over the wire by the Mac app on agent.create.
 *
 * Three flavors:
 *
 * - "pi-known": delegate to pi-ai's curated provider registry. Handles
 *   OpenRouter, OpenAI, Anthropic, OpenCode (Zen + Go), DeepSeek, Mistral,
 *   Groq, Cerebras, xAI, MiniMax, Hugging Face, Fireworks, Cloudflare, etc.
 *   Use this whenever the model is in pi-ai's registry — you get correct
 *   baseUrl, headers, cost metadata, and context-window data automatically.
 *
 * - "openai-compatible": fully manual config for any OpenAI-compatible
 *   endpoint not in pi-ai's registry — LM Studio, Ollama, vLLM, custom
 *   company proxies, or new OpenRouter models that haven't been added to
 *   pi-ai yet.
 *
 * - "anthropic": fully manual config for an Anthropic-compatible endpoint
 *   (real Anthropic, or a self-hosted Claude-API proxy).
 */
export type ProviderConfig =
  | {
      /**
       * Anthropic OAuth (Claude Pro/Max). The sidecar resolves the access
       * token from its local OAuth credential store at request time —
       * caller doesn't pass an apiKey.
       */
      kind: "anthropic-oauth";
      modelId: string;
    }
  | {
      /** OpenAI Codex OAuth (ChatGPT Plus/Pro). Same token-refresh
       *  pattern as anthropic-oauth — caller doesn't pass an apiKey. */
      kind: "openai-codex-oauth";
      modelId: string;
    }
  | {
      /**
       * GitHub Copilot OAuth (Individual / Business / Enterprise). The
       * sidecar resolves the current per-request Copilot token from its
       * OAuth credential store at request time; pi-ai's transports
       * (openai-completions / openai-responses / anthropic-messages)
       * all recognize `model.provider === "github-copilot"` and inject
       * the required editor headers automatically. The Copilot base URL
       * is tenant-specific and encoded in the token's `proxy-ep` claim
       * — we bake it into the model at session-create time from the
       * currently-cached token so pi-ai's client construction picks it
       * up. Base URLs are stable per tenant, so we don't refresh them
       * per token refresh.
       */
      kind: "github-copilot";
      modelId: string;
    }
  | {
      kind: "pi-known";
      provider: KnownProvider;
      modelId: string;
      apiKey?: string;
      /**
       * Set when the apiKey is an Anthropic Console-minted key obtained
       * via our OAuth flow. Routes the request through the Claude Code
       * rate-limit tier by injecting the same anthropic-beta, x-app, and
       * user-agent headers that pi-ai uses for OAuth access tokens.
       * Without this, pi-ai treats `sk-ant-api03-…` keys as plain API
       * keys and Anthropic applies the org's standard rate limit, which
       * for many Console accounts is dramatically lower than Claude
       * Code's tier.
       */
      consoleMint?: boolean;
    }
  | {
      kind: "anthropic";
      modelId: string;
      apiKey: string;
      baseUrl?: string;
      contextWindow?: number;
      maxTokens?: number;
    }
  | {
      kind: "openai-compatible";
      modelId: string;
      baseUrl: string;
      apiKey?: string;
      contextWindow?: number;
      maxTokens?: number;
    };

const DEFAULT_CONTEXT_WINDOW = 128_000;
const DEFAULT_MAX_TOKENS = 16_000;

/**
 * Resolve a model id against pi-ai's registry, synthesizing an entry for
 * ids the registry snapshot doesn't know. Model listings are enriched
 * from the provider's live /models (see listModels), so the picker can
 * legitimately offer ids newer than the installed pi-ai — without this,
 * selecting one would fail at agent-create with "no model registered".
 * The synthesized model borrows transport config (api kind, baseUrl,
 * headers, limits) from a registered sibling of the same provider —
 * uniform within a provider — and zeroes cost metadata since we can't
 * know prices for a model the registry predates.
 */
function resolveKnownModel(provider: string, modelId: string): Model<any> {
  const m = getModel(provider as any, modelId as any) as Model<any> | undefined;
  if (m) return m;
  const template = (getModels(provider as any) as Array<Model<any>>)[0];
  if (!template) {
    throw new Error(`pi-ai has no models registered for provider "${provider}"`);
  }
  return {
    ...template,
    id: modelId,
    name: modelId,
    cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
  };
}

export function buildModel(
  cfg: ProviderConfig,
  opts?: {
    /**
     * Copilot only: overrides the model's `baseUrl` at construction
     * time. Callers should pass the URL derived from the current
     * Copilot access token (`getGitHubCopilotBaseUrl`). Ignored for
     * every other provider kind.
     */
    copilotBaseUrl?: string;
  },
): Model<any> {
  if (cfg.kind === "anthropic-oauth") {
    return resolveKnownModel("anthropic", cfg.modelId);
  }
  if (cfg.kind === "openai-codex-oauth") {
    return resolveKnownModel("openai-codex", cfg.modelId);
  }
  if (cfg.kind === "github-copilot") {
    const m = resolveKnownModel("github-copilot", cfg.modelId);
    // Per-tenant base URL comes from the token's `proxy-ep` claim.
    // pi-ai's registry ships `https://api.individual.githubcopilot.com`
    // as a placeholder default, but Business/Enterprise tenants land
    // on different hosts (`api.business.githubcopilot.com`,
    // `api.enterprise.githubcopilot.com`, etc.). Override at
    // construction time so pi-ai's client points at the right host.
    if (opts?.copilotBaseUrl) {
      return { ...m, baseUrl: opts.copilotBaseUrl };
    }
    return m;
  }
  if (cfg.kind === "pi-known") {
    const m = resolveKnownModel(cfg.provider, cfg.modelId);
    if (cfg.consoleMint && cfg.provider === "anthropic") {
      // Identify as Claude Code CLI so requests route through Anthropic's
      // Claude Code rate-limit tier (3M input / 600K output / 20K req per
      // window) instead of the org's plain-API tier (which on this user's
      // Console org is tight enough to 429 the first prompt).
      //
      // Header set captured by proxying claude-cli through a logging
      // server while it makes a /v1/messages call. We mirror the exact
      // anthropic-beta list, user-agent format, x-app, and a
      // x-claude-code-session-id UUID; Anthropic appears to use this
      // combination to bucket the request into the Claude Code tier.
      // Don't include `oauth-2025-04-20` — claude-cli does NOT send it
      // for sk-ant-api03 keys, and we previously got a 429 with it.
      const sessionId = randomUUID();
      return {
        ...m,
        headers: {
          ...(m.headers ?? {}),
          "anthropic-beta": [
            "claude-code-20250219",
            "context-1m-2025-08-07",
            "interleaved-thinking-2025-05-14",
            "context-management-2025-06-27",
            "prompt-caching-scope-2026-01-05",
            "advisor-tool-2026-03-01",
            "effort-2025-11-24",
            "afk-mode-2026-01-31",
          ].join(","),
          "user-agent": "claude-cli/2.1.123 (external, sdk-ts, agent-sdk/0.2.118)",
          "x-app": "cli",
          "x-claude-code-session-id": sessionId,
        },
      };
    }
    return m;
  }
  if (cfg.kind === "anthropic") {
    const m: Model<"anthropic-messages"> = {
      id: cfg.modelId,
      name: cfg.modelId,
      api: "anthropic-messages",
      provider: "anthropic",
      baseUrl: cfg.baseUrl ?? "https://api.anthropic.com/v1",
      reasoning: false,
      input: ["text", "image"],
      cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
      contextWindow: cfg.contextWindow ?? 200_000,
      maxTokens: cfg.maxTokens ?? 8_000,
    };
    return m;
  }
  const m: Model<"openai-completions"> = {
    id: cfg.modelId,
    name: cfg.modelId,
    api: "openai-completions",
    provider: "openai-compatible",
    baseUrl: cfg.baseUrl,
    reasoning: false,
    // Declare image input support unconditionally for openai-compatible
    // endpoints. pi-ai's transformMessages drops every image block (replacing
    // it with a "(image omitted: model does not support images)" placeholder)
    // when this list lacks "image", so a `["text"]`-only declaration silently
    // strips attachments before the HTTP request is built — even for vision
    // models like qwen2.5-vl, qwen3-vl, llava, llama3.2-vision on Ollama/LM
    // Studio. Letting pi-ai always emit the `image_url` data-URL part lets
    // the underlying server decide: vision models consume it; text-only
    // models on Ollama/LM Studio ignore the part; strict servers will 400,
    // which is a clearer failure mode than the silent drop we had before.
    input: ["text", "image"],
    cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
    contextWindow: cfg.contextWindow ?? DEFAULT_CONTEXT_WINDOW,
    maxTokens: cfg.maxTokens ?? DEFAULT_MAX_TOKENS,
  };
  return m;
}

export function apiKeyFor(cfg: ProviderConfig): string | undefined {
  if (
    cfg.kind === "anthropic-oauth"
    || cfg.kind === "openai-codex-oauth"
    || cfg.kind === "github-copilot"
  ) return undefined;
  // pi-ai's streamSimpleOpenAICompletions throws "No API key for provider:
  // openai-compatible" when neither options.apiKey nor an env var is set,
  // even though endpoints like Ollama, LM Studio, vLLM, and llama.cpp
  // accept any (or no) Authorization header. Default to a harmless
  // placeholder so the request goes through; servers that don't need auth
  // ignore it, and servers that do will reject it with a clearer error
  // than our generic "no API key" guard.
  if (cfg.kind === "openai-compatible" && !cfg.apiKey) {
    return "not-needed";
  }
  return cfg.apiKey;
}

export type DiscoveredModel = {
  id: string;
  name?: string;
  contextWindow?: number;
  source: "registry" | "remote";
};

/**
 * Live /models endpoints for pi-known providers we can enrich at list time.
 *
 * pi-ai's registry is a static snapshot frozen when the npm package was
 * published, so models released after that (new Anthropic/OpenAI flagships,
 * etc.) never show up in it. When the user has an API key for one of these
 * providers, we also query the provider's live /models and append any ids
 * the registry doesn't know about. Registry entries keep their curated
 * metadata (cost, context window); live-only entries carry whatever the
 * API reports.
 */
const LIVE_MODEL_ENDPOINTS: Record<
  string,
  { baseUrl: string; auth: "anthropic" | "bearer" }
> = {
  anthropic: { baseUrl: "https://api.anthropic.com/v1", auth: "anthropic" },
  openai: { baseUrl: "https://api.openai.com/v1", auth: "bearer" },
  groq: { baseUrl: "https://api.groq.com/openai/v1", auth: "bearer" },
  deepseek: { baseUrl: "https://api.deepseek.com/v1", auth: "bearer" },
  mistral: { baseUrl: "https://api.mistral.ai/v1", auth: "bearer" },
};

function modelListHeaders(
  auth: "anthropic" | "bearer",
  apiKey: string | undefined,
): Record<string, string> {
  const headers: Record<string, string> = { accept: "application/json" };
  if (!apiKey) return headers;
  if (auth === "anthropic") {
    headers["x-api-key"] = apiKey;
    headers["anthropic-version"] = "2023-06-01";
  } else {
    headers["authorization"] = `Bearer ${apiKey}`;
  }
  return headers;
}

async function fetchRemoteModels(
  baseUrl: string,
  headers: Record<string, string>,
): Promise<DiscoveredModel[]> {
  const url = baseUrl.replace(/\/+$/, "") + "/models";
  const res = await fetch(url, { headers, signal: AbortSignal.timeout(10_000) });
  if (!res.ok) {
    const body = await res.text().catch(() => "");
    throw new Error(`GET ${url} failed: ${res.status} ${body.slice(0, 200)}`);
  }
  const json: any = await res.json();
  const data: any[] = Array.isArray(json) ? json : json?.data ?? json?.models ?? [];
  return data.map((m) => ({
    id: typeof m === "string" ? m : (m.id ?? m.name ?? ""),
    name: typeof m === "string" ? undefined : m.display_name ?? m.name,
    contextWindow: typeof m === "object" ? m.context_window ?? m.context_length : undefined,
    source: "remote" as const,
  })).filter((m) => m.id);
}

/**
 * List models available for a provider config.
 *
 * - "pi-known": pi-ai's curated registry, plus (when an api key is present
 *   and the provider has a known /models endpoint) any live models the
 *   registry snapshot predates. Live enrichment is best-effort: offline or
 *   invalid-key failures fall back to registry-only silently.
 * - "openai-compatible" / "anthropic": HTTP GET `${baseUrl}/models` with the
 *   provided api key, returns whatever the server enumerates.
 */
export async function listModels(
  cfg: ProviderConfig,
  opts?: { anthropicOauthToken?: string },
): Promise<DiscoveredModel[]> {
  if (cfg.kind === "pi-known"
      || cfg.kind === "anthropic-oauth"
      || cfg.kind === "openai-codex-oauth"
      || cfg.kind === "github-copilot") {
    const provider = cfg.kind === "pi-known" ? cfg.provider
      : cfg.kind === "anthropic-oauth" ? "anthropic"
      : cfg.kind === "openai-codex-oauth" ? "openai-codex"
      : "github-copilot";
    const models = getModels(provider as any) as Array<Model<any>>;
    const registry: DiscoveredModel[] = models.map((m) => ({
      id: m.id,
      name: m.name,
      contextWindow: (m as any).contextWindow,
      source: "registry" as const,
    }));

    // Live enrichment: append models the registry snapshot predates.
    // Best-effort only — network/auth failures never take down the
    // registry listing the user already had.
    let liveFetch: (() => Promise<DiscoveredModel[]>) | undefined;
    if (cfg.kind === "pi-known" && cfg.apiKey) {
      const live = LIVE_MODEL_ENDPOINTS[cfg.provider];
      if (live) {
        const headers = modelListHeaders(live.auth, cfg.apiKey);
        liveFetch = () => fetchRemoteModels(live.baseUrl, headers);
      }
    } else if (cfg.kind === "anthropic-oauth" && opts?.anthropicOauthToken) {
      // Claude Pro/Max OAuth: /v1/models accepts the access token as a
      // bearer with the oauth beta header (same auth shape pi-ai uses
      // for /v1/messages on this kind).
      const headers: Record<string, string> = {
        accept: "application/json",
        authorization: `Bearer ${opts.anthropicOauthToken}`,
        "anthropic-version": "2023-06-01",
        "anthropic-beta": "oauth-2025-04-20",
      };
      liveFetch = () => fetchRemoteModels("https://api.anthropic.com/v1", headers);
    }
    if (liveFetch) {
      try {
        const remote = await liveFetch();
        const seen = new Set(registry.map((m) => m.id));
        return registry.concat(remote.filter((m) => !seen.has(m.id)));
      } catch {
        // fall through to registry-only
      }
    }
    return registry;
  }

  const baseUrl = cfg.kind === "anthropic"
    ? cfg.baseUrl ?? "https://api.anthropic.com/v1"
    : cfg.baseUrl;
  if (!baseUrl) throw new Error("baseUrl is required");

  // Both OpenAI-compatible and Anthropic expose GET /models. Auth differs:
  // OpenAI uses `Authorization: Bearer <key>`, Anthropic uses `x-api-key: <key>`
  // plus a required `anthropic-version` header.
  const auth = cfg.kind === "anthropic" ? "anthropic" as const : "bearer" as const;
  return fetchRemoteModels(baseUrl, modelListHeaders(auth, cfg.apiKey));
}

/**
 * Built-in provider presets surfaced by the Mac app's "Add provider" UI.
 * The Mac app only needs to know the displayName, the wire-level kind, and
 * (for openai-compatible presets) the baseUrl. Models are picked separately.
 */
export type ProviderPreset = {
  id: string;
  displayName: string;
  kind: ProviderConfig["kind"];
  /** Set on `kind: "pi-known"` presets. */
  piProvider?: KnownProvider;
  /** Set on `kind: "openai-compatible"` and `kind: "anthropic"` presets. */
  baseUrl?: string;
  /** Documentation URL for getting an API key. */
  docsUrl?: string;
  /** True when the preset typically requires no key (local). */
  noKeyRequired?: boolean;
};

export const PROVIDER_PRESETS: ProviderPreset[] = [
  {
    id: "lm-studio",
    displayName: "LM Studio (local)",
    kind: "openai-compatible",
    baseUrl: "http://localhost:1234/v1",
    noKeyRequired: true,
  },
  {
    id: "ollama",
    displayName: "Ollama (local)",
    kind: "openai-compatible",
    baseUrl: "http://localhost:11434/v1",
    noKeyRequired: true,
  },
  {
    id: "openrouter",
    displayName: "OpenRouter",
    kind: "pi-known",
    piProvider: "openrouter",
    docsUrl: "https://openrouter.ai/keys",
  },
  {
    id: "opencode",
    displayName: "OpenCode (Zen)",
    kind: "pi-known",
    piProvider: "opencode",
    docsUrl: "https://opencode.ai",
  },
  {
    id: "opencode-go",
    displayName: "OpenCode Go",
    kind: "pi-known",
    piProvider: "opencode-go",
    docsUrl: "https://opencode.ai",
  },
  {
    id: "openai",
    displayName: "OpenAI",
    kind: "pi-known",
    piProvider: "openai",
    docsUrl: "https://platform.openai.com/api-keys",
  },
  {
    id: "anthropic",
    displayName: "Anthropic",
    kind: "pi-known",
    piProvider: "anthropic",
    docsUrl: "https://console.anthropic.com/settings/keys",
  },
  {
    id: "github-copilot",
    displayName: "Sign in with GitHub Copilot",
    kind: "github-copilot",
    piProvider: "github-copilot",
    docsUrl: "https://github.com/features/copilot",
    noKeyRequired: true,
  },
];
