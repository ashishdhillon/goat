import { useRef, useState } from "react";
import type { TeamRoutineView } from "@goat2/contracts-rs";
import { HostErrorText } from "../../../i18n/HostErrorText";
import { useWebT, type WebLocale } from "../../../i18n/index.ts";
import { INK, MUTED, text } from "../../../providers/ui.tsx";
import {
  disabledStyle,
  PRIMARY_BUTTON,
  SECONDARY_BUTTON,
  StatusPill,
  SUBTLE_BOX_STYLE,
} from "../../projects/styles.tsx";
import {
  formatRoutineSchedule,
  type CreateRoutineInput,
  type RoutineBotOption,
  type RoutineEntry,
  type RoutinesMutationResult,
} from "../types.ts";
import { DagCanvas } from "./DagCanvas.tsx";
import type { ScheduleActivations } from "./scheduleActivations.ts";
import { toRoutineSchedule } from "./teamRoutineSave.ts";
import type { TeamRoutineV2CommandPort } from "./teamRoutinesV2Client.ts";
import { createTeamRoutineRunsStore, TeamRoutineRunsDrawer, type TeamRoutineRunsStore } from "./TeamRoutineRunsDrawer.tsx";

const ERROR_STYLE = text(12, "var(--signal-danger)");
const DANGER_BUTTON = { ...SECONDARY_BUTTON, color: "var(--signal-danger)" };

export interface TeamRoutineDisplay {
  readonly key: string;
  readonly spec: TeamRoutineView;
  readonly scheduledRoutine: RoutineEntry | null;
  readonly inline: boolean;
  readonly resolvableFile: boolean;
}

interface TeamRoutineCardProps {
  readonly display: TeamRoutineDisplay;
  readonly bots: readonly RoutineBotOption[];
  readonly locale: WebLocale;
  readonly v2: TeamRoutineV2CommandPort | null;
  readonly v2Enabled: boolean;
  readonly activations: ScheduleActivations;
  readonly onCreateScheduledRoutine: (input: CreateRoutineInput) => Promise<RoutinesMutationResult<RoutineEntry>>;
  readonly onToggleEnabled: (id: string, enabled: boolean) => Promise<RoutinesMutationResult<RoutineEntry>>;
  readonly onRunNow: (id: string) => Promise<RoutinesMutationResult<RoutineEntry>>;
  readonly onDeleteScheduledRoutine: (id: string) => Promise<RoutinesMutationResult>;
  readonly onDeleteDefinition: (spec: TeamRoutineView, force?: boolean) => Promise<RoutinesMutationResult>;
}

