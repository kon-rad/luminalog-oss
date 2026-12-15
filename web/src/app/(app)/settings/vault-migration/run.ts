// The screen's side of the server-side migration: the two calls it makes and
// how it words what the server answers. The migration itself runs in the API.
// Nothing here reads Firestore or storage.

export type RunState = 'idle' | 'running' | 'interrupted' | 'done' | 'failed'

export type RunStage =
  | 'starting' | 'copying_entries' | 'copying_conversations' | 'copying_messages' | 'copying_profile'
  | 'copying_reports' | 'copying_memories' | 'verifying' | 'fencing' | 'copying_changes' | 'switching'

/** The answer of GET /v1/vault/migration/run. */
export interface RunView {
  runId: string | null
  state: RunState
  stage: RunStage
  done: number
  /** 0 when the server does not know how many there are. */
  total: number
  error: string | null
  dryRun: boolean
}

export const RUN_PATH = '/api/vault/migration/run'
export const ACCOUNT_PATH = '/api/vault/account'
/** How often the screen asks for progress while a run works. */
export const POLL_MS = 2000
/** How many times one visit sends the run again after the server lost it (a restart). */
export const MAX_RESUMES = 5

export type GetToken = (forceRefresh: boolean) => Promise<string>

/** The API refused. `code` is the route's stable `error` value. */
export class RunRefused extends Error {
  readonly status: number
  readonly code: string
  constructor(status: number, code: string) {
    super(`migration run: ${code} (${status})`)
    this.name = 'RunRefused'
    this.status = status
    this.code = code
  }
}

async function call(getToken: GetToken, path: string, init: { method: 'GET' | 'POST'; body?: string }): Promise<unknown> {
  const send = async (forceRefresh: boolean): Promise<Response> =>
    fetch(path, {
      method: init.method,
      headers: {
        authorization: `Bearer ${await getToken(forceRefresh)}`,
        ...(init.body === undefined ? {} : { 'content-type': 'application/json' }),
      },
      body: init.body,
      cache: 'no-store',
    })
  let res = await send(false)
  if (res.status === 401) res = await send(true)
  let payload: unknown = null
  try {
    payload = await res.json()
  } catch {
    // A body that is not JSON is reported by status below.
  }
  if (!res.ok) {
    const code = (payload as { error?: unknown } | null)?.error
    throw new RunRefused(res.status, typeof code === 'string' ? code : `http_${res.status}`)
  }
  return payload
}

/** `shown` only for an account on Firestore that the server allows to migrate. */
export async function migrationShown(getToken: GetToken): Promise<boolean> {
  try {
    const account = (await call(getToken, ACCOUNT_PATH, { method: 'GET' })) as Record<string, unknown> | null
    return account?.backend === 'firestore' && account.migrationAllowed === true
  } catch {
    return false
  }
}

export async function getRun(getToken: GetToken): Promise<RunView> {
  return (await call(getToken, RUN_PATH, { method: 'GET' })) as RunView
}

/** Start a run, continue an interrupted one, or get the run that is already working. */
export async function postRun(getToken: GetToken, dataKey: string, dryRun: boolean): Promise<{ runId: string; state: RunState }> {
  const body = JSON.stringify(dryRun ? { dataKey, dryRun: true } : { dataKey })
  return (await call(getToken, RUN_PATH, { method: 'POST', body })) as { runId: string; state: RunState }
}

export function toBase64(bytes: Uint8Array): string {
  let binary = ''
  for (const byte of bytes) binary += String.fromCharCode(byte)
  return btoa(binary)
}

const REFUSALS: Record<string, string> = {
  migration_not_allowed: 'Migration is not available for this account. Nothing was changed.',
  already_on_vault: 'This account is already on its vault. There is nothing to migrate.',
  vault_unavailable: 'The server could not reach the journal database or the account data. Nothing was changed. Try again later.',
  migration_busy: 'Another account is being migrated right now. Try again in a few minutes.',
  data_key_rejected: 'The journal key held by this browser does not open this account. Nothing was changed.',
  data_key_unverifiable: 'This account has nothing encrypted to check the journal key against, so it was not migrated.',
  invalid_request: 'The server did not accept the request. Reload the page and try again.',
  upstream_unreachable: 'The server could not be reached. Nothing was changed. Try again later.',
}

/** A refusal or a failed request, in plain words. */
export function plainRefusal(error: unknown): string {
  if (error instanceof RunRefused) return REFUSALS[error.code] ?? 'The server refused the request. Nothing was changed.'
  return 'The request did not get through. Check the connection and try again.'
}

// ---------------------------------------------------------------- stages

export type RowState = 'pending' | 'active' | 'done' | 'paused' | 'failed'

export interface StageRow {
  id: RunStage
  label: string
  state: RowState
  /** Counts of the stage, already worded, or null. */
  detail: string | null
}

/** In the order the server works through them. */
export const STAGES: [RunStage, string, string][] = [
  ['starting', 'Check the account and the key', 'items'],
  ['copying_profile', 'Copy the profile', 'profile'],
  ['copying_entries', 'Copy entries', 'entries'],
  ['copying_conversations', 'Copy conversations', 'conversations'],
  ['copying_messages', 'Copy messages', 'messages'],
  ['copying_reports', 'Copy reports', 'reports'],
  ['copying_memories', 'Copy memories', 'memories'],
  ['verifying', 'Verify the copy', 'media files checked'],
  ['fencing', 'Stop older app versions from saving', 'items'],
  ['copying_changes', 'Copy what changed meanwhile', 'documents checked'],
  ['switching', 'Switch the account to its vault', 'items'],
]

/** A dry run reads and checks. It stops before anything is fenced or switched. */
const DRY_RUN_LAST: RunStage = 'verifying'

export function stageIndex(stage: RunStage): number {
  const index = STAGES.findIndex(([id]) => id === stage)
  return index < 0 ? 0 : index
}

const number = (n: number): string => n.toLocaleString('en-US')

/** `120 of 412 entries`, or `3,210 messages` when the total is not known. */
export function countsDetail(view: RunView): string | null {
  const noun = STAGES[stageIndex(view.stage)]![2]
  if (view.total > 0) return `${number(Math.min(view.done, view.total))} of ${number(view.total)} ${noun}`
  if (view.done > 0) return `${number(view.done)} ${noun}`
  return null
}

/**
 * The rows of the stage list. `reached` is the furthest stage this visit has
 * seen: the copy is verified twice, so the current stage can lie before it.
 */
export function stageRows(view: RunView, reached: number): StageRow[] {
  const current = stageIndex(view.stage)
  const last = view.dryRun ? stageIndex(DRY_RUN_LAST) : STAGES.length - 1
  const finished = view.state === 'done'
  return STAGES.slice(0, last + 1).map(([id, label], index) => {
    let state: RowState = 'pending'
    if (finished) state = 'done'
    else if (index === current) state = view.state === 'running' ? 'active' : view.state === 'failed' ? 'failed' : 'paused'
    else if (index < current || index <= reached) state = 'done'
    return { id, label, state, detail: index === current && !finished ? countsDetail(view) : null }
  })
}
