import { describe, it, expect } from 'vitest'
import { S3Client } from '@aws-sdk/client-s3'
import {
  MAX_OBJECTS_PER_REQUEST,
  URL_EXPIRY_SECONDS,
  VaultObjectError,
  classifyVaultKey,
  createVaultObjectUrls,
  planVaultObject,
  planVaultObjects,
  signedHeadersOf,
  vaultRootForUid,
} from './objectUrls'

// Static fake credentials. Presigning is local arithmetic; nothing is sent.
const client = new S3Client({
  region: 'us-east-1',
  credentials: { accessKeyId: 'AKIDEXAMPLE', secretAccessKey: 'not-a-real-secret' },
})
const bucket = 'test-bucket'
const NOW = 1765800000000

const HEX32 = '0123456789abcdef0123456789abcdef'
const SEGMENT = `vault/segments/ab/${HEX32}`
const OBJECT = `vault/objects/cd/${HEX32}`
const MANIFEST = 'vault/manifests/000000000042-7b1d6c1e-0000-4000-8000-000000000000'
const CHECKPOINT = `vault/checkpoints/000000000040-${HEX32}`
const LEGACY_MEDIA = 'journals/J1/video-3f2a1b6c-0000-4000-8000-000000000000.mp4'
const LEGACY_VOICE = 'voice/call_123.wav'

function codeOf(fn: () => unknown): string {
  try {
    fn()
  } catch (err) {
    if (err instanceof VaultObjectError) return err.code
    throw err
  }
  return 'accepted'
}

describe('classifyVaultKey', () => {
  it.each([
    ['vault/vault.json', 'header'],
    ['vault/current', 'pointer'],
    [MANIFEST, 'manifest'],
    [SEGMENT, 'segment'],
    [CHECKPOINT, 'checkpoint'],
    [OBJECT, 'object'],
    [LEGACY_MEDIA, 'legacyJournalMedia'],
    [LEGACY_VOICE, 'legacyVoice'],
  ])('accepts %s as %s', (key, kind) => {
    expect(classifyVaultKey(key)).toBe(kind)
  })

  it.each([
    ['empty key', ''],
    ['absolute key', '/vault/current'],
    ['parent segment', 'vault/../vault/current'],
    ['parent escape to another account', '../u2/vault/current'],
    ['parent segment at the end', 'vault/segments/ab/..'],
    ['dot segment', 'vault/./current'],
    ['empty segment', 'vault//current'],
    ['trailing slash', 'vault/current/'],
    ['full bucket key', 'users/u1/vault/current'],
    ['another account by full key', 'users/u2/vault/current'],
    ['encoded slash', 'vault%2Fcurrent'],
    ['encoded parent', 'vault/%2e%2e/current'],
    ['backslash', 'vault\\current'],
    ['null byte', 'vault/current\u0000'],
    ['newline', 'vault/current\n'],
    ['query string', 'vault/current?versionId=1'],
    ['unknown vault file', 'vault/other'],
    ['unknown top folder', 'exports/all.zip'],
    ['staging recordings', 'voice-staging/call_123.wav'],
    ['bare prefix', 'vault'],
    ['pointer look-alike', 'vault/current.json'],
    ['segment with a short name', 'vault/segments/ab/0123'],
    ['segment with upper case hex', `vault/segments/AB/${HEX32.toUpperCase()}`],
    ['segment without a shard folder', `vault/segments/${HEX32}`],
    ['segment with an extra folder', `vault/segments/ab/cd/${HEX32}`],
    ['manifest with a short revision', 'vault/manifests/42-7b1d6c1e-0000'],
    ['manifest without an operation id', 'vault/manifests/000000000042-'],
    ['checkpoint with a bad suffix', 'vault/checkpoints/000000000040-xyz'],
    ['object with a path under it', `${OBJECT}/x`],
    ['legacy media nested deeper', 'journals/J1/a/b.mp4'],
    ['legacy media hidden file', 'journals/J1/.hidden'],
    ['legacy media without a file', 'journals/J1'],
    ['legacy voice nested', 'voice/a/b.wav'],
    ['over-long key', `journals/J1/${'a'.repeat(600)}`],
  ])('rejects %s', (_label, key) => {
    expect(classifyVaultKey(key)).toBeNull()
  })

  it.each([[undefined], [null], [42], [{}], [['vault/current']]])('rejects the non-string %j', value => {
    expect(classifyVaultKey(value)).toBeNull()
  })
})

