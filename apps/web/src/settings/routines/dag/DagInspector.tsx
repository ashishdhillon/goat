import { useId } from "react";
import type { TeamRoutineStepFailurePolicy, TeamRoutineStepKind } from "@goat2/contracts-rs";
import { useWebT } from "../../../i18n/index.ts";
import { INPUT_STYLE, SELECT_STYLE } from "../../projects/styles.tsx";
import type { RoutineBotOption } from "../types.ts";
import type { BuilderStep } from "./builderTypes.ts";

interface DagInspectorProps {
  readonly step: BuilderStep;
  readonly steps: readonly BuilderStep[];
  readonly bots: readonly RoutineBotOption[];
  readonly allowApproval: boolean;
  readonly disabled: boolean;
  readonly onChange: (patch: Partial<Omit<BuilderStep, "key">>) => void;
  readonly onChangeId: (id: string) => void;
  readonly onToggleDependency: (id: string) => void;
}

export function DagInspector({
  step,
  steps,
  bots,
  allowApproval,
  disabled,
  onChange,
  onChangeId,
  onToggleDependency,
}: DagInspectorProps) {
  const t = useWebT();
  const prefix = useId();
  const approval = step.kind === "approval";
  const otherSteps = steps.filter((candidate) => candidate.key !== step.key && candidate.id.length > 0);

  return (
    <aside className="dag-inspector" data-dag-inspector={step.id} aria-label={t("settings.routines.team.dag.inspectorTitle")}>
      <div className="dag-inspector-header">
        <h3 className="dag-inspector-title">{t("settings.routines.team.dag.inspectorTitle")}</h3>
      </div>
      <label className="dag-field" htmlFor={`${prefix}-id`}>
        {t("settings.routines.team.builderStepIdLabel")}
        <input
          id={`${prefix}-id`}
          value={step.id}
          disabled={disabled}
          maxLength={64}
          onChange={(event) => onChangeId(event.target.value)}
          style={INPUT_STYLE}
        />
      </label>
      <div className="dag-field">
        <label htmlFor={`${prefix}-kind`}>{t("settings.routines.team.dag.stepKind")}</label>
        <select
          id={`${prefix}-kind`}
          className="goat2-select"
          value={step.kind}
          disabled={disabled}
          onChange={(event) => onChange({ kind: event.target.value as TeamRoutineStepKind })}
          style={SELECT_STYLE}
        >
          <option value="bot">{t("settings.routines.team.dag.botKind")}</option>
          {allowApproval || approval ? <option value="approval">{t("settings.routines.team.dag.approvalKind")}</option> : null}
        </select>
      </div>
      {!approval ? (
        <div className="dag-field">
          <label htmlFor={`${prefix}-bot`}>{t("settings.routines.team.builderStepBotLabel")}</label>
          <select
            id={`${prefix}-bot`}
            className="goat2-select"
            value={step.botId}
            disabled={disabled}
            onChange={(event) => onChange({ botId: event.target.value })}
            style={SELECT_STYLE}
          >
            <option value="">{t("settings.routines.team.mainBot")}</option>
            {bots.map((bot) => <option key={bot.botId} value={bot.botId}>{bot.name}</option>)}
          </select>
        </div>
      ) : null}
      <label className="dag-field" htmlFor={`${prefix}-prompt`}>
        {approval
          ? t("settings.routines.team.dag.approvalQuestion")
          : t("settings.routines.team.builderStepPromptLabel")}
        <textarea
          id={`${prefix}-prompt`}
          rows={4}
          value={step.prompt}
          disabled={disabled}
          placeholder={approval
            ? t("settings.routines.team.dag.approvalQuestionPlaceholder")
            : t("settings.routines.team.builderStepPromptPlaceholder")}
          onChange={(event) => onChange({ prompt: event.target.value })}
          style={{ ...INPUT_STYLE, resize: "vertical" }}
        />
      </label>
      {otherSteps.length > 0 ? (
        <fieldset className="dag-dependencies" disabled={disabled}>
          <legend className="dag-field">{t("settings.routines.team.builderStepDependsLabel")}</legend>
          {otherSteps.map((candidate) => (
            <label key={candidate.key} className="dag-dependency-option">
              <input
                type="checkbox"
                checked={step.dependsOn.includes(candidate.id)}
                onChange={() => onToggleDependency(candidate.id)}
              />
              {candidate.id}
            </label>
          ))}
        </fieldset>
      ) : null}
      <div className="dag-field">
        <label htmlFor={`${prefix}-failure`}>{t("settings.routines.team.builderStepFailureLabel")}</label>
        <select
          id={`${prefix}-failure`}
          className="goat2-select"
          value={step.onFailure}
          disabled={disabled}
          onChange={(event) => onChange({ onFailure: event.target.value as TeamRoutineStepFailurePolicy })}
          style={SELECT_STYLE}
        >
          <option value="abort">{t("settings.routines.team.onFailure.abort")}</option>
          <option value="skip_dependents">{t("settings.routines.team.onFailure.skip_dependents")}</option>
          {!approval ? <option value="continue">{t("settings.routines.team.onFailure.continue")}</option> : null}
        </select>
      </div>
      {approval ? (
        <label className="dag-field" htmlFor={`${prefix}-approval-wait`}>
          {t("settings.routines.team.dag.approvalWaitMinutes")}
          <input
            id={`${prefix}-approval-wait`}
            type="number"
            min="1"
            max="10080"
            step="1"
            value={step.approvalWaitMinutes}
            disabled={disabled}
            onChange={(event) => onChange({ approvalWaitMinutes: event.target.value })}
            style={INPUT_STYLE}
          />
        </label>
      ) : (
        <>
          <label className="dag-field" htmlFor={`${prefix}-timeout`}>
            {t("settings.routines.team.dag.botTimeoutSeconds")}
            <input
              id={`${prefix}-timeout`}
              type="number"
              min="1"
              max="600"
              step="1"
              value={step.timeoutSeconds}
              disabled={disabled}
              onChange={(event) => onChange({ timeoutSeconds: event.target.value })}
              style={INPUT_STYLE}
            />
          </label>
          <label className="dag-field" htmlFor={`${prefix}-gate`}>
            {t("settings.routines.team.dag.gateScript")}
            <textarea
              id={`${prefix}-gate`}
              rows={2}
              value={step.gateScript}
              disabled={disabled}
              onChange={(event) => onChange({ gateScript: event.target.value })}
              style={{ ...INPUT_STYLE, resize: "vertical" }}
            />
          </label>
          <label className="dag-field" htmlFor={`${prefix}-gate-timeout`}>
            {t("settings.routines.team.dag.gateTimeoutSeconds")}
            <input
              id={`${prefix}-gate-timeout`}
              type="number"
              min="0.1"
              max="120"
              step="0.1"
              value={step.gateTimeoutSeconds}
              disabled={disabled}
              onChange={(event) => onChange({ gateTimeoutSeconds: event.target.value })}
              style={INPUT_STYLE}
            />
          </label>
        </>
      )}
    </aside>
  );
}
