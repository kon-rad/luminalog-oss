# Argo Journal vault format, version 1

Status: draft for review. Format name `argo-vault`, `formatVersion` 1.

A vault is a set of encrypted objects under one storage prefix that holds a person's whole journal: entries, conversations, media and the smaller personal records around them. This document specifies the objects, how they are encrypted and authenticated, how a reader reconstructs the current state, and how a writer commits a change. A reader that implements it needs the objects and one key, nothing else: no account, no database and no Argo service.

The reference implementation, test vectors and a standalone reader are in this package (`src/`, `fixtures/v1/`, `bin/argo-vault-read`).

The words MUST, MUST NOT, SHOULD and MAY are used as in RFC 2119.

## 1. Design summary

- One 256-bit data key per vault encrypts everything. It is held by the user's devices and is stored in the vault only in wrapped form.
- A small plaintext **header** identifies the format and carries the wrapped key slots.
- A plaintext **pointer** names the current **manifest** and is sealed with the data key.
- Each manifest names its predecessor by hash, an optional **checkpoint**, and the immutable **segments** written since that checkpoint.
- Segments and checkpoints hold **records**: one per item revision, plus tombstones for deletions.
- Media objects are encrypted separately and referenced from records by key.
- A commit writes new immutable objects and then replaces the pointer with a conditional write. The pointer replacement is the commit.

Version 1 adds no cryptography. It uses the AES-256-GCM envelopes, the HKDF-SHA256 recovery derivation and the `LLM1` media container that Argo clients already use, byte for byte, so content encrypted before the vault existed is copied in without being decrypted.

## 2. Conventions

- JSON is UTF-8 without a byte order mark. Unknown object members MUST be ignored by readers and SHOULD be preserved by writers that rewrite a record.
- Integrity hashes are computed over the stored bytes of an object, never over a re-serialization, so no canonical JSON form is required.
- `sha256` values are 64 lowercase hexadecimal characters.
- Base64 is the standard alphabet with padding (RFC 4648 section 4).
- Times are integer milliseconds since the Unix epoch, in members whose names end in `Ms`.
- Revisions are integers from 1 to 999999999999. A vault with a header and no pointer is at revision 0.
- An **object key** is a path relative to the vault root, with `/` separators. Every reference inside a vault is root-relative, so copying the root to another provider keeps every link valid.
- A **reference** (`ref`) to a media object is an object key that: is not empty; is at most 1024 characters long, counted in UTF-16 code units; does not start with `/`; contains no backslash and no control character (U+0000 to U+001F, U+007F); has no empty, `.` or `..` path segment; is not the bare key `vault`; and is not under `vault/` unless it is under `vault/objects/`. Readers MUST reject records with any other reference. The last two rules keep a record from aliasing the vault's own directory, the pointer, a manifest or a segment.

## 3. Cryptographic building blocks

### 3.1 Data key

32 random bytes, used directly as an AES-256-GCM key. There is no per-object key derivation. Every nonce is 12 fresh random bytes.

### 3.2 Field envelope

```json
{ "v": 1, "alg": "A256GCM", "iv": "<base64, 12 bytes>", "ct": "<base64>", "tag": "<base64, 16 bytes>" }
```

AES-256-GCM over the UTF-8 plaintext. The additional authenticated data (AAD) is a **context string**, UTF-8 encoded. `ct` and `tag` are stored separately; implementations whose GCM API returns them joined split off the last 16 bytes. An envelope opens only under the same key and the same context string.

In records, an envelope is stored together with its context string as a **sealed field**:

```json
{ "aad": "journals.title", "env": { "v": 1, "alg": "A256GCM", "iv": "...", "ct": "...", "tag": "..." } }
```

The `aad` member is not secret and not separately authenticated: changing it makes the envelope fail to open.

### 3.3 Wrapped-key envelope

```json
{ "v": 1, "iv": "<base64, 12 bytes>", "ct": "<base64>", "tag": "<base64, 16 bytes>" }
```

AES-256-GCM over the 32 raw data key bytes under a key-encryption key (KEK), with **no** AAD and no `alg` member. This is a different envelope from 3.2.

### 3.4 Recovery code

