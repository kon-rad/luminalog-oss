// Seeds the unified master persona catalogue (server/src/personas/master.json, 2,242 personas)
// into Postgres `personas`. No persona data is written to Firebase.
// Usage:
//   npx tsx src/scripts/seedPersonas.ts            (dry run, validates and writes nothing)
//   npx tsx src/scripts/seedPersonas.ts --write    (upserts all master personas into Postgres)
import fs from 'node:fs'
import path from 'node:path'
import { storedProfiles } from '../personas/registry'
import { withSeedGallery } from '../personas/companions'
import { personaSchema, type Persona } from '../personas/schema'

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

export function loadAllSeedPersonas(): Persona[] {
  return [...storedProfiles().values()]
    .map(p => withSeedGallery(p))
    .sort((a, b) => a.sortOrder - b.sortOrder || a.id.localeCompare(b.id))
}

async function main() {
  await import('dotenv/config')
  const write = process.argv.includes('--write')
  const personas = loadAllSeedPersonas()
  const visible = personas.filter(p => p.visible).length
  console.log(`Validated ${personas.length} master personas (${visible} visible, ${personas.length - visible} held for review)`)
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
