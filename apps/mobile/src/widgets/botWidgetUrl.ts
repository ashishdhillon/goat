const EXACT_WIDGET_ROUTE = /^(?:bots|threads)\/[A-Za-z0-9_-]{1,128}$/;

/** Only the two native app routes a home-screen widget may open. */
export function botWidgetUrl(value: string): string {
  if (
    !value.startsWith("goat2:") ||
    value.includes("?") ||
    value.includes("#") ||
    /[\u0000-\u0020\u007f]/.test(value)
  ) {
    return "";
  }

  let parsed: URL;
  try {
    parsed = new URL(value);
  } catch {
    return "";
  }
  if (
    parsed.protocol !== "goat2:" ||
    parsed.username !== "" ||
    parsed.password !== "" ||
    parsed.port !== ""
  ) {
    return "";
  }

  const remainder = value.slice("goat2:".length);
  let route: string;
  if (remainder.startsWith("//")) {
    const authorityAndPath = remainder.slice(2);
    if (authorityAndPath.startsWith("//")) return "";
    route = authorityAndPath.startsWith("/")
      ? authorityAndPath.slice(1)
      : authorityAndPath;
  } else {
    route = remainder.startsWith("/") ? remainder.slice(1) : remainder;
  }
  return EXACT_WIDGET_ROUTE.test(route) ? value : "";
}
