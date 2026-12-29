# Markdown transport v1

Use [Markdown v1](markdown-v1.md) only when authenticated `GET /v1/vault/account` returns `documentFormat: "argo-md/1"`. Pin its `vaultId` and `storageGeneration` to every pending operation. Never fall back to segments or file mode on failure.

`POST /v1/vault/markdown` uses Firebase bearer authentication and JSON. Every request includes `format: "argo-md/1"`, `vaultId`, `storageGeneration`, and one `op`:

| op | Additional fields | 200 response |
| --- | --- | --- |
| list | none | `{keys: string[]}` sorted document keys, all S3 pages. GET each to reconcile. |
| get | `key` | `{bytes, etag}` or 404 `not_found` |
| put | `key`, `bytes`, `ifNoneMatch: "*"` for create OR `ifMatch` and `baseRevision` for update | `{etag}` |

Keys are the exact relative keys from section 4. Bytes are standard padded base64 of the complete encrypted wire object. Preserve quoted ETags verbatim. Maximum decoded object 7 MiB, request 10 MiB. Assets are create-only. Document PUT also requires `deleted` (boolean) and `assets` (up to 128 encrypted digests, empty on deletion). These declarations are untrusted hints: clients must verify the authenticated tombstone or complete asset set and lengths independently. The server cannot extract references from ciphertext. Send no plaintext, titles, logical paths, or keys for decryption.

On timeout or 5xx retain and retry the identical encrypted request. An identical published candidate succeeds without rewriting. On 409/412 preserve the draft and reload; a generation change requires rediscovery. On 401/403/426 stop and refresh authentication or capability. A missing known head, regression, or divergent same revision fails closed. Never discard a previously verified cache on a partial scan.

The catalog is derived from S3 on GET and PUT under an owner lock. Recovery from S3 alone uses section 5. Before any future cutover drain old signed URLs, verify the source and staged inventory, then atomically advance the generation and bind the capability. No promotion endpoint is provided.