describe('owner prefix', () => {
  it('is built from the uid', () => {
    expect(vaultRootForUid('u1')).toBe('users/u1/')
  })

  it.each([[''], ['a/b'], ['..'], ['u1/..'], ['a..b'], [undefined], [7]])('refuses the uid %j', uid => {
    expect(codeOf(() => vaultRootForUid(uid))).toBe('invalid_owner')
  })

  it('prepends the caller prefix to every accepted key', () => {
    const planned = planVaultObjects('u1', [
      { key: 'vault/current', op: 'get' },
      { key: SEGMENT, op: 'put' },
      { key: LEGACY_MEDIA, op: 'get' },
    ])
    expect(planned.map(p => p.storageKey)).toEqual([
      'users/u1/vault/current',
      `users/u1/${SEGMENT}`,
      `users/u1/${LEGACY_MEDIA}`,
    ])
  })

  it.each([
    ['users/u2/vault/current'],
    ['../u2/vault/current'],
    ['../../users/u2/vault/current'],
    ['vault/../../u2/vault/current'],
    ['/users/u2/vault/current'],
    ['journals/../../u2/journals/J1/a.mp4'],
  ])('refuses the cross-account key %s for every operation', key => {
    for (const op of ['get', 'head', 'put', 'delete']) {
      expect(codeOf(() => planVaultObject('u1', { key, op, ifNoneMatch: op === 'put' ? '*' : undefined }))).toBe(
        'invalid_key',
      )
    }
  })

  it('ignores owner fields in the request', async () => {
    const [signed] = await createVaultObjectUrls(
      'u1',
      [{ key: 'vault/current', op: 'get', uid: 'u2', owner: 'u2', root: 'users/u2/', storageKey: 'users/u2/vault/current' }],
      { client, bucket, nowMs: NOW },
    )
    expect(new URL(signed.url).pathname).toBe('/users/u1/vault/current')
  })
})