A recovery code is text over the Crockford base32 alphabet `0123456789ABCDEFGHJKMNPQRSTVWXYZ`, usually shown in hyphenated groups of four.

Normalization: convert to upper case; remove hyphens and whitespace; replace `O` with `0`, `I` and `L` with `1`, and `U` with `V`.

KEK = HKDF-SHA256(input key material = UTF-8 bytes of the normalized code, salt = UTF-8 `luminalog-recovery-kek-salt-v1`, info = UTF-8 `luminalog-recovery-kek-v1`, length = 32 bytes).

The salt and info strings are fixed public constants. The security of the slot rests on the entropy of the code (256 bits when generated by an Argo client).

### 3.5 LLM1 container

Used for media, thumbnails and checkpoints.

```
"LLM1"                 4 bytes, ASCII
chunkSize              UInt32 big-endian
then, for each chunk with zero-based index i:
  length               UInt32 big-endian, the length of the three fields that follow
  iv                   12 bytes
  ciphertext           chunk plaintext length
  tag                  16 bytes
```

Each chunk is AES-256-GCM under the data key with AAD = `i` as a UInt32 big-endian. Every chunk holds `chunkSize` plaintext bytes except the last, which holds the remainder. Writers use 1 MiB (1048576) unless there is a reason not to. Readers MUST use the per-chunk length prefix, not `chunkSize`, to find chunk boundaries. An empty plaintext is the 8-byte prefix with no chunks.

The chunk index in the AAD detects reordered, duplicated and missing-in-the-middle chunks. It does not detect removal of trailing chunks. That is why every authenticated parent records the SHA-256 of the container it names (see 9.1 for the one exception).

## 4. Object layout

```
vault/vault.json                              header, plaintext JSON
vault/current                                 pointer, plaintext JSON, replaced conditionally
vault/manifests/<revision, 12 digits>-<operationId>
                                              manifest revision, one field envelope
vault/segments/<hh>/<32 hex>                  immutable segment, one field envelope
vault/checkpoints/<revision, 12 digits>-<32 hex>
                                              checkpoint, LLM1 container
vault/objects/<hh>/<32 hex>                   media and thumbnails, LLM1 container
<any other key>                               media written before the vault existed, left in place
```

- `<32 hex>` is 16 random bytes in lowercase hex. `<hh>` is its first two characters.
- `<revision, 12 digits>` is the revision in decimal, left-padded with zeros.
- `<operationId>` is 1 to 64 characters from `A-Z a-z 0-9 -`.
- New object names are random and reveal nothing. Manifest names reveal the number of commits and the operation ID.
- Media that existed before the vault keeps its original key and is referenced as it is. Argo clients have used `journals/<entryId>/<kind>-<uuid>.<ext>` and `voice/<callId>.wav`; a reader treats every reference as an opaque key.

## 5. Header: `vault/vault.json`

```json
{
  "format": "argo-vault",
  "formatVersion": 1,
  "vaultId": "0f6c9a0e-8f7b-4b6a-9e0c-1d2f3a4b5c6d",
  "createdAtMs": 1765756800000,
  "ciphers": { "record": "A256GCM-envelope-v1", "media": "LLM1" },
  "recovery": {
    "kdf": "HKDF-SHA256",
    "salt": "luminalog-recovery-kek-salt-v1",
    "info": "luminalog-recovery-kek-v1",
    "codeAlphabet": "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
  },
  "keySlots": {
    "recovery": { "v": 1, "iv": "...", "ct": "...", "tag": "..." },
    "icloud": { "v": 1, "iv": "...", "ct": "...", "tag": "..." }
  },
  "keyCheck": { "v": 1, "alg": "A256GCM", "iv": "...", "ct": "...", "tag": "..." }
}
```

| Member | Meaning |
|---|---|
| `vaultId` | 1 to 64 characters from `A-Z a-z 0-9 -`; a UUID in practice. Bound into every vault object's AAD or seal |
| `ciphers`, `recovery` | The algorithms in use. A version 1 reader MUST refuse a header whose values differ from the ones shown |
| `keySlots` | Wrapped-key envelopes (3.3), one per unlock method. `recovery` is wrapped under the recovery KEK (3.4). Other slot names are opaque to a reader that cannot derive their KEK |
| `keyCheck` | Field envelope of the `vaultId` string with AAD `vault.v1.keycheck` |

