-- Account state for the portable journal vault. One row per user who has started
-- a vault migration. A user with no row is still on Firestore.
CREATE TABLE IF NOT EXISTS schema_migrations (name text PRIMARY KEY, applied_at timestamptz NOT NULL DEFAULT now());

CREATE TABLE journal_accounts (
  uid                text PRIMARY KEY,
  backend            text NOT NULL DEFAULT 'firestore' CHECK (backend IN ('firestore','vault')),
  migration_state    text NOT NULL DEFAULT 'none'
                     CHECK (migration_state IN ('none','copying','verifying','fenced','switched','rolled_back','failed')),
  storage_generation integer NOT NULL DEFAULT 0,
  storage_kind       text CHECK (storage_kind IN ('argo_s3','user_s3')),
  vault_id           uuid,
  head_revision      bigint NOT NULL DEFAULT 0,
  head_manifest_sha256 text,
  writes_paused      boolean NOT NULL DEFAULT false,
  min_format_version integer NOT NULL DEFAULT 1,
  first_vault_write_at timestamptz,
  created_at         timestamptz NOT NULL DEFAULT now(),
  updated_at         timestamptz NOT NULL DEFAULT now()
);
