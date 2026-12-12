export type SupabaseCredentialErrorCode = "invalidUrl" | "invalidKey" | "credentialsRejected" | "connectionFailed";

export interface SupabaseCredentialValidation {
  valid: boolean;
  errorCode?: SupabaseCredentialErrorCode;
}

const JWT_KEY_PATTERN = /^[A-Za-z0-9_-]+\.([A-Za-z0-9_-]+)\.[A-Za-z0-9_-]+$/;
// Only the publishable format: an sb_secret_ key bypasses RLS and must never
// be stored in the browser or copied into a share link (docs/SECURITY.md).
const PUBLISHABLE_KEY_PATTERN = /^sb_publishable_[A-Za-z0-9_-]+$/;

function decodeBase64Url(segment: string): string | null {
  try {
    const base64 = segment.replace(/-/g, "+").replace(/_/g, "/");
    const padded = base64 + "=".repeat((4 - (base64.length % 4)) % 4);
    return atob(padded);
  } catch {
    return null;
  }
}

// A legacy JWT key is accepted only when its payload says role "anon". The
// service_role JWT has the same shape and would otherwise pass, then end up
// in localStorage and in the `key` parameter of every public share link.
function isAnonJwt(value: string): boolean {
  const match = JWT_KEY_PATTERN.exec(value);
  if (!match) return false;
  const payload = decodeBase64Url(match[1]!);
  if (!payload) return false;
  try {
    const claims = JSON.parse(payload) as { role?: unknown };
    return claims.role === "anon";
  } catch {
    return false;
  }
}

export function parseSupabaseUrl(value: string): URL | null {
  try {
    const parsed = new URL(value);
    if (parsed.protocol !== "https:" || !parsed.hostname) {
      return null;
    }

    return parsed;
  } catch {
    return null;
  }
}

// True only for keys that are safe to hold in the browser: an sb_publishable_
// key or a legacy JWT whose role is "anon". Rejects sb_secret_ keys and
// service_role JWTs.
export function isPlausibleSupabaseKey(value: string): boolean {
  return PUBLISHABLE_KEY_PATTERN.test(value) || isAnonJwt(value);
}

export async function validateSupabaseCredentials(
  url: string,
  anonKey: string,
): Promise<SupabaseCredentialValidation> {
  const parsedUrl = parseSupabaseUrl(url);
  if (!parsedUrl) {
    return { valid: false, errorCode: "invalidUrl" };
  }

  if (!isPlausibleSupabaseKey(anonKey)) {
    return { valid: false, errorCode: "invalidKey" };
  }

  let response: Response;
  try {
    // auth/v1/settings accepts anon/publishable keys and reliably distinguishes
    // a wrong key (401) from a wrong/unreachable URL (network error or non-2xx),
    // unlike rest/v1/ which now requires a secret key for its root/introspection route.
    response = await fetch(new URL("/auth/v1/settings", parsedUrl.origin), {
      method: "GET",
      headers: { apikey: anonKey },
    });
  } catch {
    return { valid: false, errorCode: "connectionFailed" };
  }

  if (response.status === 401 || response.status === 403) {
    return { valid: false, errorCode: "credentialsRejected" };
  }

  if (!response.ok) {
    return { valid: false, errorCode: "connectionFailed" };
  }

  return { valid: true };
}
