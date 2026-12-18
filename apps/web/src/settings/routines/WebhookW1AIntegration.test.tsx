// @vitest-environment jsdom
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { ScheduledTaskView, ScheduledTaskWebhookDelivery } from "@goat2/contracts-rs";
import type { HostClient } from "../../host/client.ts";
import type { CommandBody, CommandResult } from "../../host/wire.ts";
import { setWebLocaleForTest } from "../../i18n/index.ts";
import { RoutinesSettingsMain } from "../RoutinesSettingsPage.tsx";
import { createHostRoutinesStore } from "./hostAdapter.ts";
import { ROUTINE_RUNNING_REFRESH_MS } from "./useRoutinesController.ts";

(globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;

const cleanups: Array<() => void> = [];

afterEach(() => {
  for (const cleanup of cleanups.splice(0).reverse()) cleanup();
  document.body.innerHTML = "";
  setWebLocaleForTest(null);
  vi.useRealTimers();
  vi.restoreAllMocks();
});

function makeTaskView(overrides: Partial<ScheduledTaskView> = {}): ScheduledTaskView {
  return {
    routineMode: null,
    scheduledTaskId: "sched-1",
    title: "W1-A Webhook",
    prompt: "Handle {{body}}",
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

function makeDeliveryRow(
  overrides: Partial<ScheduledTaskWebhookDelivery> = {},
): ScheduledTaskWebhookDelivery {
  return {
    id: "whdel-1",
    taskId: "sched-1",
    receivedAt: "2026-12-18T12:00:00.000Z",
    method: "POST",
    contentType: "application/json",
    bodyBytes: 42,
    outcome: "accepted",
    signatureVerified: true,
    pendingWindow: null,
    firingAccepted: true,
    missingFields: [],
    error: null,
    ...overrides,
  };
}

function setNativeValue(element: HTMLInputElement | HTMLTextAreaElement, value: string): void {
  const proto =
    element instanceof HTMLTextAreaElement
      ? HTMLTextAreaElement.prototype
      : HTMLInputElement.prototype;
  const descriptor = Object.getOwnPropertyDescriptor(proto, "value");
  descriptor?.set?.call(element, value);
  element.dispatchEvent(new Event("input", { bubbles: true }));
  element.dispatchEvent(new Event("change", { bubbles: true }));
}

async function flush(): Promise<void> {
  await act(async () => {
    for (let i = 0; i < 8; i += 1) await Promise.resolve();
  });
}

function makeHostClient(
  handler: (body: CommandBody) => Promise<Omit<CommandResult, "type" | "reqId">>,
) {
  const command = vi.fn(async (body: CommandBody): Promise<CommandResult> => {
    const res = await handler(body);
    return { type: "command_result", reqId: "req-1", ...res };
  });
  const client = {
    getSnapshot: () => ({ connection: "open" as const }),
    command,
  } as unknown as HostClient;
  return { client, command };
}

async function mountWithHost(client: HostClient): Promise<HTMLDivElement> {
  const container = document.createElement("div");
  document.body.appendChild(container);
  const root: Root = createRoot(container);
  const store = createHostRoutinesStore(client);
  await act(async () => {
    root.render(<RoutinesSettingsMain store={store} />);
  });
  cleanups.push(() => {
    act(() => root.unmount());
    container.remove();
  });
  await flush();
  return container;
}

describe("W1-A real wire contract end-to-end UI integration", () => {
  it("hydrates captured sample via deliveryId detail fetch on armed -> disarmed transition and hydrates body-less drawer rows on payload expand", async () => {
    vi.useFakeTimers();
    let captureMode = true;
    const { client, command } = makeHostClient(async (body) => {
      if (body.type === "list_scheduled_tasks") {
        return {
          ok: true,
          value: {
            scheduledTasks: [
              makeTaskView({
                scheduledTaskId: "sched-cap",
                title: "Capture Routine",
                webhookAuth: "url_token",
                webhookPath: "/v1/hooks/sched-cap/tok_cap_1234",
                captureMode,
              }),
            ],
          },
        };
      }
      if (body.type === "list_webhook_deliveries" && body.scheduledTaskId === "sched-cap") {
        if (body.deliveryId === "whdel-cap-1") {
          // Detail mode: includes full request body and headers (W1-A store.rs:1297-1320).
          return {
            ok: true,
            value: {
              webhookDeliveries: [
                makeDeliveryRow({
                  id: "whdel-cap-1",
                  taskId: "sched-cap",
                  outcome: "captured",
                  signatureVerified: true,
                  headers: { "content-type": "application/json" },
                  body: '{"event_type":"deploy.finished","sha":"abc123"}',
                }),
              ],
            },
          };
        }
        // List mode: intentionally omits body (W1-A store.rs:1359-1366).
        return {
          ok: true,
          value: {
            webhookDeliveries: captureMode
              ? []
              : [
                  makeDeliveryRow({
                    id: "whdel-cap-1",
                    taskId: "sched-cap",
                    outcome: "captured",
                    signatureVerified: true,
                    bodyBytes: 46,
                  }),
                ],
          },
        };
      }
      return { ok: true, value: {} };
    });

    const container = await mountWithHost(client);
    // While armed (captureMode: true), shows waiting message.
    expect(container.textContent).toContain("Waiting for a verified webhook request to capture.");

    // Simulate external webhook arriving on host: capture auto-disarms to false and stores captured delivery.
    captureMode = false;
    await act(async () => {
      vi.advanceTimersByTime(ROUTINE_RUNNING_REFRESH_MS);
    });
    await flush();

    // Armed -> disarmed triggered list + detail-by-deliveryId fetch and rendered full captured payload!
    expect(command).toHaveBeenCalledWith({
      type: "list_webhook_deliveries",
      scheduledTaskId: "sched-cap",
      deliveryId: "whdel-cap-1",
    });
    const sampleBox = container.querySelector('[data-webhook-captured-sample="sched-cap"]');
    expect(sampleBox?.textContent).toContain("Verified");
    expect(sampleBox?.textContent).toContain("deploy.finished");
    expect(sampleBox?.textContent).toContain('"sha": "abc123"');

    // Open Recent Deliveries drawer: list mode returns body-less summary (bodyBytes: 46),
    // drawer shows "Show payload", clicking it fetches detail by deliveryId and displays the body.
    command.mockClear();
    await act(async () => {
      container.querySelector<HTMLButtonElement>("[data-webhook-deliveries-toggle]")?.click();
    });
    await flush();
    expect(command).toHaveBeenCalledWith({
      type: "list_webhook_deliveries",
      scheduledTaskId: "sched-cap",
    });
    const toggleBtn = container.querySelector<HTMLButtonElement>(
      '[data-webhook-payload-toggle="whdel-cap-1"]',
    );
    expect(toggleBtn).not.toBeNull();
    expect(container.querySelector("[data-webhook-deliveries-drawer]")?.textContent).not.toContain(
      "No payload captured",
    );

    await act(async () => {
      toggleBtn?.click();
    });
    await flush();
    expect(command).toHaveBeenCalledWith({
      type: "list_webhook_deliveries",
      scheduledTaskId: "sched-cap",
      deliveryId: "whdel-cap-1",
    });
    expect(container.querySelector('[data-webhook-delivery-id="whdel-cap-1"]')?.textContent).toContain(
      '"event_type":"deploy.finished"',
    );
  });

  it("sends write-only schedule.signature.secret on signed create and separates Rotate token vs Replace signing secret", async () => {
    const tasks: ScheduledTaskView[] = [
      makeTaskView({
        scheduledTaskId: "sched-url",
        title: "URL Hook",
        webhookAuth: "url_token",
        webhookPath: "/v1/hooks/sched-url/tok_old_1111",
      }),
      makeTaskView({
        scheduledTaskId: "sched-gh",
        title: "GitHub Hook",
        webhookAuth: "github",
        webhookPath: "/v1/hooks/sched-gh/tok_ignored",
        webhookSignature: "set",
        schedule: {
          type: "webhook",
          signature: {
            header: "X-Hub-Signature-256",
            prefix: "sha256=",
            encoding: "hex",
            secretSet: true,
          },
        },
      }),
    ];

    const { client, command } = makeHostClient(async (body) => {
      if (body.type === "list_scheduled_tasks") {
        return { ok: true, value: { scheduledTasks: [...tasks] } };
      }
      if (body.type === "list_webhook_deliveries") {
        return { ok: true, value: { webhookDeliveries: [] } };
      }
      if (body.type === "create_scheduled_task") {
        const created = makeTaskView({
          scheduledTaskId: "sched-created",
          title: body.title ?? "Created Webhook",
          prompt: body.prompt,
          webhookAuth: "github",
          webhookSignature: "set",
          schedule: {
            type: "webhook",
            signature: {
              header: "X-Hub-Signature-256",
              prefix: "sha256=",
              encoding: "hex",
              secretSet: true,
            },
          },
        });
        tasks.unshift(created);
        return { ok: true, value: { scheduledTask: created } };
      }
      if (body.type === "rotate_webhook_token") {
        return {
          ok: true,
          value: {
            scheduledTask: makeTaskView({
              scheduledTaskId: "sched-url",
              title: "URL Hook",
              webhookAuth: "url_token",
              webhookPath: "/v1/hooks/sched-url/tok_new_2222",
            }),
          },
        };
      }
      if (body.type === "update_scheduled_task") {
        return {
          ok: true,
          value: {
            scheduledTask: makeTaskView({
              scheduledTaskId: "sched-gh",
              title: "GitHub Hook",
              webhookAuth: "github",
              webhookPath: "/v1/hooks/sched-gh/tok_ignored",
              webhookSignature: "set",
              schedule: {
                type: "webhook",
                signature: {
                  header: "X-Hub-Signature-256",
                  prefix: "sha256=",
                  encoding: "hex",
                  secretSet: true,
                },
              },
            }),
          },
        };
      }
      return { ok: true, value: {} };
    });

    const container = await mountWithHost(client);

    // 1. Token routine uses rotate_webhook_token ("Rotate token").
    const urlCard = container.querySelector<HTMLElement>('[data-routine-row="sched-url"]');
    expect(urlCard?.querySelector("[data-webhook-rotate-token]")).not.toBeNull();
    expect(urlCard?.querySelector("[data-webhook-replace-secret]")).toBeNull();
    await act(async () => {
      urlCard?.querySelector<HTMLButtonElement>("[data-webhook-rotate-token]")?.click();
    });
    await act(async () => {
      urlCard?.querySelector<HTMLButtonElement>("[data-webhook-rotate-confirm-btn]")?.click();
    });
    await flush();
    expect(command).toHaveBeenCalledWith({
      type: "rotate_webhook_token",
      scheduledTaskId: "sched-url",
    });
    expect(urlCard?.querySelector('[data-webhook-bearer-preview="sched-url"]')?.textContent).toBe(
      "Authorization: Bearer ••••••••2222",
    );

    // 2. Signed GitHub routine uses update_scheduled_task ("Replace signing secret"), NEVER rotate_webhook_token.
    const ghCard = container.querySelector<HTMLElement>('[data-routine-row="sched-gh"]');
    expect(ghCard?.querySelector("[data-webhook-replace-secret]")).not.toBeNull();
    expect(ghCard?.querySelector("[data-webhook-rotate-token]")).toBeNull();
    command.mockClear();
    await act(async () => {
      ghCard?.querySelector<HTMLButtonElement>("[data-webhook-replace-secret]")?.click();
    });
    const replaceInput = ghCard?.querySelector<HTMLInputElement>("[data-webhook-replace-secret-input]");
    await act(async () => {
      if (replaceInput) setNativeValue(replaceInput, "gh_secret_rotated_write_only");
    });
    await act(async () => {
      ghCard?.querySelector<HTMLButtonElement>("[data-webhook-replace-secret-save]")?.click();
    });
    await flush();
    expect(command).toHaveBeenCalledWith({
      type: "update_scheduled_task",
      scheduledTaskId: "sched-gh",
      schedule: {
        type: "webhook",
        signature: {
          header: "X-Hub-Signature-256",
          prefix: "sha256=",
          encoding: "hex",
          secretSet: true,
          scheme: "github",
          secret: "gh_secret_rotated_write_only",
        },
      },
    });
    expect(command).not.toHaveBeenCalledWith(expect.objectContaining({ type: "rotate_webhook_token" }));
    expect(ghCard?.querySelector("[data-webhook-replace-secret-form]")).toBeNull();

    // 3. Create flow: GitHub preset requires secret, generates secret on click, sends schedule.signature.secret.
    command.mockClear();
    await act(async () => {
      [...container.querySelectorAll<HTMLButtonElement>("button")]
        .find((b) => b.textContent?.trim() === "Create routine")
        ?.click();
    });
    await act(async () => {
      [...container.querySelectorAll<HTMLButtonElement>('button[role="radio"]')]
        .find((b) => b.textContent?.trim() === "Webhook")
        ?.click();
    });
    await act(async () => {
      container.querySelector<HTMLButtonElement>('[data-webhook-preset="github"]')?.click();
    });
    const titleInput = container.querySelector<HTMLInputElement>('input[name="routineTitle"]');
    const promptInput = container.querySelector<HTMLTextAreaElement>('textarea[name="routinePrompt"]');
    await act(async () => {
      if (titleInput) setNativeValue(titleInput, "Release hook");
      if (promptInput) setNativeValue(promptInput, "Deploy {{body}}");
    });
    // Submit without secret -> refused client-side!
    await act(async () => {
      container.querySelector<HTMLButtonElement>('button[type="submit"]')?.click();
    });
    expect(command).not.toHaveBeenCalled();

    // Click Generate -> populates write-only secret and submits cleanly.
    await act(async () => {
      container.querySelector<HTMLButtonElement>("[data-webhook-generate-secret]")?.click();
    });
    const generatedSecret =
      container.querySelector<HTMLInputElement>("[data-webhook-signing-secret-input]")?.value ?? "";
    expect(generatedSecret.startsWith("whsec_")).toBe(true);
    await act(async () => {
      container.querySelector<HTMLButtonElement>('button[type="submit"]')?.click();
    });
    await flush();
    expect(command).toHaveBeenCalledWith(
      expect.objectContaining({
        type: "create_scheduled_task",
        title: "Release hook",
        schedule: expect.objectContaining({
          type: "webhook",
          signature: expect.objectContaining({
            header: "X-Hub-Signature-256",
            scheme: "github",
            secret: generatedSecret,
          }),
        }),
      }),
    );
  });
});
