import type { Metadata } from 'next'
import JournalLanding from '@/components/landing/JournalLanding'

const title = 'Argo Journal | Your private voice journal'
const description = 'A private journaling app with an AI companion that remembers everything you said and challenges you.'

export const metadata: Metadata = {
  title, description,
  alternates: { canonical: '/' },
  openGraph: { title, description, images: ['/logo-icon.png'] },
}

export default JournalLanding
