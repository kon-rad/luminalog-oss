import { vi, describe, it, expect } from 'vitest'

// Proves the credits gate (`requireCredits`) is WIRED onto every route that
// makes a hosted AI call, and equally that it is NOT wired onto routes that
// make none (journal read and write, media, keys, auth, health, entitlement).
// The gate's own decisions are covered by middleware/requireCredits.test.ts.
//
// Wiring is read from the router stack, the same approach as
// aiConsent.route.test.ts (supertest is not a dependency of this server, and
// Express names each stack layer after its handler function). The gate layer is
// then actually invoked for each route, with the real gate against a Firestore
// double that knows no subscription, so "a non-subscriber is refused on each
// gated route" is asserted on behaviour and not only on a name.
//
// The mock block mirrors aiConsent.route.test.ts: the route files pull in a wide
// service graph (providers, ffmpeg, S3, the Base/CDP chain stack, Firestore)
// purely to be importable, and none of it matters for reading route stacks.

import { usageContext } from '../services/usageLog'
vi.mock('../services/credits/ledger', () => ({
  mode: () => 'live',
  wallet: async () => ({tier:'free',remainingCredits:0,resetsAtMs:null}),
}))
vi.mock('../middleware/firebaseAuth', () => ({
  firebaseAuth: (req: any, _res: any, next: any) => { req.uid = 'u'; next() },
  db: { collection: () => ({ doc: () => ({ async get() { return { exists: false } } }) }) },
}))
vi.mock('../config', () => ({
  config: { REVENUECAT_WEBHOOK_SECRET: 's' },
  enforceAiConsentEnabled: () => false,
  enforceProEnabled: () => false,
  chainEnabled: () => false,
}))
vi.mock('firebase-admin', () => ({
  default: {
    firestore: { FieldValue: { serverTimestamp: () => ({ __serverTimestamp: true }) } },
  },
}))
vi.mock('../services/aiClient', () => ({
  chatCompletion: vi.fn(),
  transcribeAudio: vi.fn(),
  streamToBuffer: vi.fn(),
  activeChatModel: () => 'mock-model',
}))
vi.mock('../services/audioExtractor', () => ({ extractAudio: vi.fn() }))
vi.mock('@aws-sdk/client-s3', () => ({
  S3Client: class { send() { return Promise.resolve() } },
  GetObjectCommand: class {},
}))
vi.mock('../services/ragStore', () => ({
  indexEntryChunks: vi.fn(),
  deleteEntryChunks: vi.fn(),
  searchChunks: vi.fn(),
  getEntryDays: vi.fn(),
}))
vi.mock('../services/constellation/constellationService', () => ({
  updateConstellationForDay: vi.fn(),
}))
vi.mock('../services/ragGraph', () => ({ computeJournalGraph: vi.fn() }))
vi.mock('../services/summaryGenerator', () => ({
  generateSummaryText: vi.fn(),
  generateEntryAI: vi.fn(),
}))

vi.mock('../services/posthog', () => ({ capturePostHog: vi.fn(), SERVER_EVENTS: {}, posthogEnabled: () => false }))
vi.mock('../services/s3', () => ({ s3: { send: vi.fn() } }))
vi.mock('@aws-sdk/s3-request-presigner', () => ({ getSignedUrl: vi.fn() }))
vi.mock('../services/voiceRecordingStore', () => ({}))

import { aiRouter } from './ai'
import { chatRouter } from './chat'
import { ragRouter } from './rag'
import { voiceTurnRouter } from './voiceTurn'
import { voiceSpeechRouter } from './voiceSpeech'
import { infoAnswerRouter } from './infoAnswer'
import { aiSettingsRouter } from './aiSettings'
import { mediaRouter } from './media'
import { keysRouter } from './keys'
import { authRouter } from './auth'
import { healthRouter } from './health'
import { vectorsRouter } from './vectors'
import { cardGameRouter } from './cardGame'
import { entitlementRouter, revenueCatRouter } from './revenuecat'
import { creditsRouter } from './credits'
import { aiSelection } from '../services/aiSelection'

interface Layer { name: string; handle: (req: any, res: any, next: any) => unknown }
interface RouteLayer {
  name?: string
  route?: { path: string; methods: Record<string, boolean>; stack: Layer[] }
}
type AnyRouter = { stack: RouteLayer[] }

