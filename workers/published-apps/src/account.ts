import {
  decodeBase64,
  hashPasscode,
  randomToken,
  sha256Hex,
  validPasscode,
} from "./crypto";
import { apiError, jsonResponse } from "./http";
import { keys } from "./keys";
import {
  destroySnapshot,
  readSnapshot,
  readUsage,
} from "./store";
import type {
  Env,
  SnapshotRecord,
  Visibility,
} from "./types";

const SNAPSHOT_ID = /^pub_[0-9a-f]{32}$/;
const MAX_BYTES = 2 * 1024 * 1024;
const MAX_APPS = 50;
const MAX_ACCOUNT_BYTES = 50 * 1024 * 1024;
const MAX_TTL_MS = 90 * 24 * 60 * 60 * 1000;

export function validSnapshotId(id: string): boolean {
  return SNAPSHOT_ID.test(id);
}

function isObject(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function isVisibility(value: unknown): value is Visibility {
  return (
    value === "anyone_with_link" ||
    value === "private_owner_only" ||
    value === "passcode_protected"
  );
}

async function requestJson(request: Request): Promise<Record<string, unknown> | null> {
  try {
    const body = (await request.json()) as unknown;
    return isObject(body) ? body : null;
  } catch {
    return null;
  }
}

function passcodeIsValid(visibility: Visibility, passcode: unknown): boolean {
  return visibility === "passcode_protected"
    ? validPasscode(passcode)
    : passcode === undefined;
}

function validSeq(value: unknown): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0;
}

interface OwnedLookup {
  locatorAccount: string | null;
  record: SnapshotRecord | null;
  crossAccount: boolean;
}

async function ownedLookup(
  env: Env,
  accountId: string,
  snapshotId: string,
): Promise<OwnedLookup> {
  const locatorAccount = await env.META.get(keys.locator(snapshotId));
  if (locatorAccount !== null && locatorAccount !== accountId) {
    return { locatorAccount, record: null, crossAccount: true };
  }
  const record = await readSnapshot(env, accountId, snapshotId);
  return { locatorAccount, record, crossAccount: false };
}

export async function putSnapshot(
  request: Request,
  env: Env,
  accountId: string,
  snapshotId: string,
  now: number,
): Promise<Response> {
  if (!validSnapshotId(snapshotId)) {
    return apiError(400, "invalid_snapshot_id");
  }
  const owned = await ownedLookup(env, accountId, snapshotId);
  if (owned.crossAccount) return apiError(404, "not_found");
  if ((await env.META.get(keys.tombstone(accountId, snapshotId))) !== null) {
    return apiError(409, "snapshot_fenced");
  }

  const body = await requestJson(request);
  if (body === null || !isObject(body.manifest)) {
    return apiError(400, "invalid_request");
  }
  if (!isVisibility(body.visibility)) {
    return apiError(400, "invalid_visibility");
  }
  if (!passcodeIsValid(body.visibility, body.passcode)) {
    return apiError(400, "invalid_passcode");
  }
  if (body.seq !== undefined && !validSeq(body.seq)) return apiError(400, "invalid_request");
  if (
    typeof body.expiresAtMs !== "number" ||
    !Number.isSafeInteger(body.expiresAtMs) ||
    body.expiresAtMs > now + MAX_TTL_MS
  ) {
    return apiError(400, "invalid_expiry");
  }
  if (typeof body.contentBase64 !== "string") {
    return apiError(400, "invalid_content");
  }
  const content = decodeBase64(body.contentBase64);
  if (content === null) return apiError(400, "invalid_content");
  if (content.byteLength > MAX_BYTES) {
    return apiError(413, "snapshot_too_large");
  }
  const digest = sha256Hex(content);
  if (
    body.publishedSha256 !== digest ||
    body.manifest.publishedSha256 !== digest
  ) {
    return apiError(400, "sha256_mismatch");
  }

  if (owned.record !== null) {
    return owned.record.publishedSha256 === digest
      ? jsonResponse(200, { snapshotId })
      : apiError(409, "snapshot_conflict");
  }

  const usage = await readUsage(env, accountId);
  if (usage.count >= MAX_APPS) return apiError(429, "app_quota_exceeded");
  if (usage.bytes + content.byteLength > MAX_ACCOUNT_BYTES) {
    return apiError(413, "byte_quota_exceeded");
  }

  const record: SnapshotRecord = {
    snapshotId,
    accountId,
    manifest: body.manifest,
    publishedSha256: digest,
    bytes: content.byteLength,
    visibility: body.visibility,
    seq: body.seq === undefined ? 0 : body.seq as number,
    createdAtMs: now,
    expiresAtMs: body.expiresAtMs,
    ...(body.visibility === "passcode_protected"
      ? { passcode: hashPasscode(body.passcode as string) }
      : {}),
  };
  await env.SNAPSHOTS.put(keys.object(accountId, snapshotId), content);
  if ((await env.META.get(keys.tombstone(accountId, snapshotId))) !== null) {
    await env.SNAPSHOTS.delete(keys.object(accountId, snapshotId));
    return apiError(409, "snapshot_fenced");
  }
  await env.META.put(
    keys.metadata(accountId, snapshotId),
    JSON.stringify(record),
  );
  if (owned.locatorAccount === null) {
    await env.META.put(keys.locator(snapshotId), accountId);
  }
  await env.META.put(
    keys.usage(accountId),
    JSON.stringify({
      count: usage.count + 1,
      bytes: usage.bytes + content.byteLength,
    }),
  );
  if ((await env.META.get(keys.tombstone(accountId, snapshotId))) !== null) {
    await destroySnapshot(env, accountId, snapshotId, record);
    return apiError(409, "snapshot_fenced");
  }
  return jsonResponse(201, { snapshotId });
}

