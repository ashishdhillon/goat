import { describe, expect, it } from "vite-plus/test";

import config from "../../app.config";

describe("BotDashboard Expo registration", () => {
  it("registers the third widget with the requested families and Android sizing", () => {
    const plugin = config.plugins?.find(
      (entry) => Array.isArray(entry) && entry[0] === "expo-widgets",
    );
    expect(Array.isArray(plugin)).toBe(true);
    const options = plugin?.[1] as {
      widgets: Array<Record<string, unknown>>;
    };
    expect(options.widgets.map((widget) => widget.name)).toEqual([
      "SubscriptionUsage",
      "AgentActivity",
      "BotDashboard",
    ]);
    expect(options.widgets[2]).toMatchObject({
      name: "BotDashboard",
      displayName: "GOAT dashboard",
      ios: {
        supportedFamilies: [
          "systemSmall",
          "systemMedium",
          "systemLarge",
          "accessoryRectangular",
        ],
      },
      android: {
        minWidth: 250,
        minHeight: 110,
        targetCellWidth: 4,
        targetCellHeight: 2,
        resizeMode: "both",
        initialLayout: "./src/widgets/BotDashboardWidget.android.tsx",
      },
    });
  });
});
