import express, { Router, Request, Response } from 'express'
import admin from 'firebase-admin'
import { transcribeClipHandler } from './transcribeClip'
import { S3Client, GetObjectCommand } from '@aws-sdk/client-s3'
import { firebaseAuth, db } from '../middleware/firebaseAuth'
import { requireAiConsent } from '../middleware/requireAiConsent'
import { creditsGate } from '../middleware/requireCredits'
import { chatCompletion, transcribeAudio, streamToBuffer, activeChatModel } from '../services/aiClient'
import { extractAudio } from '../services/audioExtractor'
import { PROMPTS, MIRROR_TRIGGER, HANDWRITING_TRANSCRIPTION, HANDWRITING_TRANSCRIPTION_V2, stripWrapperFence } from '../services/prompts'
import { generateSummaryText, generateEntryAI } from '../services/summaryGenerator'
import { startMapJob, getMapJob } from '../services/cognitiveMap/jobs'
import { config } from '../config'
import { logUsage } from '../services/usageLog'
import type { ProfileFields } from '../services/profileContext'
import { decryptMedia } from '../crypto/mediaCipher'
import { updateConstellationForDay } from '../services/constellation/constellationService'
import { ensureSoulMinted, refreshSoulImage } from '../services/chain/soulService'
import { isStoryType, storyPrompt, storyPromptSet } from '../services/storyPrompts'
import { DAILY_PROMPT_AREAS, parseDailyPrompts, fallbackDailyPrompts } from '../services/dailyPrompts'
import {
  parseEncouragements, fallbackEncouragements,
  ENCOURAGEMENT_COUNT, ENCOURAGEMENT_TITLE_MAX, ENCOURAGEMENT_BODY_MAX,
} from '../services/dailyEncouragements'
import { searchPhoto } from '../services/unsplashService'
import { mirrorStory, parseMirrorEchoes, emptyMirrorEchoes } from '../services/dailyMirror'
import { dailyReportHandler } from './dailyReport'
import { userFactsHandler } from './userFacts'

import { completedInterviewStoryHandler, lifeStoryEditionHandler } from './lifeStoryEdition'

export const aiRouter = Router()

// Personal fal credentials and photo bytes never pass through this route.
aiRouter.get('/photo-world', firebaseAuth, requireAiConsent, (_req, res) => {
  res.setHeader('Cache-Control', 'no-store')
  res.json({ model: config.PHOTO_WORLD_MODEL, promptId: 'spherical-v1' })
})

aiRouter.post('/life-story-edition/completed-interview', firebaseAuth, creditsGate({ feature: 'life_story' }), requireAiConsent, completedInterviewStoryHandler)
aiRouter.post('/life-story-edition', firebaseAuth, creditsGate({ feature: 'life_story' }), requireAiConsent, lifeStoryEditionHandler)

/** Canonical word count: matches the iOS `WordCount.of` (whitespace split). */
function countWords(content: string): number {
  return content.split(/\s+/).filter(Boolean).length
}

// Raw audio body (no multipart): app-level express.json ignores audio/* content
// types, so this per-route parser owns the body.
aiRouter.post(
  '/transcribe-clip',
  firebaseAuth,
  // Speech recognition always runs on Argo's key, whatever key the caller sent.
  creditsGate({ feature: 'transcription', ownKey: false }),
  requireAiConsent,
  express.raw({ type: 'audio/*', limit: '25mb' }),
  transcribeClipHandler,
)

const LEGACY_HANDWRITING_MODEL = 'gemini-3-5-flash'

