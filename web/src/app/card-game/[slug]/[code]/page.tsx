import type { Metadata } from 'next'
import { notFound } from 'next/navigation'
import PageChrome from '@/components/card-game/PageChrome'
import { getDeck } from '@/lib/card-game/deck'
import { normalizeRoomCode } from '@/lib/card-game/room'
import RoomTable from './RoomTable'

export async function generateMetadata({ params }: { params: Promise<{ slug: string; code: string }> }): Promise<Metadata> {
  const deck = getDeck((await params).slug)
  const code = normalizeRoomCode((await params).code)
  if (!deck) return { title: 'Card Game, Argo' }
  return {
    title: `${code} · ${deck.title}, Argo`,
    description: deck.tagline,
  }
}

export default async function RoomPage({ params }: { params: Promise<{ slug: string; code: string }> }) {
  const deck = getDeck((await params).slug)
  if (!deck) notFound()

  // Normalized so a code shared in lowercase still opens the right document.
  const code = normalizeRoomCode((await params).code)

  return (
    <PageChrome>
      <RoomTable deck={deck} code={code} />
    </PageChrome>
  )
}
