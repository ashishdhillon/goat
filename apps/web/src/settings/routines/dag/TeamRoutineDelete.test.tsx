// @vitest-environment jsdom
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { TeamRoutineView } from "@goat2/contracts-rs";
import { setWebLocaleForTest } from "../../../i18n/index.ts";
import { TeamRoutinesPanel } from "../TeamRoutinesPanel.tsx";
import type { TeamRoutinesCatalogPort } from "../teamRoutinesClient.ts";
import type { TeamRoutineV2CommandPort } from "./teamRoutinesV2Client.ts";

(globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;

let root: Root | null = null;
let container: HTMLDivElement;

beforeEach(() => {
  setWebLocaleForTest("en");
  container = document.createElement("div");
  document.body.append(container);
});

afterEach(() => {
  if (root) act(() => root?.unmount());
  root = null;
  container.remove();
  setWebLocaleForTest(null);
  vi.restoreAllMocks();
});

async function settle() {
  await act(async () => {
    for (let index = 0; index < 6; index += 1) await Promise.resolve();
  });
}

async function click(label: string) {
  const element = Array.from(container.querySelectorAll("button")).find((item) => item.textContent === label);
  if (!element) throw new Error(`Missing button: ${label}`);
  await act(async () => {
    element.click();
    await Promise.resolve();
  });
}

const definition: TeamRoutineView = {
  id: "release",
  name: "Release",
  enabled: true,
  formatVersion: 2,
  sourceFile: "team-routines-v2/release.v2.json",
  schedule: { type: "interval", everyMs: 3_600_000 },
  maxParallelSteps: 1,
  steps: [{ id: "approve", kind: "approval", prompt: "Ship?", onFailure: "abort" }],
};

function port(overrides: Partial<TeamRoutineV2CommandPort> = {}): TeamRoutineV2CommandPort {
  return {
    saveTeamRoutine: vi.fn(),
    listTeamRoutineRuns: vi.fn(async () => ({ ok: true as const, value: [] })),
    decideTeamRoutineApproval: vi.fn(),
    deleteTeamRoutine: vi.fn(async () => ({
      ok: true as const,
      value: { receiptId: "receipt-1", routineId: "release", expiresAtMs: 1_000, cancelledRuns: 1 },
    })),
    restoreTeamRoutine: vi.fn(async () => ({ ok: true as const, value: { routineId: "release", formatVersion: 2 } })),
    ...overrides,
  };
}

async function renderPanel(v2: TeamRoutineV2CommandPort) {
  const catalog: TeamRoutinesCatalogPort & { listTeamRoutines: ReturnType<typeof vi.fn> } = {
    listTeamRoutines: vi.fn(async () => ({ ok: true as const, routines: [definition], issues: [] })),
  };
  root = createRoot(container);
  await act(async () => {
    root?.render(
      <TeamRoutinesPanel
        catalog={catalog}
        routines={[]}
        bots={[]}
        locale="en"
        teamRoutinesV2Enabled={true}
        teamRoutinesV2Client={v2}
        onCreateScheduledRoutine={vi.fn()}
        onToggleEnabled={vi.fn()}
        onRunNow={vi.fn()}
        onDeleteScheduledRoutine={vi.fn()}
      />,
    );
  });
  await settle();
  return catalog;
}

describe("team routine definition deletion", () => {
  it("shows a seven-day undo toast and restores the deleted definition", async () => {
    const v2 = port();
    const catalog = await renderPanel(v2);
    await click("Delete routine");
    await click("Confirm delete routine");
    expect(v2.deleteTeamRoutine).toHaveBeenCalledWith("release", false);
    expect(container.textContent).toContain("Undo for 7 days");
    await click("Undo");
    expect(v2.restoreTeamRoutine).toHaveBeenCalledWith("receipt-1");
    expect(container.textContent).not.toContain("Undo for 7 days");
    expect(catalog.listTeamRoutines.mock.calls.length).toBeGreaterThanOrEqual(3);
  });

  it("keeps a short conflict message in the toast when restore is refused", async () => {
    const v2 = port({
      restoreTeamRoutine: vi.fn(async () => ({ ok: false as const, message: "Already restored", reason: "scheduled_task_busy" })),
    });
    await renderPanel(v2);
    await click("Delete routine");
    await click("Confirm delete routine");
    await click("Undo");
    expect(container.textContent).toContain("This routine already exists again.");
    expect(container.textContent).toContain("Undo for 7 days");
  });
});
