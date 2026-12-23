# Argo Markdown document and sync protocol v1

Status: reference implementation. The format identifier is `argo-md/1`. Activation requires an explicit account capability and compatible readers on every writing device. Existing vault format 1, file mode 2 and the plaintext export do not imply this capability.

## 1. Logical files

One entry occupies `entries/<id>.md`. One conversation, including its entire ordered transcript, occupies `conversations/<id>.md`. Assets occupy `assets/<digest>`. These are logical paths relative to a single vault. The physical object names in section 4 conceal titles, names and file kinds.

Use a stable, randomly generated UUID for each new document and message. Preserved IDs must match `[A-Za-z0-9_-]{1,128}`. They are case-sensitive and never reused after deletion. A rename changes the title only. Handle incompatible legacy IDs through an explicit mapping before import. Never silently sanitize them.

### Entry example

```markdown
---
{"format":"argo-md/1","kind":"entry","id":"day-1","title":"First day","createdAtMs":1,"updatedAtMs":2,"assets":[]}
---
# Morning

Continue with [tomorrow](../entries/day-2.md) or [our conversation](../conversations/chat-1.md).
```

### Conversation example

```markdown
---
{"format":"argo-md/1","kind":"conversation","id":"chat-1","title":"Ideas","createdAtMs":2,"updatedAtMs":4,"assets":[]}
---
<!--argo-message:{"id":"m1","author":"user","atMs":3}-->
What should I revisit?

<!--argo-message:{"id":"m2","author":"assistant","atMs":4}-->
Read [your first day](../entries/day-1.md).

```

## 2. Text codec

Use UTF-8 without BOM. Framing uses LF (0A). The first three lines are exactly `---`, a single JSON object, and `---`, each terminated by LF. Parse the middle line with a JSON parser. Key order is immaterial. Do not normalize Unicode, strip trailing whitespace or reformat a Markdown body. Reject malformed input and unknown format versions. Preserve unknown metadata on edit. Use JSON-compatible data only.

| Field | Required meaning |
|---|---|
| format, kind, id | Exact version, entry or conversation, stable ID |
| title | String, possibly empty |
| createdAtMs, updatedAtMs | Nonnegative safe integer Unix milliseconds. Creation stays fixed. Update time cannot decrease or predate creation. Revisions control concurrency |
| assets | Array of authenticated descriptors from section 3 |
| meta | Optional JSON object for subtype, prompts, provenance, sessions, sharing preferences, source links and extensions |

The rest of an entry is its Markdown body, including any final newline. The rest of a conversation is zero or more blocks in order. Each block is the literal string `<!--argo-message:`, a single-line JSON object, `-->`, LF, message Markdown and **two additional LF bytes**. An empty conversation has zero body bytes. Empty message text is valid.

Each marker contains unique id, nonempty string author, nonnegative safe integer atMs, and optional meta. Store sources, usage and session information in meta. Encode runs of two or more hyphens inside marker JSON strings as JSON unicode escapes (U+002D) to keep arbitrary data from closing the comment. Reserve body and messages in the document header and text in message headers. Reject duplicates, invalid framing and incomplete blocks.

At the start of each message text line, if zero or more backslashes are followed by `<!--argo-message:`, prepend one backslash. After splitting into blocks remove exactly one such escape. This also handles quoted markers in code fences. Only the start of the body and LF establish a line start. Preserve all other bytes. Append by emitting another complete block, then encrypt the entire document with a fresh nonce. Never write a separate message batch.

## 3. References and arbitrary assets

Use ordinary relative Markdown destinations. Resolve within the authenticated vault only. The three allowed internal forms are:

- `[previous](../entries/<id>.md)`
- `[discussion](../conversations/<id>.md)`
- `![photo](../assets/<digest>)` or `[recording](../assets/<digest>)`

Use an image embed for supported images and ordinary links for audio, video, PDF and arbitrary binary files. Document links can be unresolved. Keep them intact on a missing target. Do not fetch external URLs automatically. Never interpret a path as a host filesystem path. Disable raw HTML and active content in renderers. A display name is never an object key or executable instruction.

An asset descriptor has `{digest,name,mime,bytes}`. Digest is 64 lowercase hex characters containing SHA-256 of the complete encrypted LLM1 object. Name is a display string without path separators or control characters. MIME is a media type without parameters, defaulting to `application/octet-stream` when unknown. Bytes is the original plaintext length. Use only descriptors from the authenticated parent to resolve an asset. This supports an attached file even without an inline link.

Encrypt binary data with the existing [LLM1 codec](vault-format-v1.md) and the unlocked 32-byte vault data key. Upload the immutable ciphertext before publishing a referencing head. Verify the complete ciphertext digest before decrypting, then compare plaintext length. A missing digest, missing object or mismatch must block publication. When replacing media, upload fresh ciphertext and change the descriptor and links. Retain old objects for pending clients and recovery. No automatic garbage collection.