describe('operation rules', () => {
  it.each([['copy'], ['PUT'], [''], [undefined], ['toString'], ['constructor']])('refuses the op %j', op => {
    expect(codeOf(() => planVaultObject('u1', { key: 'vault/current', op }))).toBe('invalid_op')
  })

  it.each([[null], ['vault/current'], [[]], [3]])('refuses the entry %j', entry => {
    expect(codeOf(() => planVaultObject('u1', entry))).toBe('invalid_request')
  })

  it('refuses an unconditional pointer put', () => {
    expect(codeOf(() => planVaultObject('u1', { key: 'vault/current', op: 'put' }))).toBe('condition_required')
  })

  it('accepts a pointer put with an entity tag', () => {
    const planned = planVaultObject('u1', { key: 'vault/current', op: 'put', ifMatch: '"9b2c"' })
    expect(planned).toMatchObject({ ifMatch: '"9b2c"', method: 'PUT', kind: 'pointer' })
    expect(planned.ifNoneMatch).toBeUndefined()
  })

  it('accepts the first pointer put with ifNoneMatch "*"', () => {
    const planned = planVaultObject('u1', { key: 'vault/current', op: 'put', ifNoneMatch: '*' })
    expect(planned.ifNoneMatch).toBe('*')
    expect(planned.ifMatch).toBeUndefined()
  })

  it.each([
    ['both conditions', { ifMatch: '"a"', ifNoneMatch: '*' }],
    ['wildcard ifMatch', { ifMatch: '*' }],
    ['unquoted entity tag', { ifMatch: '9b2c' }],
    ['weak entity tag', { ifMatch: 'W/"9b2c"' }],
    ['entity tag list', { ifMatch: '"a", "b"' }],
    ['header injection', { ifMatch: '"a"\r\nx-amz-acl: public-read' }],
    ['empty entity tag', { ifMatch: '""' }],
    ['non-string entity tag', { ifMatch: 5 }],
    ['ifNoneMatch with an entity tag', { ifNoneMatch: '"9b2c"' }],
    ['empty ifNoneMatch', { ifNoneMatch: '' }],
  ])('refuses a pointer put with %s', (_label, condition) => {
    expect(codeOf(() => planVaultObject('u1', { key: 'vault/current', op: 'put', ...condition }))).toBe(
      'invalid_condition',
    )
  })

  it('applies the pointer rules to the header', () => {
    expect(codeOf(() => planVaultObject('u1', { key: 'vault/vault.json', op: 'put' }))).toBe('condition_required')
    expect(planVaultObject('u1', { key: 'vault/vault.json', op: 'put', ifMatch: '"e1"' }).ifMatch).toBe('"e1"')
  })

  it.each([[MANIFEST], [SEGMENT], [CHECKPOINT], [OBJECT]])('puts the immutable %s with If-None-Match "*"', key => {
    expect(planVaultObject('u1', { key, op: 'put' }).ifNoneMatch).toBe('*')
    expect(planVaultObject('u1', { key, op: 'put', ifNoneMatch: '*' }).ifNoneMatch).toBe('*')
    expect(codeOf(() => planVaultObject('u1', { key, op: 'put', ifMatch: '"e1"' }))).toBe('invalid_condition')
    expect(codeOf(() => planVaultObject('u1', { key, op: 'put', ifNoneMatch: '"e1"' }))).toBe('invalid_condition')
  })

  it.each([[LEGACY_MEDIA], [LEGACY_VOICE]])('refuses a put of the legacy key %s', key => {
    expect(codeOf(() => planVaultObject('u1', { key, op: 'put', ifNoneMatch: '*' }))).toBe('put_refused')
  })

  it.each([['vault/vault.json'], ['vault/current'], [MANIFEST], [SEGMENT]])('refuses a delete of %s', key => {
    expect(codeOf(() => planVaultObject('u1', { key, op: 'delete' }))).toBe('delete_refused')
  })

  it.each([[CHECKPOINT], [OBJECT], [LEGACY_MEDIA], [LEGACY_VOICE]])('allows a delete of %s', key => {
    expect(planVaultObject('u1', { key, op: 'delete' }).method).toBe('DELETE')
  })

  it.each([['get'], ['head'], ['delete']])('refuses conditions and a content type on %s', op => {
    expect(codeOf(() => planVaultObject('u1', { key: OBJECT, op, ifMatch: '"a"' }))).toBe('invalid_condition')
    expect(codeOf(() => planVaultObject('u1', { key: OBJECT, op, ifNoneMatch: '*' }))).toBe('invalid_condition')
    expect(codeOf(() => planVaultObject('u1', { key: OBJECT, op, contentType: 'text/plain' }))).toBe(
      'invalid_condition',
    )
  })

  it.each([['text/plain; charset=utf-8'], ['json'], ['a/b\r\nx: y'], [''], [5]])(
    'refuses the content type %j',
    contentType => {
      expect(codeOf(() => planVaultObject('u1', { key: OBJECT, op: 'put', contentType }))).toBe('invalid_content_type')
    },
  )

  it('defaults the content type of a put', () => {
    expect(planVaultObject('u1', { key: OBJECT, op: 'put' }).contentType).toBe('application/octet-stream')
  })
})

describe('batch bounds', () => {
  it.each([[undefined], [[]], ['x'], [{}]])('refuses the objects value %j', objects => {
    expect(codeOf(() => planVaultObjects('u1', objects))).toBe('invalid_request')
  })

  it('accepts the maximum batch and refuses one more', () => {
    const one = { key: 'vault/current', op: 'get' }
    expect(planVaultObjects('u1', Array(MAX_OBJECTS_PER_REQUEST).fill(one))).toHaveLength(MAX_OBJECTS_PER_REQUEST)
    expect(codeOf(() => planVaultObjects('u1', Array(MAX_OBJECTS_PER_REQUEST + 1).fill(one)))).toBe('too_many_objects')
  })

  it('reports the position of the first bad entry and signs nothing', async () => {
    const batch = [
      { key: 'vault/current', op: 'get' },
      { key: 'users/u2/vault/current', op: 'get' },
    ]
    await expect(createVaultObjectUrls('u1', batch, { client, bucket, nowMs: NOW })).rejects.toMatchObject({
      code: 'invalid_key',
      index: 1,
    })
  })
})

