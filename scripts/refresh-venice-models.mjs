import { mkdir, rename, rm, writeFile } from 'node:fs/promises'
import { dirname, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

export const SOURCE = 'https://api.venice.ai/api/v1/models?type=text'
const OUTPUT = fileURLToPath(new URL('../web/config/venice-models.json', import.meta.url))

export function buildCatalog(payload, date = new Date()) {
  if (payload?.type !== 'text' || !Array.isArray(payload.data)) throw new Error('Expected a text model catalog')
  const seen = new Set()
  const models = payload.data.filter(model => model.type === 'text' && model.model_spec?.offline !== true).map(model => {
    const id = model.id
    if (typeof id !== 'string' || !/^[a-zA-Z0-9][a-zA-Z0-9._:/+-]{0,255}$/.test(id) || seen.has(id)) {
      throw new Error('Invalid or duplicate model ID')
    }
    seen.add(id)
    const name = model.model_spec?.name ?? id
    const privacy = model.model_spec?.privacy
    if (typeof name !== 'string' || !name.trim() || name.length > 200 || /[\x00-\x1f]/.test(name)) {
      throw new Error('Invalid model name')
    }
    if (privacy !== undefined && (typeof privacy !== 'string' || privacy.length > 100 || /[\x00-\x1f]/.test(privacy))) {
      throw new Error('Invalid privacy metadata')
    }
    return { id, name: name.trim(), ...(privacy ? { privacy } : {}) }
  }).sort((a, b) => a.name.localeCompare(b.name, 'en') || a.id.localeCompare(b.id, 'en'))
  if (!models.length) throw new Error('Refusing to replace the catalog with an empty model list')
  return { schemaVersion: 1, provider: 'venice', updatedAt: date.toISOString(), source: SOURCE, models }
}

export async function refreshCatalog({ output = OUTPUT, fetchImpl = fetch, date = new Date() } = {}) {
  const response = await fetchImpl(SOURCE, {
    headers: { Accept: 'application/json' }, redirect: 'error', signal: AbortSignal.timeout(20_000),
  })
  if (!response.ok) throw new Error(`Models API returned HTTP ${response.status}`)
  const text = await response.text()
  if (text.length > 2_000_000) throw new Error('Models response is too large')
  const catalog = buildCatalog(JSON.parse(text), date)
  await mkdir(dirname(output), { recursive: true })
  const temporary = `${output}.${process.pid}.tmp`
  try {
    await writeFile(temporary, JSON.stringify(catalog, null, 2) + '\n', { flag: 'wx' })
    await rename(temporary, output)
  } finally { await rm(temporary, { force: true }) }
  return catalog
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  refreshCatalog().then(catalog => {
    console.log(`Updated Venice catalog: ${catalog.models.length} models, checked ${catalog.updatedAt}`)
  }).catch(error => { console.error(`Venice catalog refresh failed: ${error.message}`); process.exitCode = 1 })
}
