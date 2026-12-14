// Tests must never reach a paid provider (LLM, speech, embeddings) or any other
// remote host. The default fetch refuses every non-loopback URL; a test that needs
// a response stubs fetch itself (vi.stubGlobal / vi.spyOn), which replaces this guard.
const realFetch = globalThis.fetch

const ALLOWED_HOSTS = ['', 'localhost', '127.0.0.1', '[::1]', '::1']

globalThis.fetch = ((input: string | URL | Request, init?: RequestInit) => {
  const raw = typeof input === 'string' ? input : input instanceof URL ? input.href : input.url
  let host = ''
  try { host = new URL(raw, 'http://localhost').hostname } catch { /* relative URL: loopback */ }
  if (ALLOWED_HOSTS.includes(host)) return realFetch(input, init)
  throw new Error(`Blocked network call in a test: ${host}. Stub fetch in the test instead.`)
}) as typeof fetch