/** Stateless image transcription. Journal plaintext is returned only to the authenticated caller. */
aiRouter.post('/transcribe-handwriting', firebaseAuth, creditsGate({ feature: 'handwriting', ownKey: false }), requireAiConsent,
  express.raw({ type: ['image/jpeg', 'image/png', 'image/webp'], limit: '15mb' }),
  async (req: Request, res: Response) => {
    if (!Buffer.isBuffer(req.body) || req.body.length === 0 || !config.VENICE_AI_API_KEY) {
      res.status(400).json({ error: 'Image or transcription provider unavailable' }); return
    }
    // Builds that send ?models=server accept whatever model the API names. Older builds check for
    // Gemini 3.5 Flash and reject any other model, so they stay on it.
    const model = req.query.models === 'server' ? config.HANDWRITING_MODEL : LEGACY_HANDWRITING_MODEL
    const effort = config.HANDWRITING_REASONING_EFFORT
    // Older app builds pin v1 and reject any other prompt ID, so v2 is opt-in (?prompt=v2).
    const prompt = req.query.prompt === 'v2' ? HANDWRITING_TRANSCRIPTION_V2 : HANDWRITING_TRANSCRIPTION
    const mimeType = req.headers['content-type']?.split(';')[0] ?? 'image/jpeg'
    try {
      const response = await fetch(`${config.VENICE_BASE_URL}/chat/completions`, {
        method: 'POST',
        headers: { Authorization: `Bearer ${config.VENICE_AI_API_KEY}`, 'Content-Type': 'application/json' },
        // reasoning_effort low: at the default effort Gemini billed 3.5k to 23k hidden reasoning
        // tokens for about 200 tokens of transcript, and the slow calls outlived the phone's request.
        body: JSON.stringify({ model, stream: false, ...(effort && effort !== 'off' ? { reasoning_effort: effort } : {}), messages: [{ role: 'user', content: [
          { type: 'text', text: prompt.text },
          { type: 'image_url', image_url: { url: `data:${mimeType};base64,${req.body.toString('base64')}` } },
        ] }], venice_parameters: { enable_web_search: 'off', enable_web_scraping: false } }),
        signal: AbortSignal.timeout(120_000),
      })
      if (!response.ok) { logUsage('venice',model,null); res.status(502).json({ error: 'Handwriting transcription failed' }); return }
      const data = await response.json() as { model?: string; choices?: Array<{ message?: { content?: string } }> }
      logUsage('venice', model, data)
      const raw = data.choices?.[0]?.message?.content?.trim()
      const content = raw ? stripWrapperFence(raw) : raw
      if (!content || data.model !== model) {
        res.status(502).json({ error: 'Handwriting transcription model or content unavailable' }); return
      }
      res.setHeader('Cache-Control', 'no-store')
      res.json({ content, modelId: data.model, promptId: prompt.id })
    } catch {
      res.status(502).json({ error: 'Handwriting transcription unavailable' })
    }
  })

const s3 = new S3Client({
  region: config.AWS_REGION,
  credentials: {
    accessKeyId: config.AWS_ACCESS_KEY_ID,
    secretAccessKey: config.AWS_SECRET_ACCESS_KEY,
  },
})

async function generate(systemPrompt: string, userContent: string): Promise<string> {
  const res = await chatCompletion(
    [{ role: 'system', content: systemPrompt }, { role: 'user', content: userContent }],
  )
  if (!res.ok) throw new Error(`AI error: ${res.status}`)
  const data = (await res.json()) as { choices: Array<{ message: { content: string } }> }
  return data.choices[0].message.content.trim()
}


async function fetchUserSummaryConfig(uid: string) {
  const snap = await db.collection('users').doc(uid).get()
  const data = snap.exists ? snap.data() : undefined
  return data?.summaryConfig as { wordLength?: number; systemPrompt?: string } | undefined
}

