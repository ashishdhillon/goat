import type {
  TeamRoutineApprovalDecision,
  TeamRoutineDefinitionInput,
  TeamRoutineDeleteReceipt,
  TeamRoutineRestoreResult,
  TeamRoutineRunSummaryView,
  TeamRoutineSaveResult,
} from "@goat2/contracts-rs";
import type { HostClient } from "../../../host/client.ts";
import type { CommandResult } from "../../../host/wire.ts";
import { webT } from "../../../i18n/index.ts";

export type TeamRoutineV2Result<T> =
  | { readonly ok: true; readonly value: T }
  | { readonly ok: false; readonly message: string; readonly reason?: string };

export interface DecideTeamRoutineApprovalInput {
  readonly runId: string;
  readonly stepId: string;
  readonly approvalRequestId: string;
  readonly decision: TeamRoutineApprovalDecision;
  readonly expectedRevision: number;
}

export interface TeamRoutineV2CommandPort {
  saveTeamRoutine(
    definition: TeamRoutineDefinitionInput,
    replace?: boolean,
  ): Promise<TeamRoutineV2Result<TeamRoutineSaveResult>>;
  listTeamRoutineRuns(routineId?: string): Promise<TeamRoutineV2Result<readonly TeamRoutineRunSummaryView[]>>;
  decideTeamRoutineApproval(
    input: DecideTeamRoutineApprovalInput,
  ): Promise<TeamRoutineV2Result<TeamRoutineRunSummaryView>>;
  deleteTeamRoutine(routineId: string, force?: boolean): Promise<TeamRoutineV2Result<TeamRoutineDeleteReceipt>>;
  restoreTeamRoutine(receiptId: string): Promise<TeamRoutineV2Result<TeamRoutineRestoreResult>>;
}

function failure(result: CommandResult): { ok: false; message: string; reason?: string } {
  return {
    ok: false,
    message: result.error?.message ?? webT("settings.routines.team.actionFailed"),
    ...(result.error?.reason ? { reason: result.error.reason } : {}),
  };
}

function unavailable(): { ok: false; message: string; reason: string } {
  return { ok: false, message: webT("settings.routines.team.unavailable"), reason: "not_connected" };
}

function unexpected(): { ok: false; message: string; reason: string } {
  return { ok: false, message: webT("settings.routines.team.actionFailed"), reason: "unexpected_payload" };
}

export function createTeamRoutinesV2Client(client: HostClient | null): TeamRoutineV2CommandPort {
  const command = async <T>(
    body: Parameters<HostClient["command"]>[0],
    read: (value: unknown) => T | null,
  ): Promise<TeamRoutineV2Result<T>> => {
    if (!client || client.getSnapshot().connection !== "open") return unavailable();
    try {
      const result = await client.command(body);
      if (!result.ok) return failure(result);
      const value = read(result.value);
      return value === null ? unexpected() : { ok: true, value };
    } catch (error) {
      return {
        ok: false,
        message: error instanceof Error ? error.message : webT("settings.routines.team.actionFailed"),
        reason: "request_failed",
      };
    }
  };

  return {
    saveTeamRoutine: (definition, replace) => command(
      { type: "save_team_routine", definition, ...(replace !== undefined ? { replace } : {}) },
      (value) => {
        if (typeof value !== "object" || value === null) return null;
        const saved = (value as { teamRoutineSaved?: unknown }).teamRoutineSaved;
        if (typeof saved !== "object" || saved === null) return null;
        const candidate = saved as Partial<TeamRoutineSaveResult>;
        return typeof candidate.routineId === "string" &&
          (candidate.formatVersion === 1 || candidate.formatVersion === 2)
          ? candidate as TeamRoutineSaveResult
          : null;
      },
    ),
    listTeamRoutineRuns: (routineId) => command(
      { type: "list_team_routine_runs", ...(routineId ? { routineId } : {}) },
      (value) => {
        if (typeof value !== "object" || value === null) return null;
        const result = (value as { teamRoutineRuns?: unknown }).teamRoutineRuns;
        if (typeof result !== "object" || result === null) return null;
        const runs = (result as { runs?: unknown }).runs;
        return Array.isArray(runs) ? runs as TeamRoutineRunSummaryView[] : null;
      },
    ),
    decideTeamRoutineApproval: (input) => command(
      { type: "decide_team_routine_approval", ...input },
      (value) => {
        if (typeof value !== "object" || value === null) return null;
        const run = (value as { teamRoutineRun?: unknown }).teamRoutineRun;
        return typeof run === "object" && run !== null ? run as TeamRoutineRunSummaryView : null;
      },
    ),
    deleteTeamRoutine: (routineId, force) => command(
      { type: "delete_team_routine", routineId, ...(force !== undefined ? { force } : {}) },
      (value) => {
        if (typeof value !== "object" || value === null) return null;
        const receipt = (value as { teamRoutineDeleted?: unknown }).teamRoutineDeleted;
        return typeof receipt === "object" && receipt !== null ? receipt as TeamRoutineDeleteReceipt : null;
      },
    ),
    restoreTeamRoutine: (receiptId) => command(
      { type: "restore_team_routine", receiptId },
      (value) => {
        if (typeof value !== "object" || value === null) return null;
        const restored = (value as { teamRoutineRestored?: unknown }).teamRoutineRestored;
        return typeof restored === "object" && restored !== null ? restored as TeamRoutineRestoreResult : null;
      },
    ),
  };
}
