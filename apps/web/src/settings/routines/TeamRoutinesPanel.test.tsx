// @vitest-environment jsdom
import { act, StrictMode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { CommandResult } from "../../host/wire.ts";
import type { HostClient } from "../../host/client.ts";
import { setWebLocaleForTest } from "../../i18n/index.ts";
import { TeamRoutinesPanel, type TeamRoutinesPanelProps } from "./TeamRoutinesPanel.tsx";
import {
  computeTeamRoutineStages,
  createHostTeamRoutinesCatalog,
  parseInlineTeamRoutinePrompt,
  parseTeamRoutineRefPrompt,
  serializeInlineTeamRoutinePrompt,
  type TeamRoutinesCatalogPort,
} from "./teamRoutinesClient.ts";
import type { CreateRoutineInput, RoutineEntry, RoutinesMutationResult } from "./types.ts";
import type { TeamRoutineStepView, TeamRoutineView } from "@goat2/contracts-rs";
import type { TeamRoutineV2CommandPort } from "./dag/teamRoutinesV2Client.ts";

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

async function settle(): Promise<void> {
  await act(async () => {
    for (let index = 0; index < 5; index += 1) await Promise.resolve();
  });
}

function mount(element: React.ReactElement): void {
  root = createRoot(container);
  act(() => root?.render(element));
}

function button(text: string, within: ParentNode = container): HTMLButtonElement {
  const match = Array.from(within.querySelectorAll("button")).find((candidate) => candidate.textContent === text);
  if (!match) throw new Error(`Missing button: ${text}`);
  return match;
}

function field<T extends HTMLElement = HTMLInputElement>(label: string, within: ParentNode = container): T {
  const match = Array.from(within.querySelectorAll("label")).find((candidate) => candidate.textContent === label);
  const element = match?.htmlFor ? within.querySelector(`#${CSS.escape(match.htmlFor)}`) : null;
  if (!element) throw new Error(`Missing field: ${label}`);
  return element as T;
}

function change(element: HTMLInputElement | HTMLTextAreaElement | HTMLSelectElement, value: string): void {
  const prototype = element instanceof HTMLTextAreaElement
    ? HTMLTextAreaElement.prototype
    : element instanceof HTMLSelectElement
      ? HTMLSelectElement.prototype
      : HTMLInputElement.prototype;
  Object.getOwnPropertyDescriptor(prototype, "value")?.set?.call(element, value);
  act(() => element.dispatchEvent(new Event(element instanceof HTMLSelectElement ? "change" : "input", { bubbles: true })));
}

async function click(element: HTMLElement): Promise<void> {
  await act(async () => {
    element.dispatchEvent(new MouseEvent("click", { bubbles: true, cancelable: true }));
    await Promise.resolve();
  });
}

async function submitBuilder(): Promise<void> {
  const form = container.querySelector("[data-team-routine-builder] form");
  if (!form) throw new Error("Missing builder form");
  await act(async () => {
    form.dispatchEvent(new Event("submit", { bubbles: true, cancelable: true }));
    await Promise.resolve();
  });
}

function step(id: string, overrides: Partial<TeamRoutineStepView> = {}): TeamRoutineStepView {
  return { id, prompt: `Run ${id}`, onFailure: "abort", ...overrides };
}

function spec(overrides: Partial<TeamRoutineView> = {}): TeamRoutineView {
  return {
    id: "release",
    name: "Release team",
    enabled: true,
    schedule: { type: "interval", everyMs: 3_600_000 },
    maxParallelSteps: 2,
    steps: [step("prepare")],
    ...overrides,
  };
}

function routine(overrides: Partial<RoutineEntry> = {}): RoutineEntry {
  return {
    id: "scheduled-1",
    title: "Release team",
    prompt: "team-routine:release",
    enabled: true,
    schedule: { type: "interval", everyMs: 3_600_000 },
    nextRunAt: null,
    lastRunAt: null,
    lastRunStatus: "never",
    lastRunError: null,
    lastRunThreadId: null,
    notificationPolicy: "all_runs",
    projectTitle: null,
    createdBy: "user",
    createdByThreadId: null,
    createdByThreadTitle: null,
    createdAt: "2026-12-18T00:00:00.000Z",
    boundThreadId: null,
    ...overrides,
  };
}

function catalogWith(
  routines: readonly TeamRoutineView[] = [],
  issues: { file: string; error: string }[] = [],
): TeamRoutinesCatalogPort & { listTeamRoutines: ReturnType<typeof vi.fn> } {
  return { listTeamRoutines: vi.fn(async () => ({ ok: true as const, routines, issues })) };
}

function v2With(overrides: Partial<TeamRoutineV2CommandPort> = {}): TeamRoutineV2CommandPort {
  return {
    saveTeamRoutine: vi.fn(),
    listTeamRoutineRuns: vi.fn(),
    decideTeamRoutineApproval: vi.fn(),
    deleteTeamRoutine: vi.fn(),
    restoreTeamRoutine: vi.fn(),
    ...overrides,
  };
}

function renderPanel(overrides: Partial<TeamRoutinesPanelProps> = {}): void {
  const defaults: TeamRoutinesPanelProps = {
    catalog: catalogWith(),
    routines: [],
    bots: [],
    locale: "en",
    onCreateScheduledRoutine: vi.fn(async () => ({ ok: true as const })),
    onToggleEnabled: vi.fn(async () => ({ ok: true as const })),
    onRunNow: vi.fn(async () => ({ ok: true as const })),
    onDeleteScheduledRoutine: vi.fn(async () => ({ ok: true as const })),
  };
  mount(<TeamRoutinesPanel {...defaults} {...overrides} />);
}

describe("team routine pure helpers", () => {
  it("layers a diamond DAG into parallel stages and detects cycles", () => {
    const diamond = [
      step("prepare"),
      step("test", { dependsOn: ["prepare"] }),
      step("docs", { dependsOn: ["prepare"] }),
      step("publish", { dependsOn: ["test", "docs"] }),
    ];
    const result = computeTeamRoutineStages(diamond);
    expect(result.hasCycle).toBe(false);
    expect(result.stages.map((stage) => stage.map((item) => item.id))).toEqual([
      ["prepare"],
      ["test", "docs"],
      ["publish"],
    ]);

    const cycle = computeTeamRoutineStages([
      step("a", { dependsOn: ["c"] }),
      step("b", { dependsOn: ["a"] }),
      step("c", { dependsOn: ["b"] }),
    ]);
    expect(cycle.hasCycle).toBe(true);
    expect(cycle.stages).toEqual([]);
  });

  it("round-trips inline JSON and recognizes only safe references", () => {
    const original = spec({
      id: "release_review",
      name: "Release review",
      gateScript: "git diff --quiet",
      gateTimeoutMs: 2500,
      steps: [
        step("prepare", { gateScript: "exit 0", gateTimeoutMs: 1000 }),
        step("review", { botId: "bot-reviewer", dependsOn: ["prepare"], onFailure: "skip_dependents" }),
      ],
    });
    const prompt = serializeInlineTeamRoutinePrompt({
      id: original.id,
      name: original.name,
      enabled: original.enabled,
      schedule: { type: "interval", everyMs: 3_600_000 },
      maxParallelSteps: original.maxParallelSteps,
      gateScript: original.gateScript ?? null,
      gateTimeoutMs: original.gateTimeoutMs ?? null,
      steps: original.steps,
    });
    expect(prompt.startsWith("goat-team-routine/v1\n")).toBe(true);
    expect(parseInlineTeamRoutinePrompt(prompt)).toEqual(original);
    expect(parseInlineTeamRoutinePrompt(`  ${prompt}\n`)).toEqual(original);
    expect(parseInlineTeamRoutinePrompt("goat-team-routine/v1\nnot-json")).toBeNull();
    const timeoutOnly = serializeInlineTeamRoutinePrompt({
      id: "timeout-only",
      name: "Timeout only",
      enabled: true,
      schedule: { type: "interval", everyMs: 60_000 },
      maxParallelSteps: 1,
      gateTimeoutMs: 1000,
      steps: [step("solo")],
    });
    expect(parseInlineTeamRoutinePrompt(timeoutOnly)?.gateTimeoutMs).toBe(1000);
    expect(parseTeamRoutineRefPrompt("  team-routine:release_review  ")).toBe("release_review");
    expect(parseTeamRoutineRefPrompt("team-routine:../release")).toBeNull();
    expect(parseTeamRoutineRefPrompt("release_review")).toBeNull();
  });

  it("sends list_team_routines and reads the typed host payload", async () => {
    const listed = spec({ sourceFile: "release.json" });
    const command = vi.fn(async (): Promise<CommandResult> => ({
      type: "command_result",
      reqId: "request-1",
      ok: true,
      value: { teamRoutines: { routines: [listed], issues: [{ file: "broken.toml", error: "invalid DAG" }] } },
    }));
    const client = { getSnapshot: () => ({ connection: "open" }), command } as unknown as HostClient;
    const result = await createHostTeamRoutinesCatalog(client).listTeamRoutines();
    expect(command).toHaveBeenCalledWith({ type: "list_team_routines" });
    expect(result).toEqual({
      ok: true,
      routines: [listed],
      issues: [{ file: "broken.toml", error: "invalid DAG" }],
    });
    const disconnected = { getSnapshot: () => ({ connection: "closed" }), command } as unknown as HostClient;
    expect(await createHostTeamRoutinesCatalog(disconnected).listTeamRoutines()).toEqual({ ok: false, kind: "disconnected" });
  });
});

describe("TeamRoutinesPanel", () => {
  it("renders file and inline routines with parallel DAG stages, resolved bots, and parse warnings", async () => {
    const fileSpec = spec({
      sourceFile: "release.json",
      gateScript: "exit 0",
      steps: [
        step("prepare"),
        step("test", { botId: "bot-qa", dependsOn: ["prepare"], onFailure: "continue" }),
        step("docs", { dependsOn: ["prepare"] }),
        step("publish", { dependsOn: ["test", "docs"], onFailure: "skip_dependents" }),
      ],
    });
    const inlineSpec = spec({ id: "inline", name: "Inline team", steps: [step("solo")] });
    const inlinePrompt = serializeInlineTeamRoutinePrompt({
      id: inlineSpec.id,
      name: inlineSpec.name,
      enabled: true,
      schedule: { type: "interval", everyMs: 3_600_000 },
      maxParallelSteps: 2,
      steps: inlineSpec.steps,
    });
    renderPanel({
      catalog: catalogWith([fileSpec], [{ file: "broken.toml", error: "unknown dependency" }]),
      routines: [routine({ id: "inline-schedule", prompt: inlinePrompt })],
      bots: [{ botId: "bot-qa", name: "QA Bot", threadId: "thread-qa" }],
    });
    await settle();

    expect(container.querySelectorAll("[data-team-routine-card]")).toHaveLength(2);
    const fileCard = container.querySelector("[data-team-routine-card='release']")!;
    expect(Array.from(fileCard.querySelectorAll("[data-team-routine-stage]")).map((stage) => stage.textContent)).toEqual([
      expect.stringContaining("Stage 1"),
      expect.stringContaining("Stage 2"),
      expect.stringContaining("Stage 3"),
    ]);
    expect(fileCard.querySelector("[data-team-routine-stage='2']")?.querySelectorAll("[data-team-routine-step]")).toHaveLength(2);
    expect(fileCard.textContent).toContain("QA Bot");
    expect(fileCard.textContent).toContain("Main Bot");
    expect(fileCard.textContent).toContain("After: test, docs");
    expect(fileCard.textContent).toContain("File: release.json");
    expect(container.querySelector("[data-team-routine-card='inline']")?.textContent).toContain("Scheduled inline");
    expect(container.textContent).toContain("Spec validation warnings (1)");
    expect(container.textContent).toContain("broken.toml");
  });

  it("activates an unscheduled file spec through a team-routine reference", async () => {
    const onCreate = vi.fn(async (_input: CreateRoutineInput) => ({ ok: true as const }));
    renderPanel({ catalog: catalogWith([spec({ sourceFile: "release.toml" })]), onCreateScheduledRoutine: onCreate });
    await settle();
    await click(button("Activate schedule"));
    expect(onCreate).toHaveBeenCalledWith({
      title: "Release team",
      prompt: "team-routine:release",
      clientRequestId: expect.any(String),
      enabled: true,
      schedule: { type: "interval", everyMs: 3_600_000 },
      notificationPolicy: "all_runs",
      boundThreadId: null,
    });
  });

  it("activates a v2 definition from the host's versioned source path", async () => {
    const onCreate = vi.fn(async (_input: CreateRoutineInput) => ({ ok: true as const }));
    renderPanel({
      catalog: catalogWith([spec({ formatVersion: 2, sourceFile: "team-routines-v2/release.v2.json" })]),
      teamRoutinesV2Enabled: true,
      teamRoutinesV2Client: v2With(),
      onCreateScheduledRoutine: onCreate,
    });
    await settle();

    expect(button("Activate schedule").disabled).toBe(false);
    await click(button("Activate schedule"));
    expect(onCreate).toHaveBeenCalledWith(expect.objectContaining({
      prompt: "team-routine:v2/release",
      teamRoutineV2Ref: "release",
    }));
  });

  it.each([
    "release.json",
    "release.v2.json",
    "team-routines-v2/other.v2.json",
    "team-routines-v2/release.json",
    "other-folder/release.v2.json",
    "team-routines-v2/nested/release.v2.json",
  ])("keeps the v2 schedule disabled for invalid source path %s", async (sourceFile) => {
    renderPanel({
      catalog: catalogWith([spec({ formatVersion: 2, sourceFile })]),
      teamRoutinesV2Enabled: true,
      teamRoutinesV2Client: v2With(),
    });
    await settle();
    expect(button("Activate schedule").disabled).toBe(true);
  });

  it("requires schedule-impact confirmation before forcing definition deletion", async () => {
    const deleteTeamRoutine = vi.fn()
      .mockResolvedValueOnce({
        ok: false as const,
        message: "Enabled schedules still use this routine.",
        reason: "scheduled_task_busy",
      })
      .mockResolvedValueOnce({
        ok: true as const,
        value: { receiptId: "receipt-1", routineId: "release", expiresAtMs: 1_000, cancelledRuns: 0 },
      });
    renderPanel({
      catalog: catalogWith([spec({ formatVersion: 2, sourceFile: "team-routines-v2/release.v2.json" })]),
      teamRoutinesV2Enabled: true,
      teamRoutinesV2Client: v2With({ deleteTeamRoutine }),
    });
    await settle();

    await click(button("Delete routine"));
    await click(button("Confirm delete routine"));
    expect(deleteTeamRoutine).toHaveBeenNthCalledWith(1, "release", false);
    expect(deleteTeamRoutine).toHaveBeenCalledTimes(1);
    expect(container.textContent).toContain("Deleting it will leave those schedules firing against a missing routine.");

    await click(button("Confirm delete routine"));
    expect(deleteTeamRoutine).toHaveBeenNthCalledWith(2, "release", true);
  });

  it("does not offer forced deletion for an unrelated busy refusal", async () => {
    const deleteTeamRoutine = vi.fn(async () => ({
      ok: false as const,
      message: "An approval is still waiting.",
      reason: "scheduled_task_busy",
    }));
    renderPanel({
      catalog: catalogWith([spec({ formatVersion: 2, sourceFile: "team-routines-v2/release.v2.json" })]),
      teamRoutinesV2Enabled: true,
      teamRoutinesV2Client: v2With({ deleteTeamRoutine }),
    });
    await settle();

    await click(button("Delete routine"));
    await click(button("Confirm delete routine"));
    expect(deleteTeamRoutine).toHaveBeenCalledWith("release", false);
    expect(container.textContent).toContain("An approval is still waiting.");
    expect(container.textContent).not.toContain("Deleting it will leave those schedules firing against a missing routine.");
  });

  it("runs, pauses, resumes, and removes a scheduled team routine", async () => {
    const onRun = vi.fn(async (_id: string) => ({ ok: true as const }));
    const onToggle = vi.fn(async (_id: string, _enabled: boolean) => ({ ok: true as const }));
    const onDelete = vi.fn(async (_id: string) => ({ ok: true as const }));
    const scheduled = routine({ id: "scheduled-release" });
    renderPanel({
      catalog: catalogWith([spec({ sourceFile: "release.toml" })]),
      routines: [scheduled],
      onRunNow: onRun,
      onToggleEnabled: onToggle,
      onDeleteScheduledRoutine: onDelete,
    });
    await settle();
    await click(button("Run now"));
    expect(onRun).toHaveBeenCalledWith("scheduled-release");
    await click(button("Pause"));
    expect(onToggle).toHaveBeenCalledWith("scheduled-release", false);
    await click(button("Remove"));
    expect(onDelete).toHaveBeenCalledWith("scheduled-release");

    act(() => root?.render(
      <TeamRoutinesPanel
        catalog={catalogWith([spec({ sourceFile: "release.toml" })])}
        routines={[routine({ id: "scheduled-release", enabled: false })]}
        bots={[]}
        locale="en"
        onCreateScheduledRoutine={vi.fn()}
        onToggleEnabled={onToggle}
        onRunNow={onRun}
        onDeleteScheduledRoutine={onDelete}
      />,
    ));
    await settle();
    await click(button("Resume"));
    expect(onToggle).toHaveBeenLastCalledWith("scheduled-release", true);
  });

  it("retries a catalog error and then renders the empty state", async () => {
    const listTeamRoutines = vi.fn()
      .mockResolvedValueOnce({ ok: false as const, kind: "error" as const, message: "Catalog offline" })
      .mockResolvedValueOnce({ ok: true as const, routines: [], issues: [] });
    renderPanel({ catalog: { listTeamRoutines } });
    await settle();
    expect(container.textContent).toContain("Could not load team routines");
    expect(container.textContent).toContain("Catalog offline");
    await click(button("Retry"));
    await settle();
    expect(listTeamRoutines).toHaveBeenCalledTimes(2);
    expect(container.textContent).toContain("No team routines yet");
  });

  it("builds a scheduled inline multi-step DAG", async () => {
    const onCreate = vi.fn(async (_input: CreateRoutineInput) => ({ ok: true as const }));
    renderPanel({
      onCreateScheduledRoutine: onCreate,
      bots: [{ botId: "bot-qa", name: "QA Bot", threadId: "thread-qa" }],
    });
    await settle();
    await click(button("New team routine"));
    change(field("Routine name"), "Release Review");
    change(field<HTMLTextAreaElement>("Step instructions"), "Prepare the release");
    await click(button("Add step"));
    expect(container.querySelectorAll("[data-dag-step]")).toHaveLength(2);
    change(field("Step ID"), "review");
    change(field("Assigned bot"), "bot-qa");
    change(field("On failure"), "skip_dependents");
    change(field<HTMLTextAreaElement>("Step instructions"), "Review the release");
    await click(container.querySelector(".dag-dependencies input[type='checkbox']")!);
    await submitBuilder();

    expect(onCreate).toHaveBeenCalledTimes(1);
    const input = onCreate.mock.calls[0]?.[0];
    if (!input) throw new Error("Missing created routine input");
    expect(input.title).toBe("Release Review");
    expect(input.schedule).toEqual({ type: "interval", everyMs: 3_600_000 });
    const createdSpec = parseInlineTeamRoutinePrompt(input.prompt);
    expect(createdSpec).toMatchObject({
      id: "release-review",
      name: "Release Review",
      maxParallelSteps: 2,
      steps: [
        { id: "step-1", prompt: "Prepare the release" },
        { id: "review", botId: "bot-qa", prompt: "Review the release", dependsOn: ["step-1"], onFailure: "skip_dependents" },
      ],
    });
    expect(container.querySelector("[data-team-routine-builder]")).toBeNull();
  });

  it("refreshes a saved v2 definition and retries only its failed schedule", async () => {
    const catalog = catalogWith();
    const saveTeamRoutine = vi.fn(async () => ({
      ok: true as const,
      value: { routineId: "release-review", formatVersion: 2 },
    }));
    const onCreate = vi.fn(async (_input: CreateRoutineInput): Promise<RoutinesMutationResult<RoutineEntry>> => ({ ok: true }));
    onCreate.mockResolvedValueOnce({ ok: false, message: "Schedule refused", code: "error" });
    renderPanel({
      catalog,
      teamRoutinesV2Enabled: true,
      teamRoutinesV2Client: v2With({ saveTeamRoutine }),
      onCreateScheduledRoutine: onCreate,
    });
    await settle();
    await click(button("New team routine"));
    change(field("Routine name"), "Release Review");
    change(field<HTMLTextAreaElement>("Step instructions"), "Prepare the release");
    await click(button("Add step"));
    change(field("Step kind"), "approval");
    change(field<HTMLTextAreaElement>("Approval question"), "Ship this release?");
    await submitBuilder();

    expect(saveTeamRoutine).toHaveBeenCalledTimes(1);
    expect(onCreate).toHaveBeenCalledTimes(1);
    expect(catalog.listTeamRoutines).toHaveBeenCalledTimes(2);
    expect(container.textContent).toContain("The routine definition was saved, but its schedule is not confirmed yet.");
    expect(field("Routine name").disabled).toBe(true);
    expect(container.querySelector<HTMLSelectElement>('select[id$="-schedule"]')?.disabled).toBe(true);
    expect(field("Run every (minutes)").disabled).toBe(true);
    expect(field("Max parallel steps").disabled).toBe(true);
    expect(field("Step ID").disabled).toBe(true);
    expect(container.querySelector<HTMLTextAreaElement>(".dag-inspector textarea")?.disabled).toBe(true);
    expect(button("Add step").disabled).toBe(true);

    await submitBuilder();
    expect(saveTeamRoutine).toHaveBeenCalledTimes(1);
    expect(onCreate).toHaveBeenCalledTimes(2);
    expect(onCreate.mock.calls[1]?.[0]).toEqual(onCreate.mock.calls[0]?.[0]);
    expect(catalog.listTeamRoutines).toHaveBeenCalledTimes(3);
    expect(container.querySelector("[data-team-routine-builder]")).toBeNull();
  });

  it("repeats a card's unconfirmed Activate with the same request", async () => {
    const onCreate = vi.fn(async (_input: CreateRoutineInput): Promise<RoutinesMutationResult<RoutineEntry>> => ({ ok: true }));
    onCreate.mockResolvedValueOnce({ ok: false, message: "Lost answer", code: "unavailable" });
    renderPanel({
      catalog: catalogWith([spec({ formatVersion: 2, sourceFile: "team-routines-v2/release.v2.json" })]),
      teamRoutinesV2Enabled: true,
      teamRoutinesV2Client: v2With(),
      onCreateScheduledRoutine: onCreate,
    });
    await settle();
    await click(button("Activate schedule"));
    await settle();
    await click(button("Activate schedule"));
    await settle();
    expect(onCreate).toHaveBeenCalledTimes(2);
    expect(onCreate.mock.calls[0]?.[0].clientRequestId).toEqual(expect.any(String));
    expect(onCreate.mock.calls[1]?.[0]).toEqual(onCreate.mock.calls[0]?.[0]);
  });

  it("sends the builder's unconfirmed v2 schedule request again from the card", async () => {
    const saved = spec({
      id: "release-review",
      name: "Release Review",
      formatVersion: 2,
      sourceFile: "team-routines-v2/release-review.v2.json",
      steps: [step("step-1"), step("step-2", { kind: "approval", dependsOn: ["step-1"] })],
    });
    const catalog = catalogWith();
    catalog.listTeamRoutines
      .mockResolvedValueOnce({ ok: true, routines: [], issues: [] })
      .mockResolvedValue({ ok: true, routines: [saved], issues: [] });
    const saveTeamRoutine = vi.fn(async () => ({
      ok: true as const,
      value: { routineId: "release-review", formatVersion: 2 },
    }));
    const onCreate = vi.fn(async (_input: CreateRoutineInput): Promise<RoutinesMutationResult<RoutineEntry>> => ({ ok: true }));
    onCreate.mockResolvedValueOnce({ ok: false, message: "The schedule may have been created.", code: "error" });
    renderPanel({
      catalog,
      teamRoutinesV2Enabled: true,
      teamRoutinesV2Client: v2With({ saveTeamRoutine }),
      onCreateScheduledRoutine: onCreate,
    });
    await settle();
    await click(button("New team routine"));
    change(field("Routine name"), "Release Review");
    change(field<HTMLTextAreaElement>("Step instructions"), "Prepare the release");
    await click(button("Add step"));
    change(field("Step kind"), "approval");
    change(field<HTMLTextAreaElement>("Approval question"), "Ship this release?");
    await submitBuilder();
    await settle();

    expect(onCreate).toHaveBeenCalledTimes(1);
    expect(container.textContent).toContain("its schedule is not confirmed yet");
    await click(button("Activate schedule"));
    await settle();
    expect(onCreate).toHaveBeenCalledTimes(2);
    expect(onCreate.mock.calls[1]?.[0]).toEqual(onCreate.mock.calls[0]?.[0]);
  });

  it("keeps the draft editable after a definite refusal and saves the correction as a new request", async () => {
    const onCreate = vi.fn(async (_input: CreateRoutineInput): Promise<RoutinesMutationResult<RoutineEntry>> => ({ ok: true }));
    onCreate.mockResolvedValueOnce({ ok: false, message: "Title is too long", code: "invalid_request" });
    renderPanel({ onCreateScheduledRoutine: onCreate });
    await settle();
    await click(button("New team routine"));
    change(field("Routine name"), "Release Review");
    change(field<HTMLTextAreaElement>("Step instructions"), "Prepare the release");
    await submitBuilder();

    expect(container.textContent).toContain("Title is too long");
    expect(field("Routine name").disabled).toBe(false);
    change(field("Routine name"), "Release");
    await submitBuilder();
    expect(onCreate).toHaveBeenCalledTimes(2);
    expect(onCreate.mock.calls[1]?.[0].title).toBe("Release");
    expect(onCreate.mock.calls[1]?.[0].clientRequestId).not.toBe(onCreate.mock.calls[0]?.[0].clientRequestId);
    expect(container.querySelector("[data-team-routine-builder]")).toBeNull();
  });

  it("never sends an offline draft's content in place of the current instructions", async () => {
    const onCreate = vi.fn(async (_input: CreateRoutineInput): Promise<RoutinesMutationResult<RoutineEntry>> => ({ ok: true }));
    onCreate.mockResolvedValueOnce({ ok: false, message: "Not connected", code: "unavailable", notSent: true });
    renderPanel({ onCreateScheduledRoutine: onCreate });
    await settle();
    await click(button("New team routine"));
    change(field("Routine name"), "Daily");
    change(field<HTMLTextAreaElement>("Step instructions"), "Discarded instructions");
    await submitBuilder();
    expect(field("Routine name").disabled).toBe(false);
    await click(button("Close"));
    await click(button("New team routine"));
    change(field("Routine name"), "Daily");
    change(field<HTMLTextAreaElement>("Step instructions"), "Current instructions");
    await submitBuilder();
    expect(onCreate).toHaveBeenCalledTimes(2);
    expect(onCreate.mock.calls[1]?.[0].prompt).toContain("Current instructions");
    expect(onCreate.mock.calls[1]?.[0].prompt).not.toContain("Discarded instructions");
  });

  it("saves changed content as a new request and shows the host's refusal of a second schedule", async () => {
    const onCreate = vi.fn(async (_input: CreateRoutineInput): Promise<RoutinesMutationResult<RoutineEntry>> => ({ ok: true }));
    onCreate
      .mockResolvedValueOnce({ ok: false, message: "The schedule may have been created.", code: "error" })
      .mockResolvedValueOnce({ ok: false, message: "this team routine already has a schedule", code: "invalid_request" });
    renderPanel({ onCreateScheduledRoutine: onCreate });
    await settle();
    await click(button("New team routine"));
    change(field("Routine name"), "Daily");
    change(field<HTMLTextAreaElement>("Step instructions"), "Old instructions");
    await submitBuilder();
    await click(button("Close"));
    await click(button("New team routine"));
    change(field("Routine name"), "Daily");
    change(field<HTMLTextAreaElement>("Step instructions"), "New instructions");
    await submitBuilder();
    await settle();
    expect(onCreate).toHaveBeenCalledTimes(2);
    expect(onCreate.mock.calls[1]?.[0].prompt).toContain("New instructions");
    expect(onCreate.mock.calls[1]?.[0].prompt).not.toContain("Old instructions");
    expect(onCreate.mock.calls[1]?.[0].clientRequestId).not.toBe(onCreate.mock.calls[0]?.[0].clientRequestId);
    expect(container.textContent).toContain("already has a schedule");
    expect(field("Routine name").disabled).toBe(false);
  });

  it("retries a bot-only routine's failed schedule with the same request without claiming a saved definition", async () => {
    const catalog = catalogWith();
    const onCreate = vi.fn(async (_input: CreateRoutineInput): Promise<RoutinesMutationResult<RoutineEntry>> => ({ ok: true }));
    onCreate.mockResolvedValueOnce({ ok: false, message: "Lost answer", code: "unavailable" });
    renderPanel({ catalog, onCreateScheduledRoutine: onCreate });
    await settle();
    await click(button("New team routine"));
    change(field("Routine name"), "Release Review");
    change(field<HTMLTextAreaElement>("Step instructions"), "Prepare the release");
    await submitBuilder();

    expect(onCreate).toHaveBeenCalledTimes(1);
    expect(container.textContent).toContain("Lost answer");
    expect(container.textContent).not.toContain("The routine definition was saved");
    expect(field("Routine name").disabled).toBe(true);
    await submitBuilder();
    expect(onCreate).toHaveBeenCalledTimes(2);
    expect(onCreate.mock.calls[1]?.[0]).toEqual(onCreate.mock.calls[0]?.[0]);
    expect(container.querySelector("[data-team-routine-builder]")).toBeNull();
  });

  it("rejects a missing name, invalid step data, and duplicate step ids", async () => {
    const onCreate = vi.fn(async (_input: CreateRoutineInput) => ({ ok: true as const }));
    renderPanel({ onCreateScheduledRoutine: onCreate });
    await settle();
    await click(button("New team routine"));
    await submitBuilder();
    expect(container.textContent).toContain("Enter a name for the team routine.");

    change(field("Routine name"), "Invalid team");
    await submitBuilder();
    expect(container.textContent).toContain("Every step needs a valid ID");
    change(field<HTMLTextAreaElement>("Step instructions"), "Do work");
    change(field("Step ID"), "bad id");
    await submitBuilder();
    expect(container.textContent).toContain("Every step needs a valid ID");

    change(field("Step ID"), "same");
    await click(button("Add step"));
    change(field("Step ID"), "same");
    change(field<HTMLTextAreaElement>("Step instructions"), "More work");
    await submitBuilder();
    expect(container.textContent).toContain("Step IDs must be unique.");
    expect(onCreate).not.toHaveBeenCalled();
  });

  it("keeps colliding file and inline specs separate, keys multiple schedules by task id, and ignores unresolvable stems", async () => {
    const onRun = vi.fn(async (_id: string) => ({ ok: true as const }));
    const onDelete = vi.fn(async (_id: string) => ({ ok: true as const }));
    const fileSpec = spec({ id: "release", name: "File Release", sourceFile: "release.toml" });
    const unresolvableFile = spec({ id: "alias-id", name: "Mismatched File", sourceFile: "other.toml" });
    const inlinePrompt = serializeInlineTeamRoutinePrompt({
      id: "release",
      name: "Inline Release",
      enabled: true,
      schedule: { type: "interval", everyMs: 600_000 },
      maxParallelSteps: 1,
      steps: [step("inline-step")],
    });
    renderPanel({
      catalog: catalogWith([fileSpec, unresolvableFile]),
      routines: [
        routine({ id: "sched-file-1", prompt: "team-routine:release" }),
        routine({ id: "sched-file-2", prompt: "team-routine:release" }),
        routine({ id: "sched-inline-1", prompt: inlinePrompt }),
        routine({ id: "sched-mismatched", prompt: "team-routine:alias-id" }),
      ],
      onRunNow: onRun,
      onDeleteScheduledRoutine: onDelete,
    });
    await settle();

    // Expect 4 cards: 2 separate schedules for release.toml, 1 unscheduled card for mismatched other.toml, 1 distinct inline card.
    const cards = Array.from(container.querySelectorAll("[data-team-routine-card]"));
    expect(cards).toHaveLength(4);
    const fileCard1 = container.querySelector("[data-team-routine-key='file-schedule:sched-file-1']")!;
    const fileCard2 = container.querySelector("[data-team-routine-key='file-schedule:sched-file-2']")!;
    const inlineCard = container.querySelector("[data-team-routine-key='inline:sched-inline-1']")!;
    const mismatchCard = container.querySelector("[data-team-routine-key='file:other.toml']")!;
    expect(fileCard1).not.toBeNull();
    expect(fileCard2).not.toBeNull();
    expect(inlineCard).not.toBeNull();
    expect(mismatchCard).not.toBeNull();
    expect(inlineCard.textContent).toContain("Inline Release");
    expect(button("Activate schedule", mismatchCard).disabled).toBe(true);

    await click(button("Run now", fileCard2));
    expect(onRun).toHaveBeenCalledWith("sched-file-2");

    // Inline DAG deletion requires explicit confirmation (cancel preserves, confirm deletes).
    await click(button("Remove", inlineCard));
    expect(onDelete).not.toHaveBeenCalled();
    expect(inlineCard.querySelector("[data-team-routine-delete-confirm]")).not.toBeNull();
    await click(button("Cancel", inlineCard));
    expect(onDelete).not.toHaveBeenCalled();
    expect(inlineCard.querySelector("[data-team-routine-delete-confirm]")).toBeNull();

    await click(button("Remove", inlineCard));
    await click(button("Confirm delete", inlineCard));
    expect(onDelete).toHaveBeenCalledWith("sched-inline-1");
  });

  it("loads cleanly under React StrictMode without stalling in loading state", async () => {
    const catalog = catalogWith([spec({ sourceFile: "release.toml" })]);
    mount(
      <StrictMode>
        <TeamRoutinesPanel
          catalog={catalog}
          routines={[]}
          bots={[]}
          locale="en"
          onCreateScheduledRoutine={vi.fn(async () => ({ ok: true as const }))}
          onToggleEnabled={vi.fn(async () => ({ ok: true as const }))}
          onRunNow={vi.fn(async () => ({ ok: true as const }))}
          onDeleteScheduledRoutine={vi.fn(async () => ({ ok: true as const }))}
        />
      </StrictMode>,
    );
    await settle();
    expect(container.querySelector("[data-team-routine-card='release']")).not.toBeNull();
  });

  it("moves between canvas steps and confirms keyboard deletion", async () => {
    renderPanel();
    await settle();
    await click(button("New team routine"));
    await click(button("Add step"));
    const first = container.querySelector<HTMLButtonElement>("[data-dag-step-key='1']")!;
    const second = container.querySelector<HTMLButtonElement>("[data-dag-step-key='2']")!;
    second.focus();
    act(() => second.dispatchEvent(new KeyboardEvent("keydown", { key: "ArrowLeft", bubbles: true })));
    expect(document.activeElement).toBe(first);
    expect(container.querySelector("[data-dag-inspector]")?.getAttribute("data-dag-inspector")).toBe("step-1");
    act(() => first.dispatchEvent(new KeyboardEvent("keydown", { key: "Delete", bubbles: true })));
    expect(container.textContent).toContain("Remove this step and its dependency links?");
    await click(button("Remove"));
    expect(container.querySelectorAll("[data-dag-step]")).toHaveLength(1);
  });
});
