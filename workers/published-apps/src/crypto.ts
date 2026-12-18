import { scrypt } from "@noble/hashes/scrypt.js";
import { sha256 } from "@noble/hashes/sha2.js";
import { bytesToHex, utf8ToBytes } from "@noble/hashes/utils.js";
import type { PasscodeRecord } from "./types";

const encoder = new TextEncoder();

export function sha256Hex(value: string | Uint8Array): string {
  return bytesToHex(sha256(typeof value === "string" ? utf8ToBytes(value) : value));
}

export function decodeBase64(value: string): Uint8Array | null {
  if (
    value.length % 4 !== 0 ||
    !/^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/.test(
      value,
    )
  ) {
    return null;
  }
  try {
    const binary = atob(value);
    return Uint8Array.from(binary, (character) => character.charCodeAt(0));
  } catch {
    return null;
  }
}

export function randomToken(): string {
  const bytes = crypto.getRandomValues(new Uint8Array(32));
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary)
    .replaceAll("+", "-")
    .replaceAll("/", "_")
    .replace(/=+$/, "");
}

export function validPasscode(passcode: unknown): passcode is string {
  if (typeof passcode !== "string") return false;
  const length = [...passcode].length;
  return length >= 8 && length <= 128;
}

export function hashPasscode(passcode: string): PasscodeRecord {
  const salt = crypto.getRandomValues(new Uint8Array(16));
  const hash = scrypt(encoder.encode(passcode), salt, {
    N: 2 ** 14,
    r: 8,
    p: 1,
    dkLen: 32,
  });
  return { saltHex: bytesToHex(salt), hashHex: bytesToHex(hash) };
}

export function constantTimeEqual(left: string, right: string): boolean {
  const leftBytes = encoder.encode(left);
  const rightBytes = encoder.encode(right);
  if (leftBytes.length !== rightBytes.length) return false;
  let difference = 0;
  for (let index = 0; index < leftBytes.length; index += 1) {
    difference |= (leftBytes[index] ?? 0) ^ (rightBytes[index] ?? 0);
  }
  return difference === 0;
}

export function verifyPasscode(
  passcode: string,
  record: PasscodeRecord,
): boolean {
  if (!/^[0-9a-f]{32}$/.test(record.saltHex)) return false;
  const salt = Uint8Array.from(
    record.saltHex.match(/.{2}/g) ?? [],
    (pair) => Number.parseInt(pair, 16),
  );
  const actual = scrypt(encoder.encode(passcode), salt, {
    N: 2 ** 14,
    r: 8,
    p: 1,
    dkLen: 32,
  });
  return constantTimeEqual(bytesToHex(actual), record.hashHex);
}
