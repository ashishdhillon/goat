import { requireOptionalNativeModule } from "expo";

import {
  botDashboardStaleDeadlines,
  emptyBotDashboardSnapshot,
  type BotDashboardSnapshot,
} from "./botDashboardSnapshot";

interface GoatWidgetExpiryModule {
  readonly schedule: (name: string, deadlines: number[]) => void;
}

function expiry(): GoatWidgetExpiryModule | null {
  return requireOptionalNativeModule<GoatWidgetExpiryModule>("GoatWidgetExpiry");
}

export async function publishBotDashboardWidget(snapshot: BotDashboardSnapshot) {
  if (!requireOptionalNativeModule("ExpoWidgets")) return;
  const { default: widget } = await import("./BotDashboardWidget");
  widget.updateSnapshot(snapshot);
  expiry()?.schedule("BotDashboard", botDashboardStaleDeadlines(snapshot));
}

export async function clearBotDashboardWidget() {
  if (requireOptionalNativeModule("ExpoWidgets")) {
    const { default: widget } = await import("./BotDashboardWidget");
    widget.updateSnapshot(emptyBotDashboardSnapshot());
  }
  // An empty deadline list is the native cancellation operation.
  expiry()?.schedule("BotDashboard", []);
}
