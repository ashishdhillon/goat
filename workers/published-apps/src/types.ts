export interface KVNamespace {
  get(key: string): Promise<string | null>;
  put(
    key: string,
    value: string,
    options?: { expirationTtl?: number },
  ): Promise<void>;
  delete(key: string): Promise<void>;
}

export interface R2ObjectBody {
  arrayBuffer(): Promise<ArrayBuffer>;
}

export interface R2Bucket {
  put(key: string, value: ArrayBuffer | Uint8Array): Promise<void>;
  get(key: string): Promise<R2ObjectBody | null>;
  delete(key: string): Promise<void>;
}

export interface Env {
  SNAPSHOTS: R2Bucket;
  META: KVNamespace;
  COOKIE_KEY: string;
  COORDINATOR: DurableObjectNamespace;
}

export type Visibility =
  | "anyone_with_link"
  | "private_owner_only"
  | "passcode_protected";

export interface PasscodeRecord {
  saltHex: string;
  hashHex: string;
}

export interface SnapshotRecord {
  snapshotId: string;
  accountId: string;
  manifest: Record<string, unknown>;
  publishedSha256: string;
  bytes: number;
  visibility: Visibility;
  seq?: number;
  changeId?: string;
  createdAtMs: number;
  expiresAtMs: number;
  passcode?: PasscodeRecord;
}

export interface AccountUsage {
  count: number;
  bytes: number;
}

export interface DurableObjectStorage {
  get<T>(key: string): Promise<T | undefined>;
  list<T>(options: { prefix: string }): Promise<Map<string, T>>;
  put<T>(key: string, value: T): Promise<void>;
  delete(key: string): Promise<boolean>;
}
export interface DurableObjectState { storage: DurableObjectStorage; waitUntil(promise: Promise<unknown>): void }
export interface DurableObjectNamespace {
  idFromName(name: string): unknown;
  get(id: unknown): { fetch(request: Request): Promise<Response> };
}
