// Typed failures. Callers branch on the class, never on message text.

export class VaultError extends Error {
  constructor(message: string) {
    super(message)
    this.name = new.target.name
  }
}

/** A JSON object or binary container does not have the v1 shape. */
export class FormatError extends VaultError {}

/** A hash, seal, tag, chain link or count does not match. Treat as tampering or corruption. */
export class IntegrityError extends VaultError {}

/** The key does not open this vault (wrong recovery code, wrong DEK, missing slot). */
export class KeyError extends VaultError {}

/** The pointer is valid but older than the state the caller already saw. */
export class RollbackError extends VaultError {
  readonly seenRevision: number
  readonly foundRevision: number
  constructor(message: string, seenRevision: number, foundRevision: number) {
    super(message)
    this.seenRevision = seenRevision
    this.foundRevision = foundRevision
  }
}

/** The vault declares a format version this codec cannot use for the attempted operation. */
export class UnsupportedFormatVersionError extends VaultError {
  readonly formatVersion: number
  constructor(message: string, formatVersion: number) {
    super(message)
    this.formatVersion = formatVersion
  }
}

/** A conditional put was refused by the store (HTTP 412, or 409 for an in-flight conflict). */
export class PreconditionFailedError extends VaultError {
  readonly key: string
  readonly status: 412 | 409
  constructor(key: string, status: 412 | 409 = 412) {
    super(`Precondition failed for ${key}`)
    this.key = key
    this.status = status
  }
}

/** A commit tried to write a live record over a tombstone without an explicit undelete. */
export class TombstonedItemError extends VaultError {
  readonly id: string
  constructor(id: string) {
    super(`Item ${id} is deleted; writing it again needs "undelete": true`)
    this.id = id
  }
}

/** A requested object is absent from the store. */
export class MissingObjectError extends VaultError {
  readonly key: string
  constructor(key: string) {
    super(`Missing object ${key}`)
    this.key = key
  }
}
