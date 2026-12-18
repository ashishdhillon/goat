import { validSnapshotId } from "./account";
import { apiError, publicNotFound } from "./http";
import { handleSnapshotRequest } from "./index";
import { keys } from "./keys";
import { authenticate } from "./store";
import type { DurableObjectState, Env, KVNamespace } from "./types";

// Every request for an id, including public reads, passes through this queue.
// External R2/KV awaits do not keep the Durable Object input gate closed.
export class SnapshotCoordinator {
  private tail: Promise<void> = Promise.resolve();
  private readonly state: DurableObjectState;
  private readonly env: Env;
  constructor(state: DurableObjectState, env: Env) { this.state = state; this.env = env; }

  fetch(request: Request): Promise<Response> {
    const result = this.tail.then(() => this.handle(request));
    this.tail = result.then(() => undefined, () => undefined);
    return result;
  }

  private async handle(request: Request): Promise<Response> {
    const path = new URL(request.url).pathname;
    const api = /^\/v1\/snapshots\/([^/]+)(?:\/(fence-revoked|visibility|owner-link))?$/.exec(path);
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
      if (isFence && !fenced) { await storage.put("fenced", true); fenced = true; }
    } else if (fenced) return publicNotFound();

    // Snapshot-scoped records are strongly consistent; mirror them to KV for
    // existing operational tooling and migration from pre-coordinator data.
    const original = this.env.META;
    const scoped = (key: string) => key === keys.locator(id) || key.includes(`:meta:${id}`) || key.includes(`:tombstone:${id}`) || key.includes(`:owner:${id}:`) || key.includes(`:lock:${id}:`);
    const meta: KVNamespace = {
      get: async key => {
        if (!scoped(key)) return original.get(key);
        const saved = await storage.get<{ value: string | null; expiresAt?: number }>(`kv:${key}`);
        return saved === undefined ? original.get(key) : saved.expiresAt !== undefined && saved.expiresAt <= Date.now() ? null : saved.value;
      },
      put: async (key, value, options) => {
        if (scoped(key)) await storage.put(`kv:${key}`, { value, ...(options?.expirationTtl === undefined ? {} : { expiresAt: Date.now() + options.expirationTtl * 1000 }) });
        await original.put(key, value, options);
      },
      delete: async key => {
        if (scoped(key)) await storage.put(`kv:${key}`, { value: null });
        await original.delete(key);
      },
    };
    return handleSnapshotRequest(request, { ...this.env, META: meta });
  }
}
