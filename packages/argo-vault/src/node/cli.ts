// argo-vault-read: verify, list and export a local copy of a vault with only a
// recovery code. No network, no account, no Argo service.

import { readFile } from 'node:fs/promises'
import { open } from '../envelope.ts'
import { listConversations, listEntries } from '../plaintext.ts'
import { liveRecords, tombstones } from '../resolve.ts'
import { readHeader, readVault, unlockWithRecoveryCode } from '../vault.ts'
import { verifyVault } from '../verify.ts'
import { DirectoryObjectStore } from './directoryStore.ts'
import { exportVault } from './exportVault.ts'

export interface CliIo {
  out: (line: string) => void
  err: (line: string) => void
  env: Record<string, string | undefined>
}

const USAGE = `argo-vault-read: read a copy of an Argo Journal vault offline

Usage:
  argo-vault-read verify <vault-dir> [options]
  argo-vault-read list   <vault-dir> [options]
  argo-vault-read export <vault-dir> <out-dir> [options]

<vault-dir> is the vault root: the directory that contains "vault/vault.json".

Recovery code, one of:
  --code-file <path>              file holding the recovery code (preferred)
  ARGO_VAULT_RECOVERY_CODE        environment variable
  --code <code>                   on the command line (visible to other processes)

Options:
  --last-seen <revision>          fail if the vault is older than this revision (rollback check)
  --skip-media                    verify: do not read media objects
`

interface Parsed {
  command: string
  positional: string[]
  flags: Map<string, string | true>
}

function parseArgs(argv: string[]): Parsed {
  const positional: string[] = []
  const flags = new Map<string, string | true>()
  const valued = new Set(['--code', '--code-file', '--last-seen'])
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i]!
    if (arg.startsWith('--')) {
      if (valued.has(arg)) {
        const value = argv[++i]
        if (value === undefined) throw new Error(`${arg} needs a value`)
        flags.set(arg, value)
      } else flags.set(arg, true)
    } else positional.push(arg)
  }
  return { command: positional.shift() ?? '', positional, flags }
}

async function recoveryCode(parsed: Parsed, io: CliIo): Promise<string> {
  const file = parsed.flags.get('--code-file')
  if (typeof file === 'string') return (await readFile(file, 'utf8')).trim()
  const inline = parsed.flags.get('--code')
  if (typeof inline === 'string') return inline
  const fromEnv = io.env.ARGO_VAULT_RECOVERY_CODE
  if (fromEnv) return fromEnv
  throw new Error('No recovery code given. Use --code-file, ARGO_VAULT_RECOVERY_CODE or --code.')
}

/** Run the reader. Returns the process exit code. */
export async function runCli(argv: string[], io: CliIo): Promise<number> {
  let parsed: Parsed
  try {
    parsed = parseArgs(argv)
  } catch (err) {
    io.err(String(err instanceof Error ? err.message : err))
    return 2
  }
  if (parsed.command === '' || parsed.command === 'help' || parsed.flags.has('--help')) {
    io.out(USAGE)
    return parsed.command === '' ? 2 : 0
  }
  if (!['verify', 'list', 'export'].includes(parsed.command)) {
    io.err(`Unknown command "${parsed.command}".\n\n${USAGE}`)
    return 2
  }
  const vaultDir = parsed.positional[0]
  const outDir = parsed.positional[1]
  if (!vaultDir || (parsed.command === 'export' && !outDir)) {
    io.err(USAGE)
    return 2
  }
  const lastSeenFlag = parsed.flags.get('--last-seen')
  let lastSeen: { revision: number } | undefined
  if (typeof lastSeenFlag === 'string') {
    const revision = Number(lastSeenFlag)
    if (!Number.isSafeInteger(revision) || revision < 0) {
      io.err('--last-seen needs a revision number')
      return 2
    }
    lastSeen = { revision }
  }

  try {
    const store = new DirectoryObjectStore(vaultDir, { readOnly: true })
    const header = await readHeader(store)
    const dek = await unlockWithRecoveryCode(header, await recoveryCode(parsed, io))

    if (parsed.command === 'verify') {
      const report = await verifyVault(store, dek, { lastSeen, skipMedia: parsed.flags.has('--skip-media') })
      io.out(`vault ${header.vaultId}`)
      io.out(`format version ${header.formatVersion}${report.readOnly ? ' (newer than this reader: read-only)' : ''}`)
      io.out(`revision ${report.revision}`)
      io.out(`hash chain: ${report.chainVerified} revision(s) verified${report.chainComplete ? ', complete to revision 1' : ''}`)
      io.out(`counts: ${Object.entries(report.counts).map(([k, v]) => `${k}=${v}`).join(' ') || '(empty)'}`)
      io.out(`media: ${report.mediaChecked} object(s) checked, ${report.mediaWithoutHash} without a recorded hash`)
      if (report.ignoredRecords > 0) io.out(`ignored records: ${report.ignoredRecords} (stale, or writes over a deletion without undelete)`)
      for (const problem of report.problems) io.err(`PROBLEM: ${problem}`)
      io.out(report.ok ? 'OK' : 'FAILED')
      return report.ok ? 0 : 1
    }

    const snapshot = await readVault(store, dek, { lastSeen })
    if (parsed.command === 'list') {
      for (const entry of listEntries(snapshot.state)) {
        const title = entry.fields.title ? await open(dek, entry.fields.title) : ''
        io.out(['entry', entry.id, new Date(entry.createdAtMs).toISOString(), entry.entryType, title].join('\t'))
      }
      for (const conversation of listConversations(snapshot.state)) {
        const title = conversation.fields.title ? await open(dek, conversation.fields.title) : ''
        io.out(['conversation', conversation.id, new Date(conversation.createdAtMs).toISOString(), conversation.kind, title].join('\t'))
      }
      for (const record of liveRecords(snapshot.state)) {
        if (['entry', 'conversation'].includes(record.t)) continue
        io.out([record.t, record.id, '', '', ''].join('\t'))
      }
      for (const t of tombstones(snapshot.state)) {
        io.out(['tombstone', t.id, new Date(t.deletedAtMs).toISOString(), t.itemType, ''].join('\t'))
      }
      return 0
    }

    const result = await exportVault(store, dek, snapshot, outDir!)
    io.out(
      `exported ${result.entries} entries, ${result.conversations} conversations (${result.messages} messages), ` +
        `${result.media} media objects, ${result.otherRecords} other records to ${outDir}`,
    )
    for (const problem of result.problems) io.err(`PROBLEM: ${problem}`)
    return result.problems.length === 0 ? 0 : 1
  } catch (err) {
    io.err(err instanceof Error ? `${err.name}: ${err.message}` : String(err))
    return 1
  }
}
