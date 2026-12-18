// The demo host's durable artifacts (GOAT Artifacts P1-D, scene "artifacts"): an in-memory store per machine that
// answers the UI socket's artifact frames as goat2-host does (docs/design/artifacts-p1d.md section 2), publishes
// artifact_updated to subscribers, and opens renders at the dev server's demo render route (vite.config.ts), which sends
// the real route's frame headers. Not a store: nothing is persisted, there is no storage bridge.
import type { ArtifactPublishReviewChallenge, ArtifactPublishVisibility, ArtifactRecord, ArtifactVersionRecord, ClientFrame, HomeWidgetSnapshot, HomeWidgetSpec, HostFrame, MachineRef, PublishFinding, PublishedAppSummary } from "@goat2/contracts-rs";

const PUBLISH_WIDGET_COMMANDS = new Set(["scan_artifact_for_publish", "publish_artifact_snapshot", "unpublish_artifact_snapshot", "list_published_apps", "update_published_app_visibility", "open_published_app", "list_home_widgets", "upsert_home_widget_spec", "delete_home_widget_spec", "run_home_widget_now"]);
export type FakePublishWidgetCommand = Extract<ClientFrame, { type: "scan_artifact_for_publish" | "publish_artifact_snapshot" | "unpublish_artifact_snapshot" | "list_published_apps" | "update_published_app_visibility" | "open_published_app" | "list_home_widgets" | "upsert_home_widget_spec" | "delete_home_widget_spec" | "run_home_widget_now" }>;
export function isPublishWidgetCommand(frame: ClientFrame): frame is FakePublishWidgetCommand {
  return PUBLISH_WIDGET_COMMANDS.has(frame.type);
}

export type FakeArtifactAnswer =
  | { readonly ok: true; readonly value: Record<string, unknown> }
  | { readonly ok: false; readonly code: string; readonly reason: string; readonly message: string };

interface StoredArtifact {
  record: ArtifactRecord;
  versions: { readonly record: ArtifactVersionRecord; readonly text: string }[];
}

interface Scope {
  readonly artifacts: Map<string, StoredArtifact>;
  readonly subs: Set<string>;
  /** clientRequestId -> the write it made (the store's request ledger). */
  readonly ledger: Map<string, { readonly args: string; readonly artifactId: string; readonly version: number }>;
  readonly deleted: Map<string, { readonly args: string; readonly artifact: ArtifactRecord }>;
  readonly files: Map<string, string>;
}

interface FakeChallenge {
  readonly review: ArtifactPublishReviewChallenge;
  readonly expiresAtMs: number;
  readonly title: string;
  readonly version: number;
}

/** The dev server route that keeps a demo frame's text and serves it with the render route's headers (vite.config.ts):
 * POST {html, ancestor} answers {token}; GET <path>/<token>/index.html serves it. */
export const DEMO_ARTIFACT_RENDER_PATH = "/__goat2-demo/artifact-render";

function hex(n: number): string {
  return n.toString(16).padStart(8, "0");
}

/** FNV-1a stand-in for the store's SHA-256 (the demo only needs a stable, text-dependent value). */
function demoHash(text: string): string {
  let h = 0x811c9dc5;
  for (let i = 0; i < text.length; i += 1) { h ^= text.charCodeAt(i); h = Math.imul(h, 0x01000193) >>> 0; }
  return hex(h).repeat(8);
}

export interface FakeArtifactSeed {
  readonly machine: MachineRef | null;
  readonly title: string;
  readonly kind: string;
  readonly projectId?: string;
  readonly threadId?: string;
  /** Oldest first; one version per entry. */
  readonly texts: readonly string[];
  readonly createdAtMs: number;
  /** A fixed id (the timeline's artifact chips name it); else the next demo id. */
  readonly artifactId?: string;
}

/** ART-UX: the seeded artifacts the demo timeline's artifact.create / update rows name (demoWorld.ts withArtifactCalls). */
export const DEMO_ARTIFACT_IDS = {
  flicker: "art_" + "0f1c".repeat(8),
  studio: "art_" + "5d10".repeat(8),
  studyGuide: "art_" + "9e7a".repeat(8),
} as const;

function validHomeWidgetId(id: string): boolean {
  return id.length > 0 && id.length <= 64 && /^[A-Za-z0-9_-]+$/.test(id);
}

function validHomeWidgetRoute(route: string): boolean {
  if (route === "") return true;
  return ["bots/", "threads/"].some((prefix) => route.startsWith(prefix) && validHomeWidgetId(route.slice(prefix.length)));
}

function validHomeWidgetSpec(spec: HomeWidgetSpec): boolean {
  return validHomeWidgetId(spec.id)
    && spec.title.trim().length > 0
    && [...spec.title].length <= 80
    && validHomeWidgetRoute(spec.deepLinkRoute)
    && spec.hostCollectIntervalSecs >= 900
    && spec.hostCollectIntervalSecs <= 86_400
    && (spec.dataSource.type !== "routine_last_output"
      || (spec.dataSource.taskIds.length >= 1 && spec.dataSource.taskIds.length <= 6 && spec.dataSource.taskIds.every((id) => id.length > 0)));
}

