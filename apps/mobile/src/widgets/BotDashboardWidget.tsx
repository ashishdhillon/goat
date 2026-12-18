import { HStack, ProgressView, Spacer, Text, VStack } from "@expo/ui/swift-ui";
import {
  containerBackground,
  environment,
  font,
  foregroundStyle,
  frame,
  layoutPriority,
  lineLimit,
  progressViewStyle,
  tint,
  widgetURL,
} from "@expo/ui/swift-ui/modifiers";
import { createWidget, type WidgetEnvironment } from "expo-widgets";

import {
  BOT_DASHBOARD_EMPTY_MESSAGE,
  type BotDashboardEntryProps,
  type BotDashboardItemProps,
  type BotDashboardSnapshot,
} from "./botDashboardSnapshot";

function BotDashboardWidget(
  props: Partial<BotDashboardSnapshot>,
  widgetEnvironment: WidgetEnvironment & { showsContainerBackground?: boolean },
) {
  "widget";
  // The extension evaluates this function without the app's module scope.
  const family = widgetEnvironment.widgetFamily;
  const accessory = family === "accessoryRectangular";
  const now = Math.max(widgetEnvironment.date?.getTime() ?? 0, Date.now());
  const monochrome =
    widgetEnvironment.widgetRenderingMode !== "fullColor" || widgetEnvironment.isLuminanceReduced;
  const mode = props.theme?.mode;
  const appearance =
    mode === "light" || mode === "dark"
      ? mode
      : widgetEnvironment.colorScheme === "dark"
        ? "dark"
        : "light";
  const palette =
    !accessory && !monochrome && widgetEnvironment.showsContainerBackground !== false
      ? props.theme?.[appearance]
      : undefined;
  const primary = palette?.foreground ?? "primary";
  const secondary = palette?.secondary ?? "secondary";
  const widgets = (accessory ? props.accessoryWidgets : props.widgets) ?? [];
  const entryLimit = accessory ? 1 : family === "systemSmall" ? 1 : family === "systemLarge" ? 4 : 2;
  const itemLimit = accessory ? 2 : family === "systemSmall" ? 2 : 3;
  const url = widgets.find((widget) => widget.url !== "")?.url ?? "";

  const renderItem = (entry: BotDashboardEntryProps, item: BotDashboardItemProps) => {
    const stale = entry.stale || entry.staleAtMs <= now;
    return (
      <VStack key={`${entry.key}:${item.label}`} alignment="leading" spacing={2}>
        <HStack spacing={4}>
          <Text modifiers={[font({ size: 12 }), foregroundStyle(secondary), lineLimit(1)]}>
            {item.label}
          </Text>
          <Spacer />
          <Text
            modifiers={[
              font({ size: 12, weight: "semibold" }),
              foregroundStyle(item.status === "error" ? (palette?.danger ?? primary) : primary),
              lineLimit(1),
              layoutPriority(1),
            ]}
          >
            {stale ? "Stale" : item.value}
          </Text>
        </HStack>
        {entry.template === "progress_card" && item.progressPermille !== null ? (
          <ProgressView
            value={Math.min(1, Math.max(0, item.progressPermille / 1_000))}
            modifiers={[
              progressViewStyle("linear"),
              frame({ height: 4 }),
              tint(palette?.accent ?? primary),
            ]}
          />
        ) : null}
      </VStack>
    );
  };

  const renderEntry = (entry: BotDashboardEntryProps) => {
    const items = entry.items.slice(0, itemLimit);
    return (
      <VStack
        key={entry.key}
        alignment="leading"
        spacing={4}
        modifiers={[frame({ maxWidth: Infinity, alignment: "leading" })]}
      >
        <Text
          modifiers={[
            font({ size: 13, weight: "semibold" }),
            foregroundStyle(primary),
            lineLimit(1),
          ]}
        >
          {entry.title}
        </Text>
        {entry.template === "metric_grid" ? (
          <HStack spacing={8}>{items.map((item) => renderItem(entry, item))}</HStack>
        ) : (
          items.map((item) => renderItem(entry, item))
        )}
      </VStack>
    );
  };

  return (
    <VStack
      alignment="leading"
      spacing={accessory ? 3 : 8}
      modifiers={[
        ...(url ? [widgetURL(url)] : []),
        ...(palette
          ? [containerBackground(palette.background, "widget"), environment("colorScheme", appearance)]
          : []),
      ]}
    >
      {widgets.length === 0 ? (
        <Text modifiers={[font({ size: 13 }), foregroundStyle(secondary), lineLimit(2)]}>
          {props.emptyMessage ?? BOT_DASHBOARD_EMPTY_MESSAGE}
        </Text>
      ) : (
        widgets.slice(0, entryLimit).map(renderEntry)
      )}
      {!accessory ? <Spacer /> : null}
      {!accessory && props.checkedAt ? (
        <Text modifiers={[font({ size: 12 }), foregroundStyle(secondary), lineLimit(1)]}>
          {new Date(props.checkedAt).toLocaleString(undefined, {
            hour: "numeric",
            minute: "2-digit",
            month: "short",
            day: "numeric",
          })}
        </Text>
      ) : null}
    </VStack>
  );
}

export default createWidget("BotDashboard", BotDashboardWidget);
