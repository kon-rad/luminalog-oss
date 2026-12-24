# Argo Private AI Journal repository

## Journal storage

Use the encrypted S3 portable vault for entries, attachments, conversations, call recordings, reports and memories. PostgreSQL owns the catalog, revisions and migration state. Firebase Authentication identifies the account. A missing account, failed request or locked key must never select Firestore or create a replacement journal.

Treat Firestore journal content as a legacy source. Preserve originals and restrict migration to the authenticated owner after unlock. Require a verified key, matching counts, readable samples, complete media references and a final reconciliation before switching. Keep normal writes disabled until the catalog confirms the vault. Never introduce Firestore or Firebase Storage as a fallback. Existing account and operational dependencies still need retirement.

The active clients export Markdown. The new reference protocol in `packages/argo-vault/spec/markdown-v1.md` specifies one encrypted Markdown document per entry and per whole conversation, with linked encrypted binary assets. Keep activation separate until clients negotiate the protocol and recovery is verified. Encrypted S3 segments and encrypted per-item files are distinct storage formats. Never infer file mode from vault membership.

This repository, `kon-rad/luminalog-oss`, contains the Argo Private AI Journal iOS app, the https://myargoquest.com website and their API.

- `ios/`: native SwiftUI iOS app.
- `macos/`: native SwiftUI macOS app (Universal Purchase with `ios/`, sharing core sources; keep both targets green when editing shared `ios/LuminaLog/` code).
- `web/`: Next.js website and authenticated web journal at myargoquest.com.
- `server/`: Express API used by the clients.

Read component documentation before making changes. Preserve compatibility with released iOS clients and protect journal data. Verify the affected user path with appropriate checks before describing a change as complete.

Keep private project notes, research, plans, build records and production configuration in the private parent workspace, outside this public repository. Never commit credentials, private journal content or private infrastructure details here. Use the owner’s established release procedure for deployments.

AI models are chosen by the API, not the iOS build: the server config names the model (for example `HANDWRITING_MODEL`), the app sends `models=server` and accepts whatever model and prompt ID the API reports. Change a model with an API release. Builds that do not send `models=server` stay pinned to the old model.

Support iPhone Duo by adapting SwiftUI views to the current window, preserving drafts and navigation across resizing, and checking compact and expanded layouts.