## 4. Storage and encryption

The caller supplies the existing unlocked data key and authenticated vault ID. The ObjectStore root MUST be isolated to one authenticated owner. Use the vault ID from the trusted account binding. Reject a locked, wrong or unknown vault. No storage request carries plaintext or an unwrapped key.

| Relative key | Contents |
|---|---|
| `vault/markdown/v1/documents/<address>` | One mutable encrypted head |
| `vault/markdown/v1/assets/<digest>` | Immutable LLM1 bytes |

Address is lowercase hex SHA-256 of UTF-8 logical path, including directory and extension. The head is UTF-8 JSON.

```json
{"revision":1,"envelope":{"v":1,"alg":"A256GCM","iv":"...","ct":"...","tag":"..."}}
```

Seal the exact Markdown bytes using the vault key and AES-256-GCM. Use a fresh random 12-byte IV per encryption, a 16-byte tag and standard padded base64. Additional authenticated data is UTF-8 of the following literal components joined by ASCII vertical bars.

```text
argo-md/1|<vaultId>|<address>|<revision>
```

Use positive safe integer revisions in decimal without padding. Verify the tag, parse strictly and recompute the address from the decrypted kind and ID before accepting the result. Never trust an unauthenticated revision. Storage observers can see object counts, sizes, revision numbers, timing and repeated writes to the same address. Hashing a predictable ID does not make it secret.

A deletion replaces the head with a freshly encrypted JSON tombstone under the same rules and next revision. Plaintext is `{"format":"argo-md/deleted/1","kind":"entry","id":"day-1"}` or its conversation equivalent. Retain the tombstone to prevent stale recreation. Restoring requires a new document ID.

## 5. Sync protocol

The reference transport is the existing ObjectStore interface. A network adapter must authorize every request and implement atomic conditional writes. The logical operations map to S3 LIST, GET and PUT. A local directory adapter without interprocess locking is unsuitable for concurrent writers.

1. **Discover.** List all document keys, following every page. GET each head together with its opaque ETag. Authenticate and decode before applying. Cache the complete verified set per owner and vault, including tombstones. Repeat after concurrent changes. A scan does not guarantee an atomic snapshot.
2. **Detect regression.** Compare against previously verified heads. Fail the scan on a disappeared head, lower revision, or changed ETag at the same revision. Keep the previous cache on failure. A first device with no trusted history cannot detect a complete rollback. A production incremental catalog must preserve these checks.
3. **Create.** Upload and verify assets. PUT revision 1 with `If-None-Match: *`. Keep the returned ETag. Never retry as an unconditional PUT.
4. **Update or delete.** Keep the base revision and ETag from the same read. Validate the live base. Publish revision base + 1 with `If-Match: <base ETag>`. Advance the local acknowledged state only after success.
5. **Conflict.** On 409 or 412 preserve the pending edit, reload the authenticated head and surface both versions. Resolve against that head with a new conditional write. Never merge by wall-clock time. Do not resurrect tombstones. A client may combine independent appended turns by stable IDs after checking shared history and preserving order. The reference implementation reports conflicts for explicit resolution.
6. **Interrupted request.** Retain the encrypted pending operation and expected base locally. Re-read after ambiguous acknowledgement. If the exact candidate ciphertext is present, acknowledge it. If the unchanged base remains, retry the same conditional PUT. Otherwise follow conflict handling. A transport without persistent queuing must retain the user's draft and report failure.
7. **Recover.** With the trusted vault ID, data key and owner prefix, repeat discovery, verify every referenced asset and rebuild derived indexes. Never interpret an authorization error as an empty listing.

The S3 documents are authoritative for this protocol. A future PostgreSQL accelerator can implement the [file index](file-index-v1.md) using opaque IDs and consented relationships. Never expose filenames, text or extracted link graphs by default. Do not send these heads to the existing format-2 files endpoint.

## 6. Compatibility and checks

The TypeScript reference in `src/markdown.ts` supports create, sync, conditional edits, deletion, link resolution and assets. `projectMarkdown` locally converts one resolved legacy entry or complete conversation. It requires an explicit map of verified source media, retains auxiliary metadata and rejects missing batches. The caller is responsible for verifying original media independently before mapping it. This routine neither switches the catalog nor covers other record types.

Before rollout, require explicit format negotiation, old-writer fencing, encrypted offline queues, lossless import checks, mixed-version recovery and client UI tests. Keep originals. A rollback to an older pointer after new writes can lose access to those writes.

From `packages/argo-vault`, run `npm run typecheck`, `npm run build` and `npm test`. On macOS the test suite includes a Swift CryptoKit peer opening and editing fresh TypeScript ciphertext for both kinds. Synthetic examples use ephemeral keys. No production credentials are needed.
