/* Backfill graphSourceIncarnation, graphSourceGeneration, and
 * userFacts/{uid}/graphSourceRegistry/{kind}_{id} for existing journals and chats.
 *
 * Usage:
 *   npx tsx scripts/backfill-graph-source-registry.ts [--dry-run] [--apply] [--uid <uid>]
 */
import crypto from 'node:crypto'
import path from 'node:path'
import { fileURLToPath } from 'node:url'
import type admin from 'firebase-admin'

const GRAPH_UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/

export interface BackfillOptions {
  apply: boolean
  uid?: string
  uuidFactory?: () => string
  logger?: { error: (...args: unknown[]) => void }
}

export interface BackfillSummary {
  scanned: number
  migrated: number
  alreadyValid: number
  errors: number
}

export function parseBackfillArgs(argv: string[]): { apply: boolean; uid?: string } {
  let apply = false
  let uid: string | undefined

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i]
    if (arg === '--apply') {
      apply = true
    } else if (arg === '--dry-run') {
      apply = false
    } else if (arg === '--uid') {
      const next = argv[i + 1]
      if (!next || next.startsWith('--')) {
        throw new Error('--uid requires a value')
      }
      uid = next
      i++
    } else if (arg.startsWith('--uid=')) {
      uid = arg.slice('--uid='.length)
      if (!uid) throw new Error('--uid requires a non-empty value')
    }
  }

  return { apply, uid }
}

function isValidUuid(value: unknown): value is string {
  return typeof value === 'string' && GRAPH_UUID_RE.test(value)
}

function isValidGeneration(value: unknown): value is number {
  return typeof value === 'number' && Number.isInteger(value) && value >= 1
}

function isRegistryValidForSource(
  sourceData: Record<string, unknown>,
  registryData: Record<string, unknown> | undefined,
): boolean {
  if (!registryData) return false
  if (!isValidUuid(sourceData.graphSourceIncarnation)) return false
  if (!isValidGeneration(sourceData.graphSourceGeneration)) return false
  return (
    registryData.incarnation === sourceData.graphSourceIncarnation &&
    registryData.generation === sourceData.graphSourceGeneration &&
    registryData.deleted === false
  )
}

export async function backfillGraphSourceRegistry(
  database: Pick<admin.firestore.Firestore, 'collection' | 'runTransaction'>,
  options: BackfillOptions,
): Promise<BackfillSummary> {
  const summary: BackfillSummary = { scanned: 0, migrated: 0, alreadyValid: 0, errors: 0 }
  const uuidFactory = options.uuidFactory ?? (() => crypto.randomUUID().toLowerCase())
  const logger = options.logger ?? console

  const collections: Array<{ name: 'journals' | 'chats'; kind: 'journal' | 'chat' }> = [
    { name: 'journals', kind: 'journal' },
    { name: 'chats', kind: 'chat' },
  ]

  for (const { name, kind } of collections) {
    let query: admin.firestore.Query = database.collection(name)
    if (options.uid) {
      query = query.where('userId', '==', options.uid)
    }
    const snap = await query.get()

    for (const docSnap of snap.docs) {
      summary.scanned++
      const initialData = docSnap.data()
      const uid = initialData?.userId
      if (typeof uid !== 'string' || !uid.trim()) {
        summary.errors++
        logger.error(`[backfill] missing userId on ${name}/${docSnap.id}`)
        continue
      }

      const sourceRef = database.collection(name).doc(docSnap.id)
      const registryRef = database
        .collection('userFacts')
        .doc(uid)
        .collection('graphSourceRegistry')
        .doc(`${kind}_${docSnap.id}`)

      try {
        if (!options.apply) {
          const regSnap = await registryRef.get()
          const regData = regSnap.exists ? regSnap.data() : undefined
          if (regData?.deleted === true) {
            summary.errors++
            logger.error(`[backfill] live ${name}/${docSnap.id} has tombstoned registry`)
          } else if (isRegistryValidForSource(initialData, regData)) {
            summary.alreadyValid++
          } else {
            summary.migrated++
          }
          continue
        }

        const outcome = await database.runTransaction(async tx => {
          const [freshSource, freshReg] = await Promise.all([
            tx.get(sourceRef),
            tx.get(registryRef),
          ])
          if (!freshSource.exists) return 'alreadyValid' as const
          const sourceData = freshSource.data() ?? {}
          const regData = freshReg.exists ? freshReg.data() : undefined

          if (regData?.deleted === true) {
            return 'tombstoned' as const
          }

          if (isRegistryValidForSource(sourceData, regData)) {
            return 'alreadyValid' as const
          }

          let incarnation: string
          let generation: number
          if (
            freshReg.exists &&
            isValidUuid(regData?.incarnation) &&
            isValidGeneration(regData?.generation)
          ) {
            incarnation = regData.incarnation
            generation = regData.generation
          } else {
            incarnation = isValidUuid(sourceData.graphSourceIncarnation)
              ? sourceData.graphSourceIncarnation
              : uuidFactory().toLowerCase()
            generation = isValidGeneration(sourceData.graphSourceGeneration)
              ? sourceData.graphSourceGeneration
              : 1
          }

          if (
            sourceData.graphSourceIncarnation !== incarnation ||
            sourceData.graphSourceGeneration !== generation
          ) {
            tx.update(sourceRef, {
              graphSourceIncarnation: incarnation,
              graphSourceGeneration: generation,
            })
          }

          if (!freshReg.exists) {
            tx.set(registryRef, { incarnation, generation, deleted: false })
          } else if (
            regData?.incarnation !== incarnation ||
            regData?.generation !== generation ||
            regData?.deleted !== false
          ) {
            tx.set(registryRef, { incarnation, generation, deleted: false })
          }

          return 'migrated' as const
        })

        if (outcome === 'alreadyValid') {
          summary.alreadyValid++
        } else if (outcome === 'migrated') {
          summary.migrated++
        } else {
          summary.errors++
          logger.error(`[backfill] live ${name}/${docSnap.id} has tombstoned registry`)
        }
      } catch (err) {
        summary.errors++
        logger.error(`[backfill] failed ${name}/${docSnap.id}:`, err)
      }
    }
  }

  return summary
}

async function main() {
  await import('dotenv/config')
  const { db } = await import('../src/middleware/firebaseAuth')
  const opts = parseBackfillArgs(process.argv.slice(2))
  const summary = await backfillGraphSourceRegistry(db, opts)
  console.log(JSON.stringify(summary))
  process.exit(summary.errors > 0 ? 1 : 0)
}

const isDirectRun = (() => {
  const entry = process.argv[1]
  if (!entry) return false
  return path.resolve(entry) === path.resolve(fileURLToPath(import.meta.url))
})()

if (isDirectRun) {
  main().catch(err => {
    console.error('[backfill] fatal:', err)
    process.exit(1)
  })
}
