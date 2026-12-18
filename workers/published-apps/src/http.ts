export const BASE_CSP =
  "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; font-src data:; connect-src 'none'; worker-src 'none'; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'; sandbox allow-scripts allow-forms";

const FORM_CSP = BASE_CSP.replace("form-action 'none'", "form-action 'self'");
const PERMISSIONS_POLICY =
  "camera=(), microphone=(), geolocation=(), payment=(), usb=(), serial=(), bluetooth=(), clipboard-read=(), clipboard-write=(), display-capture=(), fullscreen=()";

export function jsonResponse(
  status: number,
  body: Record<string, unknown>,
): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json; charset=utf-8" },
  });
}

export function apiError(status: number, code: string): Response {
  return jsonResponse(status, { code });
}

export function publicResponse(
  body: BodyInit | null,
  options: {
    status?: number;
    formPage?: boolean;
    cacheControl?: string;
    headers?: Record<string, string>;
  } = {},
): Response {
  return new Response(body, {
    status: options.status ?? 200,
    headers: {
      "Content-Type": "text/html; charset=utf-8",
      "Content-Security-Policy": options.formPage ? FORM_CSP : BASE_CSP,
      "Permissions-Policy": PERMISSIONS_POLICY,
      "X-Content-Type-Options": "nosniff",
      "Referrer-Policy": "no-referrer",
      "X-Robots-Tag": "noindex, nofollow",
      "Cache-Control": options.cacheControl ?? "no-store",
      ...options.headers,
    },
  });
}

export function publicNotFound(cacheControl = "no-store"): Response {
  return publicResponse("Not found", { status: 404, cacheControl });
}
