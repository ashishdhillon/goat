import type {
  HomeWidgetItemStatus,
  HomeWidgetSnapshot,
  HomeWidgetTemplate,
  HomeWidgetsResult,
} from "@goat2/contracts-rs";

import { botWidgetUrl } from "./botWidgetUrl";
import type { WidgetTheme } from "./widgetTheme";

export const BOT_DASHBOARD_EMPTY_MESSAGE = "Open GOAT to load your dashboard";
export type BotDashboardLockScreenPreview = "full" | "safe_generic";

export interface BotDashboardItemProps {
  readonly label: string;
  readonly value: string;
  readonly status: HomeWidgetItemStatus | null;
  readonly progressPermille: number | null;
  readonly sensitive: boolean;
}

export interface BotDashboardEntryProps {
  readonly key: string;
  readonly environmentId: string;
  readonly specId: string;
  readonly title: string;
  readonly template: HomeWidgetTemplate;
  readonly items: ReadonlyArray<BotDashboardItemProps>;
  readonly url: string;
  readonly collectedAtMs: number;
  readonly staleAtMs: number;
  readonly stale: boolean;
  readonly error: string | null;
}

export interface BotDashboardSnapshot {
  readonly theme?: WidgetTheme;
  readonly checkedAt: number;
  readonly emptyMessage: string;
  /** System family props, stripped unless the person explicitly chose full lock-screen previews. */
  readonly widgets: ReadonlyArray<BotDashboardEntryProps>;
  /** Accessory rectangular props are always stripped before this object reaches native storage. */
  readonly accessoryWidgets: ReadonlyArray<BotDashboardEntryProps>;
}

export interface BotDashboardSnapshotSource {
  readonly environmentId: string;
  readonly result: HomeWidgetsResult;
}

export function normalizeBotDashboardLockScreenPreview(
  value: unknown,
): BotDashboardLockScreenPreview {
  return value === "full" ? "full" : "safe_generic";
}

export function emptyBotDashboardSnapshot(theme?: WidgetTheme): BotDashboardSnapshot {
  return {
    ...(theme === undefined ? {} : { theme }),
    checkedAt: 0,
    emptyMessage: BOT_DASHBOARD_EMPTY_MESSAGE,
    widgets: [],
    accessoryWidgets: [],
  };
}

function routeUrl(route: string): string {
  return route === "" ? "" : botWidgetUrl(`goat2://${route}`);
}

function projectSnapshot(
  source: BotDashboardSnapshotSource,
  snapshot: HomeWidgetSnapshot,
  nowMs: number,
  stripped: boolean,
  sensitiveSource: boolean,
): BotDashboardEntryProps {
  const staleAtMs = snapshot.collectedAtMs + Math.max(0, snapshot.staleAfterMs);
  return {
    key: `${source.environmentId}:${snapshot.specId}`,
    environmentId: source.environmentId,
    specId: snapshot.specId,
    title: stripped ? "GOAT" : snapshot.title,
    template: snapshot.template,
    items: snapshot.items.map((item) =>
      (item.sensitive || sensitiveSource) && stripped
        ? {
            label: "Status",
            value: "Hidden",
            status: item.status,
            progressPermille: null,
            sensitive: true,
          }
        : {
            label: item.label,
            value: item.value,
            status: item.status,
            progressPermille:
              item.progressPermille === null
                ? null
                : Math.min(1_000, Math.max(0, Math.floor(item.progressPermille))),
            sensitive: item.sensitive,
          },
    ),
    url: stripped ? "" : routeUrl(snapshot.deepLinkRoute),
    collectedAtMs: snapshot.collectedAtMs,
    staleAtMs,
    stale: staleAtMs <= nowMs,
    error: stripped ? null : snapshot.error,
  };
}

export function buildBotDashboardSnapshot(input: {
  readonly sources: ReadonlyArray<BotDashboardSnapshotSource>;
  readonly nowMs: number;
  readonly lockScreenPreview?: unknown;
  readonly theme?: WidgetTheme;
}): BotDashboardSnapshot {
  const preview = normalizeBotDashboardLockScreenPreview(input.lockScreenPreview);
  const widgets: BotDashboardEntryProps[] = [];
  const accessoryWidgets: BotDashboardEntryProps[] = [];
  for (const source of input.sources) {
    if (!source.result.available) continue;
    const enabled = new Map(
      source.result.specs.filter((spec) => spec.enabled).map((spec) => [spec.id, spec]),
    );
    for (const snapshot of source.result.snapshots) {
      const spec = enabled.get(snapshot.specId);
      if (!spec) continue;
      const sensitiveSource = spec.dataSource.type === "routine_last_output" || spec.dataSource.type === "local_check_script";
      widgets.push(projectSnapshot(source, snapshot, input.nowMs, preview === "safe_generic", sensitiveSource));
      accessoryWidgets.push(projectSnapshot(source, snapshot, input.nowMs, true, sensitiveSource));
    }
  }
  if (widgets.length === 0) return emptyBotDashboardSnapshot(input.theme);
  return {
    ...(input.theme === undefined ? {} : { theme: input.theme }),
    checkedAt: Math.max(...widgets.map((widget) => widget.collectedAtMs)),
    emptyMessage: BOT_DASHBOARD_EMPTY_MESSAGE,
    widgets,
    accessoryWidgets,
  };
}

function atDate(snapshot: BotDashboardSnapshot, dateMs: number): BotDashboardSnapshot {
  const mark = (widget: BotDashboardEntryProps) => ({
    ...widget,
    stale: widget.staleAtMs <= dateMs,
  });
  return {
    ...snapshot,
    widgets: snapshot.widgets.map(mark),
    accessoryWidgets: snapshot.accessoryWidgets.map(mark),
  };
}

export function botDashboardStaleDeadlines(snapshot: BotDashboardSnapshot): number[] {
  return [
    ...new Set(
      [...snapshot.widgets, ...snapshot.accessoryWidgets]
        .map((widget) => widget.staleAtMs)
        .filter((deadline) => Number.isFinite(deadline) && deadline > 0),
    ),
  ].sort((left, right) => left - right);
}

export function botDashboardTimeline(snapshot: BotDashboardSnapshot, nowMs: number) {
  const deadlines = botDashboardStaleDeadlines(snapshot).filter((deadline) => deadline > nowMs);
  return [nowMs, ...deadlines].map((dateMs) => ({
    date: new Date(dateMs),
    props: atDate(snapshot, dateMs),
  }));
}
