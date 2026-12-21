import { readFileSync } from 'node:fs'
import { resolve } from 'node:path'
import { describe, expect, it } from 'vitest'
import { personaSchema } from './schema'

describe('fictional-personas-1000 catalog', () => {
  const filePath = resolve(__dirname, '../../data/fictional-personas-1000.json')
  const raw = JSON.parse(readFileSync(filePath, 'utf8')) as unknown[]

  it('contains exactly 1,000 entries', () => {
    expect(Array.isArray(raw)).toBe(true)
    expect(raw).toHaveLength(1000)
  })

  it('has 1,000 unique ids and 1,000 unique openingLines', () => {
    const ids = new Set<string>()
    const openings = new Set<string>()
    for (const item of raw as Array<{ id: string; openingLine: string }>) {
      ids.add(item.id)
      openings.add(item.openingLine)
    }
    expect(ids.size).toBe(1000)
    expect(openings.size).toBe(1000)
  })

  it('validates every entry against personaSchema with explicit fictional framing', () => {
    for (const item of raw) {
      const parsed = personaSchema.safeParse(item)
      expect(parsed.success, `Failed for ${(item as { id?: string }).id}`).toBe(true)
      if (parsed.success) {
        expect(parsed.data.isFictional).toBe(true)
        expect(parsed.data.kind).toBe('original')
        expect(parsed.data.visible).toBe(false)
        expect(parsed.data.reviewRequired).toBe(true)
        expect(parsed.data.description).toContain('[Fictional AI Persona]')
      }
    }
  })
})
