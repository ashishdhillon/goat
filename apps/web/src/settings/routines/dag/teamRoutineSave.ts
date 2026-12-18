import type {
  ScheduledTaskSchedule,
  TeamRoutineDefinitionInput,
  TeamRoutineStepInput,
  TeamRoutineStepView,
} from "@goat2/contracts-rs";
import { webT } from "../../../i18n/index.ts";
import { newId } from "../../../host/client.ts";
import { serializeInlineTeamRoutinePrompt } from "../teamRoutinesClient.ts";
import {
  normalizeWeekdays,
  type CreateRoutineInput,
  type RoutineEntry,
  type RoutineSchedule,
  type RoutinesMutationResult,
} from "../types.ts";
import type { TeamRoutineV2CommandPort } from "./teamRoutinesV2Client.ts";

export function toRoutineSchedule(schedule: ScheduledTaskSchedule): RoutineSchedule {
  if (schedule.type === "interval") return { type: "interval", everyMs: schedule.everyMs };
  if (schedule.type === "fixed_time") {
    const weekdays = normalizeWeekdays(schedule.weekdays);
    return { type: "fixed_time", timeOfDay: schedule.timeOfDay, ...(weekdays ? { weekdays } : {}) };
  }
  return {
    type: "webhook",
    ...(schedule.signature?.secretSet !== undefined ? { signatureSet: schedule.signature.secretSet } : {}),
    ...(schedule.signature?.header !== undefined ? { signatureHeader: schedule.signature.header } : {}),
  };
}

function toWireSchedule(schedule: RoutineSchedule): ScheduledTaskSchedule {
  if (schedule.type === "interval") return { type: "interval", everyMs: schedule.everyMs };
  if (schedule.type === "fixed_time") {
    const weekdays = normalizeWeekdays(schedule.weekdays);
    return { type: "fixed_time", timeOfDay: schedule.timeOfDay, ...(weekdays ? { weekdays } : {}) };
  }
  return {
    type: "webhook",
    ...(schedule.signatureHeader
      ? { signature: { header: schedule.signatureHeader, secretSet: Boolean(schedule.signatureSet) } }
      : {}),
  };
}

export interface SaveTeamRoutineFlowInput {
  readonly id: string;
  readonly name: string;
  readonly schedule: RoutineSchedule;
  readonly maxParallelSteps: number;
  readonly steps: readonly TeamRoutineStepInput[];
  readonly v2?: TeamRoutineV2CommandPort | null;
  readonly onCreateScheduledRoutine: (input: CreateRoutineInput) => Promise<RoutinesMutationResult<RoutineEntry>>;
}

export type SaveTeamRoutineFlowResult = RoutinesMutationResult<RoutineEntry> & {
  /** Retries only the schedule create, with the same request key, so the host replays a create that applied. */
  readonly retryScheduling?: () => Promise<RoutinesMutationResult<RoutineEntry>>;
  /** Whether a separate v2 definition was saved before the schedule create failed. */
  readonly definitionSaved?: boolean;
};

async function createWithRetry(
  input: CreateRoutineInput,
  onCreateScheduledRoutine: SaveTeamRoutineFlowInput["onCreateScheduledRoutine"],
  definitionSaved: boolean,
): Promise<SaveTeamRoutineFlowResult> {
  const createSchedule = () => onCreateScheduledRoutine(input);
  const scheduled = await createSchedule();
  return scheduled.ok ? scheduled : { ...scheduled, retryScheduling: createSchedule, definitionSaved };
}

/** Bot-only routines retain the inline v1 scheduler format. Approval routines are durable v2 definitions. */
export async function saveTeamRoutineFlow({
  id,
  name,
  schedule,
  maxParallelSteps,
  steps,
  v2,
  onCreateScheduledRoutine,
}: SaveTeamRoutineFlowInput): Promise<SaveTeamRoutineFlowResult> {
  const hasApproval = steps.some((step) => step.kind === "approval");
  if (!hasApproval) {
    const prompt = serializeInlineTeamRoutinePrompt({
      id,
      name,
      enabled: true,
      schedule,
      maxParallelSteps,
      steps: steps.map((step) => {
        const { kind: _kind, approvalTimeoutMs: _approvalTimeoutMs, ...botStep } = step;
        return botStep as TeamRoutineStepView;
      }),
    });
    return createWithRetry({
      title: name,
      prompt,
      clientRequestId: newId(),
      enabled: true,
      schedule,
      notificationPolicy: "all_runs",
      boundThreadId: null,
    }, onCreateScheduledRoutine, false);
  }
  if (!v2) return { ok: false, message: webT("settings.routines.team.unavailable"), code: "unavailable" };
  const definition: TeamRoutineDefinitionInput = {
    id,
    name,
    enabled: true,
    schedule: toWireSchedule(schedule),
    maxParallelSteps,
    steps: steps.map((step) => ({ ...step })),
  };
  const saved = await v2.saveTeamRoutine(definition);
  if (!saved.ok) return { ok: false, message: saved.message, code: "error" };
  if (saved.value.formatVersion !== 2 || saved.value.routineId !== id) {
    return { ok: false, message: webT("settings.routines.team.actionFailed"), code: "error" };
  }
  return createWithRetry({
    title: name,
    prompt: `team-routine:v2/${id}`,
    teamRoutineV2Ref: id,
    clientRequestId: newId(),
    enabled: true,
    schedule,
    notificationPolicy: "all_runs",
    boundThreadId: null,
  }, onCreateScheduledRoutine, true);
}
