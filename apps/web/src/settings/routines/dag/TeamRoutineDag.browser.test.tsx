import { act } from "react";
import { createRoot } from "react-dom/client";
import { page } from "vitest/browser";
import { expect, it, vi } from "vitest";
import type { TeamRoutineRunSummaryView, TeamRoutineView } from "@goat2/contracts-rs";
import "../../../app.css";
import "../../../index.css";
import "../../../lift-entry.css";
import { setWebLocaleForTest } from "../../../i18n/index.ts";
import { TeamRoutinesPanel } from "../TeamRoutinesPanel.tsx";
import type { TeamRoutinesCatalogPort } from "../teamRoutinesClient.ts";
import type { RoutineBotOption } from "../types.ts";
import type { TeamRoutineV2CommandPort } from "./teamRoutinesV2Client.ts";

(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

const bots: readonly RoutineBotOption[] = [
  { botId: "qa", name: "QA Verifier", threadId: "thr_qa" },
  { botId: "release", name: "Release Bot", threadId: "thr_release" },
];

const definition: TeamRoutineView = {
  id: "release-approval",
  name: "Release approval",
  enabled: true,
  formatVersion: 2,
  sourceFile: "team-routines-v2/release-approval.v2.json",
  schedule: { type: "fixed_time", timeOfDay: "16:00", weekdays: [1, 2, 3, 4, 5] },
  maxParallelSteps: 2,
  steps: [
    { id: "verify", botId: "qa", prompt: "Verify the release candidate and all required checks.", onFailure: "abort" },
    { id: "release_notes", botId: "release", prompt: "Prepare concise release notes.", onFailure: "skip_dependents" },
    { id: "approve", kind: "approval", prompt: "Ship this release?", dependsOn: ["verify", "release_notes"], onFailure: "abort", approvalTimeoutMs: 86_400_000 },
    { id: "publish", botId: "release", prompt: "Publish the approved release.", dependsOn: ["approve"], onFailure: "abort" },
  ],
};

const waitingRun: TeamRoutineRunSummaryView = {
  runId: "run-release-1",
  routineId: definition.id,
  routineName: definition.name,
  status: "waiting_approval",
  revision: 3,
  startedAtMs: Date.parse("2026-12-18T10:00:00Z"),
  steps: [
    { stepId: "verify", botId: "qa", status: "succeeded" },
    { stepId: "release_notes", botId: "release", status: "succeeded" },
    {
      stepId: "approve",
      kind: "approval",
      dependsOn: ["verify", "release_notes"],
      status: "waiting_approval",
      approval: {
        approvalRequestId: "wfapr_release_1",
        question: "Ship this release?",
        requestedAtMs: Date.parse("2026-12-18T10:02:00Z"),
        expiresAtMs: Date.parse("2026-12-19T10:02:00Z"),
      },
    },
    { stepId: "publish", botId: "release", dependsOn: ["approve"], status: "pending" },
  ],
};

const catalog: TeamRoutinesCatalogPort = {
  async listTeamRoutines() {
    return { ok: true, routines: [definition], issues: [] };
  },
};

const v2: TeamRoutineV2CommandPort = {
  saveTeamRoutine: vi.fn(async () => ({ ok: true as const, value: { routineId: "release-approval", formatVersion: 2 } })),
  listTeamRoutineRuns: vi.fn(async () => ({ ok: true as const, value: [waitingRun] })),
  decideTeamRoutineApproval: vi.fn(),
  deleteTeamRoutine: vi.fn(),
  restoreTeamRoutine: vi.fn(),
};

async function settle() {
  await act(async () => {
    for (let index = 0; index < 6; index += 1) await Promise.resolve();
    await new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve)));
  });
}

function button(container: ParentNode, label: string): HTMLButtonElement {
  const match = Array.from(container.querySelectorAll("button")).find((item) => item.textContent === label);
  if (!match) throw new Error(`Missing button: ${label}`);
  return match;
}

