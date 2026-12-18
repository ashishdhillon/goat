import { sha256 } from "@noble/hashes/sha2.js";
import { bytesToHex } from "@noble/hashes/utils.js";
import { vi } from "vitest";
import worker, { SnapshotCoordinator } from "../src/index";
import type {
  Env,
  KVNamespace,
  R2Bucket,
  R2ObjectBody,
  Visibility,
} from "../src/types";

export const NOW = 1_800_000_000_000;
export const TOKEN_A = "test-account-token-a";
export const TOKEN_B = "test-account-token-b";
export const COOKIE_KEY = "test-cookie-signing-key";

interface StoredKvValue {
  value: string;
  expiresAtMs?: number;
}

export class MemoryKV implements KVNamespace {
  readonly values = new Map<string, StoredKvValue>();

  async get(key: string): Promise<string | null> {
    const stored = this.values.get(key);
    if (!stored) return null;
    if (stored.expiresAtMs !== undefined && stored.expiresAtMs <= Date.now()) {
      this.values.delete(key);
      return null;
    }
    return stored.value;
  }

  async put(
    key: string,
    value: string,
    options?: { expirationTtl?: number },
  ): Promise<void> {
    const expiresAtMs =
      options?.expirationTtl === undefined
        ? undefined
        : Date.now() + options.expirationTtl * 1000;
    this.values.set(key, {
      value,
      ...(expiresAtMs === undefined ? {} : { expiresAtMs }),
    });
  }

  async delete(key: string): Promise<void> {
    this.values.delete(key);
  }
}

export class MemoryR2 implements R2Bucket {
  readonly objects = new Map<string, Uint8Array>();

  async put(key: string, value: ArrayBuffer | Uint8Array): Promise<void> {
    const bytes =
      value instanceof Uint8Array ? value : new Uint8Array(value);
    this.objects.set(key, bytes.slice());
  }

  async get(key: string): Promise<R2ObjectBody | null> {
    const bytes = this.objects.get(key);
    if (!bytes) return null;
    return {
      arrayBuffer: async () =>
        bytes.buffer.slice(
          bytes.byteOffset,
          bytes.byteOffset + bytes.byteLength,
        ) as ArrayBuffer,
    };
  }

  async delete(key: string): Promise<void> {
    this.objects.delete(key);
  }
}

export function hashHex(value: string | Uint8Array): string {
  return bytesToHex(
    sha256(typeof value === "string" ? new TextEncoder().encode(value) : value),
  );
}

export function snapshotId(number: number): string {
  return `pub_${number.toString(16).padStart(32, "0")}`;
}

export interface Harness {
  env: Env;
  kv: MemoryKV;
  r2: MemoryR2;
  waitForMirrors(): Promise<void>;
  restartCoordinators(): void;
  fetch(path: string, init?: RequestInit): Promise<Response>;
  api(
    path: string,
    token?: string,
    init?: RequestInit,
  ): Promise<Response>;
}

export function makeHarness(): Harness {
  vi.useFakeTimers();
  vi.setSystemTime(NOW);
  const kv = new MemoryKV();
  const r2 = new MemoryR2();
  const instances = new Map<string, SnapshotCoordinator>();
  const storageById = new Map<string, Map<string, unknown>>();
  const pending = new Set<Promise<unknown>>();
  const env: Env = {
    SNAPSHOTS: r2, META: kv, COOKIE_KEY,
    COORDINATOR: {
      idFromName: name => name,
      get: id => {
        const name = String(id);
        let instance = instances.get(name);
        if (!instance) {
          const values = storageById.get(name) ?? new Map<string, unknown>();
          storageById.set(name, values);
          instance = new SnapshotCoordinator({ waitUntil: promise => {
            pending.add(promise);
            void promise.finally(() => pending.delete(promise));
          }, storage: {
            get: async <T>(key: string) => values.get(key) as T | undefined,
            list: async <T>({ prefix }: { prefix: string }) => new Map([...values].filter(([key]) => key.startsWith(prefix))) as Map<string, T>,
            put: async <T>(key: string, value: T) => { values.set(key, value); },
            delete: async (key: string) => values.delete(key),
          } }, env);
          instances.set(name, instance);
        }
        return instance;
      },
    },
  };
  return {
    env,
    kv,
    r2,
    waitForMirrors: async () => { while (pending.size) await Promise.all([...pending]); },
    restartCoordinators: () => instances.clear(),
    fetch: (path, init) =>
      worker.fetch(new Request(`https://apps.example.test${path}`, init), env),
    api: (path, token = TOKEN_A, init = {}) => {
      const headers = new Headers(init.headers);
      headers.set("Authorization", `Bearer ${token}`);
      return worker.fetch(
        new Request(`https://apps.example.test${path}`, {
          ...init,
          headers,
        }),
        env,
      );
    },
  };
}

export async function registerAccount(
  harness: Harness,
  token: string,
  accountId: string,
): Promise<void> {
  await harness.kv.put(`tok:${hashHex(token)}`, accountId);
}

export interface UploadOptions {
  id?: string;
  token?: string;
  content?: string | Uint8Array;
  publishedSha256?: string;
  manifestSha256?: string;
  visibility?: Visibility;
  expiresAtMs?: number;
  passcode?: string;
  seq?: number;
}

export async function upload(
  harness: Harness,
  options: UploadOptions = {},
): Promise<Response> {
  const content = options.content ?? "<h1>Published app</h1>";
  const bytes =
    typeof content === "string" ? new TextEncoder().encode(content) : content;
  const digest = hashHex(bytes);
  const publishedSha256 = options.publishedSha256 ?? digest;
  const body = {
    manifest: {
      snapshotId: options.id ?? snapshotId(1),
      title: "Published app",
      publishedSha256: options.manifestSha256 ?? digest,
    },
    contentBase64: Buffer.from(bytes).toString("base64"),
    publishedSha256,
    visibility: options.visibility ?? "anyone_with_link",
    ...(options.seq === undefined ? {} : { seq: options.seq }),
    expiresAtMs: options.expiresAtMs ?? NOW + 60 * 60 * 1000,
    ...(options.passcode === undefined
      ? {}
      : { passcode: options.passcode }),
  };
  return harness.api(
    `/v1/snapshots/${options.id ?? snapshotId(1)}`,
    options.token ?? TOKEN_A,
    { method: "PUT", body: JSON.stringify(body) },
  );
}

export async function createSnapshot(
  harness: Harness,
  options: UploadOptions = {},
): Promise<string> {
  const response = await upload(harness, options);
  if (response.status !== 201) {
    throw new Error(`Upload failed: ${response.status} ${await response.text()}`);
  }
  return options.id ?? snapshotId(1);
}

export async function responseJson<T>(response: Response): Promise<T> {
  return (await response.json()) as T;
}