export async function summaryHandler(req: Request, res: Response): Promise<void> {
  const uid = (req as any).uid as string
  const { journalId, content: bodyContent, type: bodyType } = req.body as {
    journalId?: string; content?: string; type?: string
  }

  try {
    // Zero-knowledge: the client sends the entry's PLAINTEXT `content` directly; the
    // server never decrypts. 400 without it.
    if (typeof bodyContent !== 'string') {
      res.status(400).json({ error: 'Missing content' }); return
    }
    const content = bodyContent
    const type = bodyType ?? 'text'

    const userConfig = await fetchUserSummaryConfig(uid)
    const out = await generateSummaryText({ type, content, userConfig })
    res.json({ text: out.text, model: out.model, generatedAt: out.generatedAt })
  } catch (err: any) {
    console.error('[ai/summary]', err)
    res.status(err.status ?? 500).json({ error: err.message })
  }
}

aiRouter.post('/summary', firebaseAuth, creditsGate({ feature: 'summary' }), requireAiConsent, summaryHandler)

// Zero-knowledge (Model-1) full-entry AI: the client sends the entry's PLAINTEXT
// content and gets { summary, insights, prompts } back in ONE LLM call: the same
// three artifacts `ensureEntryAIIndexed` produces at index time on the legacy path.
// STATELESS: no getOrCreateDEK, no Firestore write. The client persists the fields
// itself (client-encrypted) via `updateAIFields`, so the Insights/Prompts tabs light
// up for migrated accounts the server can no longer index. Gated by AI_MODEL1.
export async function entryAiHandler(req: Request, res: Response): Promise<void> {
  const uid = (req as any).uid as string
  const { content, type } = req.body as { content?: string; type?: string }

  try {
    if (typeof content !== 'string' || content.trim().length === 0) {
      res.status(400).json({ error: 'Missing content' }); return
    }
    const userConfig = await fetchUserSummaryConfig(uid)
    const ai = await generateEntryAI({ type: type ?? 'text', content, userConfig })
    res.json({
      ...(ai.title ? { title: ai.title } : {}),
      summary: ai.summary,
      insights: ai.insights,
      prompts: ai.prompts,
      model: ai.model,
      generatedAt: ai.generatedAt,
    })
  } catch (err: any) {
    console.error('[ai/entry-ai]', err)
    res.status(err.status ?? 500).json({ error: err.message })
  }
}

aiRouter.post('/entry-ai', firebaseAuth, creditsGate({ feature: 'entry_ai' }), requireAiConsent, entryAiHandler)

// Zero-knowledge cognitive map, generated as a JOB. The client sends the entry's
// PLAINTEXT content and gets a ticket back immediately; it polls the job route below
// until the map is ready.
//
// WHY A JOB: the pipeline is two LLM calls plus an embedding call and measures 85 to
// 190 seconds. No client can hold a request open that long (iOS gives a JSON POST 60
// seconds, and nginx has its own read timeout), so a synchronous response could never
// arrive, however healthy the generation was.
//
// STATELESS AT REST, exactly like /entry-ai: no getOrCreateDEK, no Firestore read, no
// Firestore write, no vector write. The plaintext and the derived map live only in the
// job registry's memory. The client encrypts the map itself and persists it to
// journals/{id}.cognitiveMap, so the server never holds a readable copy of anything
// derived from the entry.
export async function entryMapHandler(req: Request, res: Response): Promise<void> {
  const uid = (req as any).uid as string
  const { content } = req.body as { content?: string }

  if (typeof content !== 'string' || content.trim().length === 0) {
    res.status(400).json({ error: 'Missing content' }); return
  }

  res.status(202).json({ jobId: startMapJob(uid, content), status: 'pending' })
}

// Poll a map job. A failed job is a 200 and not a 502 on purpose: the client has to be
// able to tell "the generation failed, stop polling" from "this poll did not land", and
// conflating them is how a retry loop becomes a hot loop. An unknown, expired, or other
// user's job is a 404, so a leaked id is indistinguishable from a wrong one.
export async function entryMapJobHandler(req: Request, res: Response): Promise<void> {
  const uid = (req as any).uid as string
  const job = getMapJob(uid, String(req.params.jobId))

  if (!job) {
    res.status(404).json({ error: 'Unknown job' }); return
  }
  if (job.status === 'pending') {
    res.json({ status: 'pending' }); return
  }
  if (job.status === 'failed') {
    res.json({ status: 'failed', error: job.error ?? 'Cognitive map generation failed' }); return
  }
  res.json({ status: 'done', ...job.result })
}

