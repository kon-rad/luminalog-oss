/** @vitest-environment jsdom */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { act, cleanup, fireEvent, render, screen } from '@testing-library/react'
import PersonaVideoCall from './PersonaVideoCall'

vi.mock('@/lib/avatar/TalkingHeadCanvas', () => ({
  default: ({ personaName, callState }: { personaName: string; callState: string }) => (
    <div data-testid="talking-head-canvas" data-state={callState}>
      {personaName} canvas
    </div>
  ),
}))

afterEach(() => {
  cleanup()
  vi.clearAllMocks()
  vi.unstubAllGlobals()
  vi.useRealTimers()
})

function renderCall(overrides: Partial<Parameters<typeof PersonaVideoCall>[0]> = {}) {
  const props: Parameters<typeof PersonaVideoCall>[0] = {
    title: 'Aristotle',
    profile: {
      id: 'aristotle',
      name: 'Aristotle',
      tagline: 'Greek philosopher of the Lyceum',
      gender: 'male',
      voiceId: 'bm_fable',
      portraitUrl: 'https://augmi-ai-gen.s3.us-east-1.amazonaws.com/personas/aristotle/1.jpg',
    },
    messages: [{ id: 'opening', role: 'assistant', text: 'What brings you to the Lyceum today?', createdAt: new Date() }],
    pendingUser: null,
    streamingReply: null,
    awaitingFirstToken: false,
    searchingWeb: false,
    responding: false,
    isOpening: false,
    openingFailed: false,
    hasLoaded: true,
    canSend: true,
    draft: 'Let us talk about virtue.',
    onDraftChange: vi.fn(),
    onSend: vi.fn(),
    onSkipOpening: vi.fn(),
    onRetryOpening: vi.fn(),
    failedSend: null,
    onRetryFailed: vi.fn(),
    onDiscardFailed: vi.fn(),
    refusal: null,
    voiceMissing: false,
    speaking: true,
    syntheticSpeaking: false,
    voiceEngine: 'kokoro',
    muted: false,
    onToggleMute: vi.fn(),
    onInterruptSpeech: vi.fn(),
    onUnlockAudio: vi.fn(),
    getAnalyser: () => null,
    getSampleRate: () => 24_000,
    onBack: vi.fn(),
    onEndCall: vi.fn(),
    ...overrides,
  }
  return { ...render(<PersonaVideoCall {...props} />), props }
}

describe('PersonaVideoCall UI', () => {
  it('renders the live talking-head stage, captions, usage notice, and speaking state', () => {
    renderCall()
    expect(screen.getByText('Aristotle')).toBeTruthy()
    expect(screen.getByTestId('talking-head-canvas').getAttribute('data-state')).toBe('speaking')
    expect(screen.getByText(/What brings you to the Lyceum today/i)).toBeTruthy()
    expect(screen.getByText(/Kokoro voice · AI usage tracked/i)).toBeTruthy()
  })

  it('toggles transcript drawer and lets users type and send a message', () => {
    const { props } = renderCall()
    expect(screen.queryByRole('complementary', { name: 'Call transcript' })).toBeNull()

    fireEvent.click(screen.getByRole('button', { name: /Show transcript/i }))
    expect(screen.getByRole('complementary', { name: 'Call transcript' })).toBeTruthy()

    fireEvent.click(screen.getByRole('button', { name: 'Send message' }))
    expect(props.onUnlockAudio).toHaveBeenCalled()
    expect(props.onSend).toHaveBeenCalled()
  })

  it('triggers mute toggle and clean end call', () => {
    const { props } = renderCall()
    fireEvent.click(screen.getByRole('button', { name: 'Mute persona voice' }))
    expect(props.onToggleMute).toHaveBeenCalledTimes(1)

    fireEvent.click(screen.getByRole('button', { name: 'End call' }))
    expect(props.onInterruptSpeech).toHaveBeenCalled()
    expect(props.onEndCall).toHaveBeenCalledTimes(1)
  })
})

describe('Hands-free microphone', () => {
  function mockMic() {
    const start = vi.fn()
    const abort = vi.fn()
    vi.stubGlobal('SpeechRecognition', class {
      start = start
      abort = abort
    })
    return { start, abort }
  }

  it('starts on the first idle tap and stops when disabled', () => {
    const mic = mockMic()
    renderCall({ speaking: false })
    expect(mic.start).not.toHaveBeenCalled()
    fireEvent.click(screen.getByText('Hands-free off'))
    expect(mic.start).toHaveBeenCalledTimes(1)
    fireEvent.click(screen.getByText('Hands-free on'))
    expect(mic.abort).toHaveBeenCalledTimes(1)
  })

  it('waits for both playback and the response to finish and cancels a pending restart', () => {
    vi.useFakeTimers()
    const mic = mockMic()
    const { props, rerender } = renderCall({ responding: true })
    fireEvent.click(screen.getByText('Hands-free off'))
    rerender(<PersonaVideoCall {...props} speaking={false} />)
    act(() => vi.advanceTimersByTime(500))
    expect(mic.start).not.toHaveBeenCalled()
    rerender(<PersonaVideoCall {...props} speaking={false} responding={false} />)
    act(() => vi.advanceTimersByTime(500))
    expect(mic.start).toHaveBeenCalledTimes(1)
    fireEvent.click(screen.getByText('Stop listening'))
    rerender(<PersonaVideoCall {...props} />)
    rerender(<PersonaVideoCall {...props} speaking={false} responding={false} />)
    fireEvent.click(screen.getByText('Hands-free on'))
    act(() => vi.advanceTimersByTime(500))
    expect(mic.start).toHaveBeenCalledTimes(1)
  })
})

it('turns hands-free off if microphone permission is denied', () => {
  vi.stubGlobal('SpeechRecognition', class {
    onerror?: (event: { error: string }) => void
    start() { this.onerror?.({ error: 'not-allowed' }) }
  })
  renderCall({ speaking: false })
  fireEvent.click(screen.getByText('Hands-free off'))
  expect(screen.getByText('Hands-free off')).toBeTruthy()
  expect(screen.getByText(/Could not access microphone/)).toBeTruthy()
})
