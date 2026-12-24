import type { AllowanceError, AllowanceErrorBody, ProRequiredError } from '@/lib/api/client'

// Deciding what a 402 means for the screen. Kept apart from the API client,
// and free of runtime imports, so UI code and tests can use it without pulling
// in the network layer. The error classes themselves live in lib/api/client.

/** What a refused user action should show. */
export type AIRefusal =
  | { kind: 'pro_required' }
  | { kind: 'allowance_used'; body: AllowanceErrorBody }

// Matched by name, not `instanceof`: an error crossing a module or bundle
// boundary can fail `instanceof` while still being the same logical error.
const named = (e: unknown, name: string) => (e as { name?: unknown } | null)?.name === name
const isAllowance = (e: unknown): e is AllowanceError => named(e, 'AllowanceError')
const isPro = (e: unknown): e is ProRequiredError => named(e, 'ProRequiredError')

/** True for any 402, shown or quiet. A 402 is never worth retrying or reporting as a fault. */
export function isAIRefused(e: unknown): boolean {
  return isAllowance(e) || isPro(e)
}

/**
 * Decide what, if anything, to show for a failed AI call.
 *
 * Returns null for errors that are not a 402 and for refusals that must stay
 * quiet: `allowance_reserved`, and any 402 on a background call. Nobody asked
 * for a background call, so nobody should be told it was declined.
 */
export function aiRefusal(e: unknown): AIRefusal | null {
  if (isAllowance(e)) {
    if (e.origin === 'background' || e.body?.error !== 'allowance_exhausted') return null
    return { kind: 'allowance_used', body: e.body }
  }
  if (isPro(e)) return e.origin === 'background' ? null : { kind: 'pro_required' }
  return null
}