The header never holds a raw key or a storage credential. It is rewritten only when a key slot changes.

To unlock with a recovery code: derive the KEK, open `keySlots.recovery`, import the 32 bytes as the data key, then open `keyCheck` and compare the result with `vaultId`. A reader MUST complete this check before it reads anything else, so a wrong code is reported as a wrong code and not as corruption.

## 6. Pointer: `vault/current`

```json
{
  "format": "argo-vault",
  "formatVersion": 1,
  "vaultId": "0f6c9a0e-8f7b-4b6a-9e0c-1d2f3a4b5c6d",
  "storageGeneration": 1,
  "revision": 42,
  "manifestKey": "vault/manifests/000000000042-7b1d6c1e-2f0a-4c3b-9d8e-5a6b7c8d9e0f",
  "manifestSha256": "<hex of the manifest object bytes>",
  "seal": { "v": 1, "alg": "A256GCM", "iv": "...", "ct": "...", "tag": "..." }
}
```

`seal` is the field envelope, with AAD `vault.v1.pointer`, of the string

```
<vaultId>|<storageGeneration>|<revision>|<manifestSha256>
```

with both numbers in decimal. A reader MUST open the seal, rebuild the string from the plaintext members and reject the pointer if they differ. It MUST also check that `vaultId` equals the header's, that `formatVersion` equals the header's, and that the revision digits in `manifestKey` equal `revision`. `manifestKey` is not in the seal; the manifest it leads to is bound by `manifestSha256` and by the manifest's own AAD.

`storageGeneration` starts at 1 and increases when a vault is moved to another storage location, so a writer still attached to the old location can be told apart.

The pointer is plain JSON, and its stored bytes are not hashed. What is authenticated is the four values in the seal: a change to `vaultId`, `storageGeneration`, `revision` or `manifestSha256`, or to the seal itself, is rejected. A change that leaves all of them intact, such as insignificant whitespace, the order of members or an added unknown member, is not detected; it does not change which manifest the pointer leads to.

Someone who can write to the storage but does not hold the data key cannot forge a pointer. They can put back an older genuine pointer. See 12.2.

## 7. Manifest

The object is one field envelope (3.2) serialized as JSON, with AAD

```
vault.v1.manifest|<vaultId>|<revision>
```

Plaintext:

```json
{
  "formatVersion": 1,
  "vaultId": "0f6c9a0e-8f7b-4b6a-9e0c-1d2f3a4b5c6d",
  "storageGeneration": 1,
  "revision": 42,
  "previous": { "revision": 41, "manifestSha256": "<hex>" },
  "operationId": "7b1d6c1e-2f0a-4c3b-9d8e-5a6b7c8d9e0f",
  "deviceId": "d-3f2a",
  "committedAtMs": 1765800000000,
  "checkpoint": { "revision": 40, "key": "vault/checkpoints/000000000040-9c...", "sha256": "<hex>" },
  "segments": [
    { "key": "vault/segments/ab/ab3f9c...", "sha256": "<hex>", "bytes": 18234, "firstRevision": 41, "lastRevision": 41 },
    { "key": "vault/segments/07/07d1e2...", "sha256": "<hex>", "bytes": 2210, "firstRevision": 42, "lastRevision": 42 }
  ],
  "counts": { "conversation": 48, "entry": 312, "messages": 131, "tombstone": 7 }
}
```

| Member | Rule |
|---|---|
| `formatVersion` | Equals the header's and the pointer's. Because the manifest is encrypted, this is the authenticated copy: a reader MUST reject a vault where the three disagree |
| `previous` | `null` at revision 1. Otherwise `revision` is exactly this revision minus 1 and `manifestSha256` is the SHA-256 of that manifest object. This is the hash chain |
| `operationId` | Chosen by the writer, stable across retries of the same change |
| `checkpoint` | `null`, or the checkpoint this manifest builds on. Its `revision` is lower than the manifest's |
| `segments` | Every segment written after the checkpoint (or since revision 1 when there is none), in revision order. `bytes` and `sha256` describe the stored object. `firstRevision` is higher than the checkpoint revision; `lastRevision` is not higher than the manifest revision. One revision MAY span several consecutive segments |
| `counts` | After resolution (section 10): the number of live records per record type, and `tombstone` for the number of deleted items. Types with a zero count MAY be omitted |

