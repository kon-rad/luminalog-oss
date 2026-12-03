import { describe, expect, it, vi } from 'vitest'
import { lifeStoryEditionHandler } from './lifeStoryEdition'
import { chatCompletion } from '../services/aiClient'

vi.mock('../services/aiClient', () => ({ chatCompletion: vi.fn() }))

const input = { sections: [
  { title: 'Chapters', answers: ['I learned the bus route.', 'I was eight.'] },
  { title: 'Bright scenes', answers: ['I showed my daughter the same stop.'] },
] }

async function run(output: unknown) {
  vi.mocked(chatCompletion).mockResolvedValue(new Response(JSON.stringify({
    choices: [{ message: { content: JSON.stringify(output) } }],
  })))
  const res = { status: vi.fn().mockReturnThis(), setHeader: vi.fn(), json: vi.fn() }
  await lifeStoryEditionHandler({ body: input } as any, res as any)
  return res
}

describe('life story edition', () => {
  it('sends the source answers in order and returns the corresponding passages', async () => {
    const result = { sections: [
      { title: 'The bus route', paragraphs: ['I was eight when I learned the bus route.'] },
      { title: 'With my daughter', paragraphs: ['I showed my daughter the same stop.'] },
    ] }
    const res = await run(result)
    expect(vi.mocked(chatCompletion).mock.lastCall?.[0][1].content).toEqual(JSON.stringify(input.sections))
    expect(res.json).toHaveBeenCalledWith(result)
    expect(res.setHeader).toHaveBeenCalledWith('Cache-Control', 'no-store')
  })
  it('refuses an edition missing a source section', async () => {
    const res = await run({ sections: [{ title: 'Chapters', paragraphs: ['I was eight.'] }] })
    expect(res.status).toHaveBeenCalledWith(502)
  })
})
