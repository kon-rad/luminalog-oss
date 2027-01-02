import Link from 'next/link'
import { Plus } from 'lucide-react'

// The raised create affordance (design A.7 / B.0): a 64px amber-gradient
// circle with a white plus, amber glow, floating half above the bottom nav
// bar, wrapped in an app-bg ring so it reads as "punched through" the bar.
// Always links to /create (T9 owns the actual Create screen).
export default function Fab() {
  return (
    <Link
      href="/create"
      aria-label="Create entry"
      className="flex items-center justify-center rounded-full transition-transform duration-150 hover:-translate-y-0.5"
      style={{
        width: 52,
        height: 52,
        marginTop: -15,
        background: 'var(--accent)',
        boxShadow: '0 0 0 4px var(--bg), 0 3px 10px #0002',
      }}
    >
      <Plus size={28} color="var(--onAccent)" strokeWidth={2.25} />
    </Link>
  )
}
