// The server's own migration rules, used as the API in these tests.
//
// The rules live in server/src/services/vault (work package P5): the migration
// state machine, the commit gate, the object URL write gate and the in-memory
// catalog store that passes the same suite as the SQL store. They import
// nothing but each other, so they load here without the server's config,
// Firebase Admin or a database.
//
// When this branch does not hold those files yet, they are read from the P5
// branch with `git show` into test/.p5 (ignored by git). Set ARGO_P5_REF to
// read another ref.

import { execFileSync } from 'node:child_process'
import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

const HERE = dirname(fileURLToPath(import.meta.url))
const REPO = resolve(HERE, '..', '..', '..', '..')
const IN_TREE = join(REPO, 'server', 'src', 'services', 'vault')
const FETCHED = resolve(HERE, '..', '.p5')
const FILES = ['catalogStore.ts', 'catalogStore.memory.ts', 'migrationState.ts', 'sync.ts', 'objectUrls.ts']
const REF = process.env.ARGO_P5_REF ?? 'origin/oren/vault-p5-sync'

/* eslint-disable @typescript-eslint/no-explicit-any */
export interface P5 {
  source: string
  MemoryCatalogStore: new () => any
  runMigrationAction: (deps: any, uid: string, request: any) => Promise<any>
  parseMigrationRequest: (body: unknown) => any
  parseCommit: (body: unknown, headers: Record<string, string>) => any
  authorizeObjectUrls: (store: any, allowList: ReadonlySet<string>, uid: string, generation: number | undefined, req: any) => Promise<void>
  accountResponse: (uid: string, account: any) => Record<string, unknown>
  toHttpError: (err: unknown) => { status: number; body: Record<string, unknown> } | null
  /** Text of objectUrls.ts, to compare its key shapes with ours. */
  objectUrlsSource: string
}

function directory(): string {
  if (existsSync(join(IN_TREE, 'migrationState.ts'))) return IN_TREE
  mkdirSync(FETCHED, { recursive: true })
  for (const file of FILES) {
    let text: string
    try {
      text = execFileSync('git', ['show', `${REF}:server/src/services/vault/${file}`], {
        cwd: REPO, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], maxBuffer: 16 << 20,
      })
    } catch {
      throw new Error(
        `The migration rules of work package P5 are not in this tree and ${REF} is not available. ` +
          'Run "git fetch origin oren/vault-p5-sync" or set ARGO_P5_REF.',
      )
    }
    writeFileSync(join(FETCHED, file), text)
  }
  return FETCHED
}

let loaded: Promise<P5> | null = null

export function loadP5(): Promise<P5> {
  loaded ??= (async () => {
    const dir = directory()
    const load = (file: string): Promise<any> => import(/* @vite-ignore */ pathToFileURL(join(dir, file)).href)
    const [memory, migration, sync] = await Promise.all([
      load('catalogStore.memory.ts'), load('migrationState.ts'), load('sync.ts'),
    ])
    return {
      source: dir === IN_TREE ? 'server/src/services/vault (this tree)' : `${REF} (git show)`,
      MemoryCatalogStore: memory.MemoryCatalogStore,
      runMigrationAction: migration.runMigrationAction,
      parseMigrationRequest: migration.parseMigrationRequest,
      parseCommit: sync.parseCommit,
      authorizeObjectUrls: sync.authorizeObjectUrls,
      accountResponse: sync.accountResponse,
      toHttpError: sync.toHttpError,
      objectUrlsSource: readFileSync(join(dir, 'objectUrls.ts'), 'utf8'),
    }
  })()
  return loaded
}
