-- Migration run records, then row level security on every per-user table.
-- checkpoint and the count columns hold IDs and numbers only.
CREATE TABLE vault_migration_runs (
  uid          text NOT NULL REFERENCES journal_accounts(uid) ON DELETE CASCADE,
  run_id       uuid NOT NULL,
  state        text NOT NULL,
  checkpoint   jsonb NOT NULL DEFAULT '{}',
  source_counts jsonb,
  vault_counts  jsonb,
  error        text,
  started_at   timestamptz NOT NULL DEFAULT now(),
  updated_at   timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (uid, run_id)
);

ALTER TABLE journal_accounts     ENABLE ROW LEVEL SECURITY;
ALTER TABLE vault_revisions      ENABLE ROW LEVEL SECURITY;
ALTER TABLE vault_items          ENABLE ROW LEVEL SECURITY;
ALTER TABLE vault_migration_runs ENABLE ROW LEVEL SECURITY;

-- FORCE applies the policies to the table owner too, so a runtime role that also
-- owns the tables is still confined to its own rows. A superuser or a role with
-- BYPASSRLS skips row security regardless: the API must not connect as one.
ALTER TABLE journal_accounts     FORCE ROW LEVEL SECURITY;
ALTER TABLE vault_revisions      FORCE ROW LEVEL SECURITY;
ALTER TABLE vault_items          FORCE ROW LEVEL SECURITY;
ALTER TABLE vault_migration_runs FORCE ROW LEVEL SECURITY;

CREATE POLICY owner_accounts  ON journal_accounts     USING (uid = current_setting('app.uid', true));
CREATE POLICY owner_revisions ON vault_revisions      USING (uid = current_setting('app.uid', true));
CREATE POLICY owner_items     ON vault_items          USING (uid = current_setting('app.uid', true));
CREATE POLICY owner_runs      ON vault_migration_runs USING (uid = current_setting('app.uid', true));
