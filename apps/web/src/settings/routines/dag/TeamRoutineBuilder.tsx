import { useId, useRef, useState, type FormEvent } from "react";
import type { TeamRoutineStepInput } from "@goat2/contracts-rs";
import { HostErrorText } from "../../../i18n/HostErrorText";
import { useWebT } from "../../../i18n/index.ts";
import { text } from "../../../providers/ui.tsx";
import { useImeSafeFormProps } from "../../../ui-state/imeForm.ts";
import { disabledStyle, INPUT_STYLE, PRIMARY_BUTTON, SECONDARY_BUTTON, SELECT_STYLE } from "../../projects/styles.tsx";
import { computeTeamRoutineStages } from "../teamRoutinesClient.ts";
import {
  MIN_ROUTINE_INTERVAL_MS,
  validateTimeOfDay,
  type CreateRoutineInput,
  type RoutineBotOption,
  type RoutineEntry,
  type RoutineSchedule,
  type RoutinesMutationResult,
} from "../types.ts";
import { builderStepToView, newBuilderStep, type BuilderStep } from "./builderTypes.ts";
import { DagCanvas, type DagCanvasItem } from "./DagCanvas.tsx";
import { DagInspector } from "./DagInspector.tsx";
import { isDefinitiveScheduleFailure, type ScheduleActivations } from "./scheduleActivations.ts";
import { saveTeamRoutineFlow, type SaveTeamRoutineFlowResult } from "./teamRoutineSave.ts";
import type { TeamRoutineV2CommandPort } from "./teamRoutinesV2Client.ts";

const ERROR_STYLE = text(12, "var(--signal-danger)");

function safeTeamRoutineId(name: string, existingIds: ReadonlySet<string>): string {
  const normalized = name.trim().toLowerCase().replace(/[^a-z0-9_-]+/g, "-").replace(/^-+|-+$/g, "").slice(0, 64);
  const base = normalized || "team-routine";
  if (!existingIds.has(base)) return base;
  for (let suffix = 2; suffix < 10_000; suffix += 1) {
    const ending = `-${suffix}`;
    const candidate = `${base.slice(0, 64 - ending.length)}${ending}`;
    if (!existingIds.has(candidate)) return candidate;
  }
  return base;
}

function toInputStep(step: BuilderStep): TeamRoutineStepInput {
  const base = builderStepToView(step);
  if (step.kind === "approval") {
    return { ...base, kind: "approval", approvalTimeoutMs: Number(step.approvalWaitMinutes) * 60_000 };
  }
  return {
    ...base,
    kind: "bot",
    ...(step.timeoutSeconds.trim() ? { timeoutMs: Number(step.timeoutSeconds) * 1_000 } : {}),
    ...(step.gateScript.trim() ? { gateScript: step.gateScript.trim() } : {}),
    ...(step.gateTimeoutSeconds.trim() ? { gateTimeoutMs: Number(step.gateTimeoutSeconds) * 1_000 } : {}),
  };
}

interface TeamRoutineBuilderProps {
  readonly bots: readonly RoutineBotOption[];
  readonly existingIds: ReadonlySet<string>;
  readonly v2: TeamRoutineV2CommandPort | null;
  readonly v2Enabled: boolean;
  readonly activations: ScheduleActivations;
  readonly onCreateScheduledRoutine: (input: CreateRoutineInput) => Promise<RoutinesMutationResult<RoutineEntry>>;
  readonly onClose: () => void;
  readonly onSaved: () => void;
}

