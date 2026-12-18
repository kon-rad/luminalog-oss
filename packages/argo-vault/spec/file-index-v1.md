# File index v1

An optional API for a vault catalog. The encrypted files remain independently stored. The API operates on one authenticated owner's catalog at a time. Supply a bearer token. Never send an owner ID.

## Publish links with a save

A catalog row identifies a file by `itemId`. Keep that ID across edits. Use `itemType` for the category, for example `entry`, `conversation` or `file`. An optional `entryType` distinguishes subtypes such as `pdf`. Include the complete set of outgoing IDs in the existing save's row flags.

```json
{"flags":{"links":["photo-12","document-9"]}}
```

Links are directed. If A links to B, A is a backlink of B. The server derives the reverse direction. A save replaces the outgoing set. Omission or an empty array clears the set. Duplicate targets collapse. Dereferencing either direction requires live records under the same owner. Unresolved IDs may remain in the original row. Clients retain authoritative links in their documents.

Publishing these IDs exposes relationships to the catalog operator. Only publish explicitly selected links. Use opaque IDs, never filenames or note text. Send at most 128 targets, each 1 to 512 characters without commas, slashes, backslashes or NUL. Reserve the `chat:` prefix for the embedding API.

## Browse

`POST /v1/vault/index` accepts a JSON object. All filters are optional and combined with AND.

| Field | Matches |
|---|---|
| itemId | One stable ID |
| itemType | Exact category |
| entryType | Exact subtype |
| updatedSinceMs | Updated at or after this Unix millisecond timestamp |
| linksTo | Files that reference this ID |
| linkedFrom | Files referenced by this ID |

`{}` lists live items. The result contains `files` ordered by ID with `itemId`, `revision`, `itemType`, `entryType`, `updatedAtMs`, `links` and `localModel`. Each page contains up to 100 files. Repeat the request with `after` set to the returned `next` until it is null. The index returns metadata only.

## Embed and search

Use the existing consent-gated `PUT /v1/rag/index` after a successful save. Supply the current revision returned by the catalog. Send only passages the owner permits the embedding provider to process. A stale revision returns 409. Use the item ID for entries and documents and `chat:<itemId>` for conversations. Local-model conversations are excluded.

```json
{"entryId":"document-9","fileRevision":7,"type":"pdf","chunks":["Example passage"],"wordCount":2,"dayIndex":20000}
```

`POST /v1/rag/search` accepts the same filters inside `fileFilter`, without pagination. Existing plan and AI consent requirements apply.

```json
{"queryText":"travel receipts","fileFilter":{"linkedFrom":"trip-1","entryType":"pdf"},"topK":5}
```

Require `available: true` and `fileFiltered: true` before using filtered hits. An older server may ignore unknown parameters. Each match identifies an entry ID, revision, chunk index and similarity score. Check the revision again when opening a result. The service applies the selected file revisions before vector ranking. More than 1,000 candidate rows returns 400 with `narrow_file_filter`. Unknown filters are rejected.

Only current revision-tagged passages qualify. An older client, metadata edit or interrupted embedding request can leave a live file without matching passages until reindexed. Empty results do not prove that indexing is complete. Ordinary unfiltered journal and chat search exclude generic documents. Use `fileFilter: {}` without a scope for all eligible indexed file types. Delete obsolete vectors with the existing `DELETE /v1/rag/:entryId` operation.
