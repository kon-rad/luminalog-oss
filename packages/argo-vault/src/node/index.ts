// Node-only parts: a directory-backed store, plaintext export and the reader CLI.

export { DirectoryObjectStore } from './directoryStore.ts'
export { exportVault, type ExportResult } from './exportVault.ts'
export { runCli, type CliIo } from './cli.ts'
