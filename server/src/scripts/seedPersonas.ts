// Seeds the full persona catalogue (data/personas/*.json + companions.json + directory.json)
// into Postgres. No persona data is written to Firebase.
// Usage:
//   npx tsx src/scripts/seedPersonas.ts            (dry run, writes nothing)
//   npx tsx src/scripts/seedPersonas.ts --write    (upserts into Postgres `personas`)
import fs from 'node:fs'
import path from 'node:path'
import { companions, directory, withSeedGallery } from '../personas/companions'
import { personaSchema, type Persona } from '../personas/schema'
import type { SeedablePersona } from '../personas/store'

const DATA_DIR = path.resolve(__dirname, path.basename(path.dirname(__dirname)) === 'dist'
  ? '../data/personas' : '../../data/personas')

export function loadPersonas(dir: string = DATA_DIR): Persona[] {
  const files = fs.readdirSync(dir).filter(f => !f.startsWith('.') && f.endsWith('.json')).sort()
  const personas: Persona[] = []
  const seen = new Set<string>()
  for (const f of files) {
    const parsed = personaSchema.safeParse(JSON.parse(fs.readFileSync(path.join(dir, f), 'utf8')))
    if (!parsed.success) throw new Error(`${f}: ${parsed.error.message}`)
    const p = parsed.data
    if (p.id !== f.replace(/\.json$/, '')) throw new Error(`${f}: id "${p.id}" does not match filename`)
    if (seen.has(p.id)) throw new Error(`duplicate persona id: ${p.id}`)
    seen.add(p.id)
    personas.push(withSeedGallery(p))
  }
  return personas.sort((a, b) => a.sortOrder - b.sortOrder)
}

export function loadAllSeedPersonas(dir: string = DATA_DIR): SeedablePersona[] {
  const fromDir = loadPersonas(dir)
  const seen = new Set(fromDir.map(p => p.id))
  const all: SeedablePersona[] = [...fromDir]
  for (const companion of companions.values()) {
    if (seen.has(companion.id)) throw new Error(`duplicate persona id across companions and data: ${companion.id}`)
    seen.add(companion.id)
    all.push(companion)
  }
  for (const profile of directory.values()) {
    if (seen.has(profile.id)) throw new Error(`duplicate persona id across directory and data: ${profile.id}`)
    seen.add(profile.id)
    all.push(profile)
  }
  return all.sort((a, b) => a.sortOrder - b.sortOrder || a.id.localeCompare(b.id))
}

async function main() {
  await import('dotenv/config')
  const write = process.argv.includes('--write')
  const personas = loadAllSeedPersonas()
  console.log('order  id                            gender     voice        kind          visible  review  prompt')
  for (const p of personas) {
    console.log(
      [String(p.sortOrder).padEnd(5), p.id.padEnd(29), p.gender.padEnd(10), p.voiceId.padEnd(12),
        p.kind.padEnd(13), String(p.visible).padEnd(8), String(p.reviewRequired).padEnd(7), p.systemPrompt.length].join(' '),
    )
  }
  const visible = personas.filter(p => p.visible).length
  console.log(`\n${personas.length} personas, ${visible} visible, ${personas.length - visible} held for review`)
  console.log('target store: Postgres table `personas` (JOURNAL_DATABASE_URL)')

  if (!write) {
    console.log('dry run: nothing written. Pass --write to seed Postgres.')
    return
  }
  const url = process.env.JOURNAL_DATABASE_URL
  if (!url) {
    throw new Error('refusing to write: JOURNAL_DATABASE_URL is not set')
  }
  // Loaded lazily so dry-run and unit tests require no full server env config.
  const { Pool } = await import('pg')
  const { upsertPersonasInDb } = await import('../personas/store.js')
  const pool = new Pool({ connectionString: url, max: 4 })
  try {
    const count = await upsertPersonasInDb(personas, pool)
    console.log(`upserted ${count} personas into Postgres`)
  } finally {
    await pool.end()
  }
}

if (require.main === module) {
  main().then(() => process.exit(0)).catch(e => { console.error(e); process.exit(1) })
}