function routeStack(router: AnyRouter, method: string, path: string): Layer[] {
  const layer = router.stack.find(l => l.route?.path === path && l.route.methods[method])
  if (!layer?.route) throw new Error(`no route registered for ${method.toUpperCase()} ${path}`)
  return layer.route.stack
}
const names = (stack: Layer[]) => stack.map(h => h.name)

/** Every route of a router as `METHOD path`, with its handler names. */
function allRoutes(router: AnyRouter): Array<{ id: string; names: string[] }> {
  return router.stack.filter(l => l.route).map(l => ({
    id: `${Object.keys(l.route!.methods)[0].toUpperCase()} ${l.route!.path}`,
    names: names(l.route!.stack),
  }))
}

function mockRes() {
  const res: any = { statusCode: 200, headersSent: false }
  res.done = new Promise<void>((resolve) => { res.finish = resolve })
  res.status = (c: number) => { res.statusCode = c; return res }
  res.json = (b: any) => { res.body = b; res.headersSent = true; res.finish(); return res }
  return res
}

/** Call a route's gate layer as a signed-in user and wait for it to answer or pass. */
async function runGate(stack: Layer[], headers: Record<string, string>, ownKey?: string) {
  const gate = stack.find(l => l.name === 'requireCredits')!
  const res = mockRes()
  let passed = false
  const next = () => { passed = true; res.finish() }
  const call = () => usageContext.run({uid:'u', route:'/'}, () => gate.handle({ uid: 'u', headers, baseUrl: '', path: '/' }, res, next))
  if (ownKey) aiSelection.run({ key: ownKey }, call)
  else call()
  await res.done
  return { res, passed }
}

// [router, method, path, whether the route uses a caller's own provider key]
const GATED: Array<[string, AnyRouter, string, string, boolean]> = [
  ['POST /v1/ai/chat', chatRouter as any, 'post', '/', true],
  ['POST /v1/ai/voice-turn', voiceTurnRouter as any, 'post', '/', true],
  ['POST /v1/ai/voice-turn/selected', voiceTurnRouter as any, 'post', '/selected', true],
  ['POST /v1/ai/voice-turn/full', voiceTurnRouter as any, 'post', '/full', true],
  ['POST /v1/ai/voice-turn/search-plan', voiceTurnRouter as any, 'post', '/search-plan', true],
  ['POST /v1/ai/voice-speech', voiceSpeechRouter as any, 'post', '/', false],
  ['POST /v1/ai/info-answer', infoAnswerRouter as any, 'post', '/', true],
  ['POST /v1/ai/life-story-edition/completed-interview', aiRouter as any, 'post', '/life-story-edition/completed-interview', true],
  ['POST /v1/ai/life-story-edition', aiRouter as any, 'post', '/life-story-edition', true],
  ['POST /v1/ai/summary', aiRouter as any, 'post', '/summary', true],
  ['POST /v1/ai/entry-ai', aiRouter as any, 'post', '/entry-ai', true],
  ['POST /v1/ai/entry-map', aiRouter as any, 'post', '/entry-map', true],
  ['GET /v1/ai/entry-map/:jobId', aiRouter as any, 'get', '/entry-map/:jobId', true],
  ['POST /v1/ai/daily-prompt', aiRouter as any, 'post', '/daily-prompt', true],
  ['POST /v1/ai/daily-report', aiRouter as any, 'post', '/daily-report', true],
  ['POST /v1/ai/user-facts', aiRouter as any, 'post', '/user-facts', true],
  ['POST /v1/ai/daily-encouragements', aiRouter as any, 'post', '/daily-encouragements', true],
  ['POST /v1/ai/daily-mirror', aiRouter as any, 'post', '/daily-mirror', true],
  ['POST /v1/ai/transcribe-clip', aiRouter as any, 'post', '/transcribe-clip', false],
  ['POST /v1/ai/transcribe-handwriting', aiRouter as any, 'post', '/transcribe-handwriting', false],
  ['PUT /v1/rag/index', ragRouter as any, 'put', '/index', false],
  ['POST /v1/rag/search', ragRouter as any, 'post', '/search', false],
  ['POST /v1/rag/graph', ragRouter as any, 'post', '/graph', false],
]

