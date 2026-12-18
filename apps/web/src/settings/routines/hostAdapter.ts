import type { ScheduledTaskSchedule } from "@goat2/contracts-rs";
import type { HostClient } from "../../host/client.ts";
import { webT } from "../../i18n/index.ts";
import type { CommandBody, CommandResult } from "../../host/wire.ts";
import {
  MIN_ROUTINE_INTERVAL_MS,
  normalizeWeekdays,
  validateTimeOfDay,
  type CreateRoutineInput,
  type RoutineCreatorKind,
  type RoutineEntry,
  type RoutineLastRunStatus,
  type RoutineNotificationPolicy,
  type RoutineSchedule,
  type RoutineWebhookDedupe,
  type RoutineWebhookSchedule,
  type RoutinesListResult,
  type RoutinesMutationResult,
  type RoutinesStorePort,
  type UpdateRoutineInput,
  type WebhookDeliveriesListResult,
} from "./types.ts";
import {
  hasExplicitFailureSignal,
  hasMismatchedWebhookTaskId,
  inferWebhookPreset,
  parseWebhookCapturedSample,
  parseWebhookDeliveriesPayload,
  parseWebhookReplayPayload,
  parseWebhookSecretRotatePayload,
  parseWebhookTestEventPayload,
  type WebhookDeliveryRecord,
  type WebhookFilterValue,
  type WebhookSecretRotateResult,
  type WebhookSignatureEncoding,
  type WebhookTestEventResult,
  type WebhookVerificationScheme,
} from "./webhookPresets.ts";

