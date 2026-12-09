import { describe, it, expect } from 'vitest'
import { loadPersonas } from '../scripts/seedPersonas'
import { PERSONA_CATEGORIES } from './schema'

const personas = loadPersonas()
const real = personas.filter(p => p.kind === 'historical' || p.kind === 'living')

describe('persona seed data', () => {
  it('has 45 personas that validate with unique ids', () => {
    expect(personas).toHaveLength(45)
    expect(new Set(personas.map(p => p.id)).size).toBe(45)
  })
  it('uses all 7 categories', () => {
    expect(new Set(personas.map(p => p.category))).toEqual(new Set(PERSONA_CATEGORIES))
  })
  it('keeps prompts within 400-3000 characters', () => {
    for (const p of personas) {
      expect(p.systemPrompt.length, p.id).toBeGreaterThanOrEqual(400)
      expect(p.systemPrompt.length, p.id).toBeLessThanOrEqual(3000)
    }
  })
  it('real-person prompts carry the simulation clause', () => {
    expect(real.length).toBeGreaterThan(0)
    for (const p of real) expect(p.systemPrompt, p.id).toContain('AI simulation')
  })
  it('companions are fictional originals that stay honest about being an AI', () => {
    const companions = personas.filter(p => p.category === 'Companions')
    expect(companions).toHaveLength(29)
    for (const p of companions) {
      expect(p.ageGate, p.id).toBe(false)
      expect(p.systemPrompt, p.id).toMatch(/sincerely asks whether you are human/)
    }
  })
  it('every persona is visible and cleared, including the living celebrities', () => {
    for (const p of personas) {
      expect(p.visible, p.id).toBe(true)
      expect(p.reviewRequired, p.id).toBe(false)
    }
    expect(personas.filter(p => p.kind === 'living').map(p => p.id).sort()).toEqual(['oprah-winfrey', 'taylor-swift'])
  })
  it('rotates female voices across the three Kokoro female voices', () => {
    const used = new Set(personas.filter(p => p.gender === 'female').map(p => p.voiceId))
    expect([...used].sort()).toEqual(['af_bella', 'af_heart', 'bf_emma'])
  })
  it('contains no em dash', () => {
    for (const p of personas) expect(JSON.stringify(p), p.id).not.toContain(String.fromCharCode(0x2014))
  })
  it('images default to an empty list and, when set, lead with the avatar', () => {
    for (const p of personas) {
      expect(Array.isArray(p.images), p.id).toBe(true)
      if (p.images.length > 0) expect(p.avatarURL ?? p.images[0], p.id).toBe(p.images[0])
    }
  })
})
