import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import prompts from '../server/dist/services/prompts.js'

test('hosted and on-device models receive the same system instruction and opening request', async () => {
  const local = await readFile(new URL('../ios/LuminaLog/Core/LocalAI/LocalConversationService.swift', import.meta.url), 'utf8')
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
