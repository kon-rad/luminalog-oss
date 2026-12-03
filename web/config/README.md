# Provider model catalogs

`venice-models.json` is the shared public text-model snapshot for the iOS and web Venice dropdowns. It contains model IDs, display names, provider-reported privacy, a source URL and a checked timestamp. It contains no credentials.

Refresh from the repository root with Node.js 20 or newer:

```sh
node scripts/refresh-venice-models.mjs
node --test scripts/refresh-venice-models.test.mjs
```

The refresh uses Venice’s public `GET /models?type=text`, without authentication or journal content. It excludes offline and non-text models, rejects empty/invalid/duplicate catalogs, and replaces the file atomically only after validation. A failed request leaves the previous file unchanged. Review and commit the updated JSON periodically; this command does not schedule a background job.

The source file lives at `web/config/venice-models.json` so it stays inside the Next.js build root. Both clients consume this single file. The web imports this file directly. XcodeGen adds the same file to the iOS resource bundle through `ios/project.yml`. Updating the bundled snapshot requires a new client build. The existing **Load models** control can obtain a current account-specific list immediately through Argo; a successful account list replaces the public snapshot, including an empty list. Account access can differ from the public catalog. Catalog listing does not prove inference access.

A saved model absent from a later list stays selected with a “not listed” label. The catalog never silently changes a saved model or the provider’s inference routing.

Sources: [Venice model API](https://docs.venice.ai/api-reference/endpoint/models/list), [text model documentation](https://docs.venice.ai/models/text).
