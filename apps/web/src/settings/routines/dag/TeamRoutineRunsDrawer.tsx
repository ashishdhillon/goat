import { useSyncExternalStore } from "react";
import type {
  TeamRoutineApprovalDecision,
  TeamRoutineRunStatus,
  TeamRoutineRunStepStatus,
  TeamRoutineRunSummaryView,
} from "@goat2/contracts-rs";
import { useWebT, type WebLocale } from "../../../i18n/index.ts";
import { disabledStyle, PRIMARY_BUTTON, SECONDARY_BUTTON } from "../../projects/styles.tsx";
import type { TeamRoutineV2CommandPort } from "./teamRoutinesV2Client.ts";

export interface TeamRoutineRunsSnapshot {
  readonly status: "loading" | "ready" | "error";
  readonly runs: readonly TeamRoutineRunSummaryView[];
  readonly decidingKey: string | null;
  readonly message: "decisionConflict" | "decisionFailed" | "refreshFailed" | null;
}

export interface TeamRoutineRunsStore {
  subscribe(listener: () => void): () => void;
  getSnapshot(): TeamRoutineRunsSnapshot;
  refresh(): Promise<void>;
  decide(runId: string, stepId: string, decision: TeamRoutineApprovalDecision): Promise<void>;
  dispose(): void;
}

function optimisticDecision(
  run: TeamRoutineRunSummaryView,
  stepId: string,
  decision: TeamRoutineApprovalDecision,
): TeamRoutineRunSummaryView {
  return {
    ...run,
    status: decision === "approved" ? "running" : "failed",
    steps: run.steps.map((step) => step.stepId !== stepId ? step : {
      ...step,
      status: decision === "approved" ? "running" : "approval_rejected",
      ...(step.approval ? { approval: { ...step.approval, decision } } : {}),
    }),
  };
}

/** Explicitly refreshed run state. Decisions are optimistic only on their own step and roll back before reload. */
export function createTeamRoutineRunsStore(
  client: TeamRoutineV2CommandPort,
  routineId: string,
): TeamRoutineRunsStore {
  let snapshot: TeamRoutineRunsSnapshot = { status: "loading", runs: [], decidingKey: null, message: null };
  let disposed = false;
  let generation = 0;
  const listeners = new Set<() => void>();
  const emit = (next: TeamRoutineRunsSnapshot) => {
    snapshot = next;
    for (const listener of listeners) listener();
  };

  const refresh = async () => {
    const token = ++generation;
    if (snapshot.runs.length === 0) emit({ ...snapshot, status: "loading", message: null });
    const result = await client.listTeamRoutineRuns(routineId);
    if (disposed || token !== generation) return;
    if (result.ok) emit({ ...snapshot, status: "ready", runs: result.value, message: null });
    else emit({ ...snapshot, status: "error", message: "refreshFailed" });
  };

  return {
    subscribe(listener) {
      listeners.add(listener);
      return () => listeners.delete(listener);
    },
    getSnapshot: () => snapshot,
    refresh,
    async decide(runId, stepId, decision) {
      if (snapshot.decidingKey) return;
      const run = snapshot.runs.find((candidate) => candidate.runId === runId);
      const step = run?.steps.find((candidate) => candidate.stepId === stepId);
      const approval = step?.approval;
      if (!run || !step || !approval || step.status !== "waiting_approval") return;
      const previousRuns = snapshot.runs;
      const key = `${runId}:${stepId}`;
      emit({
        ...snapshot,
        runs: snapshot.runs.map((candidate) => candidate.runId === runId
          ? optimisticDecision(candidate, stepId, decision)
          : candidate),
        decidingKey: key,
        message: null,
      });
      try {
        const result = await client.decideTeamRoutineApproval({
          runId,
          stepId,
          approvalRequestId: approval.approvalRequestId,
          decision,
          expectedRevision: run.revision,
        });
        if (disposed) return;
        if (!result.ok || result.value.revision <= run.revision) {
          const conflict = !result.ok && (result.reason === "scheduled_task_busy" || result.reason === "idempotency_conflict");
          const message = conflict
            ? "decisionConflict"
            : !result.ok
              ? "decisionFailed"
              : "decisionConflict";
          emit({
            ...snapshot,
            runs: previousRuns,
            message,
          });
          await refresh();
          if (!disposed && snapshot.message === null) emit({ ...snapshot, message });
          return;
        }
        emit({
          ...snapshot,
          status: "ready",
          runs: snapshot.runs.map((candidate) => candidate.runId === runId ? result.value : candidate),
          message: null,
        });
        await refresh();
      } finally {
        if (!disposed) emit({ ...snapshot, decidingKey: null });
      }
    },
    dispose() {
      disposed = true;
      generation += 1;
      listeners.clear();
    },
  };
}

