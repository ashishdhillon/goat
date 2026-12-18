import {
  createOwnerLink,
  deleteSnapshot,
  fenceSnapshot,
  putSnapshot,
  updateVisibility,
} from "./account";
import { apiError, publicNotFound } from "./http";
import {
  handlePasscode,
  openOwnerLink,
  serveSnapshot,
} from "./public";
import { authenticate } from "./store";
import type { Env } from "./types";

async function handleApi(
  request: Request,
  env: Env,
  now: number,
): Promise<Response> {
  const match = /^\/v1\/snapshots\/([^/]+)(?:\/(fence-revoked|visibility|owner-link))?$/.exec(
    new URL(request.url).pathname,
  );
  if (!match) return apiError(404, "not_found");
  const accountId = await authenticate(request, env);
  if (accountId === null) return apiError(401, "unauthorized");
  const snapshotId = match[1] ?? "";
  const action = match[2];

  if (action === undefined && request.method === "PUT") {
    return putSnapshot(request, env, accountId, snapshotId, now);
  }
  if (action === undefined && request.method === "DELETE") {
    return deleteSnapshot(env, accountId, snapshotId);
  }
  if (action === "fence-revoked" && request.method === "POST") {
    return fenceSnapshot(env, accountId, snapshotId);
  }
  if (action === "visibility" && request.method === "POST") {
    return updateVisibility(request, env, accountId, snapshotId);
  }
  if (action === "owner-link" && request.method === "POST") {
    return createOwnerLink(request, env, accountId, snapshotId, now);
  }
  return apiError(404, "not_found");
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const now = Date.now();
    const pathname = new URL(request.url).pathname;
    if (pathname.startsWith("/v1/")) return handleApi(request, env, now);

    const match = /^\/(a|o|p)\/([^/]+)$/.exec(pathname);
    const kind = match?.[1];
    const snapshotId = match?.[2] ?? "";
    if (kind === "a" && request.method === "GET") {
      return serveSnapshot(request, env, snapshotId, now);
    }
    if (kind === "o" && request.method === "GET") {
      return openOwnerLink(request, env, snapshotId, now);
    }
    if (
      kind === "p" &&
      (request.method === "GET" || request.method === "POST")
    ) {
      return handlePasscode(request, env, snapshotId, now);
    }
    if (pathname.startsWith("/a/") || pathname.startsWith("/o/") || pathname.startsWith("/p/")) {
      return publicNotFound();
    }
    return new Response("Not found", { status: 404 });
  },
};
