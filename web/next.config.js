const path = require('node:path')

// The vault codec is imported from source in ../packages/argo-vault (tsconfig
// path `@argo/vault`). Turbopack only compiles files under its root, which
// defaults to this directory, so the root is the repository root. File tracing
// uses the same root so the two settings agree.
const REPO_ROOT = path.join(__dirname, '..')

/** @type {import('next').NextConfig} */
const nextConfig = {
  turbopack: { root: REPO_ROOT },
  outputFileTracingRoot: REPO_ROOT,
  // Defaults to .next. Override so a `next dev` and a `next start` preview can
  // run side by side without overwriting each other's build manifests, which
  // shows up as the dev server serving 404s for its own chunks:
  //   NEXT_DIST_DIR=.next-dev npm run dev
  distDir: process.env.NEXT_DIST_DIR || '.next',
  images: {
    remotePatterns: [{ protocol: 'https', hostname: 'lh3.googleusercontent.com' }],
  },
  // Keep native ONNX runtime + transformers out of the bundle; they are required
  // at runtime from node_modules because bundling their .node binaries fails.
  serverExternalPackages: ['onnxruntime-node', '@huggingface/transformers'],
  async headers() {
    return [{ source: '/cybazaar/slides/:path*', headers: [{ key: 'Cache-Control', value: 'public, max-age=0, must-revalidate' }] }]
  },
  async rewrites() {
    // Agents read posts as markdown: /blog/<slug>.md -> app/blog-md/[slug]/route.ts.
    // afterFiles, so /blog/index.md and /blog/SKILL.md (their own routes) win.
    return [{ source: '/blog/:slug.md', destination: '/blog-md/:slug' }]
  },
  async redirects() {
    // The course moved under /courses and was later renamed. Keep old links working.
    return [
      { source: '/courses/kids-stem/what-is-ai', destination: '/courses/kids-stem/module-1', permanent: true },
      { source: '/courses/kids-stem/what-is-blockchain', destination: '/courses/kids-stem/module-2', permanent: true },
      { source: '/ai-power-users', destination: '/courses/ai-agent-pro', permanent: true },
      { source: '/ai-power-users/:path*', destination: '/courses/ai-agent-pro/:path*', permanent: true },
      // Renamed from "AI Power Users" to "AI Agent Pro". Luma events for
      // modules 1-7 were published against the old path, so it has to keep
      // resolving.
      { source: '/courses/ai-power-users', destination: '/courses/ai-agent-pro', permanent: true },
      { source: '/courses/ai-power-users/:path*', destination: '/courses/ai-agent-pro/:path*', permanent: true },
      // The founding preorder is retired (design 2026-08-23, section 5): it
      // sold zero subscriptions and /pricing is now the real checkout. Both
      // URLs were shared publicly, so they redirect rather than 404.
      { source: '/founding', destination: '/pricing', permanent: true },
      { source: '/founding/thanks', destination: '/pricing', permanent: true },
      // The open-source launch post (2026-10-17) and the deck pointed people at
      // /secondbrain; the platform is the homepage since 2026-11-02.
      { source: '/secondbrain', destination: '/', permanent: true },
      // The blog index became the news front at /articles (2026-11-03). Post URLs stay at /blog/<slug>.
      { source: '/blog', destination: '/articles', permanent: true },
    ]
  },
}

module.exports = nextConfig