describe('the credits gate is wired onto every hosted AI route', () => {
  it.each(GATED)('%s carries exactly one gate, after auth and before consent', (_id, router, method, path) => {
    const n = names(routeStack(router, method, path))
    expect(n.filter(x => x === 'requireCredits'), `[${n.join(', ')}]`).toHaveLength(1)
    // The old gate is not stacked beside the new one.
    expect(n).not.toContain('requirePro')
    const gate = n.indexOf('requireCredits')
    // ragRouter applies firebaseAuth with router.use, so it is not in the route stack.
    if (n.includes('firebaseAuth')) expect(gate).toBeGreaterThan(n.indexOf('firebaseAuth'))
    // A free user is asked to subscribe, not to consent.
    expect(gate).toBeLessThan(n.indexOf('requireAiConsent'))
    expect(gate).toBeLessThan(n.length - 1)
  })

  it('ragRouter authenticates every route before its gate', () => {
    expect((ragRouter as any).stack[0].name).toBe('firebaseAuth')
  })

  it('covers every route on the AI routers: nothing new is left ungated by accident', () => {
    const ungatedOnPurpose = new Set([
      'GET /interview-script', // static interview questions, no provider call
      'GET /models',           // lists models for the caller's selected provider
      'DELETE /:entryId',      // removes an entry's chunks: no provider call, and deletion is never paywalled
    ])
    for (const router of [aiRouter, chatRouter, ragRouter, voiceTurnRouter, voiceSpeechRouter, infoAnswerRouter, aiSettingsRouter] as any[]) {
      for (const route of allRoutes(router)) {
        if (ungatedOnPurpose.has(route.id)) expect(route.names, route.id).not.toContain('requireCredits')
        else expect(route.names, route.id).toContain('requireCredits')
      }
    }
  })
})

// Job polling and graph reads spend no credits, even at zero.
const consuming = GATED.filter(g => !['/entry-map/:jobId','/graph'].includes(g[3]))
describe('an exhausted free wallet is refused on each consuming route', () => {
  it.each(consuming)('%s answers 402 pro_required to a new build', async (_id, router, method, path) => {
    const { res, passed } = await runGate(routeStack(router, method, path), { 'x-argo-capabilities': 'credits' })
    expect(passed).toBe(false)
    expect(res.statusCode).toBe(402)
    expect(res.body).toEqual({ error: 'pro_required', tier: 'free', remainingCredits: 0, resetsAtMs: null, upgradeTier: null })
  })

  it.each(consuming)('%s answers an older build with the legacy pro_required body', async (_id, router, method, path) => {
    const { res, passed } = await runGate(routeStack(router, method, path), {})
    expect(passed).toBe(false)
    expect(res.statusCode).toBe(402)
    expect(res.body).toEqual({ error: 'pro_required' })
  })
})

describe('a request with the caller\'s own key', () => {
  it.each(GATED.filter(g => g[4]))('%s passes without a subscription', async (_id, router, method, path) => {
    const { res, passed } = await runGate(routeStack(router, method, path), { 'x-argo-capabilities': 'credits' }, 'sk-user')
    expect(passed).toBe(true)
    expect(res.body).toBeUndefined()
  })

  // Speech recognition, handwriting, embeddings and Vapi calls always run on
  // Argo's key, so a caller's own key does not open them.
  it.each(consuming.filter(g => !g[4]))('%s still needs a subscription, because Argo pays for it', async (_id, router, method, path) => {
    const { res, passed } = await runGate(routeStack(router, method, path), { 'x-argo-capabilities': 'credits' }, 'sk-user')
    expect(passed).toBe(false)
    expect(res.body.error).toBe('pro_required')
  })
})

describe('routes that make no hosted AI call are not gated', () => {
  it.each([
    ['media (upload, view, remove)', mediaRouter],
    ['keys (wrapped journal keys)', keysRouter],
    ['auth (wallet sign-in and linking)', authRouter],
    ['health', healthRouter],
    ['entitlement', entitlementRouter],
    ['RevenueCat webhook', revenueCatRouter],
    ['credits (the allowance display itself)', creditsRouter],
    ['vectors (encrypted vector blobs)', vectorsRouter],
    ['card game', cardGameRouter],
  ] as Array<[string, any]>)('%s', (_label, router) => {
    const routes = allRoutes(router)
    expect(routes.length).toBeGreaterThan(0)
    for (const route of routes) {
      expect(route.names, route.id).not.toContain('requireCredits')
      expect(route.names, route.id).not.toContain('requirePro')
    }
  })

  it('deleting an entry\'s chunks is not gated', () => {
    expect(names(routeStack(ragRouter as any, 'delete', '/:entryId'))).not.toContain('requireCredits')
  })
})
