import { auth } from '../firebase'
import { aiRequestHeaders } from '@/lib/ai/settings'

// Browser fetch wrapper for the same-origin proxy routes (app/api/**/route.ts).
// Attaches the signed-in user's Firebase ID token as a Bearer header and
// retries once with a force-refreshed token on a 401 (matches the iOS
// ProxyAPIClient behavior). `path` must be a same-origin route like
// '/api/keys/wrapped', never a cross-origin API_URL (avoids CORS).
//
// Dates in `body` serialize via JSON.stringify's default Date -> ISO-8601
// toJSON() behavior, so no custom replacer is needed.

async function getIdToken(forceRefresh: boolean): Promise<string> {
  const user = auth.currentUser
  if (!user) throw new Error('apiPost: no signed-in user')
  const token = await user.getIdToken(forceRefresh)
  if (auth.currentUser?.uid !== user.uid) throw new Error('Account changed. Please retry.')
  return token
}

/**
 * The server's `requirePro` guard returned 402 on an AI/RAG consumption route:
 * the caller is signed in but has no active `pro` entitlement.
 *
 * Distinct from a plain Error so UI can open the upgrade modal instead of
 * showing a generic failure, and distinct from `requireAiConsent`'s 403, which
 * means "signed in and paid, but has not accepted AI data sharing".
 */
export class ProRequiredError extends Error {
  constructor(public readonly path: string) {
    super(`Argo Pro required for ${path}`)
    this.name = 'ProRequiredError'
  }
}

/**
 * Type guard for `ProRequiredError`. Prefer this over `instanceof` at call
 * sites: an error crossing a module or bundle boundary can fail `instanceof`
 * while still being the same logical error.
 */
export function isProRequired(e: unknown): e is ProRequiredError {
  return e instanceof ProRequiredError || (e as { name?: string })?.name === 'ProRequiredError'
}

/** A non-2xx reply from a proxy route, keeping the status so callers can tell
 * a consent refusal (403) from a service failure. */
export class ApiError extends Error {
  constructor(public readonly status: number, message: string) {
    super(message)
    this.name = 'ApiError'
  }
}

/** Status of a failed proxy call, or undefined for network and other errors. */
export function apiErrorStatus(e: unknown): number | undefined {
  const status = (e as { name?: string; status?: unknown })?.name === 'ApiError' ? (e as { status?: unknown }).status : undefined
  return typeof status === 'number' ? status : undefined
}

export function textAIHeaders(path: string): Record<string, string> {
  return aiRequestHeaders(path, auth.currentUser?.uid ?? null)
}

type Method = 'GET' | 'POST' | 'PUT' | 'DELETE'

function doFetch(method: Method, path: string, token: string, body?: unknown, signal?: AbortSignal): Promise<Response> {
  const init: RequestInit = {
    method,
    signal,
    headers: { authorization: `Bearer ${token}`, ...textAIHeaders(path) },
  }
  if (body !== undefined) {
    init.headers = { ...init.headers, 'content-type': 'application/json' }
    init.body = JSON.stringify(body)
  }
  return fetch(path, init)
}

/** Issue an authed request to a same-origin proxy route, retrying once with a
 * force-refreshed token on a 401 (matches iOS ProxyAPIClient). */
async function requestRaw(method: Method, path: string, body?: unknown, signal?: AbortSignal): Promise<Response> {
  const uid = auth.currentUser?.uid
  const token = await getIdToken(false)
  let res = await doFetch(method, path, token, body, signal)
  if (res.status === 401) {
    if (auth.currentUser?.uid !== uid) throw new Error('Account changed. Please retry.')
    const refreshed = await getIdToken(true)
    res = await doFetch(method, path, refreshed, body, signal)
  }
  return res
}

async function requestJson<T>(method: Method, path: string, body?: unknown, signal?: AbortSignal): Promise<T> {
  const res = await requestRaw(method, path, body, signal)
  // 402 is never retried: a fresh token cannot fix "you have not paid".
  if (res.status === 402) throw new ProRequiredError(path)
  if (!res.ok) {
    if (path.startsWith('/api/ai/')) throw new Error(`AI request failed (${res.status}). Check your provider settings.`)
    const text = await res.text()
    throw new ApiError(res.status, `api ${method} ${path} failed: ${res.status} ${text}`)
  }
  return (await res.json()) as T
}

/** POST to a same-origin proxy route and return the raw Response (e.g. for SSE). */
export async function apiPostRaw(path: string, body: unknown): Promise<Response> {
  return requestRaw('POST', path, body)
}

/** POST to a same-origin proxy route and parse the JSON response body as `T`. */
export async function apiPost<T>(path: string, body: unknown, signal?: AbortSignal): Promise<T> {
  return requestJson<T>('POST', path, body, signal)
}

/** PUT to a same-origin proxy route and parse the JSON response body as `T`. */
export async function apiPut<T>(path: string, body: unknown): Promise<T> {
  return requestJson<T>('PUT', path, body)
}

/** GET a same-origin proxy route and parse the JSON response body as `T`. */
export async function apiGet<T>(path: string): Promise<T> {
  return requestJson<T>('GET', path)
}

/** DELETE a same-origin proxy route and parse the JSON response body as `T`. */
export async function apiDelete<T>(path: string): Promise<T> {
  return requestJson<T>('DELETE', path)
}
