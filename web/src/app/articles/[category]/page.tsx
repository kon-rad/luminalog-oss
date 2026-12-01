import type { Metadata } from 'next'
import { notFound } from 'next/navigation'
import { ArticlesLayout, ArticleList, CategoryNav, sortedPosts } from '@/components/ArticleList'
import { categoryOf, posts } from '@/lib/blog-posts'
import { CATEGORIES, CATEGORY_META, isCategory } from '@/lib/categories'

export const dynamicParams = false

export function generateStaticParams() {
  return CATEGORIES.map((category) => ({ category }))
}

export async function generateMetadata({ params }: { params: Promise<{ category: string }> }): Promise<Metadata> {
  const { category } = await params
  if (!isCategory(category)) return {}
  const { label, subline } = CATEGORY_META[category]
  return {
    title: `${label}, Argo articles`,
    description: subline,
    openGraph: { title: `${label}, Argo articles`, description: subline },
  }
}

export default async function ArticleCategoryPage({ params }: { params: Promise<{ category: string }> }) {
  const { category } = await params
  if (!isCategory(category)) notFound()
  const { label, subline } = CATEGORY_META[category]
  const list = sortedPosts(posts.filter((p) => categoryOf(p) === category))
  return (
    <ArticlesLayout title={label} subline={subline}>
      <CategoryNav active={category} />
      <ArticleList list={list} showCategory={false} emptyLabel={label} />
    </ArticlesLayout>
  )
}