aiRouter.post('/entry-map', firebaseAuth, creditsGate({ feature: 'entry_map' }), requireAiConsent, entryMapHandler)
// Polling a job makes no provider call: subscription only, so a result paid for is still readable at zero.
aiRouter.get('/entry-map/:jobId', firebaseAuth, creditsGate({ feature: 'entry_map', check: 'subscription' }), requireAiConsent, entryMapJobHandler)

// Per-entry insights and follow-up prompts are no longer generated on demand:
// they are produced together with the summary in ONE LLM call at index time
// (services/summaryService.ts → ensureEntryAIIndexed) and stored on the entry.
// The Insights/Prompts tabs are read-only displays of those stored fields, so
// the former POST /v1/ai/insights and POST /v1/ai/prompts routes were removed.

// Generates five personalized prompts (one per life area in DAILY_PROMPT_AREAS)
// in a SINGLE LLM call. Called on-demand when the app opens; the client caches
// the result for the day (keyed to the user's local midnight). `text` mirrors
// the first prompt for backward-compatibility with older clients that expect a
// single string.
export async function dailyPromptHandler(req: Request, res: Response): Promise<void> {
  const uid = (req as any).uid as string

  try {
    let sourceEntryIds: string[]
    let context: string
    let name: string
    let profile: ProfileFields

    const body = req.body as {
      entries?: Array<{ id?: string; type?: string; title?: string; content?: string }>
      profile?: ProfileFields
      name?: string
      storyType?: unknown
      storySet?: unknown
    }

    // ── Model 1 (zero-knowledge) branch ──────────────────────────────────────
    // The client sends its recent entries as PLAINTEXT (already decrypted on
    // device) plus the decrypted profile/name. We build the exact same context
    // string as the legacy path but WITHOUT getOrCreateDEK/openField.
    // Gated by AI_MODEL1, off in production. Fallback removed at the 1d cutover.
    if (!Array.isArray(body.entries)) {
      res.status(400).json({ error: 'Missing client context (entries)' }); return
    }
    {
      const entries = body.entries
      sourceEntryIds = entries.map(e => e.id).filter((id): id is string => Boolean(id))
      context = entries
        .map(e => {
          const title = (e.title ?? '') || 'Untitled'
          const content = e.content ?? ''
          return `[${e.type ?? 'text'} · ${title}]\n${content.slice(0, 500)}`
        })
        .join('\n\n---\n\n')
      name = ((body.name as string) ?? '').split(' ')[0] ?? ''
      profile = body.profile ?? {}
    }

    if (body.storyType !== undefined && !isStoryType(body.storyType)) {
      res.status(400).json({ error: 'Invalid storyType' }); return
    }
    if (body.storySet !== undefined && body.storySet !== true) {
      res.status(400).json({ error: 'Invalid storySet' }); return
    }
    if (body.storySet === true) {
      const systemPrompt = PROMPTS.dailyStoryPrompts({ name, profile, journalContext: context })
      let raw = await generate(systemPrompt, 'Generate the eight Story questions now.')
      if (!raw.includes('"stories"')) {
        raw = await generate(systemPrompt, 'Generate the eight Story questions now.')
      }
      const stories = storyPromptSet(raw)
      res.json({ stories, sourceEntryIds })
      return
    }
    const type = isStoryType(body.storyType) ? body.storyType : undefined
    const systemPrompt = PROMPTS.dailyPrompts({
      name, profile, journalContext: context, areas: DAILY_PROMPT_AREAS, storyType: type,
    })
    let raw = await generate(systemPrompt, 'Generate the prompts now.')
    let prompts = parseDailyPrompts(raw)
    if (!prompts) {
      raw = await generate(systemPrompt, 'Generate the prompts now.')
      prompts = parseDailyPrompts(raw)
    }
    if (!prompts) prompts = fallbackDailyPrompts()

    res.json({ prompts, text: prompts[0].text, sourceEntryIds, ...(type ? { story: storyPrompt(type, raw) } : {}) })
  } catch (err: any) {
    console.error('[ai/daily-prompt]', err)
    res.status(500).json({ error: err.message })
  }
}

