import { createHmac, timingSafeEqual } from 'node:crypto'
import { readFile } from 'node:fs/promises'
import { isAbsolute } from 'node:path'
import { Pool } from 'pg'
import { z } from 'zod'

export type Caller = { uid: string; chatId: string; personaId: unknown }
const uuid = z.string().uuid()
const grantSchema = z.object({
  uid: z.string().min(1), chatId: z.string().min(1), personaId: z.string().min(1),
  scope: uuid, key: z.string().regex(/^[A-Za-z0-9+/]{43}=$/),
  expires: z.number().int(), revisions: z.array(uuid).min(1).max(8),
  operations: z.array(z.enum(['catalog', 'read', 'search', 'summary'])),
}).strict()
type Operation = z.infer<typeof grantSchema>['operations'][number]
const unavailable = 'Library unavailable for this request.'
export const libraryCommand = /^\s*\/?library(?:\s|$)/i
const prefix = 'Library result\n'

// Never replay quoted documents as assistant instructions on a subsequent turn.
export function withoutLibrary<T extends { role: string; content: string }>(history: T[]) {
  return history.filter(m => m.role === 'assistant' ? !m.content.startsWith(prefix) : !libraryCommand.test(m.content))
}

async function current(file: string, caller: Caller) {
  const grants = grantSchema.array().parse(JSON.parse(await readFile(file, 'utf8')))
  const matches = grants.filter(g => g.uid === caller.uid && g.chatId === caller.chatId &&
    g.personaId === caller.personaId && g.expires > Date.now())
  if (matches.length !== 1) throw Error('Missing or ambiguous grant')
  return matches[0]
}

type Hit = { title?: string; work: string; edition: string; revision: string; start: number; end: number; section: string; text: string }
interface BookReader {
  catalog(query: string): Promise<Pick<Hit, 'title' | 'work' | 'edition' | 'revision'>[]>
  readRange(id: string, start: number, end: number): Promise<Hit>
  search(query: string, filter: { revision: string }, mode: 'literal'): Promise<{ hits: Hit[] }>
  summarize(filter: { revision: string; chapter?: string }): Promise<{ hits: Hit[]; coverage: { covered: number; total: number } }>
  answer(query: string): Promise<{ hits: Hit[] }>
}

// Sign the immutable locator together with the original selection. Changing
// speaker, account, chat, permissions or expiry invalidates old citations.
function citations(grant: z.infer<typeof grantSchema>) {
  const key = Buffer.from(grant.key, 'base64')
  const sign = (locator: string) => createHmac('sha256', key)
    .update('companion-citation-v1\0').update(JSON.stringify(grant)).update(locator).digest()
  return {
    issue(hit: Hit) {
      const locator = [hit.revision, hit.start, hit.end].join(':')
      return Buffer.from(locator).toString('base64url') + '.' + sign(locator).toString('base64url')
    },
    resolve(token: string) {
      if (!/^[\w-]+\.[\w-]{43}$/.test(token)) return ''
      const [payload, signature] = token.split('.')
      const locator = Buffer.from(payload, 'base64url').toString()
      return timingSafeEqual(sign(locator), Buffer.from(signature, 'base64url')) ? locator : ''
    },
  }
}

async function execute(reader: BookReader, command: string, refs: ReturnType<typeof citations>) {
  const [verb, ...args] = command.trim().split(/\s+/)
  const [id, chapter] = args
  let hits: Hit[]
  let heading = ''
  switch (verb.toLowerCase()) {
    case 'list': {
      const rows = await reader.catalog(args.join(' '))
      return rows.map(r => [r.title || r.work, r.edition, r.revision].join(' | ')).join('\n')
    }
    case 'read':
    case 'cite': {
      const locator = verb.toLowerCase() === 'cite' ? refs.resolve(id) : id
      if (args.length !== 1 || !/^[\da-f-]+:\d+:\d+$/.test(locator)) return ''
      const [revision, start, end] = locator.split(':')
      hits = [await reader.readRange(uuid.parse(revision), Number(start), Number(end))]
      break
    }
    case 'quote':
      if (!args[1]) return ''
      hits = (await reader.search(command.trim().replace(/^\S+\s+\S+\s+/, ''), { revision: uuid.parse(id) }, 'literal')).hits.slice(0, 1)
      break
    case 'summary': {
      if (args.length > 2) return ''
      const result = await reader.summarize({ revision: uuid.parse(id), chapter })
      heading = 'Extractive summary (' + result.coverage.covered + '/' + result.coverage.total + ' chunks)\n'
      hits = result.hits
      break
    }
    case 'ask':
      hits = (await reader.answer(args.join(' '))).hits
      heading = 'Matching passages\n'
      break
    default: return ''
  }
  if (!hits.length) return ''
  return heading + hits.map(h => (h.title || h.work) + ' | ' + h.edition + ' | section ' + h.section +
    ' | cite ' + refs.issue(h) + '\n' + h.text).join('\n\n')
}

// The trusted host installs the pinned ESM core separately. No code or policy
// path comes from a request. A citation is only a locator, never a capability.
export async function bookTool(message: string, caller: Caller, cancelled: () => boolean) {
  const { BOOK_GRANTS_FILE: file, BOOK_CORE_PATH: path, BOOK_DATABASE_URL: url } = process.env
  if (!file || !url || !path || !isAbsolute(path) || cancelled() ||
      /^(temporary-companion-|live-)/.test(caller.chatId) || message.length > 1024) return unavailable
  try {
    const grant = await current(file, caller)
    const { Library, Reader } = await import(path)
    const pool = new Pool({ connectionString: url, max: 1, connectionTimeoutMillis: 2000, statement_timeout: 3000 })
    let healthy = true
    pool.on('error', () => { healthy = false })
    try {
      const expires = Math.min(grant.expires, Date.now() + 10000)
      const live = async () => JSON.stringify(await current(file, caller)) === JSON.stringify(grant) &&
        healthy && !cancelled() && Date.now() < expires
      const library = new Library(pool, grant.scope, Buffer.from(grant.key, 'base64'))
      const reader: BookReader = new Reader(library, {
        revisions: grant.revisions, expires,
        allow: async (id: string, op: Operation) => grant.revisions.includes(id) && grant.operations.includes(op) && await live(),
      })
      const command = message.replace(libraryCommand, '').trim()
      const contents = /^contents\s+(\S+)$/i.exec(command)
      let result: string
      if (contents) {
        const revision = uuid.parse(contents[1])
        if (!grant.revisions.includes(revision) || !grant.operations.includes('read') || !await live()) return unavailable
        const book = await library.read(revision)
        if (!book || !await library.active([revision])) return unavailable
        result = book.sections.map((s: { anchor: string; heading: string }) =>
          s.anchor + ' | ' + (s.heading || 'Untitled')).join('\n')
      } else {
        result = await execute(reader, command, citations(grant))
      }
      if (result && Buffer.byteLength(result) <= 16384 && await live()) return prefix + result
    } finally {
      await pool.end()
    }
  } catch {
    // Do not expose grant, database, edition or filesystem details.
  }
  return unavailable
}
