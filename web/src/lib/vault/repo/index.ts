// Vault-backed repositories. Each module mirrors one Firestore module of
// `lib/firestore/` with the session as the first argument; `lib/data/` picks
// the backend per account and exposes the unchanged signatures.

export { VaultSession, type VaultSessionParts, type SessionStore } from './session'
export { VaultReader, type ViewRecord, type Overlay, type TimelinePage } from './reader'
export { BoundedCache, roughSize } from './sessionCache'
export * as vaultJournals from './journals'
export * as vaultChats from './chats'
export * as vaultConversation from './conversation'
export * as vaultProfile from './profile'
export * as vaultReports from './reports'
export * as vaultMemories from './memories'
export * as vaultMedia from './media'
export * from './recordCodec'
