import { issueCookie, verifyCookie } from "./cookies";
import { sha256Hex, verifyPasscode } from "./crypto";
import { publicNotFound, publicResponse } from "./http";
import { keys } from "./keys";
import { validSnapshotId } from "./account";
import { findPublicSnapshot, readJson } from "./store";
import type { Env, SnapshotRecord } from "./types";

interface LockoutRecord {
  failures: number;
  lockedUntilMs: number;
}

function cacheControl(record: SnapshotRecord): string {
  return record.visibility === "anyone_with_link"
    ? "private, max-age=60"
    : "no-store";
}

function passcodeForm(snapshotId: string, message = ""): string {
  return `<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Passcode required</title>
<style>body{font-family:system-ui,sans-serif;max-width:28rem;margin:15vh auto;padding:0 1rem;color:#202020}form{display:grid;gap:1rem}input,button{font:inherit;padding:.75rem}button{cursor:pointer}.error{min-height:1.5rem}</style></head>
<body><main><h1>Passcode required</h1><form method="post" action="/p/${snapshotId}"><label for="passcode">Passcode</label><input id="passcode" name="passcode" type="password" minlength="8" maxlength="128" required autofocus><button type="submit">Open app</button><p class="error" role="alert">${message}</p></form></main></body></html>`;
}

export async function serveSnapshot(
  request: Request,
  env: Env,
  snapshotId: string,
  now: number,
): Promise<Response> {
  if (!validSnapshotId(snapshotId)) return publicNotFound();
  const found = await findPublicSnapshot(env, snapshotId);
  if (found === null) return publicNotFound();
  const { accountId, record } = found;
  const cache = cacheControl(record);
  if (record.expiresAtMs <= now) return publicNotFound(cache);

  if (
    record.visibility === "private_owner_only" &&
    !verifyCookie(request, env, "owner", accountId, snapshotId, now)
  ) {
    return publicNotFound(cache);
  }
  if (
    record.visibility === "passcode_protected" &&
    !verifyCookie(
      request,
      env,
      "pass",
      accountId,
      snapshotId,
      now,
      record.passcode?.hashHex ?? "missing",
    )
  ) {
    return publicResponse(null, {
      status: 303,
      cacheControl: cache,
      headers: { Location: `/p/${snapshotId}` },
    });
  }
  const object = await env.SNAPSHOTS.get(keys.object(accountId, snapshotId));
  if (object === null) return publicNotFound(cache);
  return publicResponse(await object.arrayBuffer(), { cacheControl: cache });
}

export async function openOwnerLink(
  request: Request,
  env: Env,
  snapshotId: string,
  now: number,
): Promise<Response> {
  if (!validSnapshotId(snapshotId)) return publicNotFound();
  const found = await findPublicSnapshot(env, snapshotId);
  if (found === null || found.record.expiresAtMs <= now) {
    return publicNotFound();
  }
  const token = new URL(request.url).searchParams.get("t");
  if (token === null || token.length === 0) return publicNotFound();
  const tokenKey = keys.ownerToken(
    found.accountId,
    snapshotId,
    sha256Hex(token),
  );
  const stored = await readJson(await env.META.get(tokenKey));
  if (typeof stored !== "object" || stored === null) return publicNotFound();
  const expiresAtMs = (stored as { expiresAtMs?: unknown }).expiresAtMs;
  if (typeof expiresAtMs !== "number" || expiresAtMs <= now) {
    await env.META.delete(tokenKey);
    return publicNotFound();
  }

  await env.META.delete(tokenKey);
  const cookie = issueCookie(
    env,
    "owner",
    found.accountId,
    snapshotId,
    now,
  );
  if (cookie === null) {
    return publicResponse("Unavailable", { status: 503 });
  }
  return publicResponse(null, {
    status: 303,
    headers: { Location: `/a/${snapshotId}`, "Set-Cookie": cookie },
  });
}

async function readLockout(env: Env, key: string): Promise<LockoutRecord | null> {
  const stored = await readJson(await env.META.get(key));
  if (typeof stored !== "object" || stored === null) return null;
  const lockout = stored as Partial<LockoutRecord>;
  return typeof lockout.failures === "number" &&
    typeof lockout.lockedUntilMs === "number"
    ? { failures: lockout.failures, lockedUntilMs: lockout.lockedUntilMs }
    : null;
}

function lockedResponse(
  snapshotId: string,
  now: number,
  lockedUntilMs: number,
): Response {
  const retryAfter = Math.max(1, Math.ceil((lockedUntilMs - now) / 1000));
  return publicResponse(passcodeForm(snapshotId, "Try again later."), {
    status: 429,
    formPage: true,
    headers: { "Retry-After": String(retryAfter) },
  });
}

export async function handlePasscode(
  request: Request,
  env: Env,
  snapshotId: string,
  now: number,
): Promise<Response> {
  if (!validSnapshotId(snapshotId)) return publicNotFound();
  const found = await findPublicSnapshot(env, snapshotId);
  if (
    found === null ||
    found.record.expiresAtMs <= now ||
    found.record.visibility !== "passcode_protected" ||
    found.record.passcode === undefined
  ) {
    return publicNotFound();
  }
  if (request.method === "GET") {
    return publicResponse(passcodeForm(snapshotId), { formPage: true });
  }

  const ip = request.headers.get("CF-Connecting-IP")?.trim() || "unknown";
  const lockKey = keys.lockout(
    found.accountId,
    snapshotId,
    sha256Hex(ip),
  );
  const previous = await readLockout(env, lockKey);
  if (previous !== null && previous.lockedUntilMs > now) {
    await env.META.put(lockKey, JSON.stringify({ ...previous, failures: previous.failures + 1 }), { expirationTtl: Math.max(24 * 60 * 60, Math.ceil((previous.lockedUntilMs - now) / 500)) });
    return lockedResponse(snapshotId, now, previous.lockedUntilMs);
  }

  const form = await request.formData().catch(() => null);
  const submitted = form?.get("passcode");
  const passcode = typeof submitted === "string" ? submitted : "";
  if (!verifyPasscode(passcode, found.record.passcode)) {
    const failures = (previous?.failures ?? 0) + 1;
    const backoffSeconds =
      failures >= 5 ? 60 * 2 ** Math.min(failures - 5, 10) : 0;
    const lockedUntilMs = now + backoffSeconds * 1000;
    await env.META.put(
      lockKey,
      JSON.stringify({ failures, lockedUntilMs }),
      {
        expirationTtl: Math.max(24 * 60 * 60, backoffSeconds * 2),
      },
    );
    if (backoffSeconds > 0) {
      return lockedResponse(snapshotId, now, lockedUntilMs);
    }
    return publicResponse(passcodeForm(snapshotId, "Invalid passcode."), {
      status: 401,
      formPage: true,
    });
  }

  await env.META.delete(lockKey);
  const cookie = issueCookie(
    env,
    "pass",
    found.accountId,
    snapshotId,
    now,
    found.record.passcode.hashHex,
  );
  if (cookie === null) {
    return publicResponse(passcodeForm(snapshotId, "Unavailable"), {
      status: 503,
      formPage: true,
    });
  }
  return publicResponse(null, {
    status: 303,
    headers: { Location: `/a/${snapshotId}`, "Set-Cookie": cookie },
  });
}
