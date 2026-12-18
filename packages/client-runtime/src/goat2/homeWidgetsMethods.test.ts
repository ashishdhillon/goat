import type { HomeWidgetsResult } from "@goat2/contracts-rs";
import { describe, expect, it } from "@effect/vitest";
import * as Effect from "effect/Effect";
import * as Layer from "effect/Layer";
import * as Option from "effect/Option";
import * as SubscriptionRef from "effect/SubscriptionRef";
import { AsyncResult, Atom, AtomRegistry } from "effect/reactivity";

import { EnvironmentRegistry } from "../connection/registry.ts";
import * as EnvironmentSupervisor from "../connection/supervisor.ts";
import { makeHarness, session, TARGET } from "../rpc/client.testkit.ts";
import type { WsRpcProtocolClient } from "../rpc/protocol.ts";
import {
  createHomeWidgetsListCommand,
  GOAT2_HOME_WIDGETS_LIST_METHOD,
  listGoat2HomeWidgets,
  registerGoat2HomeWidgetMethods,
} from "./homeWidgetsMethods.ts";
import { goat2Methods } from "./session.ts";
import { makeHostDouble } from "./testing/hostDouble.ts";
import { makeGoat2Wire } from "./wire.ts";

const RESULT: HomeWidgetsResult = {
  available: true,
  specs: [
    {
      id: "host-overview",
      title: "Host",
      template: "metric_grid",
      dataSource: { type: "host_metrics" },
      deepLinkRoute: "",
      hostCollectIntervalSecs: 900,
      updatedAtMs: 1,
      staleAfterMs: 15_000,
      builtIn: true,
      enabled: true,
    },
  ],
  snapshots: [
    {
      specId: "host-overview",
      title: "Host",
      template: "metric_grid",
      items: [
        { label: "Running", value: "2", status: "ok", progressPermille: 500, sensitive: false },
      ],
      deepLinkRoute: "",
      collectedAtMs: 1,
      staleAfterMs: 15_000,
      error: null,
    },
  ],
};

describe("GOAT 2 home widget methods", () => {
  it("lists typed home widgets with the list_home_widgets frame", async () => {
    const host = makeHostDouble({
      command: (frame) =>
        frame.type === "list_home_widgets"
          ? { type: "command_result", ok: true, value: { homeWidgets: RESULT } }
          : { type: "command_result", ok: true },
    });
    const result = await Effect.runPromise(
      Effect.scoped(
        Effect.gen(function* () {
          const wire = yield* makeGoat2Wire(host.socket);
          return yield* listGoat2HomeWidgets(wire);
        }),
      ),
    );
    expect(result).toEqual(RESULT);
    expect(host.sent.map((frame) => frame.type)).toContain("list_home_widgets");
  });

  it("registers the session method and rejects malformed results", async () => {
    expect(registerGoat2HomeWidgetMethods()[GOAT2_HOME_WIDGETS_LIST_METHOD]).toBeDefined();
    expect(goat2Methods[GOAT2_HOME_WIDGETS_LIST_METHOD]).toBeDefined();
    const host = makeHostDouble({
      command: () => ({
        type: "command_result",
        ok: true,
        value: { homeWidgets: { available: true } as never },
      }),
    });
    const error = await Effect.runPromise(
      Effect.scoped(
        Effect.gen(function* () {
          const wire = yield* makeGoat2Wire(host.socket);
          return yield* Effect.flip(listGoat2HomeWidgets(wire));
        }),
      ),
    );
    expect(error.message).toContain("decode home widgets");
  });

  it.effect("runs the environment command through the active session", () =>
    Effect.scoped(
      Effect.gen(function* () {
        const { activeSession, supervisor } = yield* makeHarness();
        const client = {
          [GOAT2_HOME_WIDGETS_LIST_METHOD]: () => Effect.succeed(RESULT),
        } as unknown as WsRpcProtocolClient;
        yield* SubscriptionRef.set(activeSession, Option.some(session(client)));
        const runtime = Atom.runtime(
          Layer.succeed(EnvironmentRegistry, {
            run: (_environmentId: unknown, effect: Effect.Effect<unknown>) =>
              Effect.provideService(
                effect,
                EnvironmentSupervisor.EnvironmentSupervisor,
                supervisor,
              ),
          } as unknown as EnvironmentRegistry["Service"]),
        );
        const registry = yield* Effect.acquireRelease(Effect.sync(AtomRegistry.make), (value) =>
          Effect.sync(() => value.dispose()),
        );
        const command = createHomeWidgetsListCommand(runtime);
        const result = yield* Effect.promise(() =>
          command.run(registry, { environmentId: TARGET.environmentId, input: {} }),
        );
        expect(AsyncResult.isSuccess(result)).toBe(true);
        if (AsyncResult.isSuccess(result)) expect(result.value).toEqual(RESULT);
      }),
    ),
  );
});
