import type { ReactNode } from 'react'

// Tracking mode never blocks AI on a missing balance or a store outage.
// Authentication, consent and other request checks remain on the API.
export default function ProGate({
  children,
}: {
  children: ReactNode
  feature: string
  blurb?: string
  silent?: boolean
}) {
  return <>{children}</>
}
