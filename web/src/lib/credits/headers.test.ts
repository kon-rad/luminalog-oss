import { describe, expect, it } from 'vitest'
import { creditsHeaders, forwardCreditsHeaders, isAIPath, isOperationId, newOperationId, resolveTags } from './headers'

const ID = '3f2b8c1e-5d4a-4b6f-9a7c-0e1d2c3b4a59'

describe('allowance headers', () => {
  it('recognises the routes that can reach a hosted model', () => {
    for (const path of ['/api/ai/chat', '/api/ai/summary', '/api/rag/index', '/api/rag/search/semantic', '/v1/ai/entry-map']) {
      expect(isAIPath(path)).toBe(true)
    }
    for (const path of ['/api/keys/wrapped', '/api/media/upload-urls', '/api/vectors', '/api/credits', '/api/credits/usage?limit=50']) {
      expect(isAIPath(path)).toBe(false)
    }
  })

  it('generates UUID operation ids', () => {
    expect(isOperationId(newOperationId())).toBe(true)
    expect(newOperationId()).not.toBe(newOperationId())
    expect(isOperationId('opening')).toBe(false)
    expect(isOperationId(undefined)).toBe(false)
  })

  it('resolves tags once: keeps a valid id, replaces an invalid one, and tags nothing off the AI routes', () => {
    expect(resolveTags('/api/ai/chat', { operationId: ID })).toEqual({ origin: undefined, operationId: ID })
    expect(resolveTags('/api/ai/chat', { origin: 'background', operationId: 'nope' }).operationId).not.toBe('nope')
    expect(isOperationId(resolveTags('/api/ai/chat').operationId)).toBe(true)
    expect(resolveTags('/api/keys/wrapped', { origin: 'background', operationId: ID })).toEqual({})
  })

  it('builds the header set from the contract names', () => {
    expect(creditsHeaders('/api/keys/wrapped')).toEqual({ 'X-Argo-Capabilities': 'credits' })
    expect(creditsHeaders('/api/ai/chat', { operationId: ID })).toEqual({
      'X-Argo-Capabilities': 'credits',
      'X-Argo-Operation-Id': ID,
    })
    expect(creditsHeaders('/api/rag/index', { origin: 'background', operationId: ID })).toEqual({
      'X-Argo-Capabilities': 'credits',
      'X-Argo-AI-Origin': 'background',
      'X-Argo-Operation-Id': ID,
    })
    // `user` is the default and is expressed by leaving the header out.
    expect(creditsHeaders('/api/ai/chat', { origin: 'user', operationId: ID })).not.toHaveProperty('X-Argo-AI-Origin')
  })

  it('forwards only well-formed values through a proxy', () => {
    expect(forwardCreditsHeaders(new Headers({
      'x-argo-capabilities': 'credits',
      'x-argo-ai-origin': 'background',
      'x-argo-operation-id': ID,
      'x-unrelated': 'no',
    }))).toEqual({ 'X-Argo-Capabilities': 'credits', 'X-Argo-AI-Origin': 'background', 'X-Argo-Operation-Id': ID })

    expect(forwardCreditsHeaders(new Headers({
      'x-argo-capabilities': 'credits; drop table',
      'x-argo-ai-origin': 'user',
      'x-argo-operation-id': 'not-a-uuid',
    }))).toEqual({})
    expect(forwardCreditsHeaders(new Headers())).toEqual({})
  })
})
