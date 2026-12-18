import { describe, expect, it } from "vitest";
import { FakeArtifacts } from "./fakeArtifacts.ts";
import { FakeHost } from "./fakeHost.ts";
import { demoWorld } from "./demoWorld.ts";

function setup(text = "<h1>Hello</h1>") {
  const events: unknown[] = []; let now = 10_000;
  const store = new FakeArtifacts((frame) => events.push(frame), () => now);
  store.seed({ machine: null, artifactId: "art_1", title: "Report", kind: "html", texts: [text], createdAtMs: 1 });
  return { store, events, tick: () => { now += 1_000; }, advance: (ms: number) => { now += ms; } };
}
const scan = (store: FakeArtifacts, visibility = "anyone_with_link") => store.command({ type: "scan_artifact_for_publish", clientRequestId: Math.random().toString(), artifactId: "art_1", version: 1, visibility, ttlMs: 86_400_000 }, "");

describe("fake publish and home widget handlers", () => {
  it("models review, secret refusal, explicit redacted publish, replay, visibility and revoke", async () => {
    const { store, events } = setup("<p>password=hunter2</p><p>/Users/jun/private.txt</p>");
    const review = await scan(store);
    expect(review).toMatchObject({ ok: true, value: { publishReview: { secretFindingsPresent: true, localPathPreview: ["~/private.txt"] } } });
    if (!review?.ok) throw new Error("scan failed");
    const challenge = (review.value as never as { publishReview: { approvalId: string; challengeSha256: string } }).publishReview;
    const frame = { type: "publish_artifact_snapshot", clientRequestId: "publish-secret", approvalId: challenge.approvalId, challengeSha256: challenge.challengeSha256, approveLocalPaths: false, publishRedactedCopy: false };
    expect(await store.command(frame, "")).toMatchObject({ ok: false, reason: "secret_findings_present" });
    expect(await store.command({ ...frame, clientRequestId: "publish-redacted", publishRedactedCopy: true }, "")).toMatchObject({ ok: false, reason: "local_path_approval_required" });
    const publish = { ...frame, clientRequestId: "publish-1", publishRedactedCopy: true, approveLocalPaths: true };
    const first = await store.command(publish, ""); const replay = await store.command(publish, "");
    expect(first).toEqual(replay);
    expect(await store.command({ ...publish, approveLocalPaths: false }, "")).toMatchObject({ ok: false, reason: "idempotency_key_reused" });
    const snapshotId = ((first as unknown as { value: { publishedApp: { snapshotId: string } } }).value.publishedApp.snapshotId);
    expect(await store.command({ type: "update_published_app_visibility", clientRequestId: "vis", snapshotId, visibility: "passcode_protected", passcode: "short" }, "")).toMatchObject({ ok: false, reason: "invalid_passcode" });
    expect(await store.command({ type: "update_published_app_visibility", clientRequestId: "vis-2", snapshotId, visibility: "passcode_protected", passcode: "long-enough" }, "")).toMatchObject({ ok: true });
    expect(await store.command({ type: "unpublish_artifact_snapshot", clientRequestId: "revoke", snapshotId }, "")).toMatchObject({ ok: true, value: { publishedApp: { state: "revoked" } } });
    expect(events).toContainEqual({ type: "published_apps_changed" });
  });
  it("reports configuration, expiry and private owner links", async () => {
    const { store, tick } = setup();
    store.setPublishBehaviour({ configured: false });
    expect(await store.command({ type: "list_published_apps", clientRequestId: "list" }, "")).toMatchObject({ ok: true, value: { publishedApps: { configured: false } } });
    expect(await scan(store)).toMatchObject({ ok: false, reason: "publish_not_configured" });
    store.setPublishBehaviour({ configured: true });
    const review = await scan(store, "private_owner_only"); if (!review?.ok) throw new Error("scan failed");
    const challenge = (review.value as never as { publishReview: { approvalId: string; challengeSha256: string } }).publishReview;
    const published = await store.command({ type: "publish_artifact_snapshot", clientRequestId: "private", approvalId: challenge.approvalId, challengeSha256: challenge.challengeSha256, approveLocalPaths: false, publishRedactedCopy: false }, "");
    const snapshotId = ((published as unknown as { value: { publishedApp: { snapshotId: string } } }).value.publishedApp.snapshotId);
    expect(published).toMatchObject({ ok: true, value: { publishedApp: { visibility: "private_owner_only", url: null } } });
    expect(await store.command({ type: "list_published_apps", clientRequestId: "list-private" }, "")).toMatchObject({ ok: true, value: { publishedApps: { apps: [{ snapshotId, url: null }] } } });
    const firstOpen = await store.command({ type: "open_published_app", clientRequestId: "open", snapshotId }, "");
    const secondOpen = await store.command({ type: "open_published_app", clientRequestId: "open", snapshotId }, "");
    expect(firstOpen).toMatchObject({ ok: true, value: { publishedAppOpen: { url: expect.stringContaining("/o/") } } });
    expect(secondOpen).toMatchObject({ ok: true, value: { publishedAppOpen: { url: expect.stringContaining("/o/") } } });
    const firstUrl = (firstOpen as unknown as { value: { publishedAppOpen: { url: string } } }).value.publishedAppOpen.url;
    const secondUrl = (secondOpen as unknown as { value: { publishedAppOpen: { url: string } } }).value.publishedAppOpen.url;
    expect(secondUrl).not.toBe(firstUrl);
    tick();
    expect(await store.command({ ...({ type: "publish_artifact_snapshot", clientRequestId: "late", approvalId: challenge.approvalId, challengeSha256: challenge.challengeSha256, approveLocalPaths: false, publishRedactedCopy: false }) }, "")).toMatchObject({ ok: true });
  });
  it("masks passcodes in the fake host request log", async () => {
    const host = new FakeHost(demoWorld(), { connect: "open" });
    host.enableArtifacts();
    // discipline-allow: test-fixed-sleep yields one macrotask so the fake host finishes opening; no child process or deadline
    await new Promise((resolve) => setTimeout(resolve, 0));
    host.send({ type: "update_published_app_visibility", reqId: "r", clientRequestId: "c", snapshotId: "snap_missing", visibility: "passcode_protected", passcode: "fake-passcode" });
    expect(host.received).toHaveLength(1);
    expect(JSON.stringify(host.received)).not.toContain("fake-passcode");
    expect(host.received[0]).toMatchObject({ passcode: "[redacted]" });
    host.close();
  });

  it("expires an unredeemed review challenge", async () => {
    const { store, advance } = setup();
    const review = await scan(store); if (!review?.ok) throw new Error("scan failed");
    const challenge = (review.value as never as { publishReview: { approvalId: string; challengeSha256: string } }).publishReview;
    advance(600_001);
    expect(await store.command({ type: "publish_artifact_snapshot", clientRequestId: "expired", approvalId: challenge.approvalId, challengeSha256: challenge.challengeSha256, approveLocalPaths: false, publishRedactedCopy: false }, "")).toMatchObject({ ok: false, reason: "challenge_expired" });
  });

  it("serves widget specs, live run updates and unavailability", async () => {
    const { store, events } = setup();
    store.subscribeHomeWidgets("widgets");
    expect(await store.command({ type: "list_home_widgets", clientRequestId: "list-widgets" }, "")).toMatchObject({ ok: true, value: { homeWidgets: { specs: [{ id: "host-overview" }] } } });
    expect(await store.command({ type: "run_home_widget_now", clientRequestId: "run", specId: "host-overview" }, "")).toMatchObject({ ok: true, value: { homeWidgetSnapshot: { specId: "host-overview" } } });
    expect(events).toContainEqual(expect.objectContaining({ type: "home_widget_snapshot_updated", subId: "widgets" }));
    expect(await store.command({ type: "delete_home_widget_spec", clientRequestId: "delete", specId: "host-overview" }, "")).toMatchObject({ ok: false, reason: "built_in_widget" });
    store.setWidgetsAvailable(false);
    expect(await store.command({ type: "list_home_widgets", clientRequestId: "off" }, "")).toMatchObject({ ok: false, reason: "widgets_unavailable" });
  });

  it("validates widget routes with the host contract rules", async () => {
    const { store } = setup();
    const spec = { id: "custom-1", title: "Custom", template: "metric_grid", dataSource: { type: "host_metrics" }, deepLinkRoute: "home", hostCollectIntervalSecs: 900, updatedAtMs: 1, staleAfterMs: 1000, builtIn: false, enabled: true };
    expect(await store.command({ type: "upsert_home_widget_spec", clientRequestId: "invalid-route", spec }, "")).toMatchObject({ ok: false, reason: "invalid_widget" });
    for (const deepLinkRoute of ["", "bots/scout", "threads/thread_1"]) {
      expect(await store.command({ type: "upsert_home_widget_spec", clientRequestId: "valid-" + deepLinkRoute, spec: { ...spec, deepLinkRoute } }, "")).toMatchObject({ ok: true });
    }
    for (const deepLinkRoute of ["home", "bots/", "bots/a/b", "other/scout", "bots/bad.id"]) {
      expect(await store.command({ type: "upsert_home_widget_spec", clientRequestId: "invalid-" + deepLinkRoute, spec: { ...spec, deepLinkRoute } }, "")).toMatchObject({ ok: false, reason: "invalid_widget" });
    }
  });
});
