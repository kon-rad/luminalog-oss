import { mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { expect, it } from 'vitest'
import { loadPersonas } from './seedPersonas'

it('ignores macOS archive metadata but rejects malformed visible profiles', () => {
  const dir = mkdtempSync(join(tmpdir(), 'argo-personas-'))
  try {
    const profile = loadPersonas()[0]
    writeFileSync(join(dir, profile.id + '.json'), JSON.stringify(profile))
    writeFileSync(join(dir, '._' + profile.id + '.json'), Buffer.from([0, 5, 22, 7]))
    expect(loadPersonas(dir)).toEqual([profile])
    writeFileSync(join(dir, 'invalid.json'), '{')
    expect(() => loadPersonas(dir)).toThrow()
  } finally {
    rmSync(dir, { recursive: true, force: true })
  }
})