function isRecord(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function asCommandPayload(value: unknown): Record<string, unknown> | null {
  return isRecord(value) ? value : null;
}

function asString(value: unknown): string | null {
  return typeof value === "string" && value.trim().length > 0 ? value : null;
}

function parseLastRunStatus(value: unknown): RoutineLastRunStatus {
  if (value === "running" || value === "succeeded" || value === "failed" || value === "never") {
    return value;
  }
  return "never";
}

function parseNotificationPolicy(value: unknown): RoutineNotificationPolicy {
  if (value === "all_runs" || value === "failed_runs_only" || value === "important_updates") {
    return value;
  }
  return "important_updates";
}

function parseCreatorKind(value: unknown): RoutineCreatorKind {
  if (value === "agent") return "agent";
  if (isRecord(value) && value.kind === "agent") return "agent";
  return "user";
}

function parseWebhookFilters(raw: unknown): readonly WebhookFilterValue[] | undefined {
  if (!Array.isArray(raw)) return undefined;
  const parsed: WebhookFilterValue[] = [];
  for (const item of raw) {
    if (!isRecord(item)) continue;
    const path = asString(item.path);
    const op = item.op;
    if (!path || typeof op !== "string") continue;
    if (op === "exists") {
      parsed.push({ path, op: "exists" });
    } else if (op === "in" && Array.isArray(item.value)) {
      const values = item.value.filter((entry): entry is string => typeof entry === "string" && entry.trim().length > 0);
      if (values.length > 0) parsed.push({ path, op: "in", value: values });
    } else if (
      (op === "equals" || op === "notEquals" || op === "startsWith") &&
      typeof item.value === "string"
    ) {
      parsed.push({ path, op, value: item.value });
    }
  }
  return parsed.length > 0 ? parsed : undefined;
}

function parseWebhookScheme(raw: unknown): WebhookVerificationScheme | null {
  if (raw === "BearerOrPathSecret" || raw === "StandardWebhooksSvix" || raw === "HmacSha256") {
    return raw;
  }
  return null;
}

function parseWebhookEncoding(raw: unknown): WebhookSignatureEncoding | null {
  if (raw === "hex" || raw === "base64") return raw;
  return null;
}

function parseWebhookDedupe(raw: unknown): RoutineWebhookDedupe | null {
  if (!isRecord(raw)) return null;
  const replayKey = asString(raw.replayKey);
  const coalesceKey = asString(raw.coalesceKey);
  const coalesceWindowSeconds =
    typeof raw.coalesceWindowSeconds === "number" && Number.isFinite(raw.coalesceWindowSeconds)
      ? raw.coalesceWindowSeconds
      : undefined;
  if (!replayKey && !coalesceKey && coalesceWindowSeconds === undefined) return null;
  return {
    ...(replayKey ? { replayKey } : {}),
    ...(coalesceKey ? { coalesceKey } : {}),
    ...(coalesceWindowSeconds !== undefined ? { coalesceWindowSeconds } : {}),
  };
}

function parseSchedule(raw: unknown, taskRaw: Record<string, unknown>): RoutineSchedule | null {
  if (!isRecord(raw)) return null;
  if (raw.type === "interval") {
    const everyMs = typeof raw.everyMs === "number" && Number.isFinite(raw.everyMs)
      ? Math.max(MIN_ROUTINE_INTERVAL_MS, Math.round(raw.everyMs))
      : MIN_ROUTINE_INTERVAL_MS;
    return { type: "interval", everyMs };
  }
  if (raw.type === "fixed_time") {
    const timeOfDay = typeof raw.timeOfDay === "string" ? validateTimeOfDay(raw.timeOfDay) : null;
    if (!timeOfDay) return null;
    const rawDays = Array.isArray(raw.weekdays)
      ? raw.weekdays.filter((item): item is number => typeof item === "number")
      : undefined;
    const weekdays = normalizeWeekdays(rawDays);
    return {
      type: "fixed_time",
      timeOfDay,
      ...(weekdays ? { weekdays } : {}),
    };
  }
  if (raw.type === "webhook") {
    const sigObj = isRecord(raw.signature) ? raw.signature : null;
    const signatureSet =
      taskRaw.webhookSignature === "set" ||
      sigObj?.secretSet === true ||
      raw.signatureSet === true;
    const signatureRequired =
      typeof sigObj?.required === "boolean" ? sigObj.required : undefined;
    const signatureSecretRef =
      asString(sigObj?.secretRef) ??
      asString(taskRaw.webhookSignatureSecretRef) ??
      asString(raw.signatureSecretRef);
    const signatureHeader = asString(sigObj?.header) ?? asString(raw.signatureHeader);
    const signaturePrefix =
      typeof sigObj?.prefix === "string" && sigObj.prefix.length > 0
        ? sigObj.prefix
        : typeof raw.signaturePrefix === "string" && raw.signaturePrefix.length > 0
          ? raw.signaturePrefix
          : null;
    const signatureEncoding =
      parseWebhookEncoding(sigObj?.encoding) ?? parseWebhookEncoding(raw.signatureEncoding);
    const timestampHeader =
      asString(sigObj?.timestampHeader) ??
      asString(raw.timestampHeader) ??
      asString(raw.timestamp_header);
    const scheme =
      parseWebhookScheme(raw.scheme) ??
      parseWebhookScheme(sigObj?.scheme) ??
      parseWebhookScheme(taskRaw.webhookScheme);
    const rawPreset = asString(raw.preset) ?? asString(taskRaw.webhookPreset);
    const webhookUrl = asString(taskRaw.webhookUrl) ?? asString(raw.webhookUrl);
    const webhookUrlUnavailableReason =
      asString(taskRaw.webhookUrlUnavailableReason) ?? asString(raw.webhookUrlUnavailableReason);
    const secretPreview =
      asString(taskRaw.webhookSecretPreview) ??
      asString(taskRaw.webhook_secret_preview) ??
      asString(raw.secretPreview) ??
      asString(raw.secret_preview);
    const secret =
      asString(taskRaw.webhookSecret) ??
      asString(taskRaw.webhook_secret) ??
      asString(raw.secret);
    const bearerToken =
      asString(taskRaw.webhookBearerToken) ??
      asString(taskRaw.webhook_bearer_token) ??
      asString(taskRaw.webhookToken) ??
      asString(taskRaw.webhook_token) ??
      asString(raw.bearerToken) ??
      asString(raw.bearer_token);
    const maxDeliveryAgeMinutes =
      typeof raw.maxDeliveryAgeMinutes === "number" && Number.isFinite(raw.maxDeliveryAgeMinutes)
        ? raw.maxDeliveryAgeMinutes
        : undefined;
    const dedupe = parseWebhookDedupe(raw.dedupe);
    const allowChecksWithoutPullRequest =
      typeof raw.allowChecksWithoutPullRequest === "boolean"
        ? raw.allowChecksWithoutPullRequest
        : undefined;
    const filters = parseWebhookFilters(raw.filters);
    const captureModeRaw =
      raw.captureMode ?? raw.capture_mode ?? taskRaw.captureMode ?? taskRaw.capture_mode;
    const captureMode = typeof captureModeRaw === "boolean" ? captureModeRaw : undefined;
    const capturedSample = parseWebhookCapturedSample(
      raw.capturedSample ??
        raw.captured_sample ??
        taskRaw.capturedSample ??
        taskRaw.captured_sample ??
        taskRaw.lastCapturedPayload ??
        taskRaw.last_captured_payload,
    );
    const hasExtendedPresetSignal =
      rawPreset !== null ||
      scheme !== null ||
      signaturePrefix !== null ||
      signatureEncoding !== null ||
      timestampHeader !== null;
    const preset = hasExtendedPresetSignal
      ? inferWebhookPreset({
          preset: rawPreset,
          scheme,
          signatureSet,
          signatureHeader,
          signaturePrefix,
          signatureEncoding,
          timestampHeader,
        })
      : undefined;
    return {
      type: "webhook",
      signatureSet,
      ...(preset ? { preset } : {}),
      ...(scheme ? { scheme } : {}),
      ...(signatureRequired !== undefined ? { signatureRequired } : {}),
      ...(signatureSecretRef ? { signatureSecretRef } : {}),
      ...(signatureHeader ? { signatureHeader } : {}),
      ...(signaturePrefix ? { signaturePrefix } : {}),
      ...(signatureEncoding ? { signatureEncoding } : {}),
      ...(timestampHeader ? { timestampHeader } : {}),
      ...(webhookUrl ? { webhookUrl } : {}),
      ...(webhookUrlUnavailableReason ? { webhookUrlUnavailableReason } : {}),
      ...(secretPreview ? { secretPreview } : {}),
      ...(secret ? { secret } : {}),
      ...(bearerToken ? { bearerToken } : {}),
      ...(maxDeliveryAgeMinutes !== undefined ? { maxDeliveryAgeMinutes } : {}),
      ...(dedupe ? { dedupe } : {}),
      ...(allowChecksWithoutPullRequest !== undefined ? { allowChecksWithoutPullRequest } : {}),
      ...(filters ? { filters } : {}),
      ...(captureMode !== undefined ? { captureMode } : {}),
      ...(capturedSample ? { capturedSample } : {}),
    };
  }
  return null;
}

function toWireSchedule(schedule: RoutineSchedule): ScheduledTaskSchedule {
  if (schedule.type === "interval") {
    return {
      type: "interval",
      everyMs: Math.max(MIN_ROUTINE_INTERVAL_MS, Math.round(schedule.everyMs)),
    };
  }
  if (schedule.type === "fixed_time") {
    const weekdays = normalizeWeekdays(schedule.weekdays);
    return {
      type: "fixed_time",
      timeOfDay: schedule.timeOfDay,
      ...(weekdays ? { weekdays } : {}),
    };
  }
  const signatureHeader = asString(schedule.signatureHeader);
  const signaturePrefix =
    typeof schedule.signaturePrefix === "string" && schedule.signaturePrefix.length > 0
      ? schedule.signaturePrefix
      : null;
  const signatureEncoding = schedule.signatureEncoding ?? null;
  const timestampHeader = asString(schedule.timestampHeader);
  const signatureSecretRef = asString(schedule.signatureSecretRef);
  const filters =
    schedule.filters && schedule.filters.length > 0
      ? schedule.filters.map((filter) =>
          filter.op === "exists"
            ? { path: filter.path, op: filter.op }
            : filter.op === "in"
              ? { path: filter.path, op: filter.op, value: [...filter.value] }
              : { path: filter.path, op: filter.op, value: filter.value },
        )
      : undefined;
  const wire: Record<string, unknown> = {
    type: "webhook",
    ...(signatureHeader
      ? {
          signature: {
            header: signatureHeader,
            ...(signaturePrefix ? { prefix: signaturePrefix } : {}),
            ...(signatureEncoding ? { encoding: signatureEncoding } : {}),
            ...(typeof schedule.signatureRequired === "boolean"
              ? { required: schedule.signatureRequired }
              : {}),
            secretSet: Boolean(schedule.signatureSet),
            ...(signatureSecretRef ? { secretRef: signatureSecretRef } : {}),
          },
        }
      : {}),
    ...(timestampHeader ? { timestampHeader } : {}),
    ...(typeof schedule.maxDeliveryAgeMinutes === "number"
      ? { maxDeliveryAgeMinutes: schedule.maxDeliveryAgeMinutes }
      : {}),
    ...(schedule.dedupe ? { dedupe: schedule.dedupe } : {}),
    ...(typeof schedule.allowChecksWithoutPullRequest === "boolean"
      ? { allowChecksWithoutPullRequest: schedule.allowChecksWithoutPullRequest }
      : {}),
    ...(filters ? { filters } : {}),
    ...(schedule.scheme ? { scheme: schedule.scheme } : {}),
    ...(typeof schedule.captureMode === "boolean" ? { captureMode: schedule.captureMode } : {}),
  };
  return wire as unknown as ScheduledTaskSchedule;
}

function parseRoutineEntry(raw: unknown): RoutineEntry | null {
  if (!isRecord(raw)) return null;
  const id = asString(raw.scheduledTaskId) ?? asString(raw.id);
  const prompt = asString(raw.prompt);
  const title = asString(raw.title) ?? prompt;
  const schedule = parseSchedule(raw.schedule, raw);
  if (!id || !title || !prompt || !schedule) return null;

  const lastRunRecord = isRecord(raw.lastRun) ? raw.lastRun : null;
  const lastRunThreadId =
    asString(raw.lastRunThreadId) ?? asString(lastRunRecord?.threadId);
  const lastRunAt =
    asString(raw.lastRunAt) ??
    asString(lastRunRecord?.completedAt) ??
    asString(lastRunRecord?.dispatchedAt) ??
    asString(lastRunRecord?.requestedAt);
  const lastRunError =
    asString(raw.lastRunError) ?? asString(lastRunRecord?.error);

  const createdByActor = isRecord(raw.createdBy) ? raw.createdBy : null;
  const createdBy = parseCreatorKind(raw.createdBy);
  const createdByThreadId =
    asString(raw.createdByThreadId) ??
    asString(createdByActor?.threadId) ??
    (createdBy === "agent" ? asString(raw.boundThreadId) ?? asString(raw.threadId) : null);
  const createdByThreadTitle =
    asString(raw.createdByThreadTitle) ?? asString(createdByActor?.threadTitle);

  return {
    id,
    title,
    prompt,
    enabled: raw.enabled !== false,
    schedule,
    nextRunAt: asString(raw.nextRunAt),
    lastRunAt,
    lastRunStatus: parseLastRunStatus(raw.lastRunStatus),
    lastRunError,
    lastRunThreadId,
    ...(typeof raw.runCount === "number" ? { runCount: raw.runCount } : {}),
    notificationPolicy: parseNotificationPolicy(raw.notificationPolicy),
    projectTitle: asString(raw.projectTitle),
    createdBy,
    createdByThreadId,
    createdByThreadTitle,
    createdAt: asString(raw.createdAt) ?? new Date(0).toISOString(),
    boundThreadId: asString(raw.boundThreadId)?.trim() ?? null,
  };
}

function isUnsupportedCommand(result: CommandResult): boolean {
  const code = String(result.error?.code ?? "");
  const reason = result.error?.reason ?? "";
  const message = result.error?.message ?? "";
  return (
    code === "bad_frame" ||
    code === "unsupported" ||
    code === "unsupported_command" ||
    code === "not_available" ||
    code === "unimplemented" ||
    reason === "unsupported" ||
    reason === "unsupported_command" ||
    reason === "not_available" ||
    reason === "unimplemented" ||
    reason === "bad_frame" ||
    /not a valid [a-z0-9_]+ frame/i.test(message) ||
    /unsupported command/i.test(message) ||
    /unknown command/i.test(message) ||
    /unknown variant/i.test(message)
  );
}

function isDisconnectedResult(result: CommandResult): boolean {
  const code = String(result.error?.code ?? "");
  const reason = result.error?.reason ?? "";
  return (
    code === "not_connected" ||
    code === "disconnected" ||
    reason === "not_connected" ||
    reason === "disconnected"
  );
}

export type RoutinesHostAvailability = "disconnected" | "available" | "unavailable";

/**
 * Probes scheduled-task command availability directly via `list_scheduled_tasks`.
 * Live hosts implement scheduled-task WS commands unconditionally without advertising a
 * separate `host_status` capability bit, while older or restricted hosts reject the frame
 * with an explicit unsupported/bad_frame error.
 */
async function probeHostRoutinesSupport(client: HostClient): Promise<RoutinesHostAvailability> {
  if (client.getSnapshot().connection !== "open") {
    return "disconnected";
  }
  try {
    const result = await sendRoutineCommand(client, { type: "list_scheduled_tasks" });
    if (!result.ok) {
      if (isDisconnectedResult(result)) return "disconnected";
      if (isUnsupportedCommand(result)) return "unavailable";
      return "unavailable";
    }
    const valueRecord = asCommandPayload(result.value);
    return valueRecord && Array.isArray(valueRecord.scheduledTasks) ? "available" : "unavailable";
  } catch {
    return client.getSnapshot().connection === "open" ? "unavailable" : "disconnected";
  }
}

export async function probeRoutinesHostAvailability(
  client: HostClient | null,
): Promise<RoutinesHostAvailability> {
  if (!client || client.getSnapshot().connection !== "open") {
    return "disconnected";
  }
  return probeHostRoutinesSupport(client);
}

function mutationErrorCode(
  result: CommandResult,
): "invalid_request" | "not_found" | "unavailable" | "error" {
  if (isDisconnectedResult(result) || isUnsupportedCommand(result)) return "unavailable";
  if (result.error?.code === "invalid_request") return "invalid_request";
  if (result.error?.code === "not_found") return "not_found";
  return "error";
}

function sendRoutineCommand(
  client: HostClient,
  payload: CommandBody,
): Promise<CommandResult> {
  return client.command(payload);
}

/**
 * Additive bridge for W1-A webhook host commands (`list_webhook_deliveries`,
 * `test_webhook_task`, `replay_webhook_delivery`, `rotate_webhook_secret`,
 * `captureMode` updates) that land concurrently in `goat2-host`.
 */
function sendWebhookExtensionCommand(
  client: HostClient,
  payload: Readonly<Record<string, unknown>>,
): Promise<CommandResult> {
  return client.command(payload as unknown as CommandBody);
}

/**
 * Host-backed RoutinesStorePort adapter.
 * Dispatches scheduled-task WS commands directly when connected and maps disconnected,
 * unsupported-command, and malformed-payload responses cleanly to explicit store states.
 */
export function createHostRoutinesStore(client: HostClient | null): RoutinesStorePort {
  return {
    async listRoutines(): Promise<RoutinesListResult> {
      if (!client || client.getSnapshot().connection !== "open") {
        return { ok: false, kind: "disconnected" };
      }
      const result = await sendRoutineCommand(client, { type: "list_scheduled_tasks" });
      if (!result.ok) {
        if (isDisconnectedResult(result)) return { ok: false, kind: "disconnected" };
        if (isUnsupportedCommand(result)) {
          return {
            ok: false,
            kind: "unavailable",
            ...(result.error?.message ? { message: result.error.message } : {}),
          };
        }
        return {
          ok: false,
          kind: "error",
          ...(result.error?.message ? { message: result.error.message } : {}),
        };
      }
      const valueRecord = asCommandPayload(result.value);
      const rawTasks = valueRecord && Array.isArray(valueRecord.scheduledTasks)
        ? valueRecord.scheduledTasks
        : null;
      if (!rawTasks) {
        return { ok: false, kind: "unavailable" };
      }
      const routines: RoutineEntry[] = [];
      for (const item of rawTasks) {
        const parsed = parseRoutineEntry(item);
        if (parsed) routines.push(parsed);
      }
      const timeZone = valueRecord ? asString(valueRecord.timeZone) : null;
      return { ok: true, routines, ...(timeZone ? { timeZone } : {}) };
    },

    async createRoutine(input: CreateRoutineInput): Promise<RoutinesMutationResult<RoutineEntry>> {
      if (!client || client.getSnapshot().connection !== "open") {
        return { ok: false, message: webT("settings.routines.error.notConnected"), code: "unavailable" };
      }
      const boundThreadId = asString(input.boundThreadId)?.trim() ?? null;
      const result = await sendRoutineCommand(client, {
        type: "create_scheduled_task",
        title: input.title,
        prompt: input.prompt,
        enabled: input.enabled,
        schedule: toWireSchedule(input.schedule),
        notificationPolicy: input.notificationPolicy,
        // A bot's routine posts every run into the bot's own chat (freshSession stays off: the WS host refuses it).
        ...(boundThreadId ? { boundThreadId } : {}),
      });
      if (!result.ok) {
        return {
          ok: false,
          message: result.error?.message ?? webT("settings.routines.error.createFailed"),
          code: mutationErrorCode(result),
        };
      }
      const valueRecord = asCommandPayload(result.value);
      const parsed = valueRecord ? parseRoutineEntry(valueRecord.scheduledTask) : null;
      if (!parsed) {
        return { ok: false, message: webT("settings.routines.error.unexpectedPayload"), code: "error" };
      }
      return { ok: true, routine: parsed };
    },

    async updateRoutine(
      id: string,
      input: UpdateRoutineInput,
    ): Promise<RoutinesMutationResult<RoutineEntry>> {
      if (!client || client.getSnapshot().connection !== "open") {
        return { ok: false, message: webT("settings.routines.error.notConnected"), code: "unavailable" };
      }
      const boundThreadId =
        input.boundThreadId === undefined ? undefined : (asString(input.boundThreadId)?.trim() ?? null);
      const result = await sendRoutineCommand(client, {
        type: "update_scheduled_task",
        scheduledTaskId: id,
        // Present-nullable on the wire: a thread id binds, null unbinds, absent keeps the stored binding.
        ...(boundThreadId !== undefined ? { boundThreadId } : {}),
        ...(input.notificationPolicy ? { notificationPolicy: input.notificationPolicy } : {}),
      });
      if (!result.ok) {
        return {
          ok: false,
          message: result.error?.message ?? webT("settings.routines.error.updateFailed"),
          code: mutationErrorCode(result),
        };
      }
      const valueRecord = asCommandPayload(result.value);
      const parsed = valueRecord ? parseRoutineEntry(valueRecord.scheduledTask) : null;
      return parsed ? { ok: true, routine: parsed } : { ok: true };
    },

    async setRoutineEnabled(
      id: string,
      enabled: boolean,
    ): Promise<RoutinesMutationResult<RoutineEntry>> {
      if (!client || client.getSnapshot().connection !== "open") {
        return { ok: false, message: webT("settings.routines.error.notConnected"), code: "unavailable" };
      }
      const result = await sendRoutineCommand(client, {
        type: "update_scheduled_task",
        scheduledTaskId: id,
        enabled,
      });
      if (!result.ok) {
        return {
          ok: false,
          message: result.error?.message ?? webT("settings.routines.error.updateFailed"),
          code: mutationErrorCode(result),
        };
      }
      const valueRecord = asCommandPayload(result.value);
      const parsed = valueRecord ? parseRoutineEntry(valueRecord.scheduledTask) : null;
      return parsed ? { ok: true, routine: parsed } : { ok: true };
    },

    async runRoutineNow(id: string): Promise<RoutinesMutationResult<RoutineEntry>> {
      if (!client || client.getSnapshot().connection !== "open") {
        return { ok: false, message: webT("settings.routines.error.notConnected"), code: "unavailable" };
      }
      const result = await sendRoutineCommand(client, {
        type: "run_scheduled_task",
        scheduledTaskId: id,
      });
      if (!result.ok) {
        return {
          ok: false,
          message: result.error?.message ?? webT("settings.routines.error.startFailed"),
          code: mutationErrorCode(result),
        };
      }
      const valueRecord = asCommandPayload(result.value);
      const runRecord =
        valueRecord && isRecord(valueRecord.scheduledTaskRun)
          ? valueRecord.scheduledTaskRun
          : null;
      const rawTask = runRecord?.task ?? valueRecord?.scheduledTask;
      const parsed = rawTask !== undefined ? parseRoutineEntry(rawTask) : null;
      if (!parsed) return { ok: true };
      const runThreadId = asString(runRecord?.threadId);
      const routine =
        parsed.lastRunThreadId === null && runThreadId !== null
          ? { ...parsed, lastRunThreadId: runThreadId }
          : parsed;
      return { ok: true, routine };
    },

    async deleteRoutine(id: string): Promise<RoutinesMutationResult> {
      if (!client || client.getSnapshot().connection !== "open") {
        return { ok: false, message: webT("settings.routines.error.notConnected"), code: "unavailable" };
      }
      const result = await sendRoutineCommand(client, {
        type: "delete_scheduled_task",
        scheduledTaskId: id,
      });
      if (!result.ok) {
        return {
          ok: false,
          message: result.error?.message ?? webT("settings.routines.error.deleteFailed"),
          code: mutationErrorCode(result),
        };
      }
      return { ok: true };
    },

    async rotateWebhookSecret(
      id: string,
    ): Promise<RoutinesMutationResult<WebhookSecretRotateResult>> {
      if (!client || client.getSnapshot().connection !== "open") {
        return { ok: false, message: webT("settings.routines.error.notConnected"), code: "unavailable" };
      }
      const result = await sendWebhookExtensionCommand(client, {
        type: "rotate_webhook_secret",
        scheduledTaskId: id,
      });
      if (!result.ok) {
        return {
          ok: false,
          message: result.error?.message ?? webT("settings.routines.webhook.rotateError"),
          code: mutationErrorCode(result),
        };
      }
      if (
        hasMismatchedWebhookTaskId(result.value, id) ||
        hasExplicitFailureSignal(result.value)
      ) {
        return {
          ok: false,
          message: webT("settings.routines.webhook.rotateError"),
          code: "error",
        };
      }
      const parsed = parseWebhookSecretRotatePayload(result.value);
      const confirmed =
        parsed.secret !== null ||
        parsed.secretPreview !== null ||
        parsed.bearerToken !== null ||
        parsed.webhookUrl !== null ||
        parsed.rotatedAt !== null;
      if (!confirmed) {
        return {
          ok: false,
          message: webT("settings.routines.webhook.rotateError"),
          code: "error",
        };
      }
      return { ok: true, routine: parsed };
    },

    async setWebhookCaptureMode(
      id: string,
      captureMode: boolean,
      schedule?: RoutineWebhookSchedule,
    ): Promise<RoutinesMutationResult<RoutineEntry>> {
      if (!client || client.getSnapshot().connection !== "open") {
        return { ok: false, message: webT("settings.routines.error.notConnected"), code: "unavailable" };
      }
      const payload: Record<string, unknown> = schedule
        ? {
            type: "update_scheduled_task",
            scheduledTaskId: id,
            schedule: toWireSchedule({ ...schedule, captureMode }),
          }
        : {
            type: "update_scheduled_task",
            scheduledTaskId: id,
            captureMode,
          };
      const result = await sendWebhookExtensionCommand(client, payload);
      if (!result.ok) {
        return {
          ok: false,
          message: result.error?.message ?? webT("settings.routines.webhook.captureModeError"),
          code: mutationErrorCode(result),
        };
      }
      const valueRecord = asCommandPayload(result.value);
      const directCapture = valueRecord?.captureMode ?? valueRecord?.capture_mode;
      const hasTaskPayload = valueRecord !== null && valueRecord.scheduledTask !== undefined;
      if (hasTaskPayload) {
        const parsed = parseRoutineEntry(valueRecord.scheduledTask);
        if (!parsed || parsed.id !== id || parsed.schedule.type !== "webhook") {
          return {
            ok: false,
            message: webT("settings.routines.webhook.captureModeError"),
            code: "error",
          };
        }
        if (directCapture !== undefined && directCapture !== captureMode) {
          return {
            ok: false,
            message: webT("settings.routines.webhook.captureModeError"),
            code: "error",
          };
        }
        if (parsed.schedule.captureMode === captureMode) {
          return { ok: true, routine: parsed };
        }
        if (parsed.schedule.captureMode === undefined && directCapture === captureMode) {
          return {
            ok: true,
            routine: {
              ...parsed,
              schedule: {
                ...parsed.schedule,
                captureMode,
              },
            },
          };
        }
        return {
          ok: false,
          message: webT("settings.routines.webhook.captureModeError"),
          code: "error",
        };
      }
      const responseTaskId = valueRecord
        ? (asString(valueRecord.scheduledTaskId) ?? asString(valueRecord.id))
        : null;
      if (directCapture === captureMode && (responseTaskId === null || responseTaskId === id)) {
        return { ok: true };
      }
      return {
        ok: false,
        message: webT("settings.routines.webhook.captureModeError"),
        code: "error",
      };
    },

    async sendWebhookTestEvent(
      id: string,
    ): Promise<RoutinesMutationResult<WebhookTestEventResult>> {
      if (!client || client.getSnapshot().connection !== "open") {
        return { ok: false, message: webT("settings.routines.error.notConnected"), code: "unavailable" };
      }
      const result = await sendWebhookExtensionCommand(client, {
        type: "test_webhook_task",
        scheduledTaskId: id,
      });
      if (!result.ok) {
        return {
          ok: false,
          message: result.error?.message ?? webT("settings.routines.webhook.testEventError"),
          code: mutationErrorCode(result),
        };
      }
      const parsed = parseWebhookTestEventPayload(result.value);
      if (!parsed.ok) {
        return {
          ok: false,
          message: parsed.message ?? webT("settings.routines.webhook.testEventError"),
          code: "error",
        };
      }
      return { ok: true, routine: parsed };
    },

    async listWebhookDeliveries(
      id: string,
      limit = 20,
    ): Promise<WebhookDeliveriesListResult> {
      if (!client || client.getSnapshot().connection !== "open") {
        return { ok: false, message: webT("settings.routines.error.notConnected"), code: "unavailable" };
      }
      const result = await sendWebhookExtensionCommand(client, {
        type: "list_webhook_deliveries",
        scheduledTaskId: id,
        limit,
      });
      if (!result.ok) {
        return {
          ok: false,
          message: result.error?.message ?? webT("settings.routines.webhook.deliveriesError"),
          code: mutationErrorCode(result),
        };
      }
      return { ok: true, deliveries: parseWebhookDeliveriesPayload(result.value) };
    },

    async replayWebhookDelivery(
      id: string,
      deliveryId: string,
    ): Promise<RoutinesMutationResult<WebhookDeliveryRecord>> {
      if (!client || client.getSnapshot().connection !== "open") {
        return { ok: false, message: webT("settings.routines.error.notConnected"), code: "unavailable" };
      }
      const result = await sendWebhookExtensionCommand(client, {
        type: "replay_webhook_delivery",
        scheduledTaskId: id,
        deliveryId,
      });
      if (!result.ok) {
        return {
          ok: false,
          message: result.error?.message ?? webT("settings.routines.webhook.deliveryReplayError"),
          code: mutationErrorCode(result),
        };
      }
      if (hasMismatchedWebhookTaskId(result.value, id)) {
        return {
          ok: false,
          message: webT("settings.routines.webhook.deliveryReplayError"),
          code: "error",
        };
      }
      const parsed = parseWebhookReplayPayload(result.value);
      if (!parsed.ok) {
        return {
          ok: false,
          message: parsed.message ?? webT("settings.routines.webhook.deliveryReplayError"),
          code: "error",
        };
      }
      return parsed.delivery ? { ok: true, routine: parsed.delivery } : { ok: true };
    },
  };
}