export class FakeArtifacts {
  private readonly scopes = new Map<string, Scope>();
  private seq = 0;
  private renders = 0;
  private readonly challenges = new Map<string, FakeChallenge>();
  private readonly published = new Map<string, PublishedAppSummary>();
  private readonly approvals = new Map<string, string>();
  private readonly publishRequests = new Map<string, { readonly args: string; readonly answer: FakeArtifactAnswer }>();
  private publishBehaviour = { configured: true, unavailable: false, personOnly: false };
  private widgetsAvailable = true;
  private readonly widgetSubs = new Set<string>();
  private readonly widgetSpecs = new Map<string, HomeWidgetSpec>();
  private readonly widgetSnapshots = new Map<string, HomeWidgetSnapshot>();
  private readonly emit: (frame: HostFrame) => void;
  private readonly now: () => number;
  constructor(emit: (frame: HostFrame) => void, now: () => number) {
    this.emit = emit;
    this.now = now;
    const builtIn: HomeWidgetSpec = { id: "host-overview", title: "Machine overview", template: "metric_grid", dataSource: { type: "host_metrics" }, deepLinkRoute: "", hostCollectIntervalSecs: 900, updatedAtMs: now(), staleAfterMs: 1_800_000, builtIn: true, enabled: true };
    this.widgetSpecs.set(builtIn.id, builtIn);
    this.widgetSnapshots.set(builtIn.id, this.collectWidget(builtIn));
  }

  setPublishBehaviour(behaviour: Partial<typeof this.publishBehaviour>): void {
    this.publishBehaviour = { ...this.publishBehaviour, ...behaviour };
  }

  setWidgetsAvailable(available: boolean): void { this.widgetsAvailable = available; }

  subscribeHomeWidgets(subId: string): void {
    if (!this.widgetsAvailable) { this.emit({ type: "error", subId, code: "widgets_unavailable", message: "Home screen widgets are not available." }); return; }
    this.widgetSubs.add(subId);
    for (const snapshot of this.widgetSnapshots.values()) this.emit({ type: "home_widget_snapshot_updated", subId, snapshot });
  }

  unsubscribeHomeWidgets(subId: string): void { this.widgetSubs.delete(subId); }

  private collectWidget(spec: HomeWidgetSpec): HomeWidgetSnapshot {
    return {
      specId: spec.id, title: spec.title, template: spec.template,
      items: spec.enabled ? [{ label: "Running", value: "2", status: "ok", progressPermille: null, sensitive: false }, { label: "Threads", value: "8", status: null, progressPermille: null, sensitive: false }] : [],
      deepLinkRoute: spec.deepLinkRoute, collectedAtMs: this.now(), staleAfterMs: spec.staleAfterMs, error: null,
    };
  }

  private publishWidget(snapshot: HomeWidgetSnapshot): void {
    this.widgetSnapshots.set(snapshot.specId, snapshot);
    for (const subId of this.widgetSubs) this.emit({ type: "home_widget_snapshot_updated", subId, snapshot });
  }

  private scope(machine: MachineRef | null | undefined): Scope {
    const key = machine ? machine.nodeId : "";
    let scope = this.scopes.get(key);
    if (!scope) {
      scope = { artifacts: new Map(), subs: new Set(), ledger: new Map(), deleted: new Map(), files: new Map() };
      this.scopes.set(key, scope);
    }
    return scope;
  }

  private nextId(prefix: string): string {
    this.seq += 1;
    return prefix + "_demo" + String(this.seq).padStart(4, "0");
  }

  seed(seed: FakeArtifactSeed) {
    const scope = this.scope(seed.machine);
    const artifactId = seed.artifactId ?? this.nextId("art");
    const stored: StoredArtifact = { record: undefined as unknown as ArtifactRecord, versions: [] };
    seed.texts.forEach((text, index) => {
      const at = seed.createdAtMs + index * 60_000;
      stored.versions.push({ text, record: this.versionRecord(artifactId, index + 1, text, index === 0 ? "create" : "replace", at) });
    });
    const latest = stored.versions[stored.versions.length - 1];
    if (!latest) return;
    stored.record = {
      artifactId, title: seed.title, kind: seed.kind, status: "active",
      ...(seed.projectId ? { projectId: seed.projectId } : {}),
      ...(seed.threadId ? { threadId: seed.threadId } : {}),
      latestVersion: latest.record.version, latestVersionId: latest.record.versionId,
      capabilities: { ai: false, storage: false, offlineSnapshot: false, share: false },
      origin: "local", createdAtMs: seed.createdAtMs, updatedAtMs: latest.record.createdAtMs, versionCount: stored.versions.length, pinnedCount: 0,
    };
    scope.artifacts.set(artifactId, stored);
  }

  private versionRecord(artifactId: string, version: number, text: string, change: string, at: number): ArtifactVersionRecord {
    const bytes = new TextEncoder().encode(text).length;
    return { artifactId, version, versionId: this.nextId("ver"), contentSha256: demoHash(text), rawBytes: bytes, storedBytes: bytes, pinned: false, change, createdAtMs: at };
  }

  subscribe(subId: string, machine: MachineRef | null | undefined) {
    this.scope(machine).subs.add(subId);
  }

  unsubscribe(subId: string): boolean {
    for (const scope of this.scopes.values()) if (scope.subs.delete(subId)) return true;
    return false;
  }

  private publish(scope: Scope, artifact: ArtifactRecord, deleted = false) {
    for (const subId of scope.subs) this.emit({ type: "artifact_updated", subId, artifact, ...(deleted ? { deleted: true } : {}) });
  }

  /** ART-UX (scene "artifacts-fleet"): how another machine answers through the connected host: after delayMs, or with
   * remote_unreachable as goat2-host answers for a machine it cannot reach (ui_panel.rs). */
  private readonly answers = new Map<string, { readonly delayMs: number; readonly unreachable: boolean }>();
  setMachineAnswer(nodeId: string, answer: { readonly delayMs?: number; readonly unreachable?: boolean }) {
    this.answers.set(nodeId, { delayMs: answer.delayMs ?? 0, unreachable: answer.unreachable === true });
  }

