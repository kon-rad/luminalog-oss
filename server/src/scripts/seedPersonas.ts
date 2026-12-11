// Seeds the persona catalogue from server/data/personas/*.json.
// Usage:
//   npx tsx src/scripts/seedPersonas.ts            (dry run, writes nothing)
//   npx tsx src/scripts/seedPersonas.ts --write    (writes ONLY personas<suffix>)
import fs from 'node:fs'
import path from 'node:path'
import { personaSchema, personasCollection, type Persona } from '../personas/schema'

const DATA_DIR = path.resolve(__dirname, '../../data/personas')

export function loadPersonas(dir: string = DATA_DIR): Persona[] {
  const files = fs.readdirSync(dir).filter(f => f.endsWith('.json')).sort()
  const personas: Persona[] = []
  const seen = new Set<string>()
  for (const f of files) {
    const parsed = personaSchema.safeParse(JSON.parse(fs.readFileSync(path.join(dir, f), 'utf8')))
    if (!parsed.success) throw new Error(`${f}: ${parsed.error.message}`)
    const p = parsed.data
    if (p.id !== f.replace(/\.json$/, '')) throw new Error(`${f}: id "${p.id}" does not match filename`)
    if (seen.has(p.id)) throw new Error(`duplicate persona id: ${p.id}`)
    seen.add(p.id)
    personas.push(p)
  }
  return personas.sort((a, b) => a.sortOrder - b.sortOrder)
}

async function main() {
  const write = process.argv.includes('--write')
  const personas = loadPersonas()
  console.log('order  id                    category                   kind          visible  review  prompt')
  for (const p of personas) {
    console.log(
      [String(p.sortOrder).padEnd(5), p.id.padEnd(21), p.category.padEnd(26), p.kind.padEnd(13),
        String(p.visible).padEnd(8), String(p.reviewRequired).padEnd(7), p.systemPrompt.length].join(' '),
    )
  }
  const visible = personas.filter(p => p.visible).length
  console.log(`\n${personas.length} personas, ${visible} visible, ${personas.length - visible} held for review`)
  console.log(`target collection: ${personasCollection()}`)

  if (!write) {
    console.log('dry run: nothing written. Pass --write to seed.')
    return
  }
  if (!process.env.PERSONA_COLLECTION_SUFFIX) {
    throw new Error('refusing to write: PERSONA_COLLECTION_SUFFIX is empty or unset')
  }
  // Loaded lazily so a dry run needs no Firebase credentials.
  const { db } = await import('../middleware/firebaseAuth.js')
  const col = db.collection(personasCollection())
  const batch = db.batch()
  const refs = personas.map(p => col.doc(p.id))
  const existing = await db.getAll(...refs)
  for (let i = 0; i < personas.length; i++) {
    const p = personas[i]
    // Preserve live counters and a real creation time across seed updates.
    const createdAt = existing[i].exists ? {} : { createdAt: new Date().toISOString() }
    batch.set(refs[i], { ...p, ...createdAt }, { merge: true })
  }
  await batch.commit()
  console.log(`wrote ${personas.length} documents to ${personasCollection()}`)
}

if (require.main === module) {
  main().then(() => process.exit(0)).catch(e => { console.error(e); process.exit(1) })
}
