import Foundation
import Observation
import MultiharnessClient

/// A user message that was composed while the agent was mid-turn. Held in
/// `AgentStore.pendingMessages` until the active turn ends, then flushed
/// to the sidecar one-at-a-time via `agent.prompt`. Stable `id` so the UI
/// can address individual entries for cancellation.
public struct PendingMessage: Identifiable, Sendable {
    public let id: UUID
    public var text: String
    public var images: [TurnImage]

    public init(id: UUID = UUID(), text: String, images: [TurnImage] = []) {
        self.id = id
        self.text = text
        self.images = images
    }
}

@MainActor
@Observable
public final class AgentStore {
    public var workspaceId: UUID
    public var turns: [ConversationTurn] = []
    public var isStreaming: Bool = false
    public var connectionState: String = "disconnected"
    public var lastError: String?
    /// Per-groupId kind annotation, populated when an `agent_start`
    /// carries `kind: "qa"` (or rehydrated from the same field in the
    /// JSONL). Lets the UI theme the disclosure header without
    /// putting QA-specific fields on every `ConversationTurn`.
    public var groupKinds: [String: GroupKind] = [:]
    /// The kind of the most recent agent run. Mirrors `groupKinds` for
    /// the latest live group; kept around after the run ends so the
    /// composer's "🔍 QA running…" label can flip back to idle when
    /// `isStreaming` drops to false. See spec §12 ("Distinguishing
    /// primary streaming from QA streaming in the UI").
    public var lastGroupKind: GroupKind?
    /// FIFO queue of user messages composed while a turn is in flight.
    /// Drained one-at-a-time on `agent_end` — never sent concurrently with
    /// an active turn, since pi-agent-core's Agent.prompt() rejects
    /// overlapping calls.
    public var pendingMessages: [PendingMessage] = []
    /// Number of QA→build cycles already auto-fired during the current
    /// user task. Reset every time the user manually prompts (i.e. each
    /// `sendPrompt`). Compared against the hard cap (3) before firing
    /// another loop iteration so blocking findings can't burn unbounded
    /// tokens. See `App.swift maybeAutoApplyQaFindings`.
    public var qaAutoApplyCycles: Int = 0

    private let env: AppEnvironment
    private weak var control: ControlClient?
    private var historyLoadTask: Task<Void, Never>?

    public init(env: AppEnvironment, workspaceId: UUID, loadHistoryOnInit: Bool = true) {
        self.env = env
        self.workspaceId = workspaceId
        if loadHistoryOnInit {
            loadHistory()
        } else {
            scheduleHistoryLoad()
        }
    }

    /// Look up the kind of the group a turn belongs to. Returns `.build`
    /// for any group that didn't explicitly register as something else.
    public func groupKind(for groupId: String?) -> GroupKind {
        guard let id = groupId else { return .build }
        return groupKinds[id] ?? .build
    }

    /// Replay the persisted JSONL message log and reconstruct the visible turn
    /// list. Called once at construction so the user sees their prior
    /// conversation when they reopen a workspace (or after a sidecar crash).
    public func loadHistory() {
        let path = env.persistence.messagesPath(workspaceId: workspaceId)
        guard let data = try? Data(contentsOf: path),
              let text = String(data: data, encoding: .utf8) else { return }
        applyLoadedHistory(Self.rehydrateHistory(from: text))
    }

