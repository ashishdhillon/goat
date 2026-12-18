// Person-only artifact publishing and local home-widget settings. These functions keep the generated wire frames at
// the UI boundary; responses and refusals stay typed for the review dialog, Apps tab and Devices settings card.
import type {
  ArtifactPublishReviewChallenge,
  ArtifactPublishVisibility,
  ClientFrame,
  HomeWidgetSnapshot,
  HomeWidgetSpec,
  HomeWidgetsResult,
  HostFrame,
  PublishedAppOpenResult,
  PublishedAppSummary,
  PublishedAppsResult,
} from "@goat2/contracts-rs";
import type { HostClient } from "../../host/client.ts";
import type { CommandResult } from "../../host/wire.ts";
import type { Transport } from "../../host/transport.ts";

export type PublishAnswer<T> =
  | { readonly ok: true; readonly value: T }
  | { readonly ok: false; readonly code: string; readonly reason: string | null; readonly message: string; readonly retryable: boolean };

type Command = (body: never, clientRequestId?: string) => Promise<CommandResult>;
type FrameTransport = Pick<Transport, "send" | "onFrame">;

export function publishRequestId(prefix = "ui-publish"): string {
  return prefix + "-" + (globalThis.crypto?.randomUUID?.() ?? String(Date.now()) + "-" + String(Math.random()).slice(2));
}

function send(client: HostClient, body: Record<string, unknown>, clientRequestId = publishRequestId()): Promise<CommandResult> {
  return (client.command as unknown as Command)(body as never, clientRequestId);
}

function answer<T>(result: CommandResult, key: string, fallback: string): PublishAnswer<T> {
  if (!result.ok) {
    return {
      ok: false,
      code: result.error?.code ?? "unavailable",
      reason: result.error?.reason ?? null,
      message: result.error?.message ?? fallback,
      retryable: result.error?.retryable === true,
    };
  }
  const value = (result.value as Record<string, unknown> | undefined)?.[key];
  if (value === undefined || value === null) return { ok: false, code: "invalid_response", reason: null, message: fallback, retryable: false };
  return { ok: true, value: value as T };
}

export function scanArtifactForPublish(client: HostClient, input: {
  readonly artifactId: string;
  readonly version: number;
  readonly visibility: ArtifactPublishVisibility;
  readonly ttlMs: number;
}): Promise<PublishAnswer<ArtifactPublishReviewChallenge>> {
  return send(client, { type: "scan_artifact_for_publish", ...input }).then((r) => answer(r, "publishReview", "The publish review could not be loaded."));
}

export function publishArtifactSnapshot(client: HostClient, input: {
  readonly approvalId: string;
  readonly challengeSha256: string;
  readonly approveLocalPaths: boolean;
  readonly publishRedactedCopy: boolean;
  readonly passcode?: string;
}, clientRequestId: string): Promise<PublishAnswer<PublishedAppSummary>> {
  return send(client, { type: "publish_artifact_snapshot", ...input }, clientRequestId).then((r) => answer(r, "publishedApp", "The artifact could not be published."));
}

export function listPublishedApps(client: HostClient, artifactId?: string): Promise<PublishAnswer<PublishedAppsResult>> {
  return send(client, { type: "list_published_apps", ...(artifactId ? { artifactId } : {}) }).then((r) => answer(r, "publishedApps", "Published apps could not be listed."));
}

export function unpublishArtifactSnapshot(client: HostClient, snapshotId: string, clientRequestId = publishRequestId("ui-unpublish")): Promise<PublishAnswer<PublishedAppSummary>> {
  return send(client, { type: "unpublish_artifact_snapshot", snapshotId }, clientRequestId).then((r) => answer(r, "publishedApp", "The app could not be revoked."));
}

export function updatePublishedAppVisibility(client: HostClient, input: {
  readonly snapshotId: string;
  readonly visibility: ArtifactPublishVisibility;
  readonly passcode?: string;
}, clientRequestId = publishRequestId("ui-visibility")): Promise<PublishAnswer<PublishedAppSummary>> {
  return send(client, { type: "update_published_app_visibility", ...input }, clientRequestId).then((r) => answer(r, "publishedApp", "Visibility could not be changed."));
}

export function openPublishedApp(client: HostClient, snapshotId: string): Promise<PublishAnswer<PublishedAppOpenResult>> {
  return send(client, { type: "open_published_app", snapshotId }).then((r) => answer(r, "publishedAppOpen", "The private app could not be opened."));
}

export function listHomeWidgets(client: HostClient): Promise<PublishAnswer<HomeWidgetsResult>> {
  return send(client, { type: "list_home_widgets" }).then((r) => answer(r, "homeWidgets", "Home screen widgets could not be listed."));
}

export function upsertHomeWidgetSpec(client: HostClient, spec: HomeWidgetSpec, clientRequestId = publishRequestId("ui-widget-upsert")): Promise<PublishAnswer<HomeWidgetSpec>> {
  return send(client, { type: "upsert_home_widget_spec", spec }, clientRequestId).then((r) => answer(r, "homeWidgetSpec", "The widget could not be saved."));
}

export function deleteHomeWidgetSpec(client: HostClient, specId: string, clientRequestId = publishRequestId("ui-widget-delete")): Promise<PublishAnswer<Record<string, never>>> {
  return send(client, { type: "delete_home_widget_spec", specId }, clientRequestId).then((r) => {
    if (!r.ok) return answer(r, "homeWidgetSpec", "The widget could not be deleted.") as PublishAnswer<Record<string, never>>;
    return { ok: true, value: {} };
  });
}

export function runHomeWidgetNow(client: HostClient, specId: string, clientRequestId = publishRequestId("ui-widget-run")): Promise<PublishAnswer<HomeWidgetSnapshot>> {
  return send(client, { type: "run_home_widget_now", specId }, clientRequestId).then((r) => answer(r, "homeWidgetSnapshot", "The widget could not be refreshed."));
}

function transportOf(client: HostClient, transport: FrameTransport | null | undefined): FrameTransport {
  if (transport) return transport;
  // HostClient deliberately keeps its transport protected. The web provider exposes it as rawTransport; standalone
  // artifact tests construct HostClient directly, so this structural read keeps the same public Transport seam there.
  const own = (client as unknown as { transport?: FrameTransport }).transport;
  if (!own) throw new Error("A host transport is required for publish updates.");
  return own;
}

export function watchPublishedApps(client: HostClient, transport: FrameTransport | null | undefined, onChange: () => void): () => void {
  return transportOf(client, transport).onFrame((frame: HostFrame) => {
    if (frame.type === "published_apps_changed") onChange();
  });
}

export function subscribeHomeWidgets(client: HostClient, transport: FrameTransport | null | undefined, callbacks: {
  readonly onSnapshot: (snapshot: HomeWidgetSnapshot) => void;
  readonly onError?: ((code: string, message: string) => void) | undefined;
}): () => void {
  const socket = transportOf(client, transport);
  const subId = publishRequestId("home-widgets");
  const off = socket.onFrame((frame: HostFrame) => {
    if (frame.type === "home_widget_snapshot_updated" && frame.subId === subId) callbacks.onSnapshot(frame.snapshot);
    if (frame.type === "error" && frame.subId === subId) callbacks.onError?.(frame.code, frame.message ?? "");
  });
  socket.send({ type: "subscribe_home_widgets", subId } as ClientFrame);
  return () => {
    off();
    socket.send({ type: "unsubscribe", subId } as ClientFrame);
  };
}
