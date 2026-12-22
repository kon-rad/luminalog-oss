// Read-only validation of the release catalog. S3 owns the media.
import fs from 'node:fs'
import path from 'node:path'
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
    personas.push(p)
  }
  return personas.sort((a, b) => a.sortOrder - b.sortOrder)
}

if (require.main === module) {
  if (process.argv.includes('--write')) throw new Error('The Firestore seed writer has been retired')
  console.log('Validated profiles:', loadPersonas().length)
}