  /** One of the six artifact command frames; null when the frame is not one of them. */
  command(frame: { readonly type: string; readonly clientRequestId?: string; readonly machine?: MachineRef } & Record<string, unknown>, shellOrigin: string): FakeArtifactAnswer | Promise<FakeArtifactAnswer> | null {
    const behaviour = frame.machine ? this.answers.get(frame.machine.nodeId) : undefined;
    if (!behaviour || !frame.type.startsWith("artifact_")) return this.commandNow(frame, shellOrigin);
    const label = frame.machine?.name || frame.machine?.nodeId || "";
    return new Promise((resolve) => {
      setTimeout(() => {
        if (behaviour.unreachable) {
          resolve({ ok: false, code: "unavailable", reason: "remote_unreachable", message: label + " is offline or unreachable" });
          return;
        }
        void Promise.resolve(this.commandNow(frame, shellOrigin)).then((answer) => resolve(answer ?? { ok: false, code: "unavailable", reason: "not_available", message: "Not an artifact command." }));
      }, behaviour.delayMs);
    });
  }

  private commandNow(frame: { readonly type: string; readonly clientRequestId?: string; readonly machine?: MachineRef } & Record<string, unknown>, shellOrigin: string): FakeArtifactAnswer | Promise<FakeArtifactAnswer> | null {
    const scope = this.scope(frame.machine);
    const find = (id: unknown) => (typeof id === "string" ? scope.artifacts.get(id) : undefined);
    const missing: FakeArtifactAnswer = { ok: false, code: "not_found", reason: "not_found", message: "No such artifact." };
    switch (frame.type) {
      case "scan_artifact_for_publish": return this.scanForPublish(scope, frame);
      case "publish_artifact_snapshot": return this.publishSnapshot(frame);
      case "list_published_apps": return { ok: true, value: { publishedApps: { configured: this.publishBehaviour.configured, apps: [...this.published.values()].filter((app) => typeof frame.artifactId !== "string" || app.artifactId === frame.artifactId), quota: this.publishQuota() } } };
      case "unpublish_artifact_snapshot": return this.unpublishSnapshot(frame);
      case "update_published_app_visibility": return this.updateVisibility(frame);
      case "open_published_app": {
        const app = typeof frame.snapshotId === "string" ? this.published.get(frame.snapshotId) : undefined;
        if (!app || app.state !== "active") return { ok: false, code: "not_found", reason: "not_found", message: "No active published app." };
        return { ok: true, value: { publishedAppOpen: { url: "https://apps.example.test/o/" + app.snapshotId + "?t=" + demoHash(this.nextId("open")), expiresAtMs: this.now() + 60_000 } } };
      }
      case "list_home_widgets":
        if (!this.widgetsAvailable) return { ok: false, code: "unavailable", reason: "widgets_unavailable", message: "Home screen widgets are not available." };
        return { ok: true, value: { homeWidgets: { specs: [...this.widgetSpecs.values()], snapshots: [...this.widgetSnapshots.values()], available: true } } };
      case "upsert_home_widget_spec": {
        if (!this.widgetsAvailable) return { ok: false, code: "unavailable", reason: "widgets_unavailable", message: "Home screen widgets are not available." };
        const spec = frame.spec as HomeWidgetSpec | undefined;
        if (!spec || !validHomeWidgetSpec(spec)) return { ok: false, code: "invalid_request", reason: "invalid_widget", message: "Invalid home widget specification." };
        const previous = this.widgetSpecs.get(spec.id);
        const stored = { ...spec, builtIn: previous?.builtIn ?? false, updatedAtMs: this.now() };
        this.widgetSpecs.set(stored.id, stored);
        this.publishWidget(this.collectWidget(stored));
        return { ok: true, value: { homeWidgetSpec: stored } };
      }
      case "delete_home_widget_spec": {
        const spec = typeof frame.specId === "string" ? this.widgetSpecs.get(frame.specId) : undefined;
        if (!spec) return { ok: false, code: "not_found", reason: "not_found", message: "No such home widget." };
        if (spec.builtIn) return { ok: false, code: "invalid_request", reason: "built_in_widget", message: "Built-in widgets can be disabled, not deleted." };
        this.widgetSpecs.delete(spec.id); this.widgetSnapshots.delete(spec.id);
        return { ok: true, value: {} };
      }
      case "run_home_widget_now": {
        const spec = typeof frame.specId === "string" ? this.widgetSpecs.get(frame.specId) : undefined;
        if (!spec) return { ok: false, code: "not_found", reason: "not_found", message: "No such home widget." };
        if (!this.widgetsAvailable) return { ok: false, code: "unavailable", reason: "widgets_unavailable", message: "Home screen widgets are not available." };
        const snapshot = this.collectWidget(spec); this.publishWidget(snapshot);
        return { ok: true, value: { homeWidgetSnapshot: snapshot } };
      }
      case "artifact_list": {
        const limit = typeof frame.limit === "number" ? Math.min(Math.max(frame.limit, 1), 100) : 50;
        const all = [...scope.artifacts.values()].map((a) => a.record)
          .filter((a) => (typeof frame.projectId !== "string" || a.projectId === frame.projectId) && (typeof frame.threadId !== "string" || a.threadId === frame.threadId))
          .sort((a, b) => b.createdAtMs - a.createdAtMs);
        const start = typeof frame.cursor === "string" ? Number(frame.cursor) || 0 : 0;
        const page = all.slice(start, start + limit);
        return { ok: true, value: { artifactList: { artifacts: page, ...(start + limit < all.length ? { nextCursor: String(start + limit) } : {}) } } };
      }
      case "artifact_get": {
        const a = find(frame.artifactId);
        if (!a) return missing;
        return { ok: true, value: { artifactDetail: { artifact: a.record, versions: [...a.versions].reverse().map((v) => v.record) } } };
      }
      case "artifact_read_text": {
        const a = find(frame.artifactId);
        if (!a) return missing;
        const v = typeof frame.version === "number" ? a.versions.find((x) => x.record.version === frame.version) : a.versions[a.versions.length - 1];
        if (!v) return { ok: false, code: "not_found", reason: "not_found", message: "No such version." };
        return { ok: true, value: { artifactText: { artifact: a.record, version: v.record, text: v.text } } };
      }
      case "artifact_create":
      case "artifact_promote":
      case "artifact_restore":
      case "artifact_update":
        return this.write(scope, frame);
      case "artifact_rename":
      case "artifact_set_starred": {
        const a = find(frame.artifactId);
        if (!a) return missing;
        if (frame.type === "artifact_rename") {
          const title = typeof frame.title === "string" ? frame.title.trim() : "";
          if (!title || [...title].length > 200 || /\p{Cc}/u.test(title)) return { ok: false, code: "invalid_request", reason: "invalid_title", message: "Invalid title." };
          a.record = { ...a.record, title, updatedAtMs: this.now() };
        } else a.record = { ...a.record, starred: frame.starred === true };
        this.publish(scope, a.record);
        return { ok: true, value: { artifactDetail: { artifact: a.record, versions: [...a.versions].reverse().map((v) => v.record) } } };
      }
      case "artifact_delete": {
        const args = JSON.stringify({ artifactId: frame.artifactId, expectedVersion: frame.expectedVersion });
        const prior = frame.clientRequestId ? scope.deleted.get(frame.clientRequestId) : undefined;
        if (prior) return prior.args === args ? { ok: true, value: { artifactDeleted: { artifact: prior.artifact, replayed: true } } } : { ok: false, code: "conflict", reason: "idempotency_conflict", message: "This request key was used for another delete." };
        const a = find(frame.artifactId);
        if (!a) return missing;
        if (frame.expectedVersion !== a.record.latestVersion) return { ok: false, code: "conflict", reason: "version_conflict", message: "The artifact changed; open its latest version and try again." };
        scope.artifacts.delete(a.record.artifactId);
        if (frame.clientRequestId) scope.deleted.set(frame.clientRequestId, { args, artifact: a.record });
        this.publish(scope, a.record, true);
        return { ok: true, value: { artifactDeleted: { artifact: a.record, replayed: false } } };
      }
      case "artifact_save_to_workspace": {
        const a = find(frame.artifactId);
        if (!a) return missing;
        const path = typeof frame.path === "string" ? frame.path : "";
        if (!path || path.startsWith("/") || path.split(/[\\/]/).some((part) => !part || part === ".." || part === ".git") || typeof frame.threadId !== "string" || !frame.threadId) return { ok: false, code: "invalid_request", reason: "invalid_path", message: "Invalid workspace path." };
        const v = typeof frame.version === "number" ? a.versions.find((x) => x.record.version === frame.version) : a.versions.at(-1);
        if (!v) return { ok: false, code: "not_found", reason: "not_found", message: "No such version." };
        const key = frame.threadId + "\u0000" + path;
        const overwritten = scope.files.has(key);
        if (overwritten && frame.overwrite !== true) return { ok: false, code: "conflict", reason: "file_exists", message: "The file already exists." };
        scope.files.set(key, v.text);
        return { ok: true, value: { artifactSaved: { artifactId: a.record.artifactId, version: v.record.version, path, bytes: new TextEncoder().encode(v.text).length, overwritten } } };
      }
      case "artifact_set_pinned": {
        // The host's retention pin (goat2-host-store artifacts): at most 25 pinned versions per artifact.
        const a = find(frame.artifactId);
        if (!a) return missing;
        const index = a.versions.findIndex((x) => x.record.version === frame.version);
        const target = a.versions[index];
        if (!target) return { ok: false, code: "not_found", reason: "not_found", message: "No such version." };
        const pinned = frame.pinned === true;
        if (pinned && !target.record.pinned && a.versions.filter((x) => x.record.pinned).length >= 25) {
          return { ok: false, code: "conflict", reason: "pinned_version_limit_exceeded", message: "This artifact already has 25 pinned versions." };
        }
        a.versions[index] = { text: target.text, record: { ...target.record, pinned } };
        a.record = { ...a.record, pinnedCount: a.versions.filter((x) => x.record.pinned).length };
        this.publish(scope, a.record);
        return { ok: true, value: { artifactDetail: { artifact: a.record, versions: [...a.versions].reverse().map((v) => v.record) } } };
      }
      case "artifact_render_open": {
        const a = find(frame.artifactId);
        if (!a) return missing;
        if (a.record.kind !== "html") return { ok: false, code: "invalid_request", reason: "unsupported_kind", message: "Only HTML artifacts render in a frame." };
        const v = typeof frame.version === "number" ? a.versions.find((x) => x.record.version === frame.version) : a.versions[a.versions.length - 1];
        if (!v) return { ok: false, code: "not_found", reason: "not_found", message: "No such version." };
        this.renders += 1;
        const frameGeneration = this.renders;
        const record = a.record;
        return fetch(DEMO_ARTIFACT_RENDER_PATH, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ html: v.text, ancestor: shellOrigin }) })
          .then((response) => (response.ok ? response.json() as Promise<{ readonly token?: string }> : Promise.reject(new Error(String(response.status)))))
          .then((body): FakeArtifactAnswer => ({ ok: true, value: { artifactRender: {
            renderUrl: DEMO_ARTIFACT_RENDER_PATH + "/" + String(body.token) + "/index.html", expiresAt: this.now() + 3_600_000,
            artifactId: record.artifactId, version: v.record.version, versionId: v.record.versionId, contentSha256: v.record.contentSha256,
            frameGeneration, capabilities: { storage: false },
          } } }))
          .catch((): FakeArtifactAnswer => ({ ok: false, code: "unavailable", reason: "not_available", message: "The demo render route is not served here." }));
      }
      default:
        return null;
    }
  }

  private publishQuota() {
    const apps = [...this.published.values()].filter((app) => app.state !== "revoked");
    return { apps: apps.length, appsMax: 50, bytes: apps.reduce((sum, app) => sum + app.publishedBytes, 0), bytesMax: 50 * 1024 * 1024, snapshotMax: 2 * 1024 * 1024 };
  }

  private scanForPublish(scope: Scope, frame: Record<string, unknown>): FakeArtifactAnswer {
    if (!this.publishBehaviour.configured) return { ok: false, code: "unavailable", reason: "publish_not_configured", message: "Publishing is not configured." };
    if (this.publishBehaviour.unavailable) return { ok: false, code: "unavailable", reason: "publish_unavailable", message: "Publishing is temporarily unavailable." };
    if (this.publishBehaviour.personOnly) return { ok: false, code: "permission", reason: "person_only", message: "Only the local owner can publish." };
    const stored = typeof frame.artifactId === "string" ? scope.artifacts.get(frame.artifactId) : undefined;
    const version = stored?.versions.find((item) => item.record.version === frame.version);
    if (!stored || !version) return { ok: false, code: "not_found", reason: "not_found", message: "No such artifact version." };
    const visibility = frame.visibility as ArtifactPublishVisibility;
    const ttlMs = typeof frame.ttlMs === "number" ? frame.ttlMs : 0;
    if (!["private_owner_only", "anyone_with_link", "passcode_protected"].includes(visibility) || ttlMs < 86_400_000 || ttlMs > 90 * 86_400_000) return { ok: false, code: "invalid_request", reason: "invalid_request", message: "Invalid visibility or expiry." };
    const findings: PublishFinding[] = [];
    const paths: string[] = [];
    const lines = version.text.split("\n");
    lines.forEach((line, index) => {
      if (/password\s*=|api[_-]?key\s*[=:]|begin [a-z ]*private key/i.test(line)) findings.push({ line: index + 1, kind: "secret", field: "body" });
      for (const match of line.matchAll(/\/(?:Users|home)\/[^\s<>"']+/g)) {
        findings.push({ line: index + 1, kind: "local_path", field: "body" });
        paths.push(match[0].replace(/^\/(?:Users|home)\/[^/]+/, "~"));
      }
    });
    if (/password\s*=|api[_-]?key\s*[=:]/i.test(stored.record.title)) findings.push({ line: 1, kind: "secret", field: "title" });
    const publishedBytes = new TextEncoder().encode(version.text).length;
    const quota = this.publishQuota();
    if (publishedBytes > quota.snapshotMax || quota.apps >= quota.appsMax || quota.bytes + publishedBytes > quota.bytesMax) return { ok: false, code: "conflict", reason: "quota_exceeded", message: "Publishing quota is exhausted." };
    const approvalId = this.nextId("approval");
    const review: ArtifactPublishReviewChallenge = {
      approvalId, ownerSessionId: "local-ui", accountId: "demo", artifactId: stored.record.artifactId, versionId: version.record.versionId,
      sourceSha256: version.record.contentSha256, publishedSha256: demoHash(version.text + ":published"), externalManifestSha256: demoHash(stored.record.title + ":manifest"),
      visibility, expiresAtMs: this.now() + ttlMs, uploadDestination: "https://apps.example.test/v1/snapshots",
      challengeSha256: demoHash(approvalId + version.record.contentSha256 + visibility), findings,
      secretFindingsPresent: findings.some((finding) => finding.kind === "secret"), localPathPreview: [...new Set(paths)], publishedBytes, quota,
    };
    this.challenges.set(approvalId, { review, expiresAtMs: this.now() + 600_000, title: stored.record.title, version: version.record.version });
    return { ok: true, value: { publishReview: review } };
  }

  private publishSnapshot(frame: Record<string, unknown>): FakeArtifactAnswer {
    const requestId = typeof frame.clientRequestId === "string" ? frame.clientRequestId : "";
    const args = demoHash(JSON.stringify({ ...frame, reqId: undefined, clientRequestId: undefined }));
    const prior = requestId ? this.publishRequests.get(requestId) : undefined;
    if (prior) return prior.args === args ? prior.answer : { ok: false, code: "invalid_request", reason: "idempotency_key_reused", message: "This request key was used for different publish arguments." };
    if (!this.publishBehaviour.configured) return { ok: false, code: "unavailable", reason: "publish_not_configured", message: "Publishing is not configured." };
    if (this.publishBehaviour.unavailable) return { ok: false, code: "unavailable", reason: "publish_unavailable", message: "Publishing is temporarily unavailable." };
    if (this.publishBehaviour.personOnly) return { ok: false, code: "permission", reason: "person_only", message: "Only the local owner can publish." };
    const approvalId = typeof frame.approvalId === "string" ? frame.approvalId : "";
    const existing = this.approvals.get(approvalId);
    if (existing) {
      const answer: FakeArtifactAnswer = { ok: true, value: { publishedApp: this.published.get(existing) } };
      if (requestId) this.publishRequests.set(requestId, { args, answer });
      return answer;
    }
    const challenge = this.challenges.get(approvalId);
    if (!challenge || challenge.expiresAtMs < this.now()) return { ok: false, code: "conflict", reason: "challenge_expired", message: "The review expired; scan again." };
    if (frame.challengeSha256 !== challenge.review.challengeSha256) return { ok: false, code: "conflict", reason: "challenge_mismatch", message: "The review does not match." };
    if (challenge.review.secretFindingsPresent && frame.publishRedactedCopy !== true) return { ok: false, code: "conflict", reason: "secret_findings_present", message: "Secret findings require a redacted copy." };
    if (challenge.review.findings.some((finding) => finding.kind === "local_path") && frame.approveLocalPaths !== true) return { ok: false, code: "conflict", reason: "local_path_approval_required", message: "Local paths need explicit approval." };
    const passcode = typeof frame.passcode === "string" ? frame.passcode : null;
    if (challenge.review.visibility === "passcode_protected" && (passcode === null || passcode.length < 8 || passcode.length > 128)) return { ok: false, code: "invalid_request", reason: "invalid_passcode", message: "Passcode must contain 8 to 128 characters." };
    const snapshotId = this.nextId("snap");
    const summary: PublishedAppSummary = {
      snapshotId, artifactId: challenge.review.artifactId, versionId: challenge.review.versionId,
      version: challenge.version, title: challenge.title, visibility: challenge.review.visibility, state: "active",
      url: challenge.review.visibility === "private_owner_only" ? null : "https://apps.example.test/a/" + snapshotId,
      createdAtMs: this.now(), expiresAtMs: challenge.review.expiresAtMs, publishedBytes: challenge.review.publishedBytes,
    };
    this.published.set(snapshotId, summary); this.approvals.set(approvalId, snapshotId); this.challenges.delete(approvalId);
    const answer: FakeArtifactAnswer = { ok: true, value: { publishedApp: summary } };
    if (requestId) this.publishRequests.set(requestId, { args, answer });
    this.emit({ type: "published_apps_changed" });
    return answer;
  }

  private unpublishSnapshot(frame: Record<string, unknown>): FakeArtifactAnswer {
    const app = typeof frame.snapshotId === "string" ? this.published.get(frame.snapshotId) : undefined;
    if (!app) return { ok: false, code: "not_found", reason: "not_found", message: "No such published app." };
    const revoked = { ...app, state: "revoked" as const, url: null };
    this.published.set(app.snapshotId, revoked); this.emit({ type: "published_apps_changed" });
    return { ok: true, value: { publishedApp: revoked } };
  }

  private updateVisibility(frame: Record<string, unknown>): FakeArtifactAnswer {
    const app = typeof frame.snapshotId === "string" ? this.published.get(frame.snapshotId) : undefined;
    if (!app || app.state !== "active") return { ok: false, code: "not_found", reason: "not_found", message: "No active published app." };
    const visibility = frame.visibility as ArtifactPublishVisibility;
    const passcode = typeof frame.passcode === "string" ? frame.passcode : null;
    if (visibility === "passcode_protected" && (passcode === null || passcode.length < 8 || passcode.length > 128)) return { ok: false, code: "invalid_request", reason: "invalid_passcode", message: "Passcode must contain 8 to 128 characters." };
    const updated = { ...app, visibility, url: visibility === "private_owner_only" ? null : app.url ?? "https://apps.example.test/a/" + app.snapshotId };
    this.published.set(app.snapshotId, updated); this.emit({ type: "published_apps_changed" });
    return { ok: true, value: { publishedApp: updated } };
  }

  private write(scope: Scope, frame: { readonly type: string; readonly clientRequestId?: string } & Record<string, unknown>): FakeArtifactAnswer {
    const key = frame.clientRequestId ?? "";
    const args = JSON.stringify({ ...frame, reqId: undefined, clientRequestId: undefined });
    const prior = key ? scope.ledger.get(key) : undefined;
    if (prior) {
      if (prior.args !== args) return { ok: false, code: "conflict", reason: "idempotency_conflict", message: "This request key was used for another write." };
      const a = scope.artifacts.get(prior.artifactId);
      const v = a?.versions.find((x) => x.record.version === prior.version);
      if (a && v) return { ok: true, value: { artifactWrite: { artifact: a.record, version: v.record, replayed: true } } };
    }
    const at = this.now();
    let stored: StoredArtifact;
    let version: { readonly record: ArtifactVersionRecord; readonly text: string };
    if (frame.type === "artifact_restore" || frame.type === "artifact_update") {
      const a = typeof frame.artifactId === "string" ? scope.artifacts.get(frame.artifactId) : undefined;
      if (!a) return { ok: false, code: "not_found", reason: "not_found", message: "No such artifact." };
      if (frame.expectedVersion !== a.record.latestVersion) return { ok: false, code: "conflict", reason: "version_conflict", message: "The artifact changed; open its latest version and try again." };
      const from = a.versions.find((x) => x.record.version === frame.version);
      stored = a;
      let text: string;
      if (frame.type === "artifact_restore") {
        if (!from) return { ok: false, code: "not_found", reason: "not_found", message: "No such version." };
        text = from.text;
      } else text = String(frame.text ?? "");
      version = { text, record: this.versionRecord(a.record.artifactId, a.record.latestVersion + 1, text, frame.type === "artifact_restore" ? "restore" : "replace", at) };
      a.versions.push(version);
    } else {
      const text = frame.type === "artifact_promote" ? "<!doctype html><html><body><p>" + String(frame.path ?? "") + "</p></body></html>" : String(frame.text ?? "");
      const artifactId = this.nextId("art");
      version = { text, record: this.versionRecord(artifactId, 1, text, "create", at) };
      stored = { record: undefined as unknown as ArtifactRecord, versions: [version] };
      const title = typeof frame.title === "string" && frame.title.trim() ? frame.title.trim() : "Untitled";
      stored.record = {
        artifactId, title, kind: typeof frame.kind === "string" ? frame.kind : "html", status: "active",
        ...(typeof frame.projectId === "string" ? { projectId: frame.projectId } : {}),
        ...(typeof frame.threadId === "string" ? { threadId: frame.threadId } : {}),
        latestVersion: 1, latestVersionId: version.record.versionId,
        capabilities: { ai: false, storage: false, offlineSnapshot: false, share: false },
        origin: frame.type === "artifact_promote" ? "imported" : "local", createdAtMs: at, updatedAtMs: at,
      };
      scope.artifacts.set(artifactId, stored);
    }
    stored.record = { ...stored.record, latestVersion: version.record.version, latestVersionId: version.record.versionId, updatedAtMs: at, versionCount: stored.versions.length, pinnedCount: stored.versions.filter((v) => v.record.pinned).length };
    if (key) scope.ledger.set(key, { args, artifactId: stored.record.artifactId, version: version.record.version });
    this.publish(scope, stored.record);
    return { ok: true, value: { artifactWrite: { artifact: stored.record, version: version.record, replayed: false } } };
  }
}

/** Scene "artifacts": a few artifacts on this machine (two with several versions) and one on Mac Studio. */
export function seedDemoArtifacts(store: FakeArtifacts, nowMs: number) {
  const hour = 3_600_000;
  const page = (title: string, body: string) => "<!doctype html><html><head><meta charset=utf-8><title>" + title + "</title><style>body{font:14px system-ui,sans-serif;margin:24px;color:#111}h1{font-size:18px}li{margin:4px 0}</style></head><body>" + body + "</body></html>";
  store.seed({
    machine: null, artifactId: DEMO_ARTIFACT_IDS.flicker, title: "Sidebar flicker report", kind: "html", projectId: "api-server", threadId: "t-billing", createdAtMs: nowMs - 6 * hour,
    texts: [
      page("Sidebar flicker report", "<h1 id=t>Sidebar flicker report</h1><p>Rows remount on every switch.</p>"),
      page("Sidebar flicker report", "<h1 id=t>Sidebar flicker report</h1><p>Rows keep their keys.</p><ul><li>Keyed by thread id</li></ul>"),
      page("Sidebar flicker report", "<h1 id=t>Sidebar flicker report v3</h1><p>Rows keep their keys.</p><ul><li>Keyed by thread id</li><li>Memoized row renderer</li></ul>"),
    ],
  });
  store.seed({
    machine: null, title: "Release checklist", kind: "markdown", projectId: "api-server", createdAtMs: nowMs - 26 * hour,
    texts: ["# Release checklist\n\n- [ ] Tag\n- [ ] Notes\n", "# Release checklist\n\n- [x] Tag\n- [ ] Notes\n- [ ] Announce\n"],
  });
  store.seed({
    machine: null, title: "Deploy flow", kind: "mermaid", projectId: "web-dashboard", createdAtMs: nowMs - 3 * hour,
    texts: ["flowchart LR\n  A[Build] --> B[Test] --> C[Deploy]\n"],
  });
  store.seed({
    machine: { nodeId: "studio-node", name: "Mac Studio" }, artifactId: DEMO_ARTIFACT_IDS.studio, title: "Fleet load dashboard", kind: "html", projectId: "goat", createdAtMs: nowMs - 2 * hour,
    texts: [page("Fleet load dashboard", "<h1 id=t>Fleet load dashboard</h1><p>Served by Mac Studio.</p>")],
  });
}

/** Scene "bot-file-links" (e2e/bot-panel-links.spec.ts): the study guide the Reviewer bot saved as an artifact. */
export function seedDemoBotArtifact(store: FakeArtifacts, nowMs: number, machine: { readonly nodeId: string; readonly name: string } | null = null) {
  store.seed({
    machine, artifactId: DEMO_ARTIFACT_IDS.studyGuide, title: "GEHI084 study guide", kind: "markdown", projectId: "opencodex", threadId: "t-reviewer", createdAtMs: nowMs - 600_000,
    texts: ["# GEHI084 study guide\n\n- Weeks 1-7: summarized\n- Weeks 8-14: examples to add\n"],
  });
}

/** Scene "artifacts-fleet" (ART-UX flicker check, e2e/artifacts.spec.ts): eight machines that answer at different times,
 * four with artifacts, one never reachable. */
/** Scene "artifacts-gallery" (artifact viewer polish, e2e/artifacts-viewer-polish.spec.ts): the "artifacts" seed plus one
 * artifact of every remaining kind, each with a second version so the compare view has something to show. */
export function seedDemoArtifactGallery(store: FakeArtifacts, nowMs: number) {
  seedDemoArtifacts(store, nowMs);
  const minute = 60_000;
  store.seed({
    machine: null, title: "Latency review", kind: "markdown", projectId: "api-server", threadId: "t-billing", createdAtMs: nowMs - 40 * minute,
    texts: [
      "# Latency review\n\nThe p95 of the sidebar switch went from 180 ms to 64 ms.\n\n## Findings\n\n- Rows remounted on every switch\n- The list measured twice per frame\n",
      [
        "# Latency review",
        "",
        "The p95 of a sidebar switch went from **180 ms to 64 ms** after rows kept their keys and the list stopped measuring twice per frame.",
        "",
        "> Keep the row renderer memoized: a new closure per render undoes most of the gain.",
        "",
        "## Findings",
        "",
        "| Stage | Before | After |",
        "|---|---:|---:|",
        "| Parse | 22 ms | 21 ms |",
        "| Layout | 96 ms | 28 ms |",
        "| Paint | 62 ms | 15 ms |",
        "",
        "1. Rows remounted on every switch.",
        "2. The list measured twice per frame.",
        "3. The scrollbar forced a third layout.",
        "",
        "## Next",
        "",
        "- [x] Key rows by thread id",
        "- [ ] Drop the second measure pass",
        "",
        "```ts",
        "const key = threadKey(card.id, card.machine);",
        "```",
        "",
      ].join("\n"),
    ],
  });
  const svg = (accent: string, label: string) => [
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 480 200" width="480" height="200">',
    '<rect x="16" y="70" width="120" height="60" rx="10" fill="none" stroke="#6b7280" stroke-width="2"/>',
    '<text x="76" y="105" text-anchor="middle" font-family="system-ui" font-size="15" fill="#374151">Client</text>',
    '<rect x="180" y="70" width="120" height="60" rx="10" fill="none" stroke="' + accent + '" stroke-width="2"/>',
    '<text x="240" y="105" text-anchor="middle" font-family="system-ui" font-size="15" fill="#374151">' + label + "</text>",
    '<rect x="344" y="70" width="120" height="60" rx="10" fill="none" stroke="#6b7280" stroke-width="2"/>',
    '<text x="404" y="105" text-anchor="middle" font-family="system-ui" font-size="15" fill="#374151">Store</text>',
    '<path d="M136 100 H180 M300 100 H344" stroke="#9ca3af" stroke-width="2"/>',
    "</svg>",
  ].join("\n");
  store.seed({
    machine: null, title: "Request path", kind: "svg", projectId: "api-server", createdAtMs: nowMs - 30 * minute,
    texts: [svg("#6b7280", "Host"), svg("#2563eb", "Host + cache")],
  });
  store.seed({
    machine: null, title: "Weekly throughput", kind: "chart_json", projectId: "goat", createdAtMs: nowMs - 20 * minute,
    texts: [
      JSON.stringify({ type: "bar", title: "Turns per day", labels: ["Mon", "Tue", "Wed", "Thu", "Fri"], values: [42, 51, 47, 63, 58], unit: "turns" }),
      JSON.stringify({ type: "line", title: "Turns per day", labels: ["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"], values: [42, 51, 47, 63, 58, 22, 19], unit: "turns" }),
    ],
  });
  store.seed({
    machine: null, title: "rateLimiter.ts", kind: "code", projectId: "api-server", createdAtMs: nowMs - 10 * minute,
    texts: [
      "export function allow(bucket: Bucket, now: number): boolean {\n  refill(bucket, now);\n  if (bucket.tokens < 1) return false;\n  bucket.tokens -= 1;\n  return true;\n}\n",
      "/** Token bucket: one token per request, refilled at rate per second up to capacity. */\nexport function allow(bucket: Bucket, now: number, cost = 1): boolean {\n  refill(bucket, now);\n  if (bucket.tokens < cost) return false;\n  bucket.tokens -= cost;\n  return true;\n}\n\nfunction refill(bucket: Bucket, now: number): void {\n  const elapsed = (now - bucket.at) / 1000;\n  bucket.tokens = Math.min(bucket.capacity, bucket.tokens + elapsed * bucket.rate);\n  bucket.at = now;\n}\n",
    ],
  });
}

export const DEMO_ARTIFACT_FLEET = [
  { nodeId: "fleet-a", name: "Atlas", delayMs: 150, artifacts: 2 },
  { nodeId: "fleet-b", name: "Birch", delayMs: 1300, artifacts: 1 },
  { nodeId: "fleet-c", name: "Cedar", delayMs: 600, artifacts: 0 },
  { nodeId: "fleet-d", name: "Dune", delayMs: 900, artifacts: 3 },
  { nodeId: "fleet-e", name: "Elm", delayMs: 400, artifacts: 0 },
  { nodeId: "fleet-f", name: "Fjord", delayMs: 1700, artifacts: 1 },
  { nodeId: "fleet-g", name: "Grove", delayMs: 1100, artifacts: 0, unreachable: true },
] as const;

export function seedDemoArtifactFleet(store: FakeArtifacts, nowMs: number) {
  seedDemoArtifacts(store, nowMs);
  for (const machine of DEMO_ARTIFACT_FLEET) {
    store.setMachineAnswer(machine.nodeId, { delayMs: machine.delayMs, unreachable: "unreachable" in machine && machine.unreachable });
    for (let i = 0; i < machine.artifacts; i += 1) {
      store.seed({
        machine: { nodeId: machine.nodeId, name: machine.name }, title: machine.name + " report " + String(i + 1), kind: "markdown",
        projectId: "goat", createdAtMs: nowMs - (i + 1) * 3_600_000, texts: ["# " + machine.name + " report " + String(i + 1) + "\n"],
      });
    }
  }
}
