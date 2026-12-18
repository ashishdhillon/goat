import { sha256Hex } from "./crypto";
import { keys } from "./keys";
import type {
  AccountUsage,
  Env,
  SnapshotRecord,
} from "./types";

export async function authenticate(
  request: Request,
  env: Env,
): Promise<string | null> {
  const match = /^Bearer ([^\s]+)$/.exec(
    request.headers.get("Authorization") ?? "",
  );
  if (!match) return null;
  const accountId = await env.META.get(keys.token(sha256Hex(match[1] ?? "")));
  return accountId === null || accountId.length === 0 ? null : accountId;
}

export async function readJson(value: string | null): Promise<unknown> {
  if (value === null) return null;
  try {
    return JSON.parse(value) as unknown;
  } catch {
    return null;
  }
}

export async function readSnapshot(
  env: Env,
  accountId: string,
  snapshotId: string,
): Promise<SnapshotRecord | null> {
  const value = await readJson(
    await env.META.get(keys.metadata(accountId, snapshotId)),
  );
  if (typeof value !== "object" || value === null || Array.isArray(value)) {
    return null;
  }
  const record = value as Partial<SnapshotRecord>;
  if (
    record.accountId !== accountId ||
    record.snapshotId !== snapshotId ||
    typeof record.publishedSha256 !== "string" ||
    typeof record.bytes !== "number"
  ) {
    return null;
  }
  return record as SnapshotRecord;
}

export async function findPublicSnapshot(
  env: Env,
  snapshotId: string,
): Promise<{ accountId: string; record: SnapshotRecord } | null> {
  const accountId = await env.META.get(keys.locator(snapshotId));
  if (accountId === null) return null;
  const record = await readSnapshot(env, accountId, snapshotId);
  return record === null ? null : { accountId, record };
}

export async function readUsage(
  env: Env,
  accountId: string,
): Promise<AccountUsage> {
  const value = await readJson(await env.META.get(keys.usage(accountId)));
  if (typeof value !== "object" || value === null) return { count: 0, bytes: 0 };
  const usage = value as Partial<AccountUsage>;
  return {
    count:
      typeof usage.count === "number" && usage.count >= 0 ? usage.count : 0,
    bytes:
      typeof usage.bytes === "number" && usage.bytes >= 0 ? usage.bytes : 0,
  };
}

export async function destroySnapshot(
  env: Env,
  accountId: string,
  snapshotId: string,
  record: SnapshotRecord | null,
): Promise<void> {
  await env.META.put(keys.tombstone(accountId, snapshotId), "1");
  await env.SNAPSHOTS.delete(keys.object(accountId, snapshotId));
  await env.META.delete(keys.metadata(accountId, snapshotId));
  await env.META.delete(keys.locator(snapshotId));
  if (record !== null) {
    const usage = await readUsage(env, accountId);
    await env.META.put(
      keys.usage(accountId),
      JSON.stringify({
        count: Math.max(0, usage.count - 1),
        bytes: Math.max(0, usage.bytes - record.bytes),
      }),
    );
  }
}
