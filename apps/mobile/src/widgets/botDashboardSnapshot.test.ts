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
