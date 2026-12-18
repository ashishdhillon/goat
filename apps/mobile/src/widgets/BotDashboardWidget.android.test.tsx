import { describe, expect, it, vi } from "vite-plus/test";

vi.mock("@expo/ui/jetpack-compose", () => ({
  Button: "Button",
  Column: "Column",
  LinearProgressIndicator: "LinearProgressIndicator",
  Row: "Row",
  Text: "Text",
  getMaterialColors: () => ({
    surface: "surface",
    onSurface: "foreground",
    onSurfaceVariant: "secondary",
    surfaceVariant: "track",
    primary: "accent",
    error: "danger",
  }),
}));
vi.mock("@expo/ui/jetpack-compose/modifiers", () => {
  const modifier = (...args: Array<unknown>) => args;
  return {
    fillMaxSize: modifier,
    fillMaxWidth: modifier,
    height: modifier,
    padding: modifier,
    paddingAll: modifier,
    width: modifier,
  };
});
vi.mock("expo-widgets", () => ({ createWidget: (_name: string, layout: unknown) => layout }));

import { BotDashboardWidget } from "./BotDashboardWidget.android";
import { emptyBotDashboardSnapshot } from "./botDashboardSnapshot";

type Element = {
  readonly type: unknown;
  readonly props: Record<string, unknown> & { children?: unknown };
};
const render = BotDashboardWidget as unknown as (
  props: Record<string, unknown>,
  environment: Record<string, unknown>,
) => Element;

function findAll(node: unknown, type: unknown): Element[] {
  if (Array.isArray(node)) return node.flatMap((child) => findAll(child, type));
  if (typeof node !== "object" || node === null) return [];
  const element = node as Element;
  return [
    ...(element.type === type ? [element] : []),
    ...findAll(element.props.children, type),
  ];
}

describe("BotDashboard Android layout", () => {
  it("shows the empty state before the first publish", () => {
    const card = render({}, { colorScheme: "light", width: 250, height: 140 });
    expect(JSON.stringify(card)).toContain("Open GOAT to load your dashboard");
    expect(card.props.widgetURL).toBe("");
  });

  it("renders ProgressCard values as bounded permille progress", () => {
    const snapshot = {
      ...emptyBotDashboardSnapshot(),
      widgets: [
        {
          key: "env:progress",
          environmentId: "env",
          specId: "progress",
          title: "Progress",
          template: "progress_card" as const,
          items: [
            { label: "Work", value: "42%", status: "ok" as const, progressPermille: 420, sensitive: false },
          ],
          url: "goat2://threads/work",
          collectedAtMs: 1,
          staleAtMs: 100_000,
          stale: false,
          error: null,
        },
      ],
    };
    const card = render(snapshot, { colorScheme: "light", width: 250, height: 140 });
    const progress = findAll(card, "LinearProgressIndicator");
    expect(progress).toHaveLength(1);
    expect(progress[0]?.props.progress).toBe(0.42);
    expect(card.props.widgetURL).toBe("goat2://threads/work");
  });
});