it("renders the DAG editor and waiting approval drawer in Chromium", async () => {
  setWebLocaleForTest("en");
  const wasDark = document.documentElement.classList.contains("dark");
  const previousScheme = document.documentElement.style.colorScheme;
  const screenshotDir = (import.meta.env.VITE_W1E_SCREENSHOT_DIR as string | undefined) ?? "";
  const container = document.createElement("div");
  container.setAttribute("data-v1", "");
  container.className = "dag-browser-frame";
  document.body.append(container);
  const root = createRoot(container);
  const render = async () => {
    await act(async () => {
      root.render(
        <TeamRoutinesPanel
          catalog={catalog}
          routines={[]}
          bots={bots}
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
  };

  try {
    await page.viewport(1100, 820);
    await render();
    for (const theme of ["light", "dark"] as const) {
      document.documentElement.classList.toggle("dark", theme === "dark");
      document.documentElement.style.colorScheme = theme;
      await settle();
      const canvas = container.querySelector<HTMLElement>("[data-dag-canvas]");
      expect(canvas).not.toBeNull();
      expect(getComputedStyle(canvas!).display).not.toBe("none");
      expect(container.querySelectorAll("[data-dag-step]")).toHaveLength(4);
      expect(container.querySelectorAll(".dag-edges line")).toHaveLength(3);
      if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/dag-canvas-${theme}.png` });

      await act(async () => button(container, "New team routine").click());
      const kind = Array.from(container.querySelectorAll("label")).find((label) => label.textContent === "Step kind");
      const select = kind?.htmlFor ? container.querySelector<HTMLSelectElement>(`#${CSS.escape(kind.htmlFor)}`) : null;
      expect(select).not.toBeNull();
      await act(async () => {
        Object.getOwnPropertyDescriptor(HTMLSelectElement.prototype, "value")?.set?.call(select, "approval");
        select?.dispatchEvent(new Event("change", { bubbles: true }));
      });
      await settle();
      expect(container.querySelector("[data-dag-inspector]")?.textContent).toContain("Approval question");
      if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/dag-inspector-${theme}.png` });
      await act(async () => button(container, "Close").click());

      await act(async () => button(container, "Runs").click());
      await settle();
      expect(container.querySelector("[data-team-routine-approval='approve']")?.textContent).toContain("Ship this release?");
      if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/dag-runs-${theme}.png` });
      let resolveDecision!: (value: Awaited<ReturnType<TeamRoutineV2CommandPort["decideTeamRoutineApproval"]>>) => void;
      const decision = new Promise<Awaited<ReturnType<TeamRoutineV2CommandPort["decideTeamRoutineApproval"]>>>((resolve) => {
        resolveDecision = resolve;
      });
      vi.mocked(v2.decideTeamRoutineApproval).mockReturnValueOnce(decision);
      await act(async () => {
        button(container, "Approve").click();
        await Promise.resolve();
      });
      expect(button(container, "Deciding…").textContent).toBe("Deciding…");
      expect(container.querySelector("[data-team-routine-approval='approve']")?.textContent).toContain("Ship this release?");
      const committed: TeamRoutineRunSummaryView = {
        ...waitingRun,
        status: "running",
        revision: 4,
        steps: waitingRun.steps.map((step) => step.stepId === "approve" ? { ...step, status: "succeeded" } : step),
      };
      await act(async () => {
        resolveDecision({ ok: true, value: committed });
        await Promise.resolve();
      });
      await settle();
      await act(async () => button(container, "Close").click());

      await page.viewport(560, 900);
      await settle();
      expect(getComputedStyle(container.querySelector("[data-dag-canvas]")!).display).toBe("none");
      expect(getComputedStyle(container.querySelector("[data-dag-stage-list]")!).display).not.toBe("none");
      if (screenshotDir) await page.screenshot({ path: `${screenshotDir}/dag-stage-list-${theme}.png` });
      await page.viewport(1100, 820);
    }
  } finally {
    await act(async () => root.unmount());
    container.remove();
    setWebLocaleForTest(null);
    document.documentElement.classList.toggle("dark", wasDark);
    document.documentElement.style.colorScheme = previousScheme;
  }
});
