import { describe, it, expect } from 'vitest'
import { loadPersonas, loadAllSeedPersonas } from '../scripts/seedPersonas'
import {
  cleanImportedPersona,
  toPublicPersona,
  PERSONA_CATEGORIES,
  KOKORO_FEMALE_VOICES,
  KOKORO_MALE_VOICES,
  KOKORO_VOICE_IDS,
} from './schema'

const personas = loadPersonas()
const allSeed = loadAllSeedPersonas()
const real = personas.filter(p => p.kind === 'historical' || p.kind === 'living')
const femaleVoices = new Set<string>(KOKORO_FEMALE_VOICES)
const maleVoices = new Set<string>(KOKORO_MALE_VOICES)
const allVoices = new Set<string>(KOKORO_VOICE_IDS)

describe('persona seed data', () => {
  it('has 45 directory personas and 95 total seed personas with unique ids', () => {
    expect(personas).toHaveLength(45)
    expect(new Set(personas.map(p => p.id)).size).toBe(45)
    expect(allSeed).toHaveLength(95)
    expect(new Set(allSeed.map(p => p.id)).size).toBe(95)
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
  it('matches every persona to a gender-appropriate supported Kokoro voice', () => {
    for (const p of allSeed) {
      expect(p.voiceProvider, p.id).toBe('kokoro')
      expect(allVoices.has(p.voiceId), `${p.id}: ${p.voiceId}`).toBe(true)
      if (p.gender === 'female') expect(femaleVoices.has(p.voiceId), `${p.id}: ${p.voiceId}`).toBe(true)
      if (p.gender === 'male') expect(maleVoices.has(p.voiceId), `${p.id}: ${p.voiceId}`).toBe(true)
    }
    const usedFemale = new Set(allSeed.filter(p => p.gender === 'female').map(p => p.voiceId))
    const usedMale = new Set(allSeed.filter(p => p.gender === 'male').map(p => p.voiceId))
    expect(usedFemale.size).toBeGreaterThanOrEqual(4)
    expect(usedMale.size).toBeGreaterThanOrEqual(4)
  })
  it('contains no em dash', () => {
    for (const p of personas) expect(JSON.stringify(p), p.id).not.toContain(String.fromCharCode(0x2014))
  })
  it('ships a thumbnail and neutral copy for every seeded profile', () => {
    for (const p of personas) {
      expect(p.thumbnail).toMatch(/\/thumb\.jpg$/)
      expect(p.images[0]).toBe(p.avatarURL)
      expect([p.description, p.systemPrompt, ...p.tags].join(' ')).not.toMatch(/wengf/i)
    }
  })
  it('cleans existing documents for clients and conversations without breaking references', () => {
    const original = personas.find(p => p.name === 'Aiko')!
    const legacy = { ...original, tags: [...original.tags, 'wengf'],
      description: original.description + ' A fictional AI companion character from the WenGF app.',
      systemPrompt: 'An AI from the WenGF dating app.' }
    expect(toPublicPersona(legacy, true)).toEqual(toPublicPersona(original, true))
    expect(cleanImportedPersona(legacy).systemPrompt).toBe('An AI.')
  })
  it('images default to an empty list and, when set, lead with the avatar', () => {
    for (const p of personas) {
      expect(Array.isArray(p.images), p.id).toBe(true)
      if (p.images.length > 0) expect(p.avatarURL ?? p.images[0], p.id).toBe(p.images[0])
    }
  })
})