The segment written by revision R is always listed in manifest R. A checkpoint written during commit R captures the state at revision R minus 1, so manifest R lists that checkpoint and the segments of revision R.

## 8. Segment

The object is one field envelope serialized as JSON, with AAD

```
vault.v1.segment|<vaultId>|<segment object key>
```

The plaintext is at most 1048576 bytes of JSON:

```json
{ "records": [ { "t": "entry", "id": "...", "rev": 42 } ] }
```

A segment is written once and never modified. Every record's `rev` lies within the `firstRevision` to `lastRevision` range the manifest gives for the segment. A commit that does not fit in one segment is split across several; a single record larger than the limit cannot be written.

## 9. Records

Common members:

| Member | Meaning |
|---|---|
| `t` | Record type |
| `id` | Stable item ID, unique across all types within a vault. IDs of content that existed before the vault are kept unchanged |
| `rev` | The vault revision that wrote this record |
| `createdAtMs`, `updatedAtMs` | Item times. Present on every type except `messages`, `chunkmap` and `tombstone` |
| `undelete` | Optional, only ever `true`. See section 10 |

Encrypted values are sealed fields (3.2). Content that was encrypted before the vault existed is copied with the envelope unchanged and the context string it was sealed under. New writes of the same field use the same context string, so one decoder serves both. Section 14 lists the context strings.

Readers MUST keep and pass through record types they do not know, applying only the common rules.

### 9.1 `entry`

```json
{
  "t": "entry", "id": "<entryId>", "rev": 42,
  "createdAtMs": 1765700000000, "updatedAtMs": 1765800000000,
  "entryType": "voice", "wordCount": 412, "excludeFromShare": false,
  "fields": {
    "title":        { "aad": "journals.title",        "env": { } },
    "content":      { "aad": "journals.content",      "env": { } },
    "summary.text": { "aad": "journals.summary.text", "env": { } }
  },
  "prompts": [ { "aad": "journals.prompts.items.0", "env": { } } ],
  "meta": {
    "summary": { "generatedAtMs": 1765800000000, "model": "..." },
    "contentEditedAtMs": null, "editHistory": [], "emotion": null,
    "handwritingTranscription": null, "transcriptStatus": "done"
  },
  "attachments": [
    {
      "role": "original", "kind": "audio",
      "ref": "journals/<entryId>/audio-<uuid>.m4a", "cipher": "LLM1",
      "sha256": null, "bytes": null,
      "durationSec": 61.2, "width": null, "height": null,
      "thumbnailRef": null, "thumbnailSha256": null
    }
  ],
  "graph": { "incarnation": "<uuid>", "generation": 3 },
  "links": []
}
```

- `fields`, `prompts`, `meta`, `attachments` and `links` are required, also when they hold nothing: `prompts`, `attachments` and `links` are arrays (`[]`), `fields` and `meta` are objects (`{}`). Readers MUST reject an entry record in which one of them is missing or of another type. On every other record type `links` is optional.
- `entryType` is one of `text`, `photo`, `handwriting`, `video`, `voice`; readers accept other strings.
- `fields` maps a field name to a sealed field. `title` and `content` are the entry's title and its text, transcript or recognized handwriting.
- `prompts` is ordered. The context string of item `i` is `journals.prompts.items.<i>`, so position is authenticated.
- `meta` is plaintext, non-sensitive processing metadata. Readers ignore members they do not know.
- `attachments` is ordered. `ref` and `thumbnailRef` are references (section 2) to LLM1 containers. `sha256` and `bytes` describe the stored, encrypted object. They are `null` for a media object that was written before the vault existed and has not been hashed yet. For such an object the container still authenticates every chunk it holds, but a reader cannot rule out that trailing chunks were removed; readers SHOULD report these objects as unverified, and writers SHOULD fill the hash in when they next read the whole object. `thumbnailSha256` is the same for the thumbnail and MAY be absent.
- `links` holds relationships to other items as `{ "rel": "<relation>", "id": "<item id>" }`. `conflictOf` marks a sibling that was kept when two devices edited the same item: the record under the original ID holds one edit, and a new item with `"links": [{ "rel": "conflictOf", "id": "<original id>" }]` holds the other, for the user to resolve.
- `graph` is opaque to this format and MAY be `null`.

