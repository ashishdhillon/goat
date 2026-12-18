import { describe, expect, it, vi } from "vitest";
import type { ScheduledTaskView } from "@goat2/contracts-rs";
import type { HostClient } from "../../host/client.ts";
import type { CommandBody, CommandResult, CommandValue } from "../../host/wire.ts";
import { createHostRoutinesStore } from "./hostAdapter.ts";

// W1-A extends host command JSON replies beyond the current generated CommandValue fields.
// Modeling the mock wire reply explicitly keeps tests strict without pretending CommandValue already carries W1-A fields.
type MockWireReply =
  | { readonly ok: true; readonly value?: CommandValue | Readonly<Record<string, unknown>> }
  | { readonly ok: false; readonly error?: CommandResult["error"] };

function makeTaskView(overrides: Partial<ScheduledTaskView> = {}): ScheduledTaskView {
  return {
    routineMode: null,
    scheduledTaskId: "task-1",
    title: "Webhook task",
    prompt: "Handle this webhook:\n{{body}}",
    enabled: true,
    projectId: "proj-1",
    boundThreadId: null,
    freshSession: true,
    schedule: { type: "webhook" },
    notificationPolicy: "all_runs",
    nextRunAt: null,
    lastRunStatus: "never",
    lastRun: null,
    recentRuns: [],
    recentRunsIncomplete: false,
    lastRunError: null,
    runCount: 0,
    lastRunAt: null,
    webhookUrl: null,
    webhookUrlUnavailableReason: null,
    webhookSignature: null,
    webhookSignatureSecretRef: null,
    ...overrides,
  };
}

function makeClient(commandImpl: (body: CommandBody) => Promise<MockWireReply>) {
  const command = vi.fn(async (body: CommandBody): Promise<CommandResult> => {
    const partial = await commandImpl(body);
    return { type: "command_result", reqId: "req-1", ...partial } as CommandResult;
  });
  const client = {
    getSnapshot: () => ({ connection: "open" as const }),
    command,
  } as unknown as HostClient;
  return { client, command };
}