function timeLabel(ms: number, locale: WebLocale): string {
  return new Intl.DateTimeFormat(locale, { dateStyle: "medium", timeStyle: "short" }).format(new Date(ms));
}

interface TeamRoutineRunsDrawerProps {
  readonly store: TeamRoutineRunsStore;
  readonly routineName: string;
  readonly locale: WebLocale;
  readonly onClose: () => void;
}

export function TeamRoutineRunsDrawer({ store, routineName, locale, onClose }: TeamRoutineRunsDrawerProps) {
  const t = useWebT();
  const state = useSyncExternalStore(store.subscribe, store.getSnapshot);
  const runStatus = (status: TeamRoutineRunStatus) => t(`settings.routines.team.runs.runStatus.${status}`);
  const stepStatus = (status: TeamRoutineRunStepStatus) => t(`settings.routines.team.runs.stepStatus.${status}`);
  const message = state.message === "decisionConflict"
    ? t("settings.routines.team.runs.decisionConflict")
    : state.message === "decisionFailed"
      ? t("settings.routines.team.runs.decisionFailed")
      : state.message === "refreshFailed"
        ? t("settings.routines.team.runs.refreshFailed")
        : null;

  return (
    <aside className="dag-runs-drawer" role="dialog" aria-label={t("settings.routines.team.runs.title", { name: routineName })}>
      <div className="dag-drawer-header">
        <h3 className="dag-drawer-title">{t("settings.routines.team.runs.title", { name: routineName })}</h3>
        <button type="button" onClick={onClose} style={SECONDARY_BUTTON}>{t("settings.routines.team.runs.close")}</button>
      </div>
      <div>
        <button type="button" disabled={state.status === "loading"} onClick={() => void store.refresh()} style={SECONDARY_BUTTON}>
          {state.status === "loading" ? t("settings.routines.team.runs.refreshing") : t("settings.routines.team.runs.refresh")}
        </button>
      </div>
      {message ? <div className="dag-drawer-message" role="alert">{message}</div> : null}
      {state.status === "loading" && state.runs.length === 0 ? (
        <div role="status" className="dag-drawer-message">{t("settings.routines.team.runs.loading")}</div>
      ) : state.runs.length === 0 ? (
        <div className="dag-drawer-message">{t("settings.routines.team.runs.empty")}</div>
      ) : (
        <div className="dag-run-list">
          {state.runs.map((run) => (
            <section className="dag-run" key={run.runId} data-team-routine-run={run.runId} data-revision={run.revision}>
              <div className="dag-run-header">
                <span className="dag-inspector-title">{timeLabel(run.startedAtMs, locale)}</span>
                <span className="dag-step-owner">{runStatus(run.status)}</span>
              </div>
              <ol className="dag-run-steps">
                {run.steps.map((step) => {
                  const key = `${run.runId}:${step.stepId}`;
                  const deciding = state.decidingKey === key;
                  const waitingApproval = step.status === "waiting_approval" || deciding ? step.approval : undefined;
                  return (
                    <li key={step.stepId}>
                      <div className="dag-run-step" data-status={step.status}>
                        <span className="dag-step-id">{step.stepId}</span>
                        <span>{stepStatus(step.status)}</span>
                        {step.reason ? <span>{step.reason}</span> : null}
                      </div>
                      {waitingApproval ? (
                        <div className="dag-approval" data-team-routine-approval={step.stepId}>
                          <div className="dag-approval-question">{waitingApproval.question}</div>
                          <div className="dag-approval-expiry">
                            {t("settings.routines.team.runs.expires", { time: timeLabel(waitingApproval.expiresAtMs, locale) })}
                          </div>
                          <div className="dag-approval-actions">
                            <button
                              type="button"
                              disabled={state.decidingKey !== null}
                              onClick={() => void store.decide(run.runId, step.stepId, "approved")}
                              style={{ ...PRIMARY_BUTTON, ...disabledStyle(state.decidingKey !== null) }}
                            >
                              {deciding ? t("settings.routines.team.runs.deciding") : t("settings.routines.team.runs.approve")}
                            </button>
                            <button
                              type="button"
                              disabled={state.decidingKey !== null}
                              onClick={() => void store.decide(run.runId, step.stepId, "rejected")}
                              style={{ ...SECONDARY_BUTTON, ...disabledStyle(state.decidingKey !== null) }}
                            >
                              {deciding ? t("settings.routines.team.runs.deciding") : t("settings.routines.team.runs.reject")}
                            </button>
                          </div>
                        </div>
                      ) : null}
                    </li>
                  );
                })}
              </ol>
            </section>
          ))}
        </div>
      )}
    </aside>
  );
}