    private func scheduleHistoryLoad() {
        historyLoadTask?.cancel()
        let path = env.persistence.messagesPath(workspaceId: workspaceId)
        historyLoadTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let data = try? Data(contentsOf: path),
                  let text = String(data: data, encoding: .utf8)
            else { return }
            let loaded = Self.rehydrateHistory(from: text)
            guard let self else { return }
            // Keep the UI responsive: if live turns arrive before the
            // background parse finishes, don't overwrite them.
            await self.applyLoadedHistory(loaded, onlyIfEmpty: true)
        }
    }

    private func applyLoadedHistory(_ loaded: HistorySnapshot, onlyIfEmpty: Bool = false) {
        guard !onlyIfEmpty || turns.isEmpty else { return }
        self.turns = loaded.turns
        self.groupKinds = loaded.groupKinds
        self.lastGroupKind = loaded.lastGroupKind
    }

    private struct HistorySnapshot {
        let turns: [ConversationTurn]
        let groupKinds: [String: GroupKind]
        let lastGroupKind: GroupKind?
    }

    nonisolated private static func rehydrateHistory(from text: String) -> HistorySnapshot {
        var loaded: [ConversationTurn] = []
        var groupId: String?
        var groupCounter = 0
        var rehydratedKinds: [String: GroupKind] = [:]
        var rehydratedLastKind: GroupKind?
        // Re-derived from agent_start/agent_end markers in the JSONL so
        // history rehydration produces the same group structure as the
        // live event stream.
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let lineData = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let event = obj["event"] as? [String: Any],
                  let type = event["type"] as? String
            else { continue }
            switch type {
            case "agent_start":
                groupCounter += 1
                let gid = "g\(groupCounter)"
                groupId = gid
                let kind = (event["kind"] as? String) == "qa" ? GroupKind.qa : .build
                rehydratedKinds[gid] = kind
                rehydratedLastKind = kind
            case "agent_end":
                groupId = nil
            case "message_end":
                guard let msg = event["message"] as? [String: Any],
                      let role = msg["role"] as? String
                else { continue }
                let text = Self.extractText(msg["content"])
                let images = role == "user" ? Self.extractImages(msg["content"]) : []
                switch role {
                case "user":
                    // Preserve image-only user turns (no caption) — empty
                    // text alone is no longer a reason to skip.
                    if !text.isEmpty || !images.isEmpty {
                        // User turns are added before agent_start in the live
                        // flow, so they have no groupId. Persisted user
                        // message_end events arrive inside the active group;
                        // strip the groupId here so loaded history matches
                        // the live structure.
                        loaded.append(ConversationTurn(
                            role: .user,
                            text: text,
                            images: images
                        ))
                    }
                case "assistant":
                    if !text.isEmpty {
                        loaded.append(ConversationTurn(
                            role: .assistant,
                            text: text,
                            groupId: groupId
                        ))
                    }
                default:
                    break
                }
            case "tool_execution_start":
                let toolName = event["toolName"] as? String ?? "tool"
                let argsDescription = (event["args"] as? [String: Any])?["description"] as? String
                loaded.append(ConversationTurn(
                    role: .tool,
                    text: "",
                    toolName: toolName,
                    toolCallDescription: argsDescription,
                    groupId: groupId
                ))
            case "tool_execution_end":
                // Attach result to the most recent tool turn — mirrors the
                // live handleEvent path, which assumes serial execution.
                let preview = Self.extractToolResultPreview(event["result"])
                if let idx = loaded.indices.reversed().first(where: { loaded[$0].role == .tool }) {
                    loaded[idx].text = preview
                }
            case "qa_findings":
                // Reconstruct the structured QA card from the persisted
                // event. Lives inside the current group so it renders
                // alongside the rest of the QA run's tool calls.
                let verdictRaw = event["verdict"] as? String ?? "info"
                let verdict = QaVerdict(rawValue: verdictRaw)
                let summary = event["summary"] as? String ?? ""
                let findingsRaw = event["findings"] as? [[String: Any]] ?? []
                let findings = findingsRaw.compactMap(QaFinding.init(json:))
                loaded.append(ConversationTurn(
                    role: .qaFindings,
                    text: summary,
                    groupId: groupId,
                    qaVerdict: verdict,
                    qaFindings: findings
                ))
            case "context_compacted":
                // Synthetic event emitted by the sidecar when its
                // context-compactor had to elide/summarize/drop messages.
                // Render it inline so the user knows older context is no
                // longer fully present in subsequent prompts. Persisted to
                // JSONL by the sidecar so rehydration sees it.
                if let info = CompactionInfo(json: event) {
                    loaded.append(ConversationTurn(
                        role: .compaction,
                        text: "",
                        compaction: info
                    ))
                }
            default:
                break
            }
        }
        return HistorySnapshot(
            turns: loaded,
            groupKinds: rehydratedKinds,
            lastGroupKind: rehydratedLastKind
        )
    }

    nonisolated private static func extractText(_ content: Any?) -> String {
        guard let arr = content as? [[String: Any]] else {
            return content as? String ?? ""
        }
        return arr.compactMap { item -> String? in
            if (item["type"] as? String) == "text" {
                return item["text"] as? String
            }
            return nil
        }.joined()
    }

    /// Pulls image parts out of a user-message content array
    /// (pi-ai shape: `[{ type: "image", data: <base64>, mimeType }, …]`).
    /// The Mac's local JSONL persists these verbatim, so history rehydration
    /// can show the same thumbnails the user saw live.
    nonisolated private static func extractImages(_ content: Any?) -> [TurnImage] {
        guard let arr = content as? [[String: Any]] else { return [] }
        return arr.compactMap { item -> TurnImage? in
            guard (item["type"] as? String) == "image" else { return nil }
            return TurnImage(json: item)
        }
    }

    nonisolated private static func extractToolResultPreview(_ result: Any?) -> String {
        guard let dict = result as? [String: Any] else { return "" }
        if let content = dict["content"] as? [[String: Any]],
           let first = content.first,
           let text = first["text"] as? String {
            return text.count > 800 ? String(text.prefix(800)) + "…" : text
        }
        return ""
    }

    public func bind(control: ControlClient) {
        self.control = control
    }

    /// True between message_start (assistant) and message_end. While set, the
    /// next text_delta will lazily create the assistant turn — that way
    /// assistant messages that contain only tool calls (no text) never produce
    /// an empty card.
    private var assistantTurnPending = false

    /// Allocated on agent_start, cleared on agent_end. Every turn appended
    /// while this is set carries it so the renderer can collapse the run
    /// into a single disclosure group ("6 tool calls, 1 message").
    private var currentGroupId: String?
    private var liveGroupCounter: Int = 0

    /// Streaming text deltas are coalesced here and flushed into the
    /// observed `turns` array at most once per 50ms. Without this, every
    /// token from the sidecar mutates `turns` directly, so SwiftUI
    /// re-renders the whole conversation once per token (~50×/sec during
    /// fast streaming) and `text += delta` re-copies the growing string
    /// each time. Any non-delta event flushes eagerly first (see
    /// handleEvent) so text always lands in the right turn relative to
    /// tool calls and message boundaries.
    private var pendingDeltaText = ""
    private var deltaFlushTask: Task<Void, Never>?

    private static func isTextDelta(_ event: AgentEventEnvelope) -> Bool {
        guard event.type == "message_update",
              let evt = event.payload["assistantMessageEvent"] as? [String: Any]
        else { return false }
        return evt["type"] as? String == "text_delta"
    }

    private func scheduleDeltaFlush() {
        guard deltaFlushTask == nil else { return }
        deltaFlushTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard let self, !Task.isCancelled else { return }
            self.deltaFlushTask = nil
            self.flushPendingDeltaText()
        }
    }

    private func flushPendingDeltaText() {
        deltaFlushTask?.cancel()
        deltaFlushTask = nil
        guard !pendingDeltaText.isEmpty else { return }
        if let lastIdx = turns.indices.last,
           turns[lastIdx].role == .assistant {
            turns[lastIdx].text += pendingDeltaText
        }
        pendingDeltaText = ""
    }

    /// Force-clear streaming flags. Used when the underlying ControlClient
    /// disconnects mid-turn (sidecar crash, network blip). Caller is the
    /// AgentRegistryStore via its delegate path.
    public func cancelInFlight() {
        if isStreaming || assistantTurnPending {
            flushPendingDeltaText()
            isStreaming = false
            assistantTurnPending = false
            for i in turns.indices { turns[i].streaming = false }
            turns.append(ConversationTurn(
                role: .assistant,
                text: "⚠️ Connection to the agent dropped mid-response. The session was reopened; please try again.",
                groupId: currentGroupId
            ))
            currentGroupId = nil
        }
    }

    public func handleEvent(_ event: AgentEventEnvelope) {
        guard event.workspaceId == workspaceId.uuidString else { return }
        // Any event that isn't itself a text delta may append turns or
        // close the streaming message — land buffered text first so it
        // attaches to the turn it belongs to.
        if !Self.isTextDelta(event) { flushPendingDeltaText() }
        switch event.type {
        case "agent_start":
            isStreaming = true
            liveGroupCounter += 1
            // Distinct prefix from history-replay ids ("g…") so live runs
            // can never collide with rehydrated ones in the same session.
            let gid = "live-\(liveGroupCounter)"
            currentGroupId = gid
            let kind: GroupKind = (event.payload["kind"] as? String) == "qa" ? .qa : .build
            groupKinds[gid] = kind
            lastGroupKind = kind
        case "agent_end":
            isStreaming = false
            assistantTurnPending = false
            currentGroupId = nil
            for i in turns.indices { turns[i].streaming = false }
            // Drain one queued message (if any). Done after the streaming
            // flags clear so `sendPrompt` takes the immediate-send path
            // rather than re-queuing.
            flushNextPendingIfIdle()
        case "message_start":
            if let msg = event.payload["message"] as? [String: Any],
               (msg["role"] as? String) == "assistant" {
                assistantTurnPending = true
            }
        case "message_update":
            if let evt = event.payload["assistantMessageEvent"] as? [String: Any],
               evt["type"] as? String == "text_delta",
               let delta = evt["delta"] as? String {
                if assistantTurnPending {
                    turns.append(ConversationTurn(
                        role: .assistant,
                        text: "",
                        groupId: currentGroupId,
                        streaming: true
                    ))
                    assistantTurnPending = false
                }
                pendingDeltaText += delta
                scheduleDeltaFlush()
            }
        case "message_end":
            assistantTurnPending = false
            if let lastIdx = turns.indices.last {
                turns[lastIdx].streaming = false
            }
            // pi-agent-core captures provider errors (rate limits, auth
            // failures, etc.) into a message_end with empty content and
            // stopReason="error". Without surfacing them, the user sees
            // no response and a stuck spinner. Render the errorMessage
            // as a ⚠️ assistant turn so the failure is visible.
            if let msg = event.payload["message"] as? [String: Any],
               (msg["stopReason"] as? String) == "error" {
                let errText = (msg["errorMessage"] as? String) ?? "agent error"
                lastError = errText
                turns.append(ConversationTurn(
                    role: .assistant,
                    text: "⚠️ " + errText,
                    groupId: currentGroupId,
                    streaming: false
                ))
            }
        case "agent_error":
            let msg = (event.payload["message"] as? String) ?? "agent error"
            lastError = msg
            assistantTurnPending = false
            // Surface the error as a turn so it survives in the transcript.
            turns.append(ConversationTurn(
                role: .assistant,
                text: "⚠️ " + msg,
                groupId: currentGroupId,
                streaming: false
            ))
        case "tool_execution_start":
            let name = event.payload["toolName"] as? String ?? "tool"
            let args = event.payload["args"] as? [String: Any]
            let callDesc = args?["description"] as? String
            let argText: String
            if let args { argText = "\(args)" } else { argText = "" }
            let preview = argText.count > 200 ? String(argText.prefix(200)) + "…" : argText
            turns.append(ConversationTurn(
                role: .tool,
                text: preview,
                toolName: name,
                toolCallDescription: callDesc,
                groupId: currentGroupId,
                streaming: true
            ))
        case "tool_execution_end":
            if let lastIdx = turns.indices.last, turns[lastIdx].role == .tool {
                turns[lastIdx].streaming = false
                let result = event.payload["result"]
                if let dict = result as? [String: Any],
                   let content = dict["content"] as? [[String: Any]],
                   let first = content.first,
                   let text = first["text"] as? String {
                    let preview = text.count > 800 ? String(text.prefix(800)) + "…" : text
                    turns[lastIdx].text = preview
                }
            }
        case "qa_findings":
            // Synthetic event the sidecar emits when the QA agent
            // invokes the post_qa_findings tool. Renders as a
            // structured card (verdict badge + summary + findings)
            // inside the current QA group.
            let verdictRaw = event.payload["verdict"] as? String ?? "info"
            let verdict = QaVerdict(rawValue: verdictRaw)
            let summary = event.payload["summary"] as? String ?? ""
            let findingsRaw = event.payload["findings"] as? [[String: Any]] ?? []
            let findings = findingsRaw.compactMap(QaFinding.init(json:))
            turns.append(ConversationTurn(
                role: .qaFindings,
                text: summary,
                groupId: currentGroupId,
                qaVerdict: verdict,
                qaFindings: findings
            ))
        case "context_compacted":
            // Sidecar's context-compactor ran (Tier 1/2/2.5/3). Show a
            // marker in the transcript so the user knows older messages
            // were elided/summarized/dropped before the next LLM call.
            // No groupId — the marker should always render as a free-
            // standing row, not get pulled into the active agent group.
            if let info = CompactionInfo(json: event.payload) {
                turns.append(ConversationTurn(
                    role: .compaction,
                    text: "",
                    compaction: info
                ))
            }
        default:
            break
        }
    }

    public func sendPrompt(_ text: String, images: [TurnImage] = []) async {
        // User-initiated prompt starts a fresh QA auto-apply cycle.
        qaAutoApplyCycles = 0
        // While a turn is in flight, queue the message instead of sending
        // it. We can't fire two agent.prompt calls concurrently — the
        // sidecar's Agent rejects overlapping prompts — so the user-facing
        // behavior is "queued, will dispatch when the current run ends".
        if isStreaming || !pendingMessages.isEmpty {
            pendingMessages.append(PendingMessage(text: text, images: images))
            return
        }
        await dispatchPrompt(text: text, images: images)
    }

    /// Auto-apply path: feed QA findings back to the primary as a new
    /// prompt. Bypasses the user-prompt reset (we want the cycle counter
    /// to keep climbing) but still respects the queue. Caller is
    /// responsible for the 3-cycle cap; this method just sends.
    public func sendAutoApplyPrompt(_ text: String) async {
        if isStreaming || !pendingMessages.isEmpty {
            pendingMessages.append(PendingMessage(text: text, images: []))
            return
        }
        await dispatchPrompt(text: text, images: [])
    }

    /// Send a single prompt straight to the sidecar without consulting the
    /// queue. Caller is responsible for ensuring `!isStreaming` and the
    /// queue ordering invariant.
    private func dispatchPrompt(text: String, images: [TurnImage]) async {
        turns.append(ConversationTurn(role: .user, text: text, images: images))
        var params: [String: Any] = [
            "workspaceId": workspaceId.uuidString,
            "message": text,
        ]
        if !images.isEmpty {
            // Base64-encode on the way out. The sidecar decodes and re-emits
            // the same shape into the JSONL log via message_end, so the
            // round-trip preserves the bytes exactly.
            params["images"] = images.map { img -> [String: String] in
                [
                    "data": img.data.base64EncodedString(),
                    "mimeType": img.mimeType,
                ]
            }
        }
        do {
            _ = try await control?.call(method: "agent.prompt", params: params)
        } catch {
            lastError = String(describing: error)
        }
    }

    /// Checks the most recent build-group assistant turn for the QA-ready
    /// sentinel. If found, strips it from the displayed text and returns
    /// `true` so the caller can fire QA. Returns `false` if the sentinel
    /// is absent or the latest assistant turn belongs to a QA group (we
    /// never want to recursively auto-trigger QA on a QA group).
    public func consumeQaReadySentinel() -> Bool {
        for i in turns.indices.reversed() {
            let t = turns[i]
            if t.role != .assistant { continue }
            if groupKind(for: t.groupId) == .qa { return false }
            guard QaReadySentinel.isPresent(in: t.text) else { return false }
            turns[i].text = QaReadySentinel.stripped(from: t.text)
            return true
        }
        return false
    }

    /// Pull the next queued message and fire it, but only when the agent
    /// is genuinely idle. Called on `agent_end` and after manual stops.
    private func flushNextPendingIfIdle() {
        guard !isStreaming, !pendingMessages.isEmpty else { return }
        let next = pendingMessages.removeFirst()
        Task { [weak self] in
            await self?.dispatchPrompt(text: next.text, images: next.images)
        }
    }

    /// Ask the sidecar to abort the in-flight turn. The sidecar emits an
    /// `agent_end` shortly after, which clears `isStreaming` and drains
    /// the next queued message (if any) through the normal path.
    public func stopCurrentTurn() async {
        guard isStreaming else { return }
        do {
            _ = try await control?.call(
                method: "agent.abort",
                params: ["workspaceId": workspaceId.uuidString]
            )
        } catch {
            lastError = String(describing: error)
        }
    }

    /// Remove a single queued-but-not-yet-sent message. No-op if the id
    /// isn't in the queue (e.g. it already drained).
    public func cancelPendingMessage(id: UUID) {
        pendingMessages.removeAll { $0.id == id }
    }

    /// Drop every queued message without sending. Useful for "Stop and
    /// clear queue" — not currently surfaced in the UI, but kept as a
    /// hook for future use.
    public func clearPendingMessages() {
        pendingMessages.removeAll()
    }

}
