# Argo Private AI Journal repository

Argo Journal uses Firebase only for Authentication. Store journal content, files, images and assets in S3 and structured data and indexes in PostgreSQL. Never add Firestore or Firebase Storage reads, writes or fallbacks outside the one-time legacy migration.

This repository, `kon-rad/luminalog-oss`, contains the Argo Private AI Journal iOS app, the https://myargoquest.com website and their API.

- `ios/`: native SwiftUI iOS app.
- `web/`: Next.js website and authenticated web journal at myargoquest.com.
- `server/`: Express API used by the clients.

Read component documentation before making changes. Preserve compatibility with released iOS clients and protect journal data. Verify the affected user path with appropriate checks before describing a change as complete.

Keep private project notes, research, plans, build records and production configuration in the private parent workspace, outside this public repository. Never commit credentials, private journal content or private infrastructure details here. Use the owner’s established release procedure for deployments.

AI models are chosen by the API, not the iOS build: the server config names the model (for example `HANDWRITING_MODEL`), the app sends `models=server` and accepts whatever model and prompt ID the API reports. Change a model with an API release. Builds that do not send `models=server` stay pinned to the old model.

Support iPhone Duo by adapting SwiftUI views to the current window, preserving drafts and navigation across resizing, and checking compact and expanded layouts.
