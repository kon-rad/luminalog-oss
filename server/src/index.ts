import 'dotenv/config'
import { personalSpeechRouter } from './routes/personalSpeech'
import { personaVideoRouter } from './routes/personaVideo'
import express, { NextFunction, Request, Response } from 'express'
import { config } from './config'
import { healthRouter } from './routes/health'
import { chatImageRouter } from './routes/chatImage'
import { chatRouter } from './routes/chat'
import { personasRouter } from './routes/personas'
import { voiceTurnRouter } from './routes/voiceTurn'
import { voiceSpeechRouter } from './routes/voiceSpeech'
import { aiRouter } from './routes/ai'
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
import { vaultRouter } from './routes/vault'
import { markdownJobRouter } from './routes/markdownJob'
import { vaultMigrationRunRouter } from './routes/vaultMigrationRun' // TEMPORARY: delete with the server-side vault migration
import { createDeletionRouter } from './accountDeletion/routes'
import { createUserDataDeleter } from './accountDeletion/deleteUserData'
import { createJournalCatalogDeleter } from './accountDeletion/journalCatalogData'
import { journalPool } from './db/journalDb'
import { forgetAccountBackend } from './services/vault/accountBackend'
import { deleteFirebaseIdentity } from './accountDeletion/authAdapter'
import { consumeDeletionProof } from './services/deletionProof'
import { markAccountDeleted } from './services/deletedAccounts'
import { db } from './middleware/firebaseAuth'
import admin from 'firebase-admin'
import { s3 } from './services/s3'
import { getJournalsCollection, getSummariesCollection } from './db/chroma'
import { PERSONA_COLLECTION_SUFFIX } from './personas/schema'
import type { AccountVectorCollection } from './accountDeletion/storageAdapters'

import { aiSettingsRouter } from './routes/aiSettings'
import { creditsRouter } from './routes/credits'
import { aiCors } from './middleware/aiCors'

const app = express()

app.set('trust proxy', 1) // nginx is the single proxy hop; needed so req.ip is the client, not 127.0.0.1 (info-request IP rate limit)

app.use('/v1/ai', aiCors)

// TEMPORARY (server-side vault migration). Mounted before the JSON parser on purpose:
// its POST body carries the account data key, so the route parses that body itself and
// no shared parser or error handler ever holds it.
app.use('/v1/vault/migration/run', vaultMigrationRunRouter)
app.use('/v1/vault/markdown-job', markdownJobRouter)

app.use('/v1/ai/chat/image', chatImageRouter)
app.use('/v1/ai/personal-speech', personalSpeechRouter(config.PERSONAL_VOICE_SOCKET))
app.use(express.json({ limit: '10mb' }))

app.use('/health', healthRouter)
// One request deletes the Auth user, then the user's Firestore data, vectors and S3 media.
app.use('/v1/account/deletion', createDeletionRouter({
  verifyToken: token => admin.auth().verifyIdToken(token),
  consumeProof: consumeDeletionProof,
  deleteAuthUser: uid => deleteFirebaseIdentity(admin.auth(), uid),
  deleteUserData: createUserDataDeleter({
    db, s3, bucket: config.AWS_S3_BUCKET, personaSuffix: PERSONA_COLLECTION_SUFFIX,
    vectorCollections: async () => [await getJournalsCollection(), await getSummariesCollection()] as unknown as AccountVectorCollection[],
    deleteJournalCatalog: createJournalCatalogDeleter(() => journalPool(), forgetAccountBackend),
  }),
  onAuthDeleted: markAccountDeleted,
}))
app.use('/v1/ai', aiSettingsRouter)
app.use('/v1/ai/voice-turn', voiceTurnRouter) // stateless: one turn of a local (on-device STT/TTS) voice call; no audio, no DEK
app.use('/v1/ai/persona-video', personaVideoRouter)
app.use('/v1/ai/voice-speech', voiceSpeechRouter) // hosted Kokoro for a call reply while the phone's voice model loads; reply text only, nothing stored
app.use('/v1/ai/chat', chatRouter)
app.use('/v1/personas', personasRouter) // AI persona catalogue + favorites (personas_dev collections)
app.use('/v1/ai/info-answer', infoAnswerRouter) // stateless: drafts agent info-request answers from client context
app.use('/v1/ai', aiRouter)
app.use('/v1/revenuecat', revenueCatRouter)
app.use('/v1/entitlement', entitlementRouter)
app.use('/v1/credits', creditsRouter) // authed: the caller's monthly AI allowance and usage list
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
// Portable journal vault: catalog sync, object URLs, migration. Requires the PostgreSQL catalog.
app.use('/v1/vault', vaultRouter)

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