async function removeSnapshot(
  env: Env,
  accountId: string,
  snapshotId: string,
): Promise<Response> {
  if (!validSnapshotId(snapshotId)) {
    return apiError(400, "invalid_snapshot_id");
  }
  const owned = await ownedLookup(env, accountId, snapshotId);
  if (owned.crossAccount) return apiError(404, "not_found");
  await destroySnapshot(env, accountId, snapshotId, owned.record);
  return jsonResponse(200, { snapshotId });
}

export async function deleteSnapshot(
  env: Env,
  accountId: string,
  snapshotId: string,
): Promise<Response> {
  return removeSnapshot(env, accountId, snapshotId);
}

export async function fenceSnapshot(
  env: Env,
  accountId: string,
  snapshotId: string,
): Promise<Response> {
  return removeSnapshot(env, accountId, snapshotId);
}

export async function updateVisibility(
  request: Request,
  env: Env,
  accountId: string,
  snapshotId: string,
): Promise<Response> {
  if (!validSnapshotId(snapshotId)) {
    return apiError(400, "invalid_snapshot_id");
  }
  const owned = await ownedLookup(env, accountId, snapshotId);
  if (owned.crossAccount || owned.record === null) {
    return apiError(404, "not_found");
  }
  const body = await requestJson(request);
  if (body === null || !validSeq(body.seq)) return apiError(400, "invalid_request");
  if (!isVisibility(body.visibility)) {
    return apiError(400, "invalid_visibility");
  }
  if (!passcodeIsValid(body.visibility, body.passcode)) {
    return apiError(400, "invalid_passcode");
  }
  if (body.changeId !== undefined && (typeof body.changeId !== "string" || !/^[0-9a-f]{32}$/.test(body.changeId))) {
    return apiError(400, "invalid_request");
  }
  if (body.seq <= (owned.record.seq ?? 0)) {
    return jsonResponse(409, { code: "stale_visibility_change", visibility: owned.record.visibility, seq: owned.record.seq ?? 0 });
  }
  const next: SnapshotRecord = {
    ...owned.record,
    visibility: body.visibility,
    seq: body.seq,
  };
  delete next.changeId;
  if (typeof body.changeId === "string") next.changeId = body.changeId;
  delete next.passcode;
  if (body.visibility === "passcode_protected") {
    next.passcode = hashPasscode(body.passcode as string);
  }
  await env.META.put(
    keys.metadata(accountId, snapshotId),
    JSON.stringify(next),
  );
  return jsonResponse(200, { snapshotId, visibility: next.visibility, seq: next.seq });
}

export async function visibilityBarrier(request: Request, env: Env, accountId: string, snapshotId: string): Promise<Response> {
  if (!validSnapshotId(snapshotId)) return apiError(400, "invalid_snapshot_id");
  const owned = await ownedLookup(env, accountId, snapshotId);
  if (owned.crossAccount || owned.record === null) return apiError(404, "not_found");
  const body = await requestJson(request);
  if (body === null || !validSeq(body.pendingSeq) || !validSeq(body.seq) || body.seq !== body.pendingSeq + 1) return apiError(400, "invalid_request");
  const current = owned.record.seq ?? 0;
  if (current === body.pendingSeq) return jsonResponse(200, { visibility: owned.record.visibility, seq: current, applied: true });
  if (current > body.pendingSeq) return jsonResponse(200, { visibility: owned.record.visibility, seq: current, applied: false, superseded: true });
  await env.META.put(keys.metadata(accountId, snapshotId), JSON.stringify({ ...owned.record, seq: body.seq }));
  return jsonResponse(200, { visibility: owned.record.visibility, seq: body.seq, applied: false });
}

export async function createOwnerLink(
  request: Request,
  env: Env,
  accountId: string,
  snapshotId: string,
  now: number,
): Promise<Response> {
  if (!validSnapshotId(snapshotId)) {
    return apiError(400, "invalid_snapshot_id");
  }
  const owned = await ownedLookup(env, accountId, snapshotId);
  if (
    owned.crossAccount ||
    owned.record === null ||
    owned.record.expiresAtMs <= now
  ) {
    return apiError(404, "not_found");
  }
  if (env.COOKIE_KEY.length === 0) {
    return apiError(503, "cookie_key_not_configured");
  }
  const token = randomToken();
  const expiresAtMs = now + 60_000;
  await env.META.put(
    keys.ownerToken(accountId, snapshotId, sha256Hex(token)),
    JSON.stringify({ expiresAtMs }),
    { expirationTtl: 60 },
  );
  const url = new URL(request.url);
  return jsonResponse(200, {
    url: `${url.origin}/o/${snapshotId}?t=${encodeURIComponent(token)}`,
    expiresAtMs,
  });
}
