-- Opt in per account only after its old clients have drained their queues.
ALTER TABLE journal_accounts ADD COLUMN file_mode boolean NOT NULL DEFAULT false,
  ADD CONSTRAINT file_mode_requires_v2 CHECK (NOT file_mode OR
    (min_format_version = 2 AND backend = 'vault' AND storage_kind = 'argo_s3' AND vault_id IS NOT NULL));

-- Durable encrypted outbox. One slot per item, emptied after S3 acknowledges.
ALTER TABLE vault_items ADD COLUMN pending_file bytea;
CREATE TABLE vault_file_receipts (
  uid text NOT NULL REFERENCES journal_accounts(uid) ON DELETE CASCADE,
  operation_id uuid NOT NULL,
  generation integer NOT NULL,
  item_ids text[] NOT NULL,
  cursor bigint NOT NULL,
  PRIMARY KEY(uid, operation_id)
);
ALTER TABLE vault_file_receipts ENABLE ROW LEVEL SECURITY;
ALTER TABLE vault_file_receipts FORCE ROW LEVEL SECURITY;
CREATE POLICY owner_receipts ON vault_file_receipts USING (uid = current_setting('app.uid', true));
