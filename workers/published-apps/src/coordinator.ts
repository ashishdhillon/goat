import { validSnapshotId } from "./account";
import { apiError, jsonResponse, publicNotFound } from "./http";
import { handleSnapshotRequest } from "./index";
import { keys } from "./keys";
import { authenticate, readSnapshot } from "./store";
import type { DurableObjectState, Env, KVNamespace } from "./types";

// Every request for an id, including public reads, passes through this queue.
// External R2/KV awaits do not keep the Durable Object input gate closed.
export class SnapshotCoordinator {
  private tail: Promise<void> = Promise.resolve();
  private readonly state: DurableObjectState;
  private readonly env: Env;
  private readonly mirrors = new Map<string, object>();
  constructor(state: DurableObjectState, env: Env) { this.state = state; this.env = env; }

  fetch(request: Request): Promise<Response> {
    const result = this.tail.then(() => this.handle(request));
    this.tail = result.then(() => undefined, () => undefined);
    return result;
  }

  private async handle(request: Request): Promise<Response> {
    const path = new URL(request.url).pathname;
    const api = /^\/v1\/snapshots\/([^/]+)(?:\/(fence-revoked|visibility|visibility-barrier|owner-link))?$/.exec(path);
    const publicMatch = /^\/(?:a|p|o)\/([^/]+)$/.exec(path);
    const id = api?.[1] ?? publicMatch?.[1] ?? "";
    if (!validSnapshotId(id)) return api ? apiError(400, "invalid_snapshot_id") : publicNotFound();
    const storage = this.state.storage;
    let owner = await storage.get<string>("owner");
    if (owner === undefined) {
      const legacy = await this.env.META.get(keys.locator(id));
      if (legacy !== null) { owner = legacy; await storage.put("owner", owner); }
    }
    let fenced = (await storage.get<boolean>("fenced")) === true;
    if (api) {
      const account = await authenticate(request, this.env);
      if (account === null) return apiError(401, "unauthorized");
      if (owner !== undefined && owner !== account) return apiError(404, "not_found");
      const isPut = request.method === "PUT" && api[2] === undefined;
      const isFence = (request.method === "DELETE" && api[2] === undefined) || (request.method === "POST" && api[2] === "fence-revoked");
      if (isPut && fenced) return apiError(409, "snapshot_fenced");
      if ((isPut || isFence) && owner === undefined) {
        owner = account;
        await storage.put("owner", account);
      }
      if (isFence && !fenced) {
        const metadataKey = keys.metadata(account, id);
        const saved = await storage.get<{ value: string | null }>(`kv:${metadataKey}`);
        const raw = saved === undefined ? await this.env.META.get(metadataKey) : saved.value;
        if (raw !== null) {
          try {
            const record = JSON.parse(raw) as { visibility?: unknown; changeId?: unknown; seq?: unknown };
            if (record.visibility === "anyone_with_link" || record.visibility === "private_owner_only" || record.visibility === "passcode_protected") {
              await storage.put("revoked_visibility", record.visibility);
            }
            if (typeof record.changeId === "string") await storage.put("revoked_change_id", record.changeId);
            if (typeof record.seq === "number") await storage.put("revoked_seq", record.seq);
          } catch { /* corrupt metadata is not an authoritative snapshot */ }
        }
        await storage.put("fenced", true); fenced = true;
      }
    }

    // Snapshot-scoped records are strongly consistent; mirror them to KV for
    // existing operational tooling and migration from pre-coordinator data.
    const original = this.env.META;
    const scoped = (key: string) => key === keys.locator(id) || key.includes(`:meta:${id}`) || key.includes(`:tombstone:${id}`) || key.includes(`:owner:${id}:`) || key.includes(`:lock:${id}:`);
    type Stored = { value: string | null; expiresAt?: number; dirty?: boolean };
    const mirror = async (key: string, saved: Stored): Promise<void> => {
      if (!saved.dirty) return;
      try {
        if (saved.value === null || (saved.expiresAt !== undefined && saved.expiresAt <= Date.now())) {
          await original.delete(key);
        } else {
          const ttl = saved.expiresAt === undefined ? undefined : Math.max(1, Math.ceil((saved.expiresAt - Date.now()) / 1000));
          await original.put(key, saved.value, ttl === undefined ? undefined : { expirationTtl: ttl });
        }
        // Serialize the acknowledgement with requests so an old mirror cannot
        // replace a newer authoritative value while clearing its dirty bit.
        const acknowledge = this.tail.then(async () => {
          const current = await storage.get<Stored>(`kv:${key}`);
          if (current?.value === saved.value && current.expiresAt === saved.expiresAt) {
            await storage.put(`kv:${key}`, { ...saved, dirty: false });
          } else if (current !== undefined && !current.dirty) {
            // A delayed older write may have overwritten a newer mirror.
            await storage.put(`kv:${key}`, { ...current, dirty: true });
          }
        });
        this.tail = acknowledge.then(() => undefined, () => undefined);
        await acknowledge;
      } catch {
        // The durable value remains authoritative; the next read retries the mirror.
      }
    };
    const scheduleMirror = (key: string, saved: Stored): void => {
      if (!saved.dirty || this.mirrors.has(key)) return;
      const attempt = {};
      const task = (async () => {
        await mirror(key, saved);
        if (this.mirrors.get(key) === attempt) this.mirrors.delete(key);
        const latest = await storage.get<Stored>(`kv:${key}`);
        if (latest?.dirty && (latest.value !== saved.value || latest.expiresAt !== saved.expiresAt)) {
          scheduleMirror(key, latest);
        }
      })().catch(() => { if (this.mirrors.get(key) === attempt) this.mirrors.delete(key); });
      this.mirrors.set(key, attempt);
      // A stalled mirror must not prevent a later access from retrying it.
      const timeout = setTimeout(() => { if (this.mirrors.get(key) === attempt) this.mirrors.delete(key); }, 100);
      void task.finally(() => clearTimeout(timeout));
      this.state.waitUntil(task);
    };
    try {
      for (const [key, saved] of await storage.list<Stored>({ prefix: "kv:" })) {
        scheduleMirror(key.slice(3), saved);
      }
    } catch {
      // A repair scan must not change the result of an authoritative operation.
    }
    if (!api && fenced) return publicNotFound();
    const meta: KVNamespace = {
      get: async key => {
        if (!scoped(key)) return original.get(key);
        const saved = await storage.get<Stored>(`kv:${key}`);
        if (saved !== undefined) scheduleMirror(key, saved);
        return saved === undefined ? original.get(key) : saved.expiresAt !== undefined && saved.expiresAt <= Date.now() ? null : saved.value;
      },
      put: async (key, value, options) => {
        if (!scoped(key)) return original.put(key, value, options);
        const saved = { value, dirty: true, ...(options?.expirationTtl === undefined ? {} : { expiresAt: Date.now() + options.expirationTtl * 1000 }) };
        await storage.put(`kv:${key}`, saved);
        scheduleMirror(key, saved);
      },
      delete: async key => {
        if (!scoped(key)) return original.delete(key);
        const saved = { value: null, dirty: true };
        await storage.put(`kv:${key}`, saved);
        scheduleMirror(key, saved);
      },
    };
    const scopedEnv = { ...this.env, META: meta };
    if (api && api[2] === undefined && request.method === "GET" && fenced) {
      const account = await authenticate(request, scopedEnv);
      const snapshot = account === null ? null : await readSnapshot(scopedEnv, account, id);
      const visibility = snapshot?.visibility ?? await storage.get<string>("revoked_visibility");
      const changeId = snapshot?.changeId ?? await storage.get<string>("revoked_change_id") ?? null;
      const seq = snapshot?.seq ?? await storage.get<number>("revoked_seq") ?? 0;
      return visibility === undefined ? apiError(404, "not_found") : jsonResponse(200, { visibility, state: "revoked", seq, changeId });
    }
    return handleSnapshotRequest(request, scopedEnv);
  }
}
