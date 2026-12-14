// Full verification of a vault copy: everything readVault checks, plus the
// manifest hash chain back to revision 1, a replay of every segment against
// the checkpoint, and each referenced media object.

import { sha256Hex } from './bytes.ts'
import { VaultError } from './errors.ts'
import { manifestRevisionPrefix, openManifest, openSegment, type VaultManifest } from './format.ts'
import { decryptLLM1 } from './media.ts'
import { allMediaRefs } from './plaintext.ts'
import { applyRecords, checkpointRecords, countRecords, emptyState } from './resolve.ts'
import type { ObjectStore } from './store.ts'
import { readVault, type ReadOptions, type VaultSnapshot } from './vault.ts'

export interface VerifyReport {
  ok: boolean
  formatVersion: number | null
  readOnly: boolean
  revision: number
  /** Manifest revisions whose hash link was verified, head included. */
  chainVerified: number
  /** True when the chain was followed all the way to revision 1. */
  chainComplete: boolean
  counts: Record<string, number>
  mediaChecked: number
  /** Media objects with no recorded SHA-256: decrypted, but truncation cannot be ruled out. */
  mediaWithoutHash: number
  ignoredRecords: number
  problems: string[]
  snapshot: VaultSnapshot | null
}

export interface VerifyOptions extends ReadOptions {
  /** Skip reading and decrypting media objects. Default false. */
  skipMedia?: boolean
}

export async function verifyVault(store: ObjectStore, dek: CryptoKey, options: VerifyOptions = {}): Promise<VerifyReport> {
  const report: VerifyReport = {
    ok: false,
    formatVersion: null,
    readOnly: false,
    revision: 0,
    chainVerified: 0,
    chainComplete: false,
    counts: {},
    mediaChecked: 0,
    mediaWithoutHash: 0,
    ignoredRecords: 0,
    problems: [],
    snapshot: null,
  }
  let snapshot: VaultSnapshot
  try {
    snapshot = await readVault(store, dek, options)
  } catch (err) {
    report.problems.push(describe(err))
    return report
  }
  report.snapshot = snapshot
  report.formatVersion = snapshot.header.formatVersion
  report.readOnly = snapshot.readOnly
  report.revision = snapshot.revision
  report.counts = countRecords(snapshot.state)
  report.ignoredRecords = snapshot.state.ignored.length

  if (snapshot.manifest) {
    // Hash chain, newest to oldest.
    const chain: VaultManifest[] = [snapshot.manifest]
    report.chainVerified = 1
    let current = snapshot.manifest
    try {
      while (current.previous) {
        const wanted = current.previous
        let found: VaultManifest | null = null
        for (const key of await store.list(manifestRevisionPrefix(wanted.revision))) {
          const object = await store.get(key)
          if (!object || (await sha256Hex(object.bytes)) !== wanted.manifestSha256) continue
          found = await openManifest(dek, object.bytes, {
            vaultId: snapshot.header.vaultId,
            revision: wanted.revision,
            sha256: wanted.manifestSha256,
            formatVersion: snapshot.header.formatVersion,
          })
          break
        }
        if (!found) {
          report.problems.push(`Hash chain broken: no manifest for revision ${wanted.revision} matches the recorded SHA-256`)
          break
        }
        chain.push(found)
        report.chainVerified++
        current = found
      }
      report.chainComplete = current.previous === null
    } catch (err) {
      report.problems.push(`Hash chain: ${describe(err)}`)
    }

    // Replay every segment from revision 1 and compare with checkpoint plus listed segments.
    if (report.chainComplete) {
      try {
        const replay = emptyState()
        const done = new Set<string>()
        for (const manifest of chain.reverse()) {
          for (const entry of manifest.segments) {
            if (done.has(entry.key)) continue
            done.add(entry.key)
            const object = await store.get(entry.key)
            if (!object) throw new VaultError(`Missing segment ${entry.key}`)
            applyRecords(replay, await openSegment(dek, object.bytes, manifest.vaultId, entry))
          }
        }
        if (JSON.stringify(checkpointRecords(replay)) !== JSON.stringify(checkpointRecords(snapshot.state))) {
          report.problems.push('Replaying every segment gives a different state than the checkpoint and listed segments')
        }
      } catch (err) {
        report.problems.push(`Segment replay: ${describe(err)}`)
      }
    }
  }

  if (!options.skipMedia) {
    for (const media of allMediaRefs(snapshot.state)) {
      const object = await store.get(media.ref)
      if (!object) {
        report.problems.push(`Missing media object ${media.ref} (named by ${media.ownerId})`)
        continue
      }
      report.mediaChecked++
      if (media.sha256 === null) report.mediaWithoutHash++
      else if ((await sha256Hex(object.bytes)) !== media.sha256) {
        report.problems.push(`Media object ${media.ref} does not match its recorded SHA-256`)
        continue
      }
      if (media.bytes !== null && media.bytes !== object.bytes.length) {
        report.problems.push(`Media object ${media.ref} is ${object.bytes.length} bytes, record says ${media.bytes}`)
        continue
      }
      try {
        await decryptLLM1(dek, object.bytes)
      } catch (err) {
        report.problems.push(`Media object ${media.ref}: ${describe(err)}`)
      }
    }
  }

  report.ok = report.problems.length === 0
  return report
}

function describe(err: unknown): string {
  if (err instanceof Error) return `${err.name}: ${err.message}`
  return String(err)
}
