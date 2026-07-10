import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";

/**
 * Tracks per-workspace streaming state and the last `agent_end` timestamp,
 * used to compute `isStreaming` and `unseen` flags for `remote.workspaces`
 * responses and `workspace.activity` events.
 *
 * `lastAssistantAt` is loaded lazily from messages.jsonl on first request,
 * then kept up-to-date via `observe()` calls driven from the wrapped sink
 * in server.ts. Only the file's `ts` field is read, so we don't need to
 * parse big payloads.
 */
export class WorkspaceActivityTracker {
  private readonly streaming = new Set<string>();
  private readonly lastEnd = new Map<string, number>();
  /// Workspaces whose JSONL we've already scanned. Stops repeated disk
  /// reads for workspaces that have never produced an agent_end.
  private readonly scanned = new Set<string>();

  constructor(private readonly dataDir: string) {}

  observe(workspaceId: string, eventType: string): void {
    if (eventType === "agent_start") {
      this.streaming.add(workspaceId);
    } else if (eventType === "agent_end") {
      this.streaming.delete(workspaceId);
      this.lastEnd.set(workspaceId, Date.now());
      this.scanned.add(workspaceId);
    }
  }

  isStreaming(workspaceId: string): boolean {
    return this.streaming.has(workspaceId);
  }

  /** Returns the latest agent_end timestamp in ms, or null if none. */
  lastAssistantAt(workspaceId: string): number | null {
    if (!this.scanned.has(workspaceId)) {
      const ts = this.scanJsonl(workspaceId);
      if (ts !== null) this.lastEnd.set(workspaceId, ts);
      this.scanned.add(workspaceId);
    }
    return this.lastEnd.get(workspaceId) ?? null;
  }

  /** True iff the latest agent_end > lastViewedAt (or no lastViewedAt and
   *  there has been at least one agent_end). */
  isUnseen(workspaceId: string, lastViewedAt: number | null): boolean {
    const last = this.lastAssistantAt(workspaceId);
    if (last === null) return false;
    if (lastViewedAt === null) return true;
    return last > lastViewedAt;
  }

  private scanJsonl(workspaceId: string): number | null {
    const path = join(this.dataDir, "workspaces", workspaceId, "messages.jsonl");
    if (!existsSync(path)) return null;
    let text: string;
    try {
      text = readFileSync(path, "utf8");
    } catch {
      return null;
    }
    // The JSONL is append-only and chronological, so the newest agent_end
    // is the last one in the file. Scan backwards with a cheap substring
    // pre-filter and stop at the first hit — this runs synchronously on
    // the event-loop thread and workspace logs grow to thousands of
    // lines, so JSON.parsing every line from the top adds up.
    const lines = text.split("\n");
    for (let i = lines.length - 1; i >= 0; i--) {
      const line = lines[i];
      if (!line || !line.includes('"agent_end"')) continue;
      let obj: any;
      try {
        obj = JSON.parse(line);
      } catch {
        continue;
      }
      if (obj?.event?.type !== "agent_end") continue;
      const ts = typeof obj.ts === "number" ? obj.ts : -1;
      return ts < 0 ? null : ts;
    }
    return null;
  }
}
