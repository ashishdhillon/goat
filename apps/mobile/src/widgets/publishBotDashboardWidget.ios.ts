import { requireOptionalNativeModule } from "expo";

import {
  botDashboardTimeline,
  emptyBotDashboardSnapshot,
  type BotDashboardSnapshot,
} from "./botDashboardSnapshot";

export async function publishBotDashboardWidget(snapshot: BotDashboardSnapshot) {
  if (!requireOptionalNativeModule("ExpoWidgets")) return;
  const { default: widget } = await import("./BotDashboardWidget");
  widget.updateTimeline(botDashboardTimeline(snapshot, Date.now()));
}

export async function clearBotDashboardWidget() {
  if (!requireOptionalNativeModule("ExpoWidgets")) return;
  const { default: widget } = await import("./BotDashboardWidget");
  widget.updateTimeline(botDashboardTimeline(emptyBotDashboardSnapshot(), Date.now()));
}
