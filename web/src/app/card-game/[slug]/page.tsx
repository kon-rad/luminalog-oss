import type { Metadata } from 'next'
import { notFound } from 'next/navigation'
import PageChrome from '@/components/card-game/PageChrome'
import { DECKS, getDeck } from '@/lib/card-game/deck'
import DeckHome from './DeckHome'

export function generateStaticParams() {
  return DECKS.map((deck) => ({ slug: deck.slug }))
}

export async function generateMetadata({ params }: { params: Promise<{ slug: string }> }): Promise<Metadata> {
  const deck = getDeck((await params).slug)
  if (!deck) return { title: 'Card Game, Argo' }
  return {
    title: `${deck.title}, Argo`,
    description: deck.tagline,
    openGraph: { title: `${deck.title}, Argo`, description: deck.tagline },
  }
}

export default async function DeckPage({ params }: { params: Promise<{ slug: string }> }) {
  const deck = getDeck((await params).slug)
  if (!deck) notFound()

  return (
    <PageChrome>
      <DeckHome deck={deck} />
    </PageChrome>
  )
}