export function TeamRoutineBuilder({
  bots,
  existingIds,
  v2,
  v2Enabled,
  activations,
  onCreateScheduledRoutine,
  onClose,
  onSaved,
}: TeamRoutineBuilderProps) {
  const t = useWebT();
  const imeForm = useImeSafeFormProps();
  const idPrefix = useId();
  const nextStepKey = useRef(2);
  const savingRef = useRef(false);
  const [name, setName] = useState("");
  const [scheduleType, setScheduleType] = useState<"interval" | "fixed_time">("interval");
  const [intervalMinutes, setIntervalMinutes] = useState("60");
  const [timeOfDay, setTimeOfDay] = useState("09:00");
  const [maxParallelSteps, setMaxParallelSteps] = useState("2");
  const [steps, setSteps] = useState<readonly BuilderStep[]>([newBuilderStep(1, "step-1")]);
  const [selectedKey, setSelectedKey] = useState(1);
  const [confirmDeleteKey, setConfirmDeleteKey] = useState<number | null>(null);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [retryScheduling, setRetryScheduling] = useState<(() => Promise<RoutinesMutationResult<RoutineEntry>>) | null>(null);
  const [definitionSaved, setDefinitionSaved] = useState(false);
  const [forgetEarlier, setForgetEarlier] = useState<(() => void) | null>(null);
  const definitionDisabled = saving || retryScheduling !== null;
  const selected = steps.find((step) => step.key === selectedKey) ?? steps[0] ?? null;
  const items: readonly DagCanvasItem[] = steps.map((step) => ({ key: String(step.key), step: builderStepToView(step) }));

  const updateStep = (key: number, patch: Partial<Omit<BuilderStep, "key">>) => {
    setSteps((current) => current.map((step) => {
      if (step.key !== key) return step;
      if (patch.kind === "approval") {
        return {
          ...step,
          ...patch,
          botId: "",
          timeoutSeconds: "",
          gateScript: "",
          gateTimeoutSeconds: "",
          onFailure: step.onFailure === "continue" ? "abort" : step.onFailure,
        };
      }
      return { ...step, ...patch };
    }));
    setError(null);
  };

  const addStep = () => {
    const key = nextStepKey.current++;
    setSteps((current) => {
      let number = current.length + 1;
      while (current.some((step) => step.id === `step-${number}`)) number += 1;
      return [...current, newBuilderStep(key, `step-${number}`)];
    });
    setSelectedKey(key);
    setConfirmDeleteKey(null);
  };

  const removeStep = (key: number) => {
    const removed = steps.find((step) => step.key === key);
    const next = steps.filter((step) => step.key !== key).map((step) => ({
      ...step,
      dependsOn: step.dependsOn.filter((dependency) => dependency !== removed?.id),
    }));
    setSteps(next);
    setSelectedKey(next[0]?.key ?? 1);
    setConfirmDeleteKey(null);
  };

  const changeStepId = (key: number, id: string) => {
    setSteps((current) => {
      const previousId = current.find((step) => step.key === key)?.id;
      return current.map((step) => {
        if (step.key === key) return { ...step, id };
        if (!previousId || !step.dependsOn.includes(previousId)) return step;
        return { ...step, dependsOn: step.dependsOn.map((dependency) => dependency === previousId ? id : dependency) };
      });
    });
  };

  const toggleDependency = (key: number, dependency: string) => {
    setSteps((current) => current.map((step) => step.key === key
      ? {
          ...step,
          dependsOn: step.dependsOn.includes(dependency)
            ? step.dependsOn.filter((item) => item !== dependency)
            : [...step.dependsOn, dependency],
        }
      : step));
  };

  const submit = async (event: FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    if (savingRef.current) return;
    const performSave = async (operation: () => Promise<SaveTeamRoutineFlowResult>) => {
      savingRef.current = true;
      setSaving(true);
      await (async () => {
        try {
          const result = await operation();
          if (!result.ok) {
            setError(result.message || t("settings.routines.team.actionFailed"));
            if (result.definitionSaved) {
              setDefinitionSaved(true);
              onSaved();
            }
            const retry = result.retryScheduling;
            const forget = result.forgetEarlier;
            setForgetEarlier(forget ? () => forget : null);
            // Only an unconfirmed create locks the draft; a definite refusal leaves it editable.
            if (retry) setRetryScheduling(() => retry);
            else if (isDefinitiveScheduleFailure(result)) setRetryScheduling(null);
          } else {
            setRetryScheduling(null);
            setForgetEarlier(null);
            onSaved();
            onClose();
          }
        } catch {
          setError(t("settings.routines.team.actionFailed"));
        }
      })().finally(() => {
        savingRef.current = false;
        setSaving(false);
      });
    };
    if (retryScheduling) {
      await performSave(retryScheduling);
      return;
    }
    const trimmedName = name.trim();
    const wireSteps = steps.map(toInputStep);
    const ids = new Set(steps.map((step) => step.id));
    let nextError: string | null = null;
    let schedule: RoutineSchedule | null = null;
    if (!trimmedName) nextError = t("settings.routines.team.validationNameRequired");
    const invalidStep = steps.length === 0 || steps.length > 16 || steps.some((step) => {
      if (!/^[A-Za-z0-9_-]{1,64}$/.test(step.id) || !step.prompt.trim()) return true;
      if (step.dependsOn.some((dependency) => dependency === step.id || !ids.has(dependency))) return true;
      if (step.kind === "approval") {
        const wait = Number(step.approvalWaitMinutes);
        return !v2Enabled || !Number.isInteger(wait) || wait < 1 || wait > 10_080 || step.onFailure === "continue";
      }
      const timeout = step.timeoutSeconds.trim() ? Number(step.timeoutSeconds) : null;
      const gateTimeout = step.gateTimeoutSeconds.trim() ? Number(step.gateTimeoutSeconds) : null;
      return (timeout !== null && (!Number.isInteger(timeout) || timeout < 1 || timeout > 600)) ||
        (gateTimeout !== null && (!Number.isFinite(gateTimeout) || gateTimeout < 0.1 || gateTimeout > 120)) ||
        (step.gateScript.trim().length > 4_000);
    });
    if (!nextError && invalidStep) nextError = t("settings.routines.team.validationStepInvalid");
    if (!nextError && ids.size !== steps.length) nextError = t("settings.routines.team.validationDuplicateStep");
    if (!nextError && computeTeamRoutineStages(steps.map(builderStepToView)).hasCycle) {
      nextError = t("settings.routines.team.validationCycle");
    }
    if (scheduleType === "interval") {
      const minutes = Number(intervalMinutes.trim());
      if (!Number.isInteger(minutes) || minutes < 1) {
        if (!nextError) nextError = t("settings.routines.intervalInvalidError");
      } else schedule = { type: "interval", everyMs: Math.max(MIN_ROUTINE_INTERVAL_MS, minutes * 60_000) };
    } else {
      const normalizedTime = validateTimeOfDay(timeOfDay);
      if (!normalizedTime) {
        if (!nextError) nextError = t("settings.routines.timeInvalidError");
      } else schedule = { type: "fixed_time", timeOfDay: normalizedTime };
    }
    const parallel = Number(maxParallelSteps);
    if (!Number.isInteger(parallel) || parallel < 1 || parallel > 4) {
      if (!nextError) nextError = t("settings.routines.team.validationStepInvalid");
    }
    setError(nextError);
    if (nextError || !schedule) return;
    await performSave(() => saveTeamRoutineFlow({
      id: safeTeamRoutineId(trimmedName, existingIds),
      name: trimmedName,
      schedule,
      maxParallelSteps: parallel,
      steps: wireSteps,
      v2,
      activations,
      onCreateScheduledRoutine,
    }));
  };

  return (
    <section aria-label={t("settings.routines.team.builderTitle")} data-team-routine-builder="" className="dag-builder">
      <form {...imeForm} noValidate onSubmit={(event) => void submit(event)} className="dag-builder-form">
        <div className="dag-builder-fields">
          <label className="dag-field" htmlFor={`${idPrefix}-name`}>{t("settings.routines.team.builderNameLabel")}
            <input id={`${idPrefix}-name`} value={name} disabled={definitionDisabled} onChange={(event) => setName(event.target.value)} style={INPUT_STYLE} />
          </label>
          <label className="dag-field" htmlFor={`${idPrefix}-schedule`}>{t("settings.routines.scheduleTypeFieldLabel")}
            <select id={`${idPrefix}-schedule`} className="goat2-select" value={scheduleType} disabled={definitionDisabled} onChange={(event) => setScheduleType(event.target.value as typeof scheduleType)} style={SELECT_STYLE}>
              <option value="interval">{t("settings.routines.scheduleTypes.interval")}</option>
              <option value="fixed_time">{t("settings.routines.scheduleTypes.fixedTime")}</option>
            </select>
          </label>
          {scheduleType === "interval" ? (
            <label className="dag-field" htmlFor={`${idPrefix}-interval`}>{t("settings.routines.intervalMinutesLabel")}
              <input id={`${idPrefix}-interval`} type="number" min="1" value={intervalMinutes} disabled={definitionDisabled} onChange={(event) => setIntervalMinutes(event.target.value)} style={INPUT_STYLE} />
            </label>
          ) : (
            <label className="dag-field" htmlFor={`${idPrefix}-time`}>{t("settings.routines.timeOfDayLabel")}
              <input id={`${idPrefix}-time`} type="time" value={timeOfDay} disabled={definitionDisabled} onChange={(event) => setTimeOfDay(event.target.value)} style={INPUT_STYLE} />
            </label>
          )}
          <label className="dag-field" htmlFor={`${idPrefix}-parallel`}>{t("settings.routines.team.builderParallelLabel")}
            <input id={`${idPrefix}-parallel`} type="number" min="1" max="4" value={maxParallelSteps} disabled={definitionDisabled} onChange={(event) => setMaxParallelSteps(event.target.value)} style={INPUT_STYLE} />
          </label>
        </div>
        <div className="dag-inspector-header">
          <h3 className="dag-inspector-title">{t("settings.routines.team.builderStepsHeading")}</h3>
          <button type="button" disabled={definitionDisabled || steps.length >= 16} onClick={addStep} style={{ ...SECONDARY_BUTTON, ...disabledStyle(definitionDisabled || steps.length >= 16) }}>
            {t("settings.routines.team.builderAddStep")}
          </button>
        </div>
        {confirmDeleteKey !== null ? (
          <div className="dag-delete-confirm" role="region" aria-label={t("settings.routines.team.dag.deleteStepConfirm")}>
            <span>{t("settings.routines.team.dag.deleteStepConfirm")}</span>
            <button type="button" disabled={definitionDisabled} onClick={() => removeStep(confirmDeleteKey)} style={SECONDARY_BUTTON}>{t("settings.routines.team.builderRemoveStep")}</button>
            <button type="button" onClick={() => setConfirmDeleteKey(null)} style={SECONDARY_BUTTON}>{t("settings.routines.cancelButton")}</button>
          </div>
        ) : null}
        <div className="dag-editor-grid">
          <div className="dag-canvas-tray">
            <DagCanvas
              items={items}
              bots={bots}
              selectedKey={String(selectedKey)}
              onSelect={(key) => setSelectedKey(Number(key))}
              {...(definitionDisabled ? {} : { onRemove: (key: string) => setConfirmDeleteKey(Number(key)) })}
            />
          </div>
          {selected ? (
            <DagInspector
              step={selected}
              steps={steps}
              bots={bots}
              allowApproval={v2Enabled}
              disabled={definitionDisabled}
              onChange={(patch) => updateStep(selected.key, patch)}
              onChangeId={(id) => changeStepId(selected.key, id)}
              onToggleDependency={(id) => toggleDependency(selected.key, id)}
            />
          ) : null}
        </div>
        {error || retryScheduling ? (
          <div role="alert" style={ERROR_STYLE}>
            {retryScheduling && definitionSaved ? <div>{t("settings.routines.team.scheduleCreateFailedDefinitionSaved")}</div> : null}
            {error ? <HostErrorText message={error} /> : null}
            {forgetEarlier ? (
              <button
                type="button"
                onClick={() => {
                  forgetEarlier();
                  setForgetEarlier(null);
                  setError(null);
                }}
                style={SECONDARY_BUTTON}
              >
                {t("settings.routines.team.forgetEarlierRequest")}
              </button>
            ) : null}
          </div>
        ) : null}
        <div className="dag-inspector-header">
          <button type="submit" disabled={saving} style={{ ...PRIMARY_BUTTON, ...disabledStyle(saving) }}>
            {saving
              ? t(retryScheduling ? "settings.routines.team.builderRetryingScheduleButton" : "settings.routines.team.builderSavingButton")
              : t(retryScheduling ? "settings.routines.team.builderRetryScheduleButton" : "settings.routines.team.builderSaveButton")}
          </button>
          <button type="button" disabled={saving} onClick={onClose} style={SECONDARY_BUTTON}>{t("settings.routines.team.closeBuilderButton")}</button>
        </div>
      </form>
    </section>
  );
}
