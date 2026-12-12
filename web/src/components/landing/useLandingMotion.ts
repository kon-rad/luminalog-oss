import { useSyncExternalStore } from 'react'

const query = '(prefers-reduced-motion: reduce)'
function subscribe(change: () => void) {
  const media = matchMedia(query)
  media.addEventListener('change', change)
  return () => media.removeEventListener('change', change)
}

// Match the server markup through hydration before selecting the static layout.
export function useLandingReducedMotion() {
  return useSyncExternalStore(subscribe, () => matchMedia(query).matches, () => false)
}
