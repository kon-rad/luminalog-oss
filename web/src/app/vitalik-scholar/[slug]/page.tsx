import type { Metadata } from 'next'
import { notFound } from 'next/navigation'
import { ScholarPostView } from '@/components/vitalik-scholar'
import { scholarPosts, getScholarPost } from '@/lib/vitalik-scholar'

export function generateStaticParams() {
  return scholarPosts.map((p) => ({ slug: p.slug }))
}

export async function generateMetadata({ params }: { params: Promise<{ slug: string }> }): Promise<Metadata> {
  const post = getScholarPost((await params).slug)
  if (!post) return { title: 'Not found, Argo' }
  return {
    title: `${post.title}, Vitalik Scholar`,
    description: post.description,
    openGraph: { title: post.title, description: post.description, type: 'article', images: [post.hero.src] },
  }
}

export default async function ScholarPostPage({ params }: { params: Promise<{ slug: string }> }) {
  const post = getScholarPost((await params).slug)
  if (!post) notFound()
  return <ScholarPostView post={post} />
}
