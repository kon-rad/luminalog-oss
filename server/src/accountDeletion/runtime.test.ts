import { describe, expect, it } from 'vitest'
import { assertAccountOperationsDrained, createProductionDeletionRuntime } from './runtime'

function database(marker: boolean, leases: boolean): any {
  return { collection: (name: string) => ({ doc: (_uid: string) => name === 'accountDeletionMarkers'
    ? { get: async () => ({ exists: marker }) }
    : { collection: () => ({ limit: () => ({ get: async () => ({ empty: !leases }) }) }) } }) }
}
describe('production deletion runtime', () => {
  it('refuses work without marker or with any outstanding lease', async () => {
    await expect(assertAccountOperationsDrained(database(false, false), 'alice')).rejects.toThrow('marker missing')
    await expect(assertAccountOperationsDrained(database(true, true), 'alice')).rejects.toThrow('remain active')
    await expect(assertAccountOperationsDrained(database(true, false), 'alice')).resolves.toBeUndefined()
  })
  it('starts the scheduler only when its required settings exist', () => {
    const runtime = createProductionDeletionRuntime({ db: database(true, false), auth: {} as any, s3: {} as any,
      bucket: 'fixture', personaSuffix: '_dev', revenueCatProjectID: 'fixture', revenueCatSecret: 'fixture', vectorCollections: async () => [] })
    expect(runtime.isReady()).toBe(true)
    const unconfigured = createProductionDeletionRuntime({ db: database(true, false), auth: {} as any, s3: {} as any,
      bucket: 'fixture', personaSuffix: '_dev', revenueCatProjectID: '', revenueCatSecret: '', vectorCollections: async () => [] })
    expect(unconfigured.isReady()).toBe(false)
  })
})
