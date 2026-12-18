import type { HomeWidgetsResult } from "@goat2/contracts-rs";
import { describe, expect, it } from "vite-plus/test";

import {
  botDashboardTimeline,
  buildBotDashboardSnapshot,
  emptyBotDashboardSnapshot,
} from "./botDashboardSnapshot";

const NOW = 10_000;

export const dashboardResult = (): HomeWidgetsResult => ({
  available: true,
  specs: [
    {
      id: "host-overview",
      title: "Machine overview",
      template: "metric_grid",
      dataSource: { type: "host_metrics" },
      deepLinkRoute: "",
      hostCollectIntervalSecs: 900,
      updatedAtMs: 1,
      staleAfterMs: 5_000,
      builtIn: true,
      enabled: true,
    },
    {
      id: "bot-scout",
      title: "Scout's private routine",
      template: "status_list",
      dataSource: { type: "routine_last_output", botId: "scout", taskIds: ["task-1"] },
      deepLinkRoute: "bots/scout",
      hostCollectIntervalSecs: 900,
      updatedAtMs: 1,
      staleAfterMs: 5_000,
      builtIn: true,
      enabled: true,
    },
  ],
  snapshots: [
    {
      specId: "host-overview",
      title: "Machine overview",
      template: "metric_grid",
      items: [
        { label: "Running", value: "2", status: "ok", progressPermille: 500, sensitive: false },
      ],
      deepLinkRoute: "",
      collectedAtMs: NOW - 1_000,
      staleAfterMs: 5_000,
      error: null,
    },
    {
      specId: "bot-scout",
      title: "Scout's private routine",
      template: "status_list",
      items: [
        {
          label: "Secret thread output",
          value: "Private launch plan",
          status: "warn",
          progressPermille: null,
          sensitive: true,
        },
      ],
      deepLinkRoute: "bots/scout",
      collectedAtMs: NOW - 1_000,
      staleAfterMs: 5_000,
      error: "Scout failed in Secret thread",
    },
  ],
});

const input = (lockScreenPreview?: unknown) => ({
  sources: [{ environmentId: "env-a", result: dashboardResult() }],
  nowMs: NOW,
  lockScreenPreview,
});

describe("bot dashboard snapshots", () => {
  it("defaults to safe generic values before any props can be persisted", () => {
    const snapshot = buildBotDashboardSnapshot(input());
    for (const projection of [snapshot.widgets, snapshot.accessoryWidgets]) {
      expect(projection[1]).toMatchObject({
        title: "GOAT",
        url: "",
        error: null,
        items: [{ label: "Status", value: "Hidden", sensitive: true }],
      });
      expect(JSON.stringify(projection)).not.toContain("Scout");
      expect(JSON.stringify(projection)).not.toContain("Private launch plan");
      expect(JSON.stringify(projection)).not.toContain("Secret thread");
    }
    expect(snapshot.widgets[0]).toMatchObject({ title: "GOAT", stale: false });
  });

  it("allows full system values only for an explicit full preference and always strips accessory values", () => {
    const snapshot = buildBotDashboardSnapshot(input("full"));
    expect(snapshot.widgets[1]).toMatchObject({
      title: "Scout's private routine",
      url: "goat2://bots/scout",
      items: [{ value: "Private launch plan" }],
    });
    expect(snapshot.accessoryWidgets[1]).toMatchObject({
      title: "GOAT",
      url: "",
      error: null,
      items: [{ label: "Status", value: "Hidden" }],
    });
  });

  it("hides routine and local script collector output even when item flags are not sensitive", () => {
    const result = dashboardResult();
    result.snapshots[1]!.title = "Nightly customer audit";
    result.snapshots[1]!.items = [{
      label: "Routine stdout",
      value: "Customer C-1042: launch approved by Maya at maya@example.test",
      status: "ok",
      progressPermille: 750,
      sensitive: false,
    }];
    result.specs.push({
      id: "local-check",
      title: "Finance check private title",
      template: "status_list",
      dataSource: { type: "local_check_script", scriptPath: "~/checks/finance.sh" },
      deepLinkRoute: "",
      hostCollectIntervalSecs: 900,
      updatedAtMs: 1,
      staleAfterMs: 5_000,
      builtIn: false,
      enabled: true,
    });
    result.snapshots.push({
      specId: "local-check",
      title: "Finance check private title",
      template: "status_list",
      items: [{ label: "Check output", value: "Invoice INV-8841 is overdue", status: "warn", progressPermille: null, sensitive: false }],
      deepLinkRoute: "",
      collectedAtMs: NOW - 1_000,
      staleAfterMs: 5_000,
      error: null,
    });
    const safe = buildBotDashboardSnapshot({ ...input(), sources: [{ environmentId: "env-a", result }] });
    const accessory = buildBotDashboardSnapshot({ ...input("full"), sources: [{ environmentId: "env-a", result }] });
    for (const projection of [safe.widgets.slice(1), accessory.accessoryWidgets.slice(1)]) {
      for (const widget of projection) {
        expect(widget).toMatchObject({
          title: "GOAT",
          items: [{ label: "Status", value: "Hidden", progressPermille: null, sensitive: true }],
        });
        expect(JSON.stringify(widget)).not.toContain("Customer C-1042");
        expect(JSON.stringify(widget)).not.toContain("Invoice INV-8841");
        expect(JSON.stringify(widget)).not.toContain("private title");
        expect(JSON.stringify(widget)).not.toContain("Nightly customer audit");
      }
    }
  });

  it("fails closed for unknown preference values and invalid deep links", () => {
    const result = dashboardResult();
    result.snapshots[1]!.deepLinkRoute = "javascript:alert(1)";
    const snapshot = buildBotDashboardSnapshot({
      ...input("unexpected"),
      sources: [{ environmentId: "env-a", result }],
    });
    expect(snapshot.widgets[1]?.url).toBe("");
    expect(snapshot.widgets[1]?.title).toBe("GOAT");
  });

  it("marks stale entries at collectedAtMs + staleAfterMs and advances timeline props", () => {
    const snapshot = buildBotDashboardSnapshot({ ...input("full"), nowMs: NOW + 4_000 });
    expect(snapshot.widgets[0]?.stale).toBe(true);
    expect(snapshot.widgets[0]?.staleAtMs).toBe(NOW + 4_000);
    const timeline = botDashboardTimeline(snapshot, NOW + 4_000);
    expect(timeline.map((entry) => entry.date.getTime())).toEqual([NOW + 4_000]);

    const fresh = buildBotDashboardSnapshot(input("full"));
    const future = botDashboardTimeline(fresh, NOW);
    expect(future.map((entry) => entry.date.getTime())).toEqual([NOW, NOW + 4_000]);
    expect(future[1]?.props.widgets.every((widget) => widget.stale)).toBe(true);
    expect(future[1]?.props.accessoryWidgets.every((widget) => widget.stale)).toBe(true);
  });

  it("uses the empty state for unavailable hosts and resets timelines", () => {
    const snapshot = buildBotDashboardSnapshot({
      ...input(),
      sources: [{ environmentId: "env-a", result: { available: false, specs: [], snapshots: [] } }],
    });
    expect(snapshot.widgets).toEqual([]);
    expect(snapshot.accessoryWidgets).toEqual([]);
    expect(snapshot.emptyMessage).toBe("Open GOAT to load your dashboard");
    expect(emptyBotDashboardSnapshot()).toEqual(snapshot);
    expect(botDashboardTimeline(snapshot, NOW)).toHaveLength(1);
  });
});
