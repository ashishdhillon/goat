import { useEffect } from "react";

import { useBotDashboard } from "./useBotDashboard";
import { createWidgetTheme } from "./widgetTheme";

/** Appearance values the parent coordinator already reads (one import site for the settings appearance hook). */
export interface BotDashboardAppearance {
  readonly themeMode: Parameters<typeof createWidgetTheme>[0];
  readonly themeVariablesByAppearance: Parameters<typeof createWidgetTheme>[1];
  /** Resolved system appearance on Android (stored colors follow it), null elsewhere. */
  readonly androidAppearance: unknown;
  readonly appearanceReady: boolean;
}

export function BotDashboardCoordinator({
  themeMode,
  themeVariablesByAppearance,
  androidAppearance,
  appearanceReady,
}: BotDashboardAppearance) {
  const controller = useBotDashboard();
  useEffect(() => {
    if (!appearanceReady) return;
    void controller
      .setTheme(createWidgetTheme(themeMode, themeVariablesByAppearance))
      .catch((error: unknown) => {
        console.warn("Could not update bot dashboard widget theme", error);
      });
  }, [
    appearanceReady,
    controller,
    themeMode,
    themeVariablesByAppearance,
    // oxlint-disable-next-line react/exhaustive-effect-dependencies -- Android stores resolved colors for the current system appearance.
    androidAppearance,
  ]);
  return null;
}
