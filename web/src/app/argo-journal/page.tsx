import type { Metadata } from 'next'
import JournalLanding from '@/components/landing/JournalLanding'

const title = 'Argo Journal | Your private voice journal'
const description = 'All your scattered notes, one private place, just by talking. Build a daily journal habit with prompts, streaks and AI conversations.'

export const metadata: Metadata = {
  title, description,
  alternates: { canonical: '/' },
  openGraph: { title, description, images: ['/logo-icon.png'] },
}

export default JournalLanding