export function TeamRoutineCard({
  display,
  bots,
  locale,
  v2,
  v2Enabled,
  activations,
  onCreateScheduledRoutine,
  onToggleEnabled,
  onRunNow,
  onDeleteScheduledRoutine,
  onDeleteDefinition,
}: TeamRoutineCardProps) {
  const t = useWebT();
  const { spec, scheduledRoutine, inline } = display;
  const [pending, setPending] = useState<"schedule" | "run" | "toggle" | "remove" | "definition" | null>(null);
  const [confirmingDelete, setConfirmingDelete] = useState(false);
  const [confirmingDefinition, setConfirmingDefinition] = useState(false);
  const [forceDefinitionDelete, setForceDefinitionDelete] = useState(false);
  const [actionError, setActionError] = useState<string | null>(null);
  const [forgetEarlier, setForgetEarlier] = useState<(() => void) | null>(null);
  const [runsStore, setRunsStore] = useState<TeamRoutineRunsStore | null>(null);
  const pendingRef = useRef(false);
  const busy = pending !== null;
  const running = scheduledRoutine?.lastRunStatus === "running";
  const hasApproval = spec.steps.some((step) => step.kind === "approval");
  const approvalVisible = !hasApproval || v2Enabled;

  const perform = async (kind: NonNullable<typeof pending>) => {
    if (pendingRef.current) return;
    pendingRef.current = true;
    setPending(kind);
    setActionError(null);
    await (async () => {
      try {
        let result: RoutinesMutationResult<RoutineEntry> | RoutinesMutationResult;
        if (kind === "definition") {
          result = await onDeleteDefinition(spec, forceDefinitionDelete);
          if (!result.ok && result.reason === "scheduled_task_busy" && result.message.toLowerCase().includes("schedule")) {
            setForceDefinitionDelete(true);
            return;
          }
        } else if (kind === "schedule") {
          const v2Reference = spec.formatVersion === 2;
          // The same request as the builder's unconfirmed one for this routine, so a retry never creates twice.
          const activation = await activations.activate(`${v2Reference ? "v2" : "v1"}:${spec.id}`, () => ({
            title: spec.name,
            prompt: v2Reference ? `team-routine:v2/${spec.id}` : `team-routine:${spec.id}`,
            ...(v2Reference ? { teamRoutineV2Ref: spec.id } : {}),
            enabled: spec.enabled,
            schedule: toRoutineSchedule(spec.schedule),
            notificationPolicy: "all_runs",
            boundThreadId: null,
          }), onCreateScheduledRoutine);
          const forget = activation.forgetEarlier;
          setForgetEarlier(forget ? () => forget : null);
          result = activation;
        } else if (scheduledRoutine) {
          if (kind === "run") result = await onRunNow(scheduledRoutine.id);
          else if (kind === "toggle") result = await onToggleEnabled(scheduledRoutine.id, !scheduledRoutine.enabled);
          else result = await onDeleteScheduledRoutine(scheduledRoutine.id);
        } else return;
        if (!result.ok) setActionError(result.message || t("settings.routines.team.actionFailed"));
        else if (kind === "remove") setConfirmingDelete(false);
        else if (kind === "definition") {
          setConfirmingDefinition(false);
          setForceDefinitionDelete(false);
        }
      } catch {
        setActionError(t("settings.routines.team.actionFailed"));
      }
    })().finally(() => {
      pendingRef.current = false;
      setPending(null);
    });
  };

  const openRuns = () => {
    if (!v2) return;
    const store = createTeamRoutineRunsStore(v2, spec.id);
    setRunsStore(store);
    void store.refresh();
  };
  const closeRuns = () => {
    runsStore?.dispose();
    setRunsStore(null);
  };
  const sourceLabel = inline
    ? t("settings.routines.team.sourceInline")
    : scheduledRoutine
      ? t("settings.routines.team.sourceScheduled")
      : t("settings.routines.team.sourceUnscheduled");

  return (
    <article
      aria-label={spec.name}
      data-team-routine-card={spec.id}
      data-team-routine-key={display.key}
      data-scheduled-task-id={scheduledRoutine?.id}
      className="dag-routine-card"
    >
      <div className="dag-routine-header">
        <div className="dag-routine-summary">
          <div style={text(14, INK, 600)}>{spec.name}</div>
          <div className="dag-routine-badges">
            <StatusPill label={formatRoutineSchedule(scheduledRoutine ? scheduledRoutine.schedule : toRoutineSchedule(spec.schedule), locale)} />
            <StatusPill label={sourceLabel} tone={scheduledRoutine ? "ready" : "muted"} />
            {spec.sourceFile ? <StatusPill label={t("settings.routines.team.sourceFile", { file: spec.sourceFile })} /> : null}
            <StatusPill label={t("settings.routines.team.parallelBadge", { count: spec.maxParallelSteps })} />
            <StatusPill label={t("settings.routines.team.stepsBadge", { count: spec.steps.length })} />
            {spec.gateScript ? <StatusPill label={t("settings.routines.gate.configuredBadge")} /> : null}
          </div>
        </div>
        <div className="dag-routine-actions">
          {v2Enabled && v2 && spec.formatVersion === 2 ? (
            <button type="button" onClick={openRuns} style={SECONDARY_BUTTON}>{t("settings.routines.team.runs.open")}</button>
          ) : null}
          {scheduledRoutine ? (
            <>
              <button type="button" disabled={busy || running} onClick={() => void perform("run")} style={{ ...SECONDARY_BUTTON, ...disabledStyle(busy || running) }}>
                {pending === "run" ? t("settings.routines.team.runningButton") : t("settings.routines.team.runNowButton")}
              </button>
              <button type="button" disabled={busy} onClick={() => void perform("toggle")} style={{ ...SECONDARY_BUTTON, ...disabledStyle(busy) }}>
                {scheduledRoutine.enabled ? t("settings.routines.team.pauseButton") : t("settings.routines.team.resumeButton")}
              </button>
              <button
                type="button"
                disabled={busy}
                onClick={() => inline ? setConfirmingDelete(true) : void perform("remove")}
                style={{ ...SECONDARY_BUTTON, ...disabledStyle(busy) }}
              >
                {t("settings.routines.team.removeScheduleButton")}
              </button>
            </>
          ) : (
            <button type="button" disabled={busy || !display.resolvableFile || !approvalVisible} onClick={() => void perform("schedule")} style={{ ...PRIMARY_BUTTON, ...disabledStyle(busy || !display.resolvableFile || !approvalVisible) }}>
              {pending === "schedule" ? t("settings.routines.team.schedulingButton") : t("settings.routines.team.scheduleButton")}
            </button>
          )}
          {v2Enabled && v2 && !inline ? (
            <button type="button" disabled={busy} onClick={() => {
              setForceDefinitionDelete(false);
              setConfirmingDefinition(true);
            }} style={{ ...DANGER_BUTTON, ...disabledStyle(busy) }}>
              {t("settings.routines.team.deleteDefinition")}
            </button>
          ) : null}
        </div>
      </div>

      {confirmingDelete && inline && scheduledRoutine ? (
        <div role="region" aria-label={t("settings.routines.confirmDeleteButton")} data-team-routine-delete-confirm="" style={SUBTLE_BOX_STYLE}>
          <div style={text(12, INK)}>{t("settings.routines.deleteConfirmPrompt", { title: spec.name })}</div>
          <div className="dag-routine-actions">
            <button type="button" disabled={busy} onClick={() => void perform("remove")} style={DANGER_BUTTON}>
              {pending === "remove" ? t("settings.routines.deletingButton") : t("settings.routines.confirmDeleteButton")}
            </button>
            <button type="button" disabled={busy} onClick={() => setConfirmingDelete(false)} style={SECONDARY_BUTTON}>{t("settings.routines.cancelButton")}</button>
          </div>
        </div>
      ) : null}
      {confirmingDefinition ? (
        <div className="dag-delete-confirm" role="region" aria-label={t("settings.routines.team.deleteDefinitionConfirm")}>
          <span>{t(forceDefinitionDelete
            ? "settings.routines.team.deleteDefinitionSchedulesConfirm"
            : "settings.routines.team.deleteDefinitionConfirm")}</span>
          <button type="button" disabled={busy} onClick={() => void perform("definition")} style={DANGER_BUTTON}>
            {pending === "definition" ? t("settings.routines.deletingButton") : t("settings.routines.team.confirmDeleteDefinition")}
          </button>
          <button type="button" disabled={busy} onClick={() => {
            setConfirmingDefinition(false);
            setForceDefinitionDelete(false);
          }} style={SECONDARY_BUTTON}>{t("settings.routines.cancelButton")}</button>
        </div>
      ) : null}
      {actionError ? (
        <div role="alert" style={ERROR_STYLE}>
          <HostErrorText message={actionError} />
          {forgetEarlier ? (
            <button
              type="button"
              onClick={() => {
                forgetEarlier();
                setForgetEarlier(null);
                setActionError(null);
              }}
              style={SECONDARY_BUTTON}
            >
              {t("settings.routines.team.forgetEarlierRequest")}
            </button>
          ) : null}
        </div>
      ) : null}
      {approvalVisible ? (
        <DagCanvas items={spec.steps.map((step) => ({ key: step.id, step }))} bots={bots} />
      ) : (
        <div role="status" style={text(12, MUTED)}>{t("settings.routines.team.v2Unavailable")}</div>
      )}
      {runsStore ? <TeamRoutineRunsDrawer store={runsStore} routineName={spec.name} locale={locale} onClose={closeRuns} /> : null}
    </article>
  );
}
