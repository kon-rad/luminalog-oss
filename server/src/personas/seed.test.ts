import { describe, it, expect } from 'vitest'
import { companions, companionCard, directory, withSeedGallery } from './companions'
import { loadPersonas } from '../scripts/seedPersonas'
import { cleanImportedPersona, toPublicPersona, PERSONA_CATEGORIES } from './schema'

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

describe('published gallery inventory', () => {
  it('matches the seed media and image credits in the deployment bundle', () => {
    for (const p of personas.filter(p => p.kind !== 'living')) {
      const card = companionCard(withSeedGallery({ ...p, images: [], thumbnail: undefined, avatarURL: undefined }))
      expect(card.images, p.id).toEqual(p.images)
      expect(card.thumbnail, p.id).toBe(p.thumbnail)
      if (p.kind === 'historical') expect(card.credits, p.id).toHaveLength(p.images.length)
    }
  })
  it('only ships distinct approved profiles and attributed galleries', () => {
    const ids = [...personas.map(p => p.id), ...companions.keys(), ...directory.keys()]
    expect(new Set(ids).size).toBe(ids.length)
    expect(directory.size).toBe(305)
    for (const p of directory.values()) {
      expect(p.visible && !p.reviewRequired && !p.ageGate).toBe(true)
      expect(new Set(p.images).size).toBe(p.images.length)
      for (const url of [p.thumbnail, ...p.images]) {
        expect(url.startsWith('https://augmi-ai-gen.s3.us-east-1.amazonaws.com/personas/gallery-v1/' + p.id + '/')).toBe(true)
      }
      if (p.kind === 'historical') {
        expect(p.images.length).toBeGreaterThan(1)
        expect(p.credits).toHaveLength(p.images.length)
        expect(p.systemPrompt).toContain('AI simulation')
      }
    }
  })
})
