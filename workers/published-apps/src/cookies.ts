import { hmac } from "@noble/hashes/hmac.js";
import { sha256 } from "@noble/hashes/sha2.js";
import { bytesToHex, utf8ToBytes } from "@noble/hashes/utils.js";
import { constantTimeEqual } from "./crypto";
import type { Env } from "./types";

const COOKIE_LIFETIME_MS = 60 * 60 * 1000;
type CookieKind = "owner" | "pass";

function signature(
  env: Env,
  kind: CookieKind,
  accountId: string,
  snapshotId: string,
  expiresAtMs: number,
  passcodeHash: string,
): string | null {
  if (env.COOKIE_KEY.length === 0) return null;
  const message = [
    "v1",
    kind,
    accountId,
    snapshotId,
    String(expiresAtMs),
    passcodeHash,
  ].join("\n");
  return bytesToHex(
    hmac(sha256, utf8ToBytes(env.COOKIE_KEY), utf8ToBytes(message)),
  );
}

export function issueCookie(
  env: Env,
  kind: CookieKind,
  accountId: string,
  snapshotId: string,
  now: number,
  passcodeHash = "",
): string | null {
  const expiresAtMs = now + COOKIE_LIFETIME_MS;
  const signed = signature(
    env,
    kind,
    accountId,
    snapshotId,
    expiresAtMs,
    passcodeHash,
  );
  if (signed === null) return null;
  const value = `${expiresAtMs}.${signed}`;
  return `goat_${kind}_${snapshotId}=${value}; HttpOnly; Secure; SameSite=Strict; Path=/a/${snapshotId}; Max-Age=3600`;
}

function readCookie(request: Request, name: string): string | null {
  for (const part of (request.headers.get("Cookie") ?? "").split(";")) {
    const trimmed = part.trim();
    const separator = trimmed.indexOf("=");
    if (separator < 0) continue;
    if (trimmed.slice(0, separator) === name) {
      return trimmed.slice(separator + 1);
    }
  }
  return null;
}

export function verifyCookie(
  request: Request,
  env: Env,
  kind: CookieKind,
  accountId: string,
  snapshotId: string,
  now: number,
  passcodeHash = "",
): boolean {
  const value = readCookie(request, `goat_${kind}_${snapshotId}`);
  if (value === null) return false;
  const match = /^(\d+)\.([0-9a-f]{64})$/.exec(value);
  if (!match) return false;
  const expiresAtMs = Number(match[1]);
  if (
    !Number.isSafeInteger(expiresAtMs) ||
    expiresAtMs <= now ||
    expiresAtMs > now + COOKIE_LIFETIME_MS
  ) {
    return false;
  }
  const expected = signature(
    env,
    kind,
    accountId,
    snapshotId,
    expiresAtMs,
    passcodeHash,
  );
  return expected !== null && constantTimeEqual(match[2] ?? "", expected);
}