aiRouter.post('/daily-prompt', firebaseAuth, creditsGate({ feature: 'daily_prompt' }), requireAiConsent, dailyPromptHandler)


aiRouter.post('/daily-report', firebaseAuth, creditsGate({ feature: 'daily_report' }), requireAiConsent, dailyReportHandler)

// "What Argo knows" (user facts). Handler lives in ./userFacts.ts; stateless ZK.
aiRouter.post('/user-facts', firebaseAuth, creditsGate({ feature: 'user_facts' }), requireAiConsent, userFactsHandler)


/** Shared entry shape both `/daily-encouragements` and `/daily-mirror` accept. */
interface JournalContextEntry {
  id?: string
  type?: string
  title?: string
  content?: string
  createdAt?: string
}

/** `[type · title]\nsnippet` blocks joined by a divider, one per entry. */
function buildJournalContext(entries: JournalContextEntry[]): string {
  return entries
    .map(e => {
      const title = (e.title ?? '') || 'Untitled'
      const content = e.content ?? ''
      const date = typeof e.createdAt === 'string' ? e.createdAt.slice(0, 10) : ''
      return `[${e.type ?? 'text'} · ${title}${date ? ` · ${date}` : ''}]\n${content.slice(0, 800)}`
    })
    .join('\n\n---\n\n')
}

/**
 * Generates the morning batch of encouragement messages in ONE LLM call.
 *
 * Zero-knowledge: the client sends its last seven days of entries as PLAINTEXT
 * (already decrypted on device) plus the decrypted profile and name. The server
 * never decrypts, never persists, and holds no key. The client owns storage and
 * schedules the local notifications itself.
 */
export async function dailyEncouragementsHandler(req: Request, res: Response): Promise<void> {
  try {
    const body = (req.body ?? {}) as {
      entries?: Array<{ id?: string; type?: string; title?: string; content?: string }>
      profile?: ProfileFields
      name?: string
    }

    if (!Array.isArray(body.entries)) {
      res.status(400).json({ error: 'Missing client context (entries)' }); return
    }

    const entries = body.entries
    const sourceEntryIds = entries.map(e => e.id).filter((id): id is string => Boolean(id))

    // Nothing to ground the messages in: return empty rather than ask the model
    // to invent a week the user did not write.
    if (entries.length === 0) {
      res.json({ messages: [], sourceEntryIds: [] }); return
    }

    const journalContext = buildJournalContext(entries)

    const systemPrompt = PROMPTS.dailyEncouragements({
      name: ((body.name as string) ?? '').split(' ')[0] ?? '',
      profile: body.profile ?? {},
      journalContext,
      count: ENCOURAGEMENT_COUNT,
      titleMax: ENCOURAGEMENT_TITLE_MAX,
      bodyMax: ENCOURAGEMENT_BODY_MAX,
    })

    const trigger = 'Generate the messages now as strict JSON.'
    let messages = parseEncouragements(await generate(systemPrompt, trigger))
    if (!messages) messages = parseEncouragements(await generate(systemPrompt, trigger))
    if (!messages) messages = fallbackEncouragements()

    res.json({ messages, sourceEntryIds })
  } catch (err: any) {
    console.error('[ai/daily-encouragements]', err)
    res.status(500).json({ error: err.message })
  }
}

