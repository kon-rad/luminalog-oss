// Request tagging for the monthly AI allowance. The server is the only
// authority on tiers, metering and refusals; the client only says what it
// understands and what kind of call it is making.
//
// This module has no imports on purpose: both the browser client and the
// same-origin proxy routes (app/api/**/route.ts) use it.

/** Tells the server this client understands the allowance 402 bodies. */
export const CAPABILITIES_HEADER = 'X-Argo-Capabilities'
export const CAPABILITIES_VALUE = 'credits'
/** Present (as `background`) when no user action started the call. */
export const ORIGIN_HEADER = 'X-Argo-AI-Origin'
/** One UUID per user action, reused when that same action is retried. */
export const OPERATION_ID_HEADER = 'X-Argo-Operation-Id'

export type AIOrigin = 'user' | 'background'

export interface RequestTags {
  /** Defaults to `user`. Pass `background` for calls no user action started. */
  origin?: AIOrigin
  /** Reuse the same id when retrying the same action. Generated when omitted. */
  operationId?: string
}

/** Tag for calls that run without a user action (indexing, automatic summaries). */
export const BACKGROUND: RequestTags = { origin: 'background' }

const AI_PATH_PREFIXES = ['/api/ai/', '/api/rag/', '/v1/ai/']
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i

/** True for the routes that can reach a hosted AI model. */
export function isAIPath(path: string): boolean {
  return AI_PATH_PREFIXES.some(prefix => path.startsWith(prefix))
}

export function isOperationId(value: unknown): value is string {
  return typeof value === 'string' && UUID.test(value)
}

export function newOperationId(): string {
  return crypto.randomUUID()
}

/**
 * Give an AI request its operation id once, before the first attempt, so an
 * automatic retry (the 401 token refresh) sends the same id. A caller-supplied
 * id that is not a UUID is replaced, never forwarded.
 */
export function resolveTags(path: string, tags?: RequestTags): RequestTags {
  if (!isAIPath(path)) return {}
  return {
    origin: tags?.origin,
    operationId: isOperationId(tags?.operationId) ? tags.operationId : newOperationId(),
  }
}

/**
 * Headers for one request. The capability header goes on every API request;
 * origin and operation id only on AI requests. `tags` must already have been
 * through `resolveTags`.
 */
export function creditsHeaders(path: string, tags?: RequestTags): Record<string, string> {
  const headers: Record<string, string> = { [CAPABILITIES_HEADER]: CAPABILITIES_VALUE }
  if (!isAIPath(path)) return headers
  if (tags?.origin === 'background') headers[ORIGIN_HEADER] = 'background'
  if (isOperationId(tags?.operationId)) headers[OPERATION_ID_HEADER] = tags.operationId
  return headers
}

/**
 * Proxy side: copy the three allowance headers from the browser request to the
 * upstream API request. Only well-formed values pass, so a proxy never relays
 * arbitrary header content.
 */
export function forwardCreditsHeaders(source: Headers): Record<string, string> {
  const result: Record<string, string> = {}
  const capabilities = source.get(CAPABILITIES_HEADER)
  if (capabilities && /^[a-z0-9_,-]{1,64}$/i.test(capabilities)) result[CAPABILITIES_HEADER] = capabilities
  if (source.get(ORIGIN_HEADER) === 'background') result[ORIGIN_HEADER] = 'background'
  const operationId = source.get(OPERATION_ID_HEADER)
  if (isOperationId(operationId)) result[OPERATION_ID_HEADER] = operationId
  return result
}
