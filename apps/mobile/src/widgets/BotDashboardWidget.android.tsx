import {
  Button,
  Column,
  getMaterialColors,
  LinearProgressIndicator,
  Row,
  Text,
} from "@expo/ui/jetpack-compose";
import {
  fillMaxSize,
  fillMaxWidth,
  height,
  padding,
  paddingAll,
} from "@expo/ui/jetpack-compose/modifiers";
import { createWidget, type WidgetEnvironment } from "expo-widgets";

import {
  BOT_DASHBOARD_EMPTY_MESSAGE,
  type BotDashboardEntryProps,
  type BotDashboardItemProps,
  type BotDashboardSnapshot,
} from "./botDashboardSnapshot";

export function BotDashboardWidget(
  props: Partial<BotDashboardSnapshot>,
  environment: WidgetEnvironment,
) {
  "widget";
  // The widget runtime evaluates this function without the app's module scope.
  const now = Date.now();
  const mode = props.theme?.mode;
  const appearance =
    mode === "light" || mode === "dark"
      ? mode
      : environment.colorScheme === "dark"
        ? "dark"
        : "light";
  const palette = props.theme?.[appearance];
  const colors = palette
    ? {
        surface: palette.background,
        onSurface: palette.foreground,
        onSurfaceVariant: palette.secondary,
        surfaceVariant: palette.track,
        primary: palette.accent,
        error: palette.danger,
      }
    : getMaterialColors({ scheme: appearance });
  const widgets = props.widgets ?? [];
  const openGoat = { widgetURL: widgets.find((widget) => widget.url !== "")?.url ?? "" };
  const contentHeight = Math.max(48, (environment.height ?? 140) - 32);
  const rowHeight = 24;
  const capacity = Math.max(1, Math.floor(contentHeight / rowHeight));
  let remainingRows = capacity;

  const item = (entry: BotDashboardEntryProps, value: BotDashboardItemProps) => {
    const stale = entry.stale || entry.staleAtMs <= now;
    return (
      <Column key={`${entry.key}:${value.label}`} modifiers={[fillMaxWidth()]}>
        <Row modifiers={[fillMaxWidth()]}>
          <Text color={colors.onSurfaceVariant} maxLines={1} style={{ fontSize: 12 }}>
            {value.label}
          </Text>
          <Text
            color={value.status === "error" ? colors.error : colors.onSurface}
            maxLines={1}
            style={{ fontSize: 12, fontWeight: "600" }}
          >
            {stale ? "Stale" : value.value}
          </Text>
        </Row>
        {entry.template === "progress_card" && value.progressPermille !== null ? (
          <LinearProgressIndicator
            progress={Math.min(1, Math.max(0, value.progressPermille / 1_000))}
            color={value.status === "error" ? colors.error : colors.primary}
            trackColor={colors.surfaceVariant}
            modifiers={[fillMaxWidth(), height(4), padding(0, 2, 0, 0)]}
          />
        ) : null}
      </Column>
    );
  };

  const card = (entry: BotDashboardEntryProps) => {
    const items = entry.items.slice(0, Math.max(0, remainingRows - 1));
    remainingRows -= Math.min(remainingRows, items.length + 1);
    return (
      <Column key={entry.key} modifiers={[fillMaxWidth()]}>
        <Text
          color={colors.onSurface}
          maxLines={1}
          style={{ fontSize: 13, fontWeight: "600" }}
        >
          {entry.title}
        </Text>
        {entry.template === "metric_grid" ? (
          <Row modifiers={[fillMaxWidth()]}>{items.map((value) => item(entry, value))}</Row>
        ) : (
          items.map((value) => item(entry, value))
        )}
      </Column>
    );
  };

  return (
    <Button {...openGoat} colors={{ containerColor: colors.surface }} modifiers={[fillMaxSize()]}>
      <Column modifiers={[fillMaxSize(), paddingAll(16)]}>
        {widgets.length === 0 ? (
          <Text color={colors.onSurfaceVariant} maxLines={2} style={{ fontSize: 13 }}>
            {props.emptyMessage ?? BOT_DASHBOARD_EMPTY_MESSAGE}
          </Text>
        ) : (
          widgets.slice(0, capacity).map(card)
        )}
      </Column>
    </Button>
  );
}

export default createWidget("BotDashboard", BotDashboardWidget);