Device and pipeline state (upload progress, processing errors, local caches) is not written to a vault.

### 9.2 `conversation` and `messages`

```json
{
  "t": "conversation", "id": "<conversationId>", "rev": 42,
  "createdAtMs": 0, "updatedAtMs": 0, "kind": "text",
  "fields": {
    "title":         { "aad": "chats.title",         "env": { } },
    "rawTranscript": { "aad": "chats.rawTranscript", "env": { } }
  },
  "journalId": null, "mirrorId": null, "interview": null, "localModelId": null,
  "sessions": [
    {
      "sessionId": "<callId>", "mode": "voice", "startedAtMs": 0,
      "recording": { "ref": "voice/<callId>.wav", "cipher": "LLM1", "durationSec": 12.5, "sha256": null, "bytes": null }
    }
  ],
  "batchCount": 3
}
```

```json
{
  "t": "messages", "id": "<conversationId>#000002", "conversationId": "<conversationId>", "batch": 2, "rev": 42,
  "messages": [
    {
      "id": "<messageId>", "author": "user", "agentId": null, "atMs": 0,
      "inputMode": "typed", "sessionId": null, "voiceSequence": null,
      "text": { "aad": "messages.text", "env": { } },
      "sources": [
        {
          "journalId": "...", "type": "voice", "date": "...", "score": 0.71,
          "snippet": { "aad": "messages.sources.0.snippet", "env": { } },
          "title":   { "aad": "messages.sources.0.title",   "env": { } }
        }
      ],
      "modelUsage": null, "promptDetails": null, "attachments": []
    }
  ]
}
```

- A conversation's messages are stored in **batches** of at most 50, in order. The batch record ID is the conversation ID, `#`, and the batch number as six decimal digits. `batchCount` is the number of batches; they are numbered from 0.
- A batch is appended to by writing a new record with the same `id` and a higher `rev` that holds all of its messages, until it is full. Message IDs are unique within a conversation.
- The conversation order is batch number, then position in the batch.
- A message has an ID, an `author` (`user`, `assistant` or another role), an optional `agentId`, a time, a sealed `text`, an `inputMode` (`typed` or `voice`), an optional `sessionId` and attachments in the form of 9.1. `modelUsage` and `promptDetails` are `null` or sealed fields.
- A **session** groups the turns of one call inside the thread: messages carry its `sessionId`. `recording` is `null` or a reference to the call recording, with optional `sha256` and `bytes` as in 9.1.
- Every message carries `sources` and `attachments` as arrays, `[]` when it has none. Readers MUST reject a `messages` record in which a message lacks either, or holds something other than an array.
- In `sources`, the context strings carry the array index, so position is authenticated. `snippet` and `title` MAY be `null`.

### 9.3 `chunkmap`

```json
{
  "t": "chunkmap", "id": "chunkmap:<conversationId>", "conversationId": "<conversationId>", "rev": 42,
  "chunkerVersion": 1,
  "chunks": [ { "chunkIndex": 0, "batch": 0, "firstMessageId": "...", "lastMessageId": "..." } ]
}
```

Maps each search chunk of a conversation to the one batch that holds its messages, so a search hit can be shown without loading the whole conversation. `chunkerVersion` identifies the chunking rules of the search index that produced the chunk numbers.

### 9.4 `tombstone`

```json
{ "t": "tombstone", "id": "<item id>", "rev": 43, "itemType": "entry", "deletedAtMs": 0, "releasedRefs": [ "journals/<id>/audio-<uuid>.m4a" ] }
```

Marks the item with this `id` as deleted. `itemType` is the record type of the deleted item. `releasedRefs` lists media objects that no longer have an owner. Deleting those objects is a separate step that runs after the tombstone is committed; a reader never deletes anything.

### 9.5 `profile`, `preferences`, `report`, `memory`, `state`, `collection`

These share one shape:

```json
{
  "t": "report", "id": "report:daily:2025-12-15", "rev": 42,
  "createdAtMs": 0, "updatedAtMs": 0,
  "kind": "daily",
  "fields": { "insights": { "aad": "dailyReports.insights", "env": { } } },
  "lists": { },
  "meta": { "date": "2025-12-15" }
}
```

- `fields` maps a name to a sealed field. `lists`, optional, maps a name to an ordered array of sealed fields. `meta` is plaintext. `kind`, optional, is a subtype.

| `t` | Holds | Notes |
|---|---|---|
| `profile` | Biography and profile details | Single record with ID `profile` |
| `preferences` | Settings and the daily prompt | Single record with ID `preferences`; plain settings such as the time zone are in `meta` |
| `report` | Generated daily reports, encouragement messages and their inputs | `kind` is `daily`, `encouragement` or `mirror-inputs` |
| `memory` | One remembered fact about the user | ID is the fact ID |
| `state` | Rebuildable progress state | No encrypted fields required |
| `collection` | A named group of items | Item IDs in `meta.itemIds` |

## 10. Resolution: from records to current state

A reader applies records in order: the checkpoint's records first, then each segment in the order the manifest lists them, and within a segment in array order. It keeps, for every `id`, the latest accepted record.

For each record `r`, with `held` the record currently kept for `r.id`:

