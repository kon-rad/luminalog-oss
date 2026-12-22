// TEMPORARY (vault migration runner). Delete with the rest of this folder.
//
// The one place the API imports the vault packages from. `vendor/` holds two
// symbolic links into `packages/` at the repository root, so `tsc` compiles the
// packages into `dist/` next to this file and the build needs nothing outside
// `dist/` at run time. `preserveSymlinks` in tsconfig.json is what keeps those
// files inside `rootDir`.

export {
  HEADER_KEY,
  isFieldEnvelope,
  openField,
  POINTER_KEY,
  PreconditionFailedError,
  importDek,
  parseHeader,
  verifyKeyCheck,
  type ObjectStore,
  type PutCondition,
  type StoredObject,
} from './vendor/argo-vault/src/index.ts'

export {
  DOCUMENT_ID,
  COPY_ORDER,
  MigrationApiError,
  MigrationNotAllowed,
  MigrationRunFinished,
  MissingIndexError,
  Unmappable,
  collectionFor,
  createMigrator,
  mapChat,
  mapJournal,
  mapMessage,
  mapUser,
  newMapStats,
  type CheckpointStore,
  type FirestoreReader,
  type MapContext,
  type MigrationApi,
  type MigrationCheckpoint,
  type MigrationObjectStore,
  type MigrationReport,
  type MigrationRequest,
  type MigrationStatus,
  type ProgressEvent,
  type RevisionCommit,
  type RevisionResult,
  type SourceCollection,
  type SourceDoc,
  type SourceFilter,
  type SourcePageQuery,
} from './vendor/argo-vault-migrate/src/index.ts'
