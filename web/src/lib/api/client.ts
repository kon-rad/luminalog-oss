import { auth } from '../firebase'
import { aiRequestHeaders } from '@/lib/ai/settings'
import { automaticEnabled } from '@/lib/credits/automatic'
import { creditsHeaders, resolveTags, type AIOrigin, type RequestTags } from '@/lib/credits/headers'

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
 * The server answered 402 with `pro_required` (or with a body this client does
 * not recognise) on an AI/RAG consumption route: the caller is signed in but
 * has no active subscription and is not using their own key.
 *
 * Distinct from a plain Error so UI can open the upgrade modal instead of
 * showing a generic failure, and distinct from `requireAiConsent`'s 403, which
 * means "signed in and paid, but has not accepted AI data sharing".
 */
export class ProRequiredError extends Error {
  constructor(public readonly path: string, public readonly origin: AIOrigin = 'user') {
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

export type AllowanceErrorCode = 'allowance_exhausted' | 'allowance_reserved'
export type CreditsTier = 'free' | 'pro' | 'pro_plus'

/** The 402 body the server sends when a subscriber's monthly allowance stops a call. */
export interface AllowanceErrorBody {
  error: AllowanceErrorCode
  tier: CreditsTier | null
  remainingCredits: number
  /** When the allowance resets, or null when the server did not say. */
  resetsAtMs: number | null
  /** The tier that would lift the limit, or null when there is none. */
  upgradeTier: 'pro_plus' | null
}

/**
 * The server answered 402 because the monthly AI allowance stopped the call:
 * `allowance_exhausted` (nothing left) or `allowance_reserved` (a background
 * call that would eat into the share kept for the person's own requests).
 */
export class AllowanceError extends Error {
  constructor(
    public readonly path: string,
    public readonly body: AllowanceErrorBody,
    public readonly origin: AIOrigin = 'user',
  ) {
    super(`AI allowance refused ${path}: ${body.error}`)
    this.name = 'AllowanceError'
  }

  get code(): AllowanceErrorCode {
    return this.body.error
  }
}

/** Type guard for `AllowanceError`; see `isProRequired` for why not `instanceof`. */
export function isAllowanceError(e: unknown): e is AllowanceError {
  return e instanceof AllowanceError || (e as { name?: string })?.name === 'AllowanceError'
}

const TIERS: CreditsTier[] = ['free', 'pro', 'pro_plus']
const finite = (value: unknown): number | null => (typeof value === 'number' && Number.isFinite(value) ? value : null)

/**
 * Turn a 402 response into the typed error for it. Anything that is not a
 * recognised allowance body (including `pro_required`, an empty body or
 * non-JSON) stays a `ProRequiredError`, which is what every 402 meant before.
 */
export async function errorFor402(path: string, res: Response, origin: AIOrigin = 'user'): Promise<ProRequiredError | AllowanceError> {
  let parsed: unknown = null
  try { parsed = await res.json() } catch { /* not JSON: treated as pro_required */ }
  const body = (parsed && typeof parsed === 'object' ? parsed : {}) as Record<string, unknown>
  if (body.error !== 'allowance_exhausted' && body.error !== 'allowance_reserved') return new ProRequiredError(path, origin)
  return new AllowanceError(path, {
    error: body.error,
    tier: TIERS.includes(body.tier as CreditsTier) ? (body.tier as CreditsTier) : null,
    remainingCredits: finite(body.remainingCredits) ?? 0,
    resetsAtMs: finite(body.resetsAtMs),
    upgradeTier: body.upgradeTier === 'pro_plus' ? 'pro_plus' : null,
  }, origin)
}

export function textAIHeaders(path: string): Record<string, string> {
  return aiRequestHeaders(path, auth.currentUser?.uid ?? null)
}

type Method = 'GET' | 'POST' | 'PUT' | 'DELETE'

function doFetch(method: Method, path: string, token: string, body?: unknown, signal?: AbortSignal, tags?: RequestTags): Promise<Response> {
  const init: RequestInit = {
    method,
    signal,
    headers: { authorization: `Bearer ${token}`, ...textAIHeaders(path), ...creditsHeaders(path, tags) },
  }
  if (body !== undefined) {
    init.headers = { ...init.headers, 'content-type': 'application/json' }
    init.body = JSON.stringify(body)
  }
  return fetch(path, init)
}

/** Issue an authed request to a same-origin proxy route, retrying once with a
 * force-refreshed token on a 401 (matches iOS ProxyAPIClient). */
async function requestRaw(method: Method, path: string, body?: unknown, signal?: AbortSignal, tags?: RequestTags): Promise<Response> {
  const uid = auth.currentUser?.uid
  const token = await getIdToken(false)
  // Resolved once so the 401 retry below sends the same operation id.
  if (tags?.origin === 'background' && auth.currentUser && !automaticEnabled(auth.currentUser.uid)) {
    throw new Error('Automatic processing paused in Settings.')
  }
  const resolved = resolveTags(path, tags)
  let res = await doFetch(method, path, token, body, signal, resolved)
  if (res.status === 401) {
    if (auth.currentUser?.uid !== uid) throw new Error('Account changed. Please retry.')
    const refreshed = await getIdToken(true)
    res = await doFetch(method, path, refreshed, body, signal, resolved)
  }
  return res
}

async function requestJson<T>(method: Method, path: string, body?: unknown, signal?: AbortSignal, tags?: RequestTags): Promise<T> {
  const res = await requestRaw(method, path, body, signal, tags)
  // 402 is never retried: a fresh token cannot fix "you have not paid" or
  // "this month's allowance is used".
  if (res.status === 402) throw await errorFor402(path, res, tags?.origin ?? 'user')
  if (!res.ok) {
    if (path.startsWith('/api/ai/')) throw new Error(`AI request failed (${res.status}). Check your provider settings.`)
    const text = await res.text()
    throw new ApiError(res.status, `api ${method} ${path} failed: ${res.status} ${text}`)
  }
  return (await res.json()) as T
}

/** POST to a same-origin proxy route and return the raw Response (e.g. for SSE). */
export async function apiPostRaw(path: string, body: unknown, tags?: RequestTags): Promise<Response> {
  return requestRaw('POST', path, body, undefined, tags)
}

/** POST to a same-origin proxy route and parse the JSON response body as `T`. */
export async function apiPost<T>(path: string, body: unknown, signal?: AbortSignal, tags?: RequestTags): Promise<T> {
  return requestJson<T>('POST', path, body, signal, tags)
}

/** PUT to a same-origin proxy route and parse the JSON response body as `T`. */
export async function apiPut<T>(path: string, body: unknown, tags?: RequestTags): Promise<T> {
  return requestJson<T>('PUT', path, body, undefined, tags)
}

/** GET a same-origin proxy route and parse the JSON response body as `T`. */
export async function apiGet<T>(path: string, tags?: RequestTags): Promise<T> {
  return requestJson<T>('GET', path, undefined, undefined, tags)
}

/** DELETE a same-origin proxy route and parse the JSON response body as `T`. */
export async function apiDelete<T>(path: string): Promise<T> {
  return requestJson<T>('DELETE', path)
}