describe("createHostRoutinesStore webhook extensions (W1-A/W1-D compatibility)", () => {
  it("serializes webhook preset scheme, prefix, encoding, filters, and captureMode on create_scheduled_task", async () => {
    const created = makeTaskView({
      scheduledTaskId: "task-svix",
      title: "Svix billing hook",
      prompt: "Triage billing event:\n{{body}}",
      schedule: {
        type: "webhook",
        signature: {
          header: "webhook-signature",
          prefix: "v1,",
          encoding: "base64",
          secretSet: true,
        },
        filters: [
          { path: "body.event_type", op: "equals", value: "invoice.failed" },
          { path: "body.env", op: "in", value: ["prod", "staging"] },
          { path: "headers.webhook-id", op: "exists" },
        ],
      },
      webhookUrl: "https://hooks.example.test/task-svix",
      webhookSignature: "set",
    });
    const { client, command } = makeClient(async () => ({
      ok: true,
      value: {
        scheduledTask: {
          ...created,
          capture_mode: true,
          webhook_secret_preview: "••••••••9f2a",
          captured_sample: {
            received_at: "2026-12-18T09:00:00.000Z",
            verified: true,
            event_type: "invoice.failed",
            payload: '{"event_type":"invoice.failed","amount":4200}',
          },
        },
      },
    }));

    const store = createHostRoutinesStore(client);
    const res = await store.createRoutine({
      title: "Svix billing hook",
      prompt: "Triage billing event:\n{{body}}",
      enabled: true,
      schedule: {
        type: "webhook",
        preset: "standard_webhooks",
        scheme: "StandardWebhooksSvix",
        signatureSet: true,
        signatureHeader: "webhook-signature",
        signaturePrefix: "v1,",
        signatureEncoding: "base64",
        timestampHeader: "webhook-timestamp",
        filters: [
          { path: "body.event_type", op: "equals", value: "invoice.failed" },
          { path: "body.env", op: "in", value: ["prod", "staging"] },
          { path: "headers.webhook-id", op: "exists" },
        ],
        captureMode: true,
      },
      notificationPolicy: "all_runs",
    });

    expect(command).toHaveBeenCalledWith({
      type: "create_scheduled_task",
      title: "Svix billing hook",
      prompt: "Triage billing event:\n{{body}}",
      enabled: true,
      schedule: {
        type: "webhook",
        scheme: "StandardWebhooksSvix",
        timestampHeader: "webhook-timestamp",
        captureMode: true,
        signature: {
          header: "webhook-signature",
          prefix: "v1,",
          encoding: "base64",
          secretSet: true,
        },
        filters: [
          { path: "body.event_type", op: "equals", value: "invoice.failed" },
          { path: "body.env", op: "in", value: ["prod", "staging"] },
          { path: "headers.webhook-id", op: "exists" },
        ],
      },
      notificationPolicy: "all_runs",
    });
    expect(res.ok).toBe(true);
    if (!res.ok || !res.routine || res.routine.schedule.type !== "webhook") return;
    expect(res.routine.schedule.preset).toBe("standard_webhooks");
    expect(res.routine.schedule.captureMode).toBe(true);
    expect(res.routine.schedule.secretPreview).toBe("••••••••9f2a");
    expect(res.routine.schedule.filters).toHaveLength(3);
    expect(res.routine.schedule.capturedSample).toMatchObject({
      receivedAt: "2026-12-18T09:00:00.000Z",
      verified: true,
      eventType: "invoice.failed",
    });
  });

  it("handles rotate_webhook_secret, captureMode toggle, test_webhook_task, list_webhook_deliveries, and replay_webhook_delivery", async () => {
    const { client, command } = makeClient(async (body) => {
      const type = (body as { type: string }).type;
      if (type === "rotate_webhook_secret") {
        return {
          ok: true,
          value: {
            webhookSecretRotation: {
              secret: "whsec_live_rotated_7788",
              bearer_token: "tok_bearer_7788",
              webhook_url: "https://hooks.example.test/rotated-1",
              rotated_at: "2026-12-18T10:00:00.000Z",
            },
          },
        };
      }
      if (type === "update_scheduled_task") {
        return {
          ok: true,
          value: {
            scheduledTask: {
              ...makeTaskView({ scheduledTaskId: "task-hook", schedule: { type: "webhook" } }),
              captureMode: true,
            },
          },
        };
      }
      if (type === "test_webhook_task") {
        return {
          ok: true,
          value: {
            ok: true,
            message: "Synthetic test verified",
            delivery: {
              delivery_id: "del-test-1",
              received_at: "2026-12-18T10:01:00.000Z",
              outcome: "accepted",
              reason: "Verified synthetic payload",
              payload_preview: '{"test":true}',
            },
            captured_sample: {
              received_at: "2026-12-18T10:01:00.000Z",
              verified: true,
              event_type: "goat.test",
              payload: '{"test":true}',
            },
          },
        };
      }
      if (type === "list_webhook_deliveries") {
        return {
          ok: true,
          value: {
            deliveries: [
              {
                delivery_id: "del-1",
                received_at: "2026-12-18T10:01:00.000Z",
                status: "verified",
                ok: true,
                reason: "Signature valid",
                payload_preview: '{"event_type":"deploy.done"}',
              },
              {
                delivery_id: "del-2",
                received_at: "2026-12-18T09:50:00.000Z",
                outcome: "rejected_signature",
                reason: "HMAC mismatch",
                payload_preview: '{"event_type":"deploy.done"}',
              },
            ],
          },
        };
      }
      if (type === "replay_webhook_delivery") {
        return {
          ok: true,
          value: {
            delivery_id: "del-replay-1",
            received_at: "2026-12-18T10:02:00.000Z",
            status: "verified",
            ok: true,
            reason: "Replayed from del-2",
            replayed_from_delivery_id: "del-2",
            payload_preview: '{"event_type":"deploy.done"}',
          },
        };
      }
      return {
        ok: false,
        error: { code: "invalid_request", reason: "unsupported_command", retryable: false, message: "unsupported" },
      };
    });

    const store = createHostRoutinesStore(client);

    const rotated = await store.rotateWebhookSecret?.("task-hook");
    expect(rotated?.ok).toBe(true);
    if (rotated?.ok) {
      expect(rotated.routine?.secret).toBe("whsec_live_rotated_7788");
      expect(rotated.routine?.secretPreview).toBe("••••••••7788");
      expect(rotated.routine?.bearerToken).toBe("tok_bearer_7788");
    }

    const captured = await store.setWebhookCaptureMode?.("task-hook", true, {
      type: "webhook",
      signatureSet: true,
      signatureHeader: "X-Hub-Signature-256",
    });
    expect(captured?.ok).toBe(true);
    expect(command).toHaveBeenCalledWith(
      expect.objectContaining({
        type: "update_scheduled_task",
        scheduledTaskId: "task-hook",
        schedule: expect.objectContaining({ type: "webhook", captureMode: true }),
      }),
    );

    const tested = await store.sendWebhookTestEvent?.("task-hook");
    expect(tested?.ok).toBe(true);
    if (tested?.ok) {
      expect(tested.routine?.delivery?.deliveryId).toBe("del-test-1");
      expect(tested.routine?.capturedSample?.eventType).toBe("goat.test");
    }

    const listed = await store.listWebhookDeliveries?.("task-hook", 15);
    expect(listed?.ok).toBe(true);
    if (listed?.ok) {
      expect(listed.deliveries).toHaveLength(2);
      expect(listed.deliveries[0]?.ok).toBe(true);
      expect(listed.deliveries[1]?.ok).toBe(false);
    }

    const replayed = await store.replayWebhookDelivery?.("task-hook", "del-2");
    expect(replayed?.ok).toBe(true);
    if (replayed?.ok) {
      expect(replayed.routine?.replayedFromDeliveryId).toBe("del-2");
    }
  });

  it("degrades webhook extension commands cleanly when host returns unsupported_command", async () => {
    const { client } = makeClient(async (body) => ({
      ok: false,
      error: {
        code: "invalid_request",
        reason: "unsupported_command",
        retryable: false,
        message: `unsupported command ${(body as { type: string }).type}`,
      },
    }));
    const store = createHostRoutinesStore(client);
    expect(await store.listWebhookDeliveries?.("task-1")).toMatchObject({ ok: false, code: "unavailable" });
    expect(await store.sendWebhookTestEvent?.("task-1")).toMatchObject({ ok: false, code: "unavailable" });
    expect(await store.replayWebhookDelivery?.("task-1", "del-1")).toMatchObject({ ok: false, code: "unavailable" });
    expect(await store.rotateWebhookSecret?.("task-1")).toMatchObject({ ok: false, code: "unavailable" });
    expect(await store.setWebhookCaptureMode?.("task-1", true)).toMatchObject({ ok: false, code: "unavailable" });
  });

  it("fails closed on empty rotate/captureMode responses and preserves all schedule fields including Slack timestampHeader", async () => {
    const { client: emptyClient } = makeClient(async () => ({ ok: true, value: {} }));
    const emptyStore = createHostRoutinesStore(emptyClient);
    expect(await emptyStore.rotateWebhookSecret?.("task-1")).toMatchObject({ ok: false, code: "error" });
    expect(await emptyStore.setWebhookCaptureMode?.("task-1", true)).toMatchObject({ ok: false, code: "error" });

    // Reject conflicting task id, reject conflicting top-level captureMode, and propagate matching top-level captureMode.
    const { client: wrongIdClient } = makeClient(async () => ({
      ok: true,
      value: {
        captureMode: true,
        scheduledTask: makeTaskView({ scheduledTaskId: "other-task", schedule: { type: "webhook" } }),
      },
    }));
    expect(await createHostRoutinesStore(wrongIdClient).setWebhookCaptureMode?.("task-1", true)).toMatchObject({
      ok: false,
      code: "error",
    });

    const { client: conflictingTopLevelClient } = makeClient(async () => ({
      ok: true,
      value: {
        captureMode: false,
        scheduledTask: {
          ...makeTaskView({ scheduledTaskId: "task-conflict", schedule: { type: "webhook" } }),
          captureMode: true,
        },
      },
    }));
    expect(
      await createHostRoutinesStore(conflictingTopLevelClient).setWebhookCaptureMode?.("task-conflict", true),
    ).toMatchObject({
      ok: false,
      code: "error",
    });

    const { client: topLevelCaptureClient } = makeClient(async () => ({
      ok: true,
      value: {
        captureMode: true,
        scheduledTask: makeTaskView({ scheduledTaskId: "task-top", schedule: { type: "webhook" } }),
      },
    }));
    const propagated = await createHostRoutinesStore(topLevelCaptureClient).setWebhookCaptureMode?.("task-top", true);
    expect(propagated?.ok).toBe(true);
    if (propagated?.ok && propagated.routine?.schedule.type === "webhook") {
      expect(propagated.routine.schedule.captureMode).toBe(true);
    }

    const { client: losslessClient, command } = makeClient(async () => ({
      ok: true,
      value: {
        scheduledTask: {
          ...makeTaskView({
            scheduledTaskId: "task-slack",
            schedule: {
              type: "webhook",
              signature: {
                header: "X-Slack-Signature",
                prefix: "v0=",
                encoding: "hex",
                required: true,
                secretSet: true,
                secretRef: "sec-slack-1",
              },
              maxDeliveryAgeMinutes: 15,
              dedupe: { replayKey: "{{headers.x-slack-request-id}}", coalesceWindowSeconds: 60 },
              allowChecksWithoutPullRequest: true,
            },
          }),
          captureMode: true,
        },
      },
    }));
    const store = createHostRoutinesStore(losslessClient);
    const updated = await store.setWebhookCaptureMode?.("task-slack", true, {
      type: "webhook",
      scheme: "HmacSha256",
      signatureSet: true,
      signatureRequired: true,
      signatureSecretRef: "sec-slack-1",
      signatureHeader: "X-Slack-Signature",
      signaturePrefix: "v0=",
      signatureEncoding: "hex",
      timestampHeader: "X-Slack-Request-Timestamp",
      maxDeliveryAgeMinutes: 15,
      dedupe: { replayKey: "{{headers.x-slack-request-id}}", coalesceWindowSeconds: 60 },
      allowChecksWithoutPullRequest: true,
    });
    expect(updated?.ok).toBe(true);
    expect(command).toHaveBeenCalledWith({
      type: "update_scheduled_task",
      scheduledTaskId: "task-slack",
      schedule: {
        type: "webhook",
        scheme: "HmacSha256",
        captureMode: true,
        timestampHeader: "X-Slack-Request-Timestamp",
        maxDeliveryAgeMinutes: 15,
        dedupe: { replayKey: "{{headers.x-slack-request-id}}", coalesceWindowSeconds: 60 },
        allowChecksWithoutPullRequest: true,
        signature: {
          header: "X-Slack-Signature",
          prefix: "v0=",
          encoding: "hex",
          required: true,
          secretSet: true,
          secretRef: "sec-slack-1",
        },
      },
    });
  });

  it("rejects cross-task rotate_webhook_secret responses and fails closed on rejected or unconfirmed replay_webhook_delivery replies", async () => {
    // Top-level mismatched scheduledTaskId on rotate must be rejected.
    const { client: topMismatchRotateClient } = makeClient(async () => ({
      ok: true,
      value: {
        scheduledTaskId: "r2",
        webhookSecretRotation: {
          secret: "whsec_wrong_task_1111",
          webhook_url: "https://hooks.example.test/r2",
        },
      },
    }));
    expect(await createHostRoutinesStore(topMismatchRotateClient).rotateWebhookSecret?.("r1")).toMatchObject({
      ok: false,
      code: "error",
    });

    // Nested mismatched scheduledTaskId inside webhookSecretRotation must also be rejected.
    const { client: nestedMismatchRotateClient } = makeClient(async () => ({
      ok: true,
      value: {
        webhookSecretRotation: {
          scheduledTaskId: "r2",
          secret: "whsec_wrong_nested_2222",
          webhook_url: "https://hooks.example.test/r2",
        },
      },
    }));
    expect(await createHostRoutinesStore(nestedMismatchRotateClient).rotateWebhookSecret?.("r1")).toMatchObject({
      ok: false,
      code: "error",
    });

    // Matching scheduledTaskId on rotate succeeds cleanly.
    const { client: matchingRotateClient } = makeClient(async () => ({
      ok: true,
      value: {
        scheduledTaskId: "r1",
        webhookSecretRotation: {
          scheduledTaskId: "r1",
          secret: "whsec_right_task_3333",
          webhook_url: "https://hooks.example.test/r1",
        },
      },
    }));
    expect(await createHostRoutinesStore(matchingRotateClient).rotateWebhookSecret?.("r1")).toMatchObject({
      ok: true,
      routine: { secret: "whsec_right_task_3333", secretPreview: "••••••••3333" },
    });

    // Replay transport ok:true with rejected_signature + signatureVerified:false must fail closed.
    const { client: rejectedReplayClient } = makeClient(async () => ({
      ok: true,
      value: {
        delivery: {
          deliveryId: "d2",
          receivedAt: "2026-12-18T10:00:00Z",
          outcome: "rejected_signature",
          signatureVerified: false,
          reason: "Invalid HMAC signature",
        },
      },
    }));
    expect(await createHostRoutinesStore(rejectedReplayClient).replayWebhookDelivery?.("r1", "d2")).toMatchObject({
      ok: false,
      code: "error",
      message: "Invalid HMAC signature",
    });

    // Replay transport ok:true with empty unconfirmed payload must fail closed.
    const { client: emptyReplayClient } = makeClient(async () => ({
      ok: true,
      value: {},
    }));
    expect(await createHostRoutinesStore(emptyReplayClient).replayWebhookDelivery?.("r1", "d2")).toMatchObject({
      ok: false,
      code: "error",
    });

    // Replay transport ok:true with explicit queued:true confirmation (no failure flags) succeeds.
    const { client: queuedReplayClient } = makeClient(async () => ({
      ok: true,
      value: { ok: true, queued: true },
    }));
    expect(await createHostRoutinesStore(queuedReplayClient).replayWebhookDelivery?.("r1", "d2")).toMatchObject({
      ok: true,
    });
  });
});
