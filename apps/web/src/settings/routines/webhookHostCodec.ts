import type {
  ScheduledTaskWebhookDelivery,
  ScheduledTaskWebhookScheme,
} from "@goat2/contracts-rs";
import type { RoutineWebhookDedupe, RoutineWebhookSchedule } from "./types.ts";
import type {
  WebhookCapturedSample,
  WebhookDeliveryRecord,
  WebhookFilterValue,
  WebhookPresetId,
  WebhookSignatureEncoding,
  WebhookVerificationScheme,
} from "./webhookPresets.ts";

function isRecord(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function asString(value: unknown): string | null {
  return typeof value === "string" && value.trim().length > 0 ? value : null;
}

export function parseWebhookFilters(raw: unknown): readonly WebhookFilterValue[] | undefined {
  if (!Array.isArray(raw)) return undefined;
  const parsed: WebhookFilterValue[] = [];
  for (const item of raw) {
    if (!isRecord(item)) continue;
    const path = asString(item.path);
    const op = item.op;
    if (!path || typeof op !== "string") continue;
    if (op === "exists") {
      parsed.push({ path, op: "exists" });
    } else if (op === "in" && Array.isArray(item.value)) {
      const values = item.value.filter(
        (entry): entry is string => typeof entry === "string" && entry.trim().length > 0,
      );
      if (values.length > 0) parsed.push({ path, op: "in", value: values });
    } else if (
      (op === "equals" || op === "notEquals" || op === "startsWith") &&
      typeof item.value === "string"
    ) {
      parsed.push({ path, op, value: item.value });
    }
  }
  return parsed.length > 0 ? parsed : undefined;
}

export function parseWebhookScheme(raw: unknown): WebhookVerificationScheme | null {
  if (raw === "BearerOrPathSecret" || raw === "url_token") return "BearerOrPathSecret";
  if (raw === "StandardWebhooksSvix" || raw === "standard_webhooks") return "StandardWebhooksSvix";
  if (raw === "HmacSha256" || raw === "hmac" || raw === "github" || raw === "slack") {
    return "HmacSha256";
  }
  return null;
}

export function presetFromWebhookAuth(raw: unknown): WebhookPresetId | null {
  if (raw === "url_token") return "simple_url";
  if (raw === "github") return "github";
  if (raw === "slack") return "slack";
  if (raw === "standard_webhooks") return "standard_webhooks";
  if (raw === "hmac") return "custom_hmac";
  return null;
}

export function toWireWebhookScheme(
  schedule: RoutineWebhookSchedule,
): ScheduledTaskWebhookScheme | undefined {
  if (schedule.preset === "github") return "github";
  if (schedule.preset === "slack") return "slack";
  if (schedule.preset === "standard_webhooks" || schedule.scheme === "StandardWebhooksSvix") {
    return "standard_webhooks";
  }
  if (
    schedule.scheme === "BearerOrPathSecret" ||
    schedule.preset === "simple_url" ||
    schedule.preset === "bearer_token"
  ) {
    return undefined;
  }
  if (schedule.preset === "custom_hmac" || schedule.scheme === "HmacSha256") {
    return "hmac";
  }
  return undefined;
}

export function resolveWebhookUrl(rawUrl: string | null, rawPath: string | null): string | null {
  if (rawUrl) return rawUrl;
  if (!rawPath) return null;
  if (
    rawPath.startsWith("/") &&
    typeof window !== "undefined" &&
    typeof window.location?.origin === "string" &&
    /^https?:\/\//.test(window.location.origin)
  ) {
    return `${window.location.origin}${rawPath}`;
  }
  return rawPath;
}

/**
 * Extracts the URL token from W1-A's `/v1/hooks/<taskId>/<token>` path or URL so token-mode
 * (`url_token`) routines can offer 1-click Copy `Authorization: Bearer <token>` without ever
 * exposing an HMAC signing secret as a Bearer credential.
 */
export function extractUrlTokenFromHookEndpoint(endpoint: string | null): string | null {
  if (!endpoint) return null;
  const trimmed = endpoint.trim();
  if (trimmed.length === 0) return null;
  let pathname = trimmed;
  try {
    pathname = new URL(trimmed).pathname;
  } catch {
    pathname = trimmed.split("?")[0] ?? trimmed;
  }
  const match = /^\/v1\/hooks\/[^/]+\/([^/]+)$/.exec(pathname);
  const token = match?.[1]?.trim() ?? "";
  return token.length > 0 ? token : null;
}

export function parseWebhookEncoding(raw: unknown): WebhookSignatureEncoding | null {
  if (raw === "hex" || raw === "base64") return raw;
  return null;
}

export function parseWebhookDedupe(raw: unknown): RoutineWebhookDedupe | null {
  if (!isRecord(raw)) return null;
  const replayKey = asString(raw.replayKey);
  const coalesceKey = asString(raw.coalesceKey);
  const coalesceWindowSeconds =
    typeof raw.coalesceWindowSeconds === "number" && Number.isFinite(raw.coalesceWindowSeconds)
      ? raw.coalesceWindowSeconds
      : undefined;
  if (!replayKey && !coalesceKey && coalesceWindowSeconds === undefined) return null;
  return {
    ...(replayKey ? { replayKey } : {}),
    ...(coalesceKey ? { coalesceKey } : {}),
    ...(coalesceWindowSeconds !== undefined ? { coalesceWindowSeconds } : {}),
  };
}

export function capturedSampleFromDelivery(
  row: ScheduledTaskWebhookDelivery,
  parsed: WebhookDeliveryRecord,
): WebhookCapturedSample | null {
  if (parsed.status !== "captured" && row.outcome !== "captured") return null;
  return {
    receivedAt: parsed.receivedAt,
    verified: row.signatureVerified,
    reason: parsed.reason,
    eventType: parsed.eventType,
    headers: row.headers ?? null,
    payload: row.body ?? parsed.payloadPreview ?? "",
  };
}
