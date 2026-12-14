// Vault synchronization: the catalog client, the durable pending operation
// store and the engine that commits staged changes to the vault and the
// catalog. Nothing here imports Firebase; `repo/session.ts` binds these parts
// to the signed-in user.

export * from './catalogClient'
export * from './mutations'
export * from './pendingStore'
export * from './delta'
export * from './engine'
