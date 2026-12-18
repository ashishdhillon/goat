import type { ChatApprovalTargetBinding, RequestOpened } from "@goat2/contracts-rs";

const ACCEPT_WORDS = new Set([
  "yes",
  "y",
  "yep",
  "approve",
  "approved",
  "승인",
  "허용",
  "응",
  "ㅇㅇ",
]);
const DECLINE_WORDS = new Set(["no", "n", "deny", "reject", "거절", "취소"]);
const CHAT_APPROVAL_WINDOW_MS = 10 * 60 * 1000;
export const CHAT_APPROVAL_CARD_CHANGED = "Approval card changed; tap the card to review.";

export function normalizeChatApprovalText(text: string): string {
  return text.trim().replace(/[.!]+$/, "").trimEnd().toLowerCase();
}

export function classifyChatApproval(text: string): "accept" | "decline" | null {
  const normalized = normalizeChatApprovalText(text);
  if (ACCEPT_WORDS.has(normalized)) return "accept";
  if (DECLINE_WORDS.has(normalized)) return "decline";
  return null;
}

/** Chat can answer only the sole open request, and only a plain approval card. */
export function chatApprovalTarget(
  openRequests: ReadonlyArray<RequestOpened>,
): RequestOpened | null {
  if (openRequests.length !== 1) return null;
  const request = openRequests[0];
  if (
    !request ||
    request.kind !== "approval" ||
    request.computerUseApp !== undefined ||
    !request.openedAt
  ) {
    return null;
  }
  return request;
}

export async function computeChatApprovalBinding(
  request: RequestOpened,
): Promise<ChatApprovalTargetBinding> {
  if (!request.openedAt) throw new Error("An approval card needs its opening time.");
  const canonical = JSON.stringify([
    request.requestId,
    request.kind,
    request.summary,
    request.context ?? "",
    request.itemId ?? "",
    request.expiresAt ?? "",
  ]);
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(canonical));
  const hex = Array.from(new Uint8Array(digest), (byte) => byte.toString(16).padStart(2, "0")).join(
    "",
  );
  const cardRevision = Math.floor(Date.parse(request.openedAt));
  return {
    requestId: request.requestId,
    approvalContentHash: `sha256:${hex}`,
    cardRevision,
    expiresAtMs: request.expiresAt
      ? Math.floor(Date.parse(request.expiresAt))
      : cardRevision + CHAT_APPROVAL_WINDOW_MS,
  };
}
