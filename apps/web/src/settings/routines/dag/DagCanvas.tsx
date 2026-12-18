import type { CSSProperties, KeyboardEvent } from "react";
import type { TeamRoutineStepView } from "@goat2/contracts-rs";
import { useWebT } from "../../../i18n/index.ts";
import type { RoutineBotOption } from "../types.ts";
import { computeTeamRoutineStages } from "../teamRoutinesClient.ts";
import "./dag.css";

export interface DagCanvasItem {
  readonly key: string;
  readonly step: TeamRoutineStepView;
}

interface DagCanvasProps {
  readonly items: readonly DagCanvasItem[];
  readonly bots: readonly RoutineBotOption[];
  readonly selectedKey?: string | null;
  readonly onSelect?: (key: string) => void;
  readonly onRemove?: (key: string) => void;
}

interface PositionedItem extends DagCanvasItem {
  readonly stageIndex: number;
  readonly x: number;
  readonly y: number;
}

function layout(items: readonly DagCanvasItem[]): {
  stages: readonly (readonly DagCanvasItem[])[];
  positioned: readonly PositionedItem[];
  hasCycle: boolean;
} {
  const computed = computeTeamRoutineStages(items.map((item) => item.step));
  const byId = new Map(items.map((item) => [item.step.id, item]));
  const stages = computed.hasCycle
    ? [items]
    : computed.stages.map((stage) => stage.flatMap((step) => {
        const item = byId.get(step.id);
        return item ? [item] : [];
      }));
  const laneCount = Math.max(1, ...stages.map((stage) => stage.length));
  const stageCount = Math.max(1, stages.length);
  const positioned = stages.flatMap((stage, stageIndex) => stage.map((item, laneIndex) => ({
    ...item,
    stageIndex,
    x: ((laneIndex + (laneCount - stage.length) / 2 + 0.5) / laneCount) * 100,
    y: ((stageIndex + 0.5) / stageCount) * 100,
  })));
  return { stages, positioned, hasCycle: computed.hasCycle };
}

export function DagCanvas({ items, bots, selectedKey, onSelect, onRemove }: DagCanvasProps) {
  const t = useWebT();
  const { stages, positioned, hasCycle } = layout(items);
  const positions = new Map(positioned.map((item) => [item.step.id, item]));
  const botNames = new Map(bots.map((bot) => [bot.botId, bot.name]));
  const editable = Boolean(onSelect);
  const edges = items.flatMap((item) => (item.step.dependsOn ?? []).flatMap((dependency) => {
    const from = positions.get(dependency);
    const to = positions.get(item.step.id);
    return from && to && !hasCycle ? [{ key: `${dependency}:${item.step.id}`, from, to }] : [];
  }));

  const moveFocus = (event: KeyboardEvent<HTMLButtonElement>, key: string) => {
    if (!editable) return;
    const index = items.findIndex((item) => item.key === key);
    let next = index;
    if (event.key === "ArrowRight" || event.key === "ArrowDown") next = Math.min(items.length - 1, index + 1);
    else if (event.key === "ArrowLeft" || event.key === "ArrowUp") next = Math.max(0, index - 1);
    else if (event.key === "Delete") {
      event.preventDefault();
      onRemove?.(key);
      return;
    } else return;
    event.preventDefault();
    const nextItem = items[next];
    if (!nextItem) return;
    onSelect?.(nextItem.key);
    const canvas = event.currentTarget.closest("[data-dag-canvas]");
    canvas?.querySelector<HTMLButtonElement>(`[data-dag-step-key="${CSS.escape(nextItem.key)}"]`)?.focus();
  };

  const cardContent = (item: DagCanvasItem) => {
    const approval = item.step.kind === "approval";
    const owner = approval
      ? t("settings.routines.team.dag.approvalKind")
      : item.step.botId
        ? botNames.get(item.step.botId) ?? item.step.botId
        : t("settings.routines.team.mainBot");
    return (
      <>
        <span className="dag-step-heading">
          <span className="dag-step-id">{item.step.id}</span>
          <span className="dag-step-owner">{owner}</span>
        </span>
        <span className="dag-step-prompt">{item.step.prompt || t("settings.routines.team.dag.emptyStep")}</span>
        {(item.step.dependsOn ?? []).length > 0 ? (
          <span className="dag-step-dependencies">
            {t("settings.routines.team.dependsOn", { deps: (item.step.dependsOn ?? []).join(", ") })}
          </span>
        ) : null}
      </>
    );
  };

  return (
    <div className="dag-layout" data-dag-layout="">
      <div
        className="dag-canvas"
        data-dag-canvas=""
        role="group"
        aria-label={t("settings.routines.team.dag.canvasLabel")}
        style={{ "--dag-stage-count": Math.max(1, stages.length) } as CSSProperties}
      >
        <svg className="dag-edges" viewBox="0 0 100 100" preserveAspectRatio="none" aria-hidden="true">
          {edges.map(({ key, from, to }) => (
            <line
              key={key}
              x1={from.x}
              y1={from.y}
              x2={to.x}
              y2={to.y}
              vectorEffect="non-scaling-stroke"
            />
          ))}
        </svg>
        {positioned.map((item) => (
          <button
            key={item.key}
            type="button"
            className="dag-step-card"
            data-dag-step={item.step.id}
            data-dag-step-key={item.key}
            data-selected={selectedKey === item.key ? "true" : undefined}
            disabled={!editable}
            aria-label={t("settings.routines.team.dag.stepLabel", { id: item.step.id })}
            aria-keyshortcuts={editable ? "ArrowLeft ArrowRight ArrowUp ArrowDown Enter Delete" : undefined}
            onClick={() => onSelect?.(item.key)}
            onKeyDown={(event) => moveFocus(event, item.key)}
            style={{ "--dag-x": item.x, "--dag-y": item.y } as CSSProperties}
          >
            {cardContent(item)}
          </button>
        ))}
      </div>

      <div className="dag-stage-list" data-dag-stage-list="">
        {stages.map((stage, stageIndex) => (
          <section
            key={stageIndex}
            className="dag-stage"
            data-team-routine-stage={stageIndex + 1}
            aria-label={t("settings.routines.team.stageHeading", { index: stageIndex + 1 })}
          >
            <h4>{t("settings.routines.team.stageHeading", { index: stageIndex + 1 })}</h4>
            <div className="dag-stage-steps">
              {stage.map((item) => (
                <button
                  key={item.key}
                  type="button"
                  className="dag-stage-step"
                  data-team-routine-step={item.step.id}
                  data-selected={selectedKey === item.key ? "true" : undefined}
                  disabled={!editable}
                  onClick={() => onSelect?.(item.key)}
                >
                  {cardContent(item)}
                </button>
              ))}
            </div>
          </section>
        ))}
      </div>
    </div>
  );
}
