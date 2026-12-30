// Public surface of the Argo vault format v1 reference codec. Everything here
// runs on WebCrypto alone, in browsers and in Node 20+. Node-only parts (the
// directory store, export and the reader CLI) are in `@argo/vault/node`.

export * from './errors.ts'
export { systemRandom, randomUuid, type RandomSource } from './random.ts'
export { toBase64, fromBase64, toHex, fromHex, sha256Hex, utf8, fromUtf8 } from './bytes.ts'
export {
  importDek,
  sealField,
  openField,
  seal,
  open,
  isFieldEnvelope,
  isSealedField,
  type FieldEnvelope,
  type SealedField,
} from './envelope.ts'
export { wrapKey, unwrapKey, isWrappedKeyEnvelope, type WrappedKeyEnvelope } from './wrappedKey.ts'
export {
  normalizeRecoveryCode,
  deriveRecoveryKek,
  deriveRecoveryKekBytes,
  RECOVERY_KDF,
  RECOVERY_SALT,
  RECOVERY_INFO,
  RECOVERY_CODE_ALPHABET,
} from './recovery.ts'
export { encryptLLM1, decryptLLM1, LLM1_MAGIC, LLM1_DEFAULT_CHUNK_SIZE } from './media.ts'
export * from './format.ts'
export * from './records.ts'
export * from './resolve.ts'
export { MemoryObjectStore, contentEtag, type ObjectStore, type StoredObject, type PutCondition } from './store.ts'
export {
  createVault,
  readHeader,
  readVault,
  commit,
  loadManifestState,
  unlockWithRecoveryCode,
  wrapDekForRecoveryCode,
  CHECKPOINT_EVERY_REVISIONS,
  CHECKPOINT_SEGMENT_BYTES,
  type VaultSnapshot,
  type LastSeen,
  type ReadOptions,
  type CreateVaultInput,
  type CommitInput,
  type CommitResult,
  type CommitConflict,
} from './vault.ts'
export { verifyVault, type VerifyReport, type VerifyOptions } from './verify.ts'
export {
  listEntries,
  listConversations,
  conversationMessages,
  openEntry,
  openMessage,
  openGeneric,
  openFields,
  mediaRefs,
  allMediaRefs,
  type PlainEntry,
  type PlainMessage,
  type MediaRef,
} from './plaintext.ts'
export * from './markdown.ts'
export { projectMarkdown } from './markdownProjection.ts'

export * from './portable.ts'
export * from './documentFile.ts'
export * from './readable.ts'
