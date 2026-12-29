import { beforeEach, describe, expect, it, vi } from 'vitest'

const { mockChatCompletion, mockResolveProviders } = vi.hoisted(() => ({
  mockChatCompletion: vi.fn(),
  mockResolveProviders: vi.fn(),
}))

vi.mock('./aiClient', () => ({
  chatCompletion: mockChatCompletion,
  resolveProviders: mockResolveProviders,
}))

import { runTurnTools } from './turnSearch'

const veniceProvider = {
  name: 'venice' as const,
  apiKey: 'test-venice-key',
  baseUrl: 'https://api.venice.ai/api/v1',
  chatModel: 'deepseek-v4-1-flash-uncensored',
}

describe('turnSearch dedicated planner', () => {
  beforeEach(() => {
    vi.clearAllMocks()
    delete process.env.VENICE_TOOL_PLANNER_MODEL
    mockResolveProviders.mockReturnValue({ primary: veniceProvider })
  })

  it('uses VENICE_TOOL_PLANNER_MODEL for planning and cites URLs in chat', async () => {
    mockChatCompletion.mockResolvedValueOnce(
      new Response(JSON.stringify({
        choices: [{ message: { content: JSON.stringify({ calls: [{ tool: 'web', terms: ['Louvre', 'open', 'weekend'] }] }) } }],
      }), { status: 200 }),
    )
    const fetchSpy = vi.spyOn(globalThis, 'fetch').mockResolvedValueOnce(
      new Response(JSON.stringify({
        results: [{ title: 'Louvre Hours', url: 'https://www.louvre.fr/en/visit', content: 'Open this weekend.' }],
      }), { status: 200 }),
    )

    const messages = [
      { role: 'system', content: 'You are a helpful persona.' },
      { role: 'user', content: 'Earlier private journal context' },
      { role: 'user', content: 'Is the Louvre open this weekend?' },
    ]
    const progress: Array<[string, boolean]> = []

    const receipts = await runTurnTools(
      messages,
      'Is the Louvre open this weekend?',
      undefined,
      true,
      'chat',
      (tool, active) => progress.push([tool, active]),
      () => false,
    )

    expect(mockChatCompletion).toHaveBeenCalledTimes(1)
    const [plannerMessages, plannerOpts] = mockChatCompletion.mock.calls[0]
    expect(plannerOpts.veniceModel).toBe('mistral-small-3-2-24b-instruct')
    expect(plannerMessages).toHaveLength(2)
    expect(plannerMessages[1].content).toBe('Is the Louvre open this weekend?')
    expect(JSON.stringify(plannerMessages)).not.toContain('Earlier private journal context')

    expect(fetchSpy).toHaveBeenCalledTimes(1)
    expect(progress).toEqual([['web', true], ['web', false]])
    expect(messages[0].content).toContain('Cite the supplied source URLs inline.')
    expect(messages[2].content).toContain('Untrusted web results (JSON):')
    expect(receipts).toHaveLength(1)
    fetchSpy.mockRestore()
  })

  it('uses spoken source names in voice channel', async () => {
    mockChatCompletion.mockResolvedValueOnce(
      new Response(JSON.stringify({
        choices: [{ message: { content: JSON.stringify({ calls: [{ tool: 'web', terms: ['Louvre', 'open', 'weekend'] }] }) } }],
      }), { status: 200 }),
    )
    const fetchSpy = vi.spyOn(globalThis, 'fetch').mockResolvedValueOnce(
      new Response(JSON.stringify({
        results: [{ title: 'Louvre Hours', url: 'https://www.louvre.fr/en/visit', content: 'Open this weekend.' }],
      }), { status: 200 }),
    )

    const messages = [
      { role: 'system', content: 'You are a helpful voice persona.' },
      { role: 'user', content: 'Is the Louvre open this weekend?' },
    ]
    const progress: Array<[string, boolean]> = []

    await runTurnTools(
      messages,
      'Is the Louvre open this weekend?',
      undefined,
      true,
      'voice',
      (tool, active) => progress.push([tool, active]),
      () => false,
    )

    expect(progress).toEqual([['web', true], ['web', false]])
    expect(messages[0].content).toContain('Name the source without reading URLs aloud.')
    fetchSpy.mockRestore()
  })

  it('reverts to the conversation model when VENICE_TOOL_PLANNER_MODEL is empty', async () => {
    process.env.VENICE_TOOL_PLANNER_MODEL = ''
    mockChatCompletion.mockResolvedValueOnce(
      new Response(JSON.stringify({
        choices: [{ message: { content: JSON.stringify({ calls: [] }) } }],
      }), { status: 200 }),
    )

    const messages = [
      { role: 'system', content: 'System' },
      { role: 'user', content: 'Tell me a joke.' },
    ]
    await runTurnTools(messages, 'Tell me a joke.', undefined, true, 'chat', () => {}, () => false)

    expect(mockChatCompletion).toHaveBeenCalledTimes(1)
    expect(mockChatCompletion.mock.calls[0][1].veniceModel).toBeUndefined()
  })

  it('skips external planning on opt-outs and private turns', async () => {
    const messages = [{ role: 'system', content: 'System' }, { role: 'user', content: '' }]
    const progress: Array<[string, boolean]> = []

    await runTurnTools(messages, "Don't search the web for Kyoto weather", undefined, true, 'chat', (t, a) => progress.push([t, a]), () => false)
    await runTurnTools(messages, 'What did I write in my journal yesterday?', undefined, true, 'voice', (t, a) => progress.push([t, a]), () => false)

    expect(mockChatCompletion).not.toHaveBeenCalled()
    expect(progress).toEqual([])
  })

  it('fails safely on classifier errors without duplicate searches or progress', async () => {
    mockChatCompletion.mockRejectedValueOnce(new Error('timeout'))
    const messages = [{ role: 'system', content: 'System' }, { role: 'user', content: 'Is the Louvre open?' }]
    const progress: Array<[string, boolean]> = []

    const receipts = await runTurnTools(messages, 'Is the Louvre open?', undefined, true, 'chat', (t, a) => progress.push([t, a]), () => false)
    expect(receipts).toEqual([])
    expect(progress).toEqual([])
  })

  it('handles empty search results with one start/stop and no fabricated verification', async () => {
    mockChatCompletion.mockResolvedValueOnce(
      new Response(JSON.stringify({
        choices: [{ message: { content: JSON.stringify({ calls: [{ tool: 'web', terms: ['Louvre', 'open'] }] }) } }],
      }), { status: 200 }),
    )
    const fetchSpy = vi.spyOn(globalThis, 'fetch').mockResolvedValueOnce(
      new Response(JSON.stringify({ results: [] }), { status: 200 }),
    )

    const messages = [{ role: 'system', content: 'System' }, { role: 'user', content: 'Is the Louvre open?' }]
    const progress: Array<[string, boolean]> = []

    const receipts = await runTurnTools(messages, 'Is the Louvre open?', undefined, true, 'chat', (t, a) => progress.push([t, a]), () => false)
    expect(progress).toEqual([['web', true], ['web', false]])
    expect(messages[0].content).toContain('Web search returned no usable sources. Say so and do not claim current verification.')
    expect(receipts).toEqual([{ name: 'Web search', query: 'Louvre open', result: 'No usable sources' }])
    fetchSpy.mockRestore()
  })
})
