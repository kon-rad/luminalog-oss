// The one module app code imports the vault codec from.
//
// The codec itself is the reference implementation in `packages/argo-vault`
// (`@argo/vault`): header, pointer, manifest, segment, checkpoint and record
// encode and decode, `readVault`, `commit`, the typed errors and the
// `ObjectStore` interface. Nothing is reimplemented here, so the web app and
// the standalone reader cannot drift apart. The Node-only parts of the package
// (directory store, export, CLI) are not re-exported.

export * from '@argo/vault'
export { VaultLockedError, sessionVaultKey, unlockVaultWithSessionKey, openSessionVault } from './sessionKey'
