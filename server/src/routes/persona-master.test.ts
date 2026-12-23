import { expect, it, vi } from 'vitest'
import type { Request, Response } from 'express'
import { storedProfiles } from '../personas/registry'

vi.mock('../middleware/firebaseAuth', () => ({ firebaseAuth: vi.fn() }))
vi.mock('../personas/store', () => ({
  PersonaStoreUnavailableError: class extends Error {},
  getAvailablePersonaFromDb: async (id: string) => {
    const p = storedProfiles().get(id)
    return p && p.visible && !p.reviewRequired ? p : undefined
  },
  listAvailablePersonasFromDb: async () => ({
    personas: [...storedProfiles().values()].filter(p => p.visible && !p.reviewRequired).sort((a, b) => a.sortOrder - b.sortOrder),
    favoriteIds: new Set<string>(),
  }),
  listCompanionPersonasFromDb: async () =>
    [...storedProfiles().values()].filter(p => p.visible && !p.reviewRequired && !p.ageGate).sort((a, b) => a.sortOrder - b.sortOrder),
  isPersonaFavoriteInDb: async () => false,
  setPersonaFavoriteInDb: async () => true,
  deletePersonaFavoriteInDb: async () => {},
}))

import { listCompanionsHandler, listPersonasHandler, getPersonaHandler } from './personas'
import { loadAvailablePersona } from '../personas/turn'

it('serves the master IDs in both lists and resolves detail and turns by the same ID', async () => {
  const send = vi.fn()
  const res = { json: send } as unknown as Response
  const req = { uid: 'test', query: { gallery: '1' }, params: { id: 'actus-bold' } } as unknown as Request
  await listCompanionsHandler(req, res)
  const cards = send.mock.lastCall![0]
  await listPersonasHandler(req, res)
  const profiles = send.mock.lastCall![0].personas
  expect(cards).toHaveLength(2242)
  expect(new Set(cards.map((p: { id: string }) => p.id))).toEqual(new Set(profiles.map((p: { id: string }) => p.id)))
  expect(cards.find((p: { id: string }) => p.id === 'nikola-tesla').credits).toHaveLength(3)
  await getPersonaHandler(req, res)
  const detail = send.mock.lastCall![0].persona
  expect(detail.name).toBe('Mara Bennett')
  expect(detail.description).toContain('repair café')
  expect(detail).not.toHaveProperty('systemPrompt')
  expect((await loadAvailablePersona(detail.id))?.systemPrompt).toContain(detail.description)
})