1. No `held`: accept `r`.
2. `r.rev` lower than `held.rev`: ignore `r`.
3. `held` is a tombstone: accept `r` only if `r` is a tombstone, or if `r.undelete` is `true` and `r.rev` is higher than `held.rev`. Otherwise ignore `r`.
4. Otherwise accept `r`, which supersedes `held`. A record MUST NOT change the type of an existing item (a tombstone's `itemType` counts as its type); a reader rejects the vault if one does.

An item is **live** when its kept record is not a tombstone. In addition, a record with a `conversationId` member (`messages`, `chunkmap`) is not live while the conversation it names is tombstoned.

Rule 3 is the guarantee that a deletion is never resurrected silently. A device that edited an item offline while another device deleted it MUST NOT write the item back under the same ID; it keeps the edit as a new item or drops it. `undelete` is set only for an explicit user action that restores the item. After an accepted undelete the item is an ordinary live item again: later edits do not carry the flag.

A reader SHOULD surface ignored records in diagnostics. They indicate a faulty writer, not corruption.

## 11. Checkpoint

An LLM1 container (3.5) under the data key whose plaintext is JSON:

```json
{ "vaultId": "0f6c9a0e-...", "revision": 40, "records": [ ] }
```

`records` holds the kept record for every item at that revision: the latest record of each live item and the tombstone of each deleted item, at most one record per `id`, none with a `rev` above the checkpoint revision. Order is not significant. Applying it to an empty state gives the same result as applying every segment from revision 1 through the checkpoint revision.

The manifest names the checkpoint with its SHA-256. A new reader loads pointer, manifest, checkpoint and the listed segments; it does not need older objects. The reference writer adds a checkpoint when 200 revisions have passed since the last one or when the listed segments exceed 8 MiB. These thresholds are writer policy, not part of the format.

## 12. Integrity

### 12.1 What is authenticated

| Object | Authenticated by | Bound to |
|---|---|---|
| Header | `keyCheck` proves the data key; each slot is GCM under its KEK | `vaultId` |
| Pointer | `seal` | Vault, storage generation, revision, manifest hash |
| Manifest | GCM tag with vault and revision in the AAD; SHA-256 in the pointer or in the next manifest | The previous manifest's hash |
| Segment | GCM tag with vault and object key in the AAD; SHA-256 and size in the manifest | Its own key, so it cannot stand in for another segment |
| Checkpoint | Per-chunk GCM; SHA-256 in the manifest | The manifest that names it |
| Media | Per-chunk GCM; SHA-256 in the record when present | The record that names it |
| Field values | Their envelope | Field name, and array position where the context string has an index |

### 12.2 Limits a reader must know

- **Rollback.** An older genuine pointer is still valid. A client MUST remember the newest storage generation, revision and manifest hash it accepted and refuse a pointer that is older, or that names a different manifest for the same revision. A reader with no memory, such as a first restore, cannot detect a rollback from the vault alone.
- **Header members outside `keyCheck` and the slots are not authenticated.** A reader therefore accepts only the known `ciphers` and `recovery` values, and takes the format version from the manifest (section 7).
- **Media without a recorded hash** (9.1) can be truncated at a chunk boundary without detection.
- **Metadata that is visible without the key:** the number and sizes of objects, the commit count, operation IDs, the vault ID, the names of key slots, and the keys of media that existed before the vault (which contain entry and call IDs).
- Record members outside sealed fields (types, times, counts, IDs, links) are confidential and authenticated only as part of the encrypted segment that holds them.

## 13. Reading a vault

1. Read `vault/vault.json`. Check `format`, the format version (section 15), `ciphers` and `recovery`.
2. Obtain the data key (for example from the recovery slot) and open `keyCheck`.
3. Read `vault/current` and note its entity tag. No pointer means revision 0. Verify the seal and the checks in section 6, then the rollback check in 12.2.
4. Read the object at `manifestKey`. Compare its SHA-256 with `manifestSha256` before decrypting. Decrypt with the manifest AAD. Check that `vaultId`, `revision`, `storageGeneration` and `formatVersion` match the pointer and header, and the rules in section 7.
5. If a checkpoint is named: read it, compare its SHA-256, decrypt it, and check `vaultId` and `revision`.
6. For each listed segment in order: read it, compare size and SHA-256, decrypt with the segment AAD, and check every record's `rev` against the segment's range.
7. Resolve (section 10). Compare the result with `counts`.

A reader MUST treat any mismatch as a failure of the whole read and MUST NOT present partial content as the vault.

A full verification additionally walks the hash chain: for each manifest, find the object under `vault/manifests/<previous revision, 12 digits>-` whose SHA-256 equals `previous.manifestSha256`, open it, and continue to revision 1. Several manifests may exist for one revision when a commit lost a conflict; only the one with the recorded hash is part of the chain. Replaying every segment named along the chain MUST give the same state as step 7. Each referenced media object is read, compared with its recorded hash and size where present, and decrypted.

## 14. Context strings

Version 1 object strings:

| Context string | Used for |
|---|---|
| `vault.v1.keycheck` | Header `keyCheck` |
| `vault.v1.pointer` | Pointer `seal` |
| `vault.v1.manifest\|<vaultId>\|<revision>` | Manifest |
| `vault.v1.segment\|<vaultId>\|<segment key>` | Segment |
| `vault.v1.collection.name` | `collection` field `name` |

Field strings that predate the vault and stay valid forever:

| Record | Field | Context string |
|---|---|---|
| `entry` | `title`, `content` | `journals.title`, `journals.content` |
| `entry` | `summary.text`, `insights.text` | `journals.summary.text`, `journals.insights.text` |
| `entry` | `cognitiveMap.data`, `promptText` | `journals.cognitiveMap.data`, `journals.promptText` |
| `entry` | `prompts[i]` | `journals.prompts.items.<i>` |
| `conversation` | `title`, `rawTranscript` | `chats.title`, `chats.rawTranscript` |
| `messages` | `text`, `modelUsage`, `promptDetails` | `messages.text`, `messages.modelUsage`, `messages.promptDetails` |
| `messages` | `sources[i].snippet`, `sources[i].title` | `messages.sources.<i>.snippet`, `messages.sources.<i>.title` |
| `profile` | `biography`, `profileDetails.<key>` | `users.biography`, `users.profileDetails.<key>` |
| `preferences` | `dailyPrompt.text`, list `dailyPrompt.prompts` | `users.dailyPrompt.text`, `users.dailyPrompt.prompts.text` (same string for every list item) |
| `report`, kind `daily` | `insights`, `findings`, `question`, `emotionSummary` | `dailyReports.<field>` |
| `report`, kind `encouragement` | `text` | `dailyEncouragements.text` |
| `report`, kind `encouragement` (first version, no `text`) | `title`, `body` | `dailyEncouragements.title`, `dailyEncouragements.body` |
| `report`, kind `mirror-inputs` | `sources`, `system`, `user`, optional `carousel` | `dailyEncouragementInputs.<field>` |
| `memory` | `category`, `subject`, `statement`, `proposal`, `meta` | `userFacts.<field>` |

A reader does not need this table to decrypt: every sealed field carries its own context string. The table is what writers use. New fields introduced with or after version 1 take a context string under the `vault.v1.` prefix.

## 15. Versioning

`formatVersion` is a single integer. A reader built for version N that meets a higher version:

- MUST NOT write to the vault. A writer checks the version before its first write of any object.
- MAY open it read-only if every object still parses and authenticates under the version N rules.
- Otherwise MUST refuse to open it.

A higher version that keeps the version 1 layout readable can therefore be introduced without locking older readers out, and one that does not is refused cleanly.

Additions that older readers can ignore (new optional members, new record types, new key slot names) do not change `formatVersion`.

## 16. Committing a change

Storage requirements: read an object with an entity tag; write an object only if no object exists at the key (HTTP `If-None-Match: *`); write an object only if the current entity tag matches (HTTP `If-Match`); list keys by prefix. S3-compatible stores provide these.

1. Refuse before any write if the vault's format version is not the writer's, or if a record would write a live item over a tombstone without `undelete` (section 10).
2. Assign the new revision: the current revision plus 1. Set `rev` on every record.
3. Write new media objects, the checkpoint if one is due, the segment or segments, and the manifest. Each is a new key written with `If-None-Match: *`, so repeating the step is harmless: an identical object already at the key counts as success.
4. Replace `vault/current` with `If-Match` set to the entity tag read with the pointer. The first commit of a vault uses `If-None-Match: *`. **This write is the commit.**
5. If the store answers `412 Precondition Failed` (or `409 Conflict` while a competing write is in flight), another writer committed first. Nothing visible has changed; the objects from step 3 are unreferenced. Read the new head and rebase:
   - items the other writer did not touch: stage again on the new head;
   - an item the other writer deleted: never write it back; keep the local edit as a new item or drop it;
   - an item both edited: keep the committed record under the original ID and write the local version as a sibling with a `conflictOf` link (9.1);
   - message batches: merge by message ID, order by `atMs` then ID.
   Then retry with a new revision number and the same `operationId`.
6. A writer that loses the response to step 4 reads the pointer again: if the head manifest carries its `operationId`, the commit succeeded.

Unreferenced objects left by lost commits are harmless and can be collected later. Nothing in version 1 requires deleting them.

A pointer MUST NOT be written unconditionally.

## 17. Test vectors and the standalone reader

`fixtures/v1/` holds, generated by `scripts/generate-fixtures.ts` from fixed plaintext and a seeded test random source:

| Path | Content |
|---|---|
| `main/` | A complete vault at revision 5: seven live entries covering every entry type, a conversation of 55 typed and voice messages in two batches with one call session and its recording, a chunk map, one record of each other kind, a deletion that stays deleted, a write over that deletion that readers must ignore, an explicit undelete, a conflict sibling, a checkpoint at revision 3 and two later segments, media with and without recorded hashes, and one media object in five chunks |
| `format-v2/` | A vault that declares `formatVersion` 2 and keeps the version 1 layout. A version 1 reader opens it read-only and refuses to write |
| `keys.json` | The test data key and test recovery code. These are public test values and protect nothing |
| `expected.json` | The plaintext and ordering a correct reader obtains from `main/` |

The `recovery` key slot of `main/` is an envelope produced by an existing Argo client for the same test key and code, copied unchanged.

An implementation conforms when it reads `main/` to `expected.json`, rejects the vault after any single-byte change to the head manifest, the checkpoint or a listed segment, rejects it after a change to the pointer's `vaultId`, `storageGeneration`, `revision`, `manifestSha256` or `seal` (section 6: the pointer's bytes are not hashed, so a change outside those values, such as insignificant whitespace, is not detected), treats `format-v2/` as read-only, and writes vaults that the reference reader verifies.

The reader works on a local copy of a vault root and needs no network:

```
argo-vault-read verify <vault-dir> --code-file <file>
argo-vault-read list   <vault-dir> --code-file <file>
argo-vault-read export <vault-dir> <out-dir> --code-file <file>
```

`verify` checks the hash chain, every checksum, the counts and the media. `list` prints the items. `export` writes entries and conversations as markdown, the other records as JSON and every media object decrypted. The recovery code can also be given in the `ARGO_VAULT_RECOVERY_CODE` environment variable.
