/** @vitest-environment jsdom */
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen } from '@testing-library/react'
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
