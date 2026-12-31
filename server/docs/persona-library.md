# Companion library

The same explicit tool serves the AI clone and every available persona in hosted chat and voice. Sign-in, credits, consent, conversation ownership, persona visibility and sharing flags still apply. A hosted conversation needs a separate book grant. Live and temporary calls are excluded. Library commands return extractive text in the normal SSE delta, without running a completion, web search or exchange recorder. The server excludes tagged library replies and commands from later conversation history. Clients should treat the result as plain text and exclude it from indexing, logging and automatic context collection.

## Install locally

Use Node 22, Python 3 and a dedicated PostgreSQL database. Check out [Zovo](https://github.com/kon-rad/zovo/tree/2e1b1bdc3b6c8c1b513cde42b971074a8b4eb355/packages/book-retrieval) at the linked revision. Apply only the up section of its app/db/migrations/1756000023200_library.sql. The connection role must be able to assume sb_book_worker. Keep this database separate from journal storage. From packages/book-retrieval run the following commands.

```sh
npm ci
npx tsc --target es2022 --module nodenext --strict --skipLibCheck index.ts --outDir compiled
cp extract.py compiled/
```

Keep compiled under the package's ESM manifest. Set BOOK_CORE_PATH to the absolute path of compiled/index.js, BOOK_DATABASE_URL to the dedicated connection string and BOOK_GRANTS_FILE to a private file outside any checkout. The server must have read-only access to the code and policy. Leave these settings absent to disable reads.

Use the package's Library.import with a new UUID scope and random 32-byte key per owner. Only import authorized material. A trusted operator must verify territory and display rights and select permitted revisions before issuing grants. Restrict the grant file to the service account, replace it atomically and remove expired or withdrawn grants. Never send the file to a client. It is a JSON array with one object per authorized combination.

| Field | Value |
|---|---|
| uid, chatId, personaId | Exact authenticated account, durable conversation and speaker IDs. Use ai-clone for the clone. |
| scope, key | Owner UUID and standard base64 of the 32 bytes used during import |
| expires | Expiration in Unix milliseconds |
| revisions | One to eight selected import UUIDs |
| operations | Array drawn from catalog, read, search and summary. Search and summary also require read. |

## Examples

Replace REV with the exact revision from the list, ANCHOR with a contents entry and TOKEN with the signed value after cite. Byte offsets are UTF-8, zero-based and end-exclusive within one section.

- library list
- library list Pier
- library contents REV
- library read REV:10:26
- library quote REV Blue lamps
- library cite TOKEN
- library summary REV ANCHOR
- library summary REV
- library ask Which lamps shine?

Questions use lexical retrieval across selected works. Summaries show chunk coverage. Responses above 16 KiB, missing editions, disallowed operations and expired or ambiguous grants return unavailable. Use a narrower chapter or range. Citations bind the original grant and exact passage. Resolving one checks the current grant and active edition again.

## Integration test

Use a disposable database only. Apply the library migration above and server/migrations/journal/0008_personas.sql. Set TEST_BOOK_CORE and TEST_BOOK_DATABASE to the compiled entry and disposable connection string. Run npm ci and npx vitest run src/routes/library.test.ts from server. The test seeds Kai, imports synthetic texts and exercises both Express routers over loopback. It substitutes authentication, billing, consent and the vault catalog. It rejects any completion call. The database test skips without both test settings.
