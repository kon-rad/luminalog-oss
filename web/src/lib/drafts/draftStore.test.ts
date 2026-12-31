import 'fake-indexeddb/auto'
import { beforeEach, describe, expect, it } from 'vitest'
import {
  deleteDraft,
  getDraft,
  isDraftEmpty,
  listDrafts,
  newDraftId,
  putDraft,
  saveOrPruneDraft,
  type DraftEntry,
} from '@/lib/drafts/draftStore'

function makeDraft(overrides: Partial<DraftEntry> = {}): DraftEntry {
  return {
    draftId: newDraftId(),
    text: 'hello world',
    createdAtEpoch: 1000,
    updatedAtEpoch: 1000,
    attachments: [],
    ...overrides,
  }
}

beforeEach(async () => {

  const existing = await listDrafts('owner')
  await Promise.all(existing.map((d) => deleteDraft('owner', d.draftId)))
})

describe('draftStore', () => {
  it('put + get round-trip', async () => {
    const draft = makeDraft({ text: 'a round trip draft' })
    await putDraft('owner', draft)
    const loaded = await getDraft('owner', draft.draftId)
    expect(loaded).toEqual(draft)
  })

  it('get returns undefined for a missing draft', async () => {
    const loaded = await getDraft('owner', newDraftId())
    expect(loaded).toBeUndefined()
  })

  it('list is sorted by updatedAtEpoch desc', async () => {
    const older = makeDraft({ updatedAtEpoch: 100 })
    const newest = makeDraft({ updatedAtEpoch: 300 })
    const middle = makeDraft({ updatedAtEpoch: 200 })

    // Insert out of order.
    await putDraft('owner', older)
    await putDraft('owner', newest)
    await putDraft('owner', middle)

    const listed = await listDrafts('owner')
    expect(listed.map((d) => d.draftId)).toEqual([
      newest.draftId,
      middle.draftId,
      older.draftId,
    ])
  })

  it('delete removes the draft', async () => {
    const draft = makeDraft()
    await putDraft('owner', draft)
    await deleteDraft('owner', draft.draftId)
    expect(await getDraft('owner', draft.draftId)).toBeUndefined()
  })

  it('rejects an empty draftId', async () => {
    await expect(getDraft('owner', '')).rejects.toThrow()
    await expect(deleteDraft('owner', '')).rejects.toThrow()
    await expect(putDraft('owner', makeDraft({ draftId: '' }))).rejects.toThrow()
  })

  describe('isDraftEmpty', () => {
    it('true for blank text and no attachments', () => {
      expect(isDraftEmpty(makeDraft({ text: '' }))).toBe(true)
    })

    it('true for whitespace-only text and no attachments', () => {
      expect(isDraftEmpty(makeDraft({ text: '   \n\t  ' }))).toBe(true)
    })

    it('false when text is present', () => {
      expect(isDraftEmpty(makeDraft({ text: 'not empty' }))).toBe(false)
    })

    it('false when attachments are present even with blank text', () => {
      expect(
        isDraftEmpty(
          makeDraft({
            text: '',
            attachments: [
              { id: 'a1', kind: 'photo', fileName: 'a.jpg', order: 0 },
            ],
          })
        )
      ).toBe(false)
    })
  })

  describe('saveOrPruneDraft', () => {
    it('deletes an existing draft that became empty', async () => {
      const draft = makeDraft({ text: 'will be cleared' })
      await putDraft('owner', draft)

      await saveOrPruneDraft('owner', { ...draft, text: '   ' })

      expect(await getDraft('owner', draft.draftId)).toBeUndefined()
    })

    it('persists a non-empty draft', async () => {
      const draft = makeDraft({ text: 'keep me' })
      await saveOrPruneDraft('owner', draft)
      expect(await getDraft('owner', draft.draftId)).toEqual(draft)
    })
  })

  it('newDraftId returns distinct ids', () => {
    const ids = new Set([newDraftId(), newDraftId(), newDraftId()])
    expect(ids.size).toBe(3)
  })
})

it('isolates drafts across owners, including matching IDs and pruning', async () => {
  const first = makeDraft()
  await putDraft('a', first)
  expect(await listDrafts('b')).toEqual([])
  expect(await getDraft('b', first.draftId)).toBeUndefined()
  await putDraft('b', { ...first, text: 'second' })
  await saveOrPruneDraft('b', { ...first, text: '' })
  expect(await getDraft('a', first.draftId)).toEqual(first)
  await expect(listDrafts('')).rejects.toThrow()
})
