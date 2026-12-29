ALTER TABLE journal_accounts ADD COLUMN markdown_generation integer,
  ADD CONSTRAINT markdown_binding CHECK (markdown_generation IS NULL OR
    (markdown_generation = storage_generation AND storage_generation > 0 AND
     backend = 'vault' AND storage_kind IS NOT DISTINCT FROM 'argo_s3' AND
     vault_id IS NOT NULL AND NOT file_mode AND min_format_version = 3 AND
     migration_state IN ('none','switched')));

CREATE TABLE vault_markdown_heads (
  uid text NOT NULL REFERENCES journal_accounts(uid) ON DELETE CASCADE,
  generation integer NOT NULL,
  address text NOT NULL CHECK (address ~ '^[0-9a-f]{64}$'),
  revision bigint NOT NULL CHECK (revision > 0),
  etag text NOT NULL,
  deleted boolean NOT NULL,
  PRIMARY KEY (uid, generation, address)
);
ALTER TABLE vault_markdown_heads ENABLE ROW LEVEL SECURITY;
ALTER TABLE vault_markdown_heads FORCE ROW LEVEL SECURITY;
CREATE POLICY owner_markdown ON vault_markdown_heads USING (uid = current_setting('app.uid', true));
