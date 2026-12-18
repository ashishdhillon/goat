import { beforeEach, describe, expect, it, vi } from "vite-plus/test";

const mocks = vi.hoisted(() => ({
  requireOptionalNativeModule: vi.fn(),
  updateSnapshot: vi.fn(),
  schedule: vi.fn(),
}));

vi.mock("expo", () => ({ requireOptionalNativeModule: mocks.requireOptionalNativeModule }));
vi.mock("./BotDashboardWidget", () => ({ default: { updateSnapshot: mocks.updateSnapshot } }));

import { emptyBotDashboardSnapshot } from "./botDashboardSnapshot";
import {
  clearBotDashboardWidget,
  publishBotDashboardWidget,
} from "./publishBotDashboardWidget.android";

describe("publishBotDashboardWidget.android", () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mocks.requireOptionalNativeModule.mockImplementation((name: string) => {
      if (name === "ExpoWidgets") return {};
      if (name === "GoatWidgetExpiry") return { schedule: mocks.schedule };
      return null;
    });
  });

  it("publishes stripped props and schedules each stale deadline once", async () => {
    const snapshot = {
      ...emptyBotDashboardSnapshot(),
      widgets: [
        { ...emptyEntry("a"), staleAtMs: 5_000 },
        { ...emptyEntry("b"), staleAtMs: 9_000 },
        { ...emptyEntry("c"), staleAtMs: 5_000 },
      ],
    };
    await publishBotDashboardWidget(snapshot);
    expect(mocks.updateSnapshot).toHaveBeenCalledWith(snapshot);
    expect(mocks.schedule).toHaveBeenCalledWith("BotDashboard", [5_000, 9_000]);
  });

  it("clears stored props and cancels expiry independently", async () => {
    await clearBotDashboardWidget();
    expect(mocks.updateSnapshot).toHaveBeenCalledWith(emptyBotDashboardSnapshot());
    expect(mocks.schedule).toHaveBeenCalledWith("BotDashboard", []);
  });

  it("does not publish without ExpoWidgets but still cancels expiry on clear", async () => {
    mocks.requireOptionalNativeModule.mockImplementation((name: string) =>
      name === "GoatWidgetExpiry" ? { schedule: mocks.schedule } : null,
    );
    await publishBotDashboardWidget(emptyBotDashboardSnapshot());
    expect(mocks.updateSnapshot).not.toHaveBeenCalled();
    await clearBotDashboardWidget();
    expect(mocks.updateSnapshot).not.toHaveBeenCalled();
    expect(mocks.schedule).toHaveBeenCalledWith("BotDashboard", []);
  });
});

function emptyEntry(specId: string) {
  return {
    key: `env:${specId}`,
    environmentId: "env",
    specId,
    title: "GOAT",
    template: "metric_grid" as const,
    items: [],
    url: "",
    collectedAtMs: 1,
    staleAtMs: 1,
    stale: false,
    error: null,
  };
}