describe('signed URLs', () => {
  async function sign(request: Record<string, unknown>) {
    const [signed] = await createVaultObjectUrls('u1', [request], { client, bucket, nowMs: NOW })
    return { signed, url: new URL(signed.url), query: [...new URL(signed.url).searchParams.keys()].map(k => k.toLowerCase()) }
  }

  it('binds If-Match of a pointer put into the signature and keeps it out of the query', async () => {
    const { signed, url, query } = await sign({
      key: 'vault/current',
      op: 'put',
      contentType: 'application/json',
      ifMatch: '"9b2c"',
    })
    expect(signed.method).toBe('PUT')
    expect(signed.headers).toEqual({ 'Content-Type': 'application/json', 'If-Match': '"9b2c"' })
    expect(signedHeadersOf(signed.url)).toEqual(['content-type', 'host', 'if-match'])
    expect(query).not.toContain('if-match')
    expect(query).not.toContain('content-type')
    expect(url.pathname).toBe('/users/u1/vault/current')
    expect(url.hostname.startsWith('test-bucket.')).toBe(true)
  })

  it('binds If-None-Match of the first pointer put into the signature', async () => {
    const { signed, query } = await sign({ key: 'vault/current', op: 'put', ifNoneMatch: '*' })
    expect(signed.headers).toEqual({ 'Content-Type': 'application/octet-stream', 'If-None-Match': '*' })
    expect(signedHeadersOf(signed.url)).toEqual(['content-type', 'host', 'if-none-match'])
    expect(query).not.toContain('if-none-match')
  })

  it.each([[MANIFEST], [SEGMENT], [CHECKPOINT], [OBJECT]])('binds If-None-Match for the immutable %s', async key => {
    const { signed, query } = await sign({ key, op: 'put' })
    expect(signed.headers['If-None-Match']).toBe('*')
    expect(signedHeadersOf(signed.url)).toContain('if-none-match')
    expect(query).not.toContain('if-none-match')
  })

  it('signs a different URL for a different entity tag', async () => {
    const a = await sign({ key: 'vault/current', op: 'put', ifMatch: '"aaaa"' })
    const b = await sign({ key: 'vault/current', op: 'put', ifMatch: '"bbbb"' })
    expect(a.url.searchParams.get('X-Amz-Signature')).not.toBe(b.url.searchParams.get('X-Amz-Signature'))
    expect(a.signed.url).not.toContain('aaaa')
  })

  it('leaves no presign-time checksum on a put', async () => {
    const { query } = await sign({ key: SEGMENT, op: 'put' })
    expect(query.filter(name => name.startsWith('x-amz-checksum') || name === 'x-amz-sdk-checksum-algorithm')).toEqual([])
  })

  it.each([
    ['get', 'GET'],
    ['head', 'HEAD'],
    ['delete', 'DELETE'],
  ])('signs %s with no required headers', async (op, method) => {
    const { signed } = await sign({ key: OBJECT, op })
    expect(signed.method).toBe(method)
    expect(signed.headers).toEqual({})
    expect(signedHeadersOf(signed.url)).toEqual(['host'])
  })

  it('uses the fixed expiry', async () => {
    const { signed, url } = await sign({ key: 'vault/current', op: 'get', expiresIn: 604800 })
    expect(url.searchParams.get('X-Amz-Expires')).toBe(String(URL_EXPIRY_SECONDS))
    expect(signed.expiresAtMs).toBe(NOW + URL_EXPIRY_SECONDS * 1000)
    expect(URL_EXPIRY_SECONDS).toBeLessThanOrEqual(3600)
  })

  it('returns one result per request, in order', async () => {
    const signed = await createVaultObjectUrls(
      'u1',
      [
        { key: SEGMENT, op: 'put', ifNoneMatch: '*' },
        { key: 'vault/current', op: 'put', contentType: 'application/json', ifMatch: '"9b2c"' },
        { key: 'vault/current', op: 'get' },
      ],
      { client, bucket, nowMs: NOW },
    )
    expect(signed.map(s => [s.key, s.op])).toEqual([
      [SEGMENT, 'put'],
      ['vault/current', 'put'],
      ['vault/current', 'get'],
    ])
  })
})

it('signs each version for the same owner file and refuses direct mutation', () => {
  const path = 'vault/items/' + 'a'.repeat(64)
  for (const version of [1, 2]) {
    const key = path + '/' + version + '/' + 'b'.repeat(64)
    expect(planVaultObject('u', { key, op: 'get' }).storageKey).toBe(vaultRootForUid('u') + path)
    for (const op of ['put', 'delete']) expect(() => planVaultObject('u', { key, op })).toThrow()
  }
})
