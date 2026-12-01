import type { Metadata } from 'next'
import { notFound } from 'next/navigation'
import { BlogPostLayout } from '@/components/blog'
import { posts, getPost, imageOf } from '@/lib/blog-posts'
import { postMarkdown } from '@/lib/blog-markdown'

export function generateStaticParams() {
  return posts.map((p) => ({ slug: p.slug }))
}

export async function generateMetadata({ params }: { params: Promise<{ slug: string }> }): Promise<Metadata> {
  const { slug } = await params
  const post = getPost(slug)
  if (!post) return { title: 'Not found, Argo' }
  return {
    title: `${post.title}, Argo`,
    description: post.description,
    openGraph: {
      title: post.title,
      description: post.description,
      type: 'article',
      images: [{ url: imageOf(post), width: 1600, height: 900 }],
    },
    // Agents that look for an alternate format find the markdown version.
    alternates: { types: { 'text/markdown': `/blog/${post.slug}.md` } },
  }
}

export default async function BlogPostPage({ params }: { params: Promise<{ slug: string }> }) {
  // Next 16: params is a Promise. Reading params.slug directly gave undefined and every post 404ed.
  const { slug } = await params
  const post = getPost(slug)
  if (!post) notFound()

  const { Content } = post
  return (
    <BlogPostLayout
      title={post.title}
      date={post.date}
      readingTime={post.readingTime}
      agent={{ markdown: postMarkdown(post), markdownUrl: `/blog/${post.slug}.md` }}
    >
      <Content />
    </BlogPostLayout>
  )
}