aiRouter.post('/daily-encouragements', firebaseAuth, creditsGate({ feature: 'daily_encouragements' }), requireAiConsent, dailyEncouragementsHandler)

/**
 * Generates today's three Mirror Echoes: one sentence each for the morning,
 * afternoon, and evening notification slots. ADDITIVE alongside
 * `/daily-encouragements` (ADR-0150) rather than a change to it: the already
 * shipped App Store build keeps calling the old route with the old shape
 * unmodified, and only an updated client calls this one, so this ships with
 * no risk of breaking an installed build that has not updated yet.
 *
 * Zero-knowledge: same contract as `/daily-encouragements` (plaintext
 * entries/profile/name in, nothing persisted server-side). Internally this
 * makes ONE model call for all three slots at once (up to two on a single
 * retry), same as `/daily-encouragements`; it is still at most ONE
 * client-triggered generation per user per day, since the client only calls
 * it once `hasBatch` is false.
 */
export async function dailyMirrorHandler(req: Request, res: Response): Promise<void> {
  try {
    const body = (req.body ?? {}) as {
      entries?: JournalContextEntry[]
      profile?: ProfileFields
      name?: string
      carousel?: boolean
      previousMirrors?: string[]
      localDate?: string
    }

    if (!Array.isArray(body.entries)) {
      res.status(400).json({ error: 'Missing client context (entries)' }); return
    }

    const entries = body.entries
    const sourceEntryIds = entries.map(e => e.id).filter((id): id is string => Boolean(id))

    // Nothing to ground the echoes in: return null for every slot rather than
    // ask the model to invent a week the user did not write.
    if (entries.length === 0) {
      res.json({ morning: null, afternoon: null, evening: null, sourceEntryIds: [], prompt: null }); return
    }

    const journalContext = buildJournalContext(entries)
    const previousMirrors = Array.isArray(body.previousMirrors)
      ? body.previousMirrors.filter((value): value is string => typeof value === 'string').slice(0, 12).map(value => value.slice(0, 160))
      : []
    const localDate = typeof body.localDate === 'string' && /^\d{4}-\d{2}-\d{2}$/.test(body.localDate)
      ? body.localDate : undefined
    const systemPrompt = PROMPTS.mirrorEchoes({ journalContext, previousMirrors, localDate, carousel: body.carousel === true })
    let attempts = 1
    const trigger = body.carousel === true
      ? 'Return the three echoes, private story, themes and four anonymous shareCaptions as strict JSON.'
      : MIRROR_TRIGGER
    let raw = await generate(systemPrompt, trigger)
    let echoes = parseMirrorEchoes(raw, previousMirrors)
    if (!echoes) {
      attempts = 2
      raw = await generate(systemPrompt, trigger)
      echoes = parseMirrorEchoes(raw, previousMirrors)
    }
    if (!echoes) echoes = emptyMirrorEchoes()

    const arc = body.carousel === true && Object.values(echoes).some(Boolean) ? mirrorStory(raw, [journalContext, ...Object.values(echoes), ...previousMirrors].join('\n')) : undefined
    const carousel = arc && {
      theme: arc.theme, story: arc.story, cardThemes: arc.cardThemes, shareCaptions: arc.shareCaptions,
      photo: await searchPhoto(arc.query).catch(() => null),
    }
    // The exact strings sent to the model, so the client can show what it saw.
    // Built from plaintext the client sent; nothing is persisted here.
    res.json({
      ...echoes,
      ...(carousel && { carousel }),
      sourceEntryIds,
      prompt: {
        system: systemPrompt,
        user: trigger,
        model: activeChatModel(),
        attempts,
        fallbackSlots: [],
      },
    })
  } catch {
    res.status(500).json({ error: 'Could not generate Daily Mirror' })
  }
}

aiRouter.post('/daily-mirror', firebaseAuth, creditsGate({ feature: 'daily_mirror' }), requireAiConsent, dailyMirrorHandler)
