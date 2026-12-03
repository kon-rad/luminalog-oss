import { describe, expect, it, vi } from 'vitest'
import { completedInterviewStoryHandler, lifeStoryEditionHandler } from './lifeStoryEdition'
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

describe('completed interview story', () => {
  const sections = Array.from({ length: 7 }, (_, i) => ({
    title: `Part ${i + 1}`,
    transcript: [{ role: 'assistant', text: 'What happened?' }, { role: 'user', text: `Scene ${i + 1}` }],
  }))

  async function render(paragraphs: string[]) {
    const result = { title: 'My story', paragraphs }
    vi.mocked(chatCompletion).mockClear().mockResolvedValue(new Response(JSON.stringify({
      choices: [{ message: { content: JSON.stringify(result) } }],
    })))
    const res = { status: vi.fn().mockReturnThis(), setHeader: vi.fn(), json: vi.fn() }
    await completedInterviewStoryHandler({ body: { sections } } as any, res as any)
    return { res, result }
  }

  it('avoids generation when the transcript has only interviewer questions', async () => {
    vi.mocked(chatCompletion).mockClear()
    const res = { status: vi.fn().mockReturnThis(), json: vi.fn() }
    await completedInterviewStoryHandler({ body: { sections: [{
      title: 'Life chapters', transcript: [{ role: 'assistant', text: 'Where did you grow up?' }],
    }] } } as any, res as any)
    expect(res.status).toHaveBeenCalledWith(400)
    expect(chatCompletion).not.toHaveBeenCalled()
  })

  it.each([2, 3])('generates one %i-paragraph story from every part', async count => {
    const { res, result } = await render(Array.from({ length: count }, (_, i) => `Scene ${i + 1}.`))
    expect(chatCompletion).toHaveBeenCalledTimes(1)
    expect(vi.mocked(chatCompletion).mock.lastCall?.[0][1].content).toEqual(JSON.stringify(sections))
    expect(res.json).toHaveBeenCalledWith(result)
    expect(res.setHeader).toHaveBeenCalledWith('Cache-Control', 'no-store')
  })

  it.each([['Only one.'], ['One.', 'Two.', 'Three.', 'Four.'], ['One.', '   '], ['One.\n\nTwo.', 'Three.']])(
    'rejects a malformed paragraph count or shape', async (...paragraphs) => {
      const { res } = await render(paragraphs)
      expect(res.status).toHaveBeenCalledWith(502)
    })
})
