import { test } from 'node:test'
import assert from 'node:assert/strict'
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { buildCatalog, refreshCatalog, SOURCE } from './refresh-venice-models.mjs'

const model = (id, extra = {}) => ({ id, type: 'text', model_spec: { name: id, privacy: 'private' }, ...extra })

test('the shared committed snapshot has valid metadata and canonical unique model entries', async () => {
  const catalog = JSON.parse(await readFile(new URL('../web/config/venice-models.json', import.meta.url), 'utf8'))
  assert.equal(catalog.schemaVersion, 1)
  assert.equal(catalog.provider, 'venice')
  assert.equal(catalog.source, SOURCE)
  const normalized = buildCatalog({ type: 'text', data: catalog.models.map(item => ({
    id: item.id, type: 'text', model_spec: { name: item.name, privacy: item.privacy },
  })) }, new Date(catalog.updatedAt))
  assert.deepEqual(catalog, normalized)
})

test('keeps active text IDs and privacy metadata, excluding other modalities and offline models', () => {
  const result = buildCatalog({ type: 'text', data: [model('z'), model('a'), model('image', { type: 'image' }),
    model('offline', { model_spec: { offline: true } })] }, new Date('2026-12-03T00:00:00Z'))
  assert.deepEqual(result.models.map(item => item.id), ['a', 'z'])
  assert.equal(result.models[0].privacy, 'private')
  assert.equal(result.source, SOURCE)
})

test('rejects malformed, empty and duplicate catalogs', () => {
  for (const data of [[], [model('bad\nID')], [model('same'), model('same')]]) {
    assert.throws(() => buildCatalog({ type: 'text', data }))
  }
})

test('failed refreshes leave the previous file unchanged; a valid response atomically replaces it without credentials', async () => {
  const directory = await mkdtemp(join(tmpdir(), 'venice-catalog-'))
  const output = join(directory, 'catalog.json')
  try {
    await writeFile(output, 'previous catalog')
    for (const response of [new Response('', { status: 503 }), new Response('not JSON'),
      new Response(JSON.stringify({ type: 'text', data: [] }))]) {
      await assert.rejects(refreshCatalog({ output, fetchImpl: async () => response }))
      assert.equal(await readFile(output, 'utf8'), 'previous catalog')
    }
    const result = await refreshCatalog({ output, fetchImpl: async (url, options) => {
      assert.equal(url, SOURCE)
      assert.equal(options.headers.Authorization, undefined)
      return new Response(JSON.stringify({ type: 'text', data: [model('current')] }))
    } })
    assert.equal(JSON.parse(await readFile(output, 'utf8')).models[0].id, 'current')
    assert.equal(result.models.length, 1)
  } finally { await rm(directory, { recursive: true, force: true }) }
})
