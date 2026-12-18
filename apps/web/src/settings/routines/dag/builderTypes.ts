import type { TeamRoutineStepFailurePolicy, TeamRoutineStepKind, TeamRoutineStepView } from "@goat2/contracts-rs";

export interface BuilderStep {
  readonly key: number;
  readonly id: string;
  readonly kind: TeamRoutineStepKind;
  readonly botId: string;
  readonly prompt: string;
  readonly dependsOn: readonly string[];
  readonly onFailure: TeamRoutineStepFailurePolicy;
  readonly timeoutSeconds: string;
  readonly gateScript: string;
  readonly gateTimeoutSeconds: string;
  readonly approvalWaitMinutes: string;
}

export function newBuilderStep(key: number, id: string): BuilderStep {
  return {
    key,
    id,
    kind: "bot",
    botId: "",
    prompt: "",
    dependsOn: [],
    onFailure: "abort",
    timeoutSeconds: "",
    gateScript: "",
    gateTimeoutSeconds: "",
    approvalWaitMinutes: "1440",
  };
}

export function builderStepToView(step: BuilderStep): TeamRoutineStepView {
  return {
    id: step.id,
    kind: step.kind,
    ...(step.kind === "bot" && step.botId ? { botId: step.botId } : {}),
    prompt: step.prompt.trim(),
    dependsOn: [...step.dependsOn],
    onFailure: step.onFailure,
  };
}
