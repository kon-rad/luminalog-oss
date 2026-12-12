import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFile, access } from 'node:fs/promises'
import prompts from '../server/dist/services/prompts.js'

const localFile = new URL('../ios/LuminaLog/Core/LocalAI/LocalConversationService.swift', import.meta.url)
// The release branch ships no on-device models; the beta branch keeps this check.
const hasLocalModels = await access(localFile).then(() => true, () => false)

test('hosted and on-device models receive the same system instruction and opening request', { skip: !hasLocalModels && 'no on-device models on this branch' }, async () => {
  const local = await readFile(localFile, 'utf8')
  const expected = {
    systemInstruction: prompts.CONVERSATION_INSTRUCTION,
    openingInstruction: prompts.PROMPTS.openConversation,
  }
  for (const [name, value] of Object.entries(expected)) {
    const declaration = local.match(new RegExp(`static let ${name} = "([^"]+)"`))
    assert.ok(declaration, `Missing Swift declaration for ${name}`)
    assert.equal(declaration[1], value, `${name} must match the hosted prompt`)
  }
})
