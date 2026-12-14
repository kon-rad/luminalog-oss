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
  summary: 'Summary',
  daily_prompt: 'Daily prompts',
  entry_map: 'Entry map',
  facts: 'Memory',
  index: 'Indexing',
  search: 'Search',
  voice: 'Voice',
  speech: 'Voice',
  transcription: 'Transcription',
  handwriting: 'Handwriting',
}

/** A readable name for a server feature key; unknown keys are shown tidied, not hidden. */
export function featureLabel(feature: string): string {
  const known = FEATURE_LABELS[feature]
  if (known) return known
  const words = feature.replace(/[_-]+/g, ' ').trim()
  return words ? words.charAt(0).toUpperCase() + words.slice(1) : 'AI'
}

export function tierName(tier: 'free' | 'pro' | 'pro_plus' | null | undefined): string {
  return tier === 'pro_plus' ? 'Argo Pro Plus' : tier === 'pro' ? 'Argo Pro' : 'Free plan'
}
