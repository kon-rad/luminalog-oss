// Display helpers for the allowance UI. Kept pure so they can be tested
// without a DOM.

/** "1,587.5" style: grouped, at most two decimals, no trailing zeros. */
export function formatCredits(value: number): string {
  return new Intl.NumberFormat('en-US', { maximumFractionDigits: 2 }).format(Math.max(0, value))
}

/** "January 15, 2027" in the viewer's own time zone, or null without a date. */
export function formatResetDate(resetsAtMs: number | null | undefined): string | null {
  if (typeof resetsAtMs !== 'number' || !Number.isFinite(resetsAtMs)) return null
  return new Intl.DateTimeFormat('en-US', { month: 'long', day: 'numeric', year: 'numeric' }).format(new Date(resetsAtMs))
}

/** Share of the allowance already used, clamped to 0..100 for the meter. */
export function usedPercent(usedCredits: number, allowanceCredits: number): number {
  if (!(allowanceCredits > 0)) return 0
  return Math.min(100, Math.max(0, (usedCredits / allowanceCredits) * 100))
}

const FEATURE_LABELS: Record<string, string> = {
  chat: 'Chat',
  companion_chat: 'Companion chat',
  companion_voice: 'Companion voice call',
  companion_video: 'Premium persona video',
  companion_image: 'Companion image',
  summary: 'Summary',
  entry_ai: 'Entry insights',
  daily_prompt: 'Daily prompts',
  daily_report: 'Daily report',
  daily_encouragements: 'Daily encouragements',
  daily_mirror: 'Mirror echoes',
  entry_map: 'Entry map',
  facts: 'Memory',
  user_facts: 'Memory',
  life_story: 'Life story',
  info_answer: 'Info request',
  index: 'Indexing',
  rag_index: 'Indexing',
  search: 'Search',
  rag_search: 'Search',
  search_plan: 'Search',
  voice: 'Voice',
  voice_turn: 'Voice call',
  speech: 'Voice',
  voice_speech: 'Voice',
  transcription: 'Transcription',
  handwriting: 'Handwriting',
  image_generation: 'Image generation',
  music_generation: 'Music generation',
  video_generation: 'Video generation',
}

/** A readable name for a server feature key; unknown keys are shown tidied, not hidden. */
export function featureLabel(feature: string): string {
  const known = FEATURE_LABELS[feature]
  if (known) return known
  const words = feature.replace(/[_-]+/g, ' ').trim()
  return words ? words.charAt(0).toUpperCase() + words.slice(1) : 'AI'
}

export function tierName(tier: 'free' | 'pro' | 'pro_plus' | null | undefined): string {
  return tier === 'pro_plus' ? 'Argo Max' : tier === 'pro' ? 'Argo Pro' : 'Free plan'
}
