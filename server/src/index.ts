import 'dotenv/config'
import express, { NextFunction, Request, Response } from 'express'
import { config } from './config'
import { healthRouter } from './routes/health'
import { chatRouter } from './routes/chat'
import { personasRouter } from './routes/personas'
import { voiceTurnRouter } from './routes/voiceTurn'
import { aiRouter } from './routes/ai'
import { vapiRouter } from './routes/vapi'
import { revenueCatRouter, entitlementRouter } from './routes/revenuecat'
import { mediaRouter } from './routes/media'
import { keysRouter } from './routes/keys'
import { authRouter } from './routes/auth'
import { authSolanaRouter } from './routes/authSolana'
import { leaderboardRouter } from './routes/leaderboard'
import { soulRouter } from './routes/soul'
import { nftRouter } from './routes/nft'
import { courseRouter } from './routes/course'
import { courseBadgeRouter } from './routes/courseBadge'
import { eventsRouter } from './routes/events'
import { vectorsRouter } from './routes/vectors'
import { ragRouter } from './routes/rag'
import { consentRouter } from './routes/consent'
import { profileRouter } from './routes/profile'
import { analyticsRouter } from './routes/analytics'
import { cardGameRouter } from './routes/cardGame'
import { inboxRouter } from './routes/inbox'
import { infoAnswerRouter } from './routes/infoAnswer'
import { createDisabledDeletionRoute } from './accountDeletion/disabledRoute'
import { createProductionDeletionRuntime } from './accountDeletion/runtime'
import { db } from './middleware/firebaseAuth'
import admin from 'firebase-admin'
import { s3 } from './services/s3'
import { getJournalsCollection, getSummariesCollection } from './db/chroma'
import { PERSONA_COLLECTION_SUFFIX } from './personas/schema'
import type { AccountVectorCollection } from './accountDeletion/storageAdapters'

import { aiSettingsRouter } from './routes/aiSettings'
import { aiCors } from './middleware/aiCors'

const app = express()

app.set('trust proxy', 1) // nginx is the single proxy hop; needed so req.ip is the client, not 127.0.0.1 (info-request IP rate limit)

app.use('/v1/ai', aiCors)

app.use(express.json({ limit: '10mb' }))

app.use('/health', healthRouter)
// Activation is gated both by operator configuration and the independent
// readiness check. Currently readiness is false until upload drain is proven.
const deletionEnabled = process.env.ACCOUNT_DELETION_ENABLED === 'true'
const deletionRuntime = createProductionDeletionRuntime({
  db, auth: admin.auth(), s3, bucket: config.AWS_S3_BUCKET, personaSuffix: PERSONA_COLLECTION_SUFFIX,
  revenueCatProjectID: process.env.REVENUECAT_PROJECT_ID ?? '',
  revenueCatSecret: process.env.REVENUECAT_V2_SECRET ?? '',
  vectorCollections: async () => [await getJournalsCollection(), await getSummariesCollection()] as unknown as AccountVectorCollection[],
})
// Expired status receipts must be purged even if deletion later becomes disabled.
const receiptCleanupTimer = setInterval(() => {
  void deletionRuntime.cleanupReceipts().catch(() => console.error('[account-deletion] receipt cleanup failed'))
}, 60 * 60 * 1000)
receiptCleanupTimer.unref()
void deletionRuntime.cleanupReceipts().catch(() => console.error('[account-deletion] receipt cleanup failed'))
if (deletionEnabled && deletionRuntime.isReady()) {
  app.use('/v1/account/deletion', deletionRuntime.router)
  const deletionTimer = setInterval(() => {
    void deletionRuntime.runOnce().catch(() => console.error('[account-deletion] scheduler failed'))
  }, 10_000)
  deletionTimer.unref()
  void deletionRuntime.runOnce().catch(() => console.error('[account-deletion] scheduler failed'))
} else {
  app.use('/v1/account/deletion', createDisabledDeletionRoute(deletionEnabled))
}
app.use('/v1/ai', aiSettingsRouter)
app.use('/v1/ai/voice-turn', voiceTurnRouter) // stateless: one turn of a local (on-device STT/TTS) voice call; no audio, no DEK
app.use('/v1/ai/chat', chatRouter)
app.use('/v1/personas', personasRouter) // AI persona catalogue + favorites (personas_dev collections)
app.use('/v1/ai/info-answer', infoAnswerRouter) // stateless: drafts agent info-request answers from client context
app.use('/v1/ai', aiRouter)
app.use('/v1/vapi', vapiRouter)
app.use('/v1/revenuecat', revenueCatRouter)
app.use('/v1/entitlement', entitlementRouter)
app.use('/v1/media', mediaRouter)
app.use('/v1/keys', keysRouter)
app.use('/v1/auth', authRouter) // SIWE sign-in/link (nonce + verify unauthenticated, link authenticated)
app.use('/v1/auth', authSolanaRouter) // SIWS sign-in/link (nonce + verify unauthenticated, link authenticated)
app.use('/v1/leaderboards', leaderboardRouter)
app.use('/v1/soul', soulRouter)
app.use('/v1/vectors', vectorsRouter) // encrypted per-user vector blob store (client-side semantic RAG)
app.use('/v1/rag', ragRouter) // chunk-level semantic RAG (server embeds via the active provider; no text at rest)
app.use('/v1/nft', nftRouter) // public (no auth): ERC-721 metadata for tokenURI
app.use('/v1/course', courseRouter) // authed: quiz submit + mint
app.use('/v1/course-badge', courseBadgeRouter) // public (no auth): ERC-721 metadata for tokenURI
app.use('/v1/events', eventsRouter) // public (no auth): past-events archive for the website
app.use('/v1/ph', analyticsRouter) // public (no auth): PostHog ingestion reverse proxy, keeps tracking domains out of the iOS privacy manifest
app.use('/v1/consent', consentRouter) // ZK AI-data-sharing consent record (1b)
app.use('/v1/profile', profileRouter) // authed: public username claim/check (agent info requests)
// Card game: authed room/answer writes, public playback. Deliberately NOT
// zero-knowledge; audio lives under the public/cardgame/ S3 prefix (ADR-0129).
app.use('/v1/cardgame', cardGameRouter)
app.use('/v1/inbox', inboxRouter) // agent info requests: POST /requests + GET /signer public, rest authed

// Backstop error middleware: catches anything routes forward via next(err).
// (Express 4 does not auto-forward async-handler rejections; that's handled
// per-route, but this covers sync throws and explicit next(err) calls.)
app.use((err: unknown, _req: Request, res: Response, _next: NextFunction) => {
  console.error('[express]', err)
  if (!res.headersSent) res.status(500).json({ error: 'Internal error' })
})

// Last-resort guards so one bad request can never take the whole process down
// and trigger the PM2 restart/EADDRINUSE loop. Log loudly; keep serving.
process.on('unhandledRejection', reason => {
  console.error('[unhandledRejection]', reason)
})
process.on('uncaughtException', err => {
  console.error('[uncaughtException]', err)
})

app.listen(Number(config.PORT), config.HOST, () => {
  console.log(`[luminalog-api] running on ${config.HOST}:${config.PORT} (${config.NODE_ENV})`)
})
