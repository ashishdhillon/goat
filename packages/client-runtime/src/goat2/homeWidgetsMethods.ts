import type { EnvironmentId } from "@goat2/contracts";
import type { HomeWidgetsResult } from "@goat2/contracts-rs";
import * as Effect from "effect/Effect";
import type { Atom } from "effect/reactivity";
import * as Schema from "effect/Schema";

import type * as EnvironmentRegistry from "../connection/registry.ts";
import type { AtomCommand } from "../state/runtime.ts";
import { Goat2WireError, type makeGoat2Wire } from "./wire.ts";

type Wire = Effect.Success<ReturnType<typeof makeGoat2Wire>>;

export const GOAT2_HOME_WIDGETS_LIST_METHOD = "goat2.homeWidgets.list" as const;

const HomeWidgetTemplate = Schema.Literals(["metric_grid", "status_list", "progress_card"]);
const HomeWidgetDataSource = Schema.Union([
  Schema.Struct({ type: Schema.Literal("host_metrics") }),
  Schema.Struct({
    type: Schema.Literal("routine_last_output"),
    botId: Schema.NullOr(Schema.String),
    taskIds: Schema.Array(Schema.String),
  }),
  Schema.Struct({ type: Schema.Literal("local_check_script"), scriptPath: Schema.String }),
]);
const HomeWidgetItem = Schema.Struct({
  label: Schema.String,
  value: Schema.String,
  status: Schema.NullOr(Schema.Literals(["ok", "warn", "error", "idle"])),
  progressPermille: Schema.NullOr(Schema.Number.check(Schema.isBetween({ minimum: 0, maximum: 1000 }))),
  sensitive: Schema.Boolean,
});
const HomeWidgetSpec = Schema.Struct({
  id: Schema.String,
  title: Schema.String,
  template: HomeWidgetTemplate,
  dataSource: HomeWidgetDataSource,
  deepLinkRoute: Schema.String,
  hostCollectIntervalSecs: Schema.Number,
  updatedAtMs: Schema.Number,
  staleAfterMs: Schema.Number,
  builtIn: Schema.Boolean,
  enabled: Schema.Boolean,
});
const HomeWidgetSnapshot = Schema.Struct({
  specId: Schema.String,
  title: Schema.String,
  template: HomeWidgetTemplate,
  items: Schema.Array(HomeWidgetItem),
  deepLinkRoute: Schema.String,
  collectedAtMs: Schema.Number,
  staleAfterMs: Schema.Number,
  error: Schema.NullOr(Schema.String),
});
const HomeWidgetsResultSchema = Schema.Struct({
  specs: Schema.Array(HomeWidgetSpec),
  snapshots: Schema.Array(HomeWidgetSnapshot),
  available: Schema.Boolean,
});
const decodeHomeWidgetsResult = Schema.decodeUnknownSync(HomeWidgetsResultSchema);

export function listGoat2HomeWidgets(wire: Wire) {
  return wire.command({ type: "list_home_widgets" }).pipe(
    Effect.flatMap((value) => {
      if (value?.homeWidgets === undefined) {
        return Effect.fail(
          new Goat2WireError({ message: "Host did not return home widgets." }),
        );
      }
      return Effect.try({
        try: () => decodeHomeWidgetsResult(value.homeWidgets) as HomeWidgetsResult,
        catch: () =>
          new Goat2WireError({
            message: "Could not decode home widgets returned by the host.",
            kind: "protocol",
          }),
      });
    }),
  );
}

export function registerGoat2HomeWidgetMethods() {
  return {
    [GOAT2_HOME_WIDGETS_LIST_METHOD]: (wire: Wire) => listGoat2HomeWidgets(wire),
  };
}

export interface HomeWidgetsListInput {
  readonly environmentId: EnvironmentId;
  readonly input: Record<string, never>;
}

/** Uses the same environment command runtime as the mobile routine reads. */
export function createHomeWidgetsListCommand<R, E>(
  runtime: Atom.AtomRuntime<EnvironmentRegistry.EnvironmentRegistry | R, E>,
): AtomCommand<HomeWidgetsListInput, HomeWidgetsResult, unknown> {
  const label = "environment-data:goat2:home-widgets:list";
  let inner: Promise<AtomCommand<HomeWidgetsListInput, HomeWidgetsResult, unknown>> | undefined;
  const load = () => {
    // Session registration imports this module. Load the environment machinery on first use,
    // after that session has finished initializing, so unrelated session readers see no cycle.
    inner ??= Promise.all([
      import("../rpc/client.ts"),
      import("../state/commandPermissions.ts"),
      import("../state/runtime.ts"),
    ]).then(
      ([
        { currentSession, requestInSession },
        { createCommandPermissions },
        { createEnvironmentCommand },
      ]) => {
        const permissions = createCommandPermissions(runtime, GOAT2_HOME_WIDGETS_LIST_METHOD);
        return createEnvironmentCommand(runtime, {
          label,
          concurrency: {
            mode: "singleFlight",
            key: ({ environmentId }: HomeWidgetsListInput) => environmentId,
          },
          execute: (input: Record<string, never>, registry, environmentId) =>
            permissions.authorize(registry, environmentId, input).pipe(
              Effect.andThen(() => currentSession()),
              Effect.flatMap(
                (session) =>
                  requestInSession(
                    session,
                    GOAT2_HOME_WIDGETS_LIST_METHOD as never,
                    input as never,
                  ) as Effect.Effect<HomeWidgetsResult, unknown>,
              ),
            ),
        }) as AtomCommand<HomeWidgetsListInput, HomeWidgetsResult, unknown>;
      },
    );
    return inner;
  };
  return {
    label,
    run: (registry, input) => load().then((command) => command.run(registry, input)),
  };
}
