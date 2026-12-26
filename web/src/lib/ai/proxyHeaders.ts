import { forwardCreditsHeaders } from '@/lib/credits/headers'

// Forward only the BYOK contract and the allowance tags. Never log these
// headers or upstream errors.
export function forwardAIHeaders(source: Headers): Record<string, string> {
  const result: Record<string, string> = forwardCreditsHeaders(source)
  for (const name of ['X-Argo-AI-Provider', 'X-Argo-AI-Model', 'X-Argo-AI-Key', 'X-Argo-AI-Base-URL']) {
    const value = source.get(name)
    if (value) result[name] = value
  }
  return result
}
