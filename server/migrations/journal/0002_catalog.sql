-- Revision log and item catalog. The catalog holds no title, text or envelope:
-- only types, dates, object keys and the few plaintext flags a server gate needs.
CREATE TABLE vault_revisions (
  uid                text NOT NULL REFERENCES journal_accounts(uid) ON DELETE CASCADE,
  storage_generation integer NOT NULL,
  revision           bigint NOT NULL,
  predecessor        bigint NOT NULL,
  operation_id       uuid NOT NULL,
  manifest_key       text NOT NULL,
  manifest_sha256    text NOT NULL,
  device_id          text NOT NULL,
  item_count         integer NOT NULL,
  response           jsonb NOT NULL,
  committed_at       timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (uid, storage_generation, revision),
  UNIQUE (uid, operation_id)
);

-- item_id uses the "C" collation so the timeline and change order is plain byte
-- order on every host, whatever the database locale is.
CREATE TABLE vault_items (
  uid          text NOT NULL REFERENCES journal_accounts(uid) ON DELETE CASCADE,
  item_id      text COLLATE "C" NOT NULL,
  item_type    text NOT NULL,
  parent_id    text,
  entry_type   text,
  created_at   timestamptz NOT NULL,
  updated_at   timestamptz NOT NULL,
  revision     bigint NOT NULL,
  deleted      boolean NOT NULL DEFAULT false,
  segment_key  text NOT NULL,
  refs         jsonb NOT NULL DEFAULT '[]',
  flags        jsonb NOT NULL DEFAULT '{}',
  PRIMARY KEY (uid, item_id)
);
CREATE INDEX vault_items_timeline ON vault_items (uid, item_type, created_at DESC, item_id DESC) WHERE NOT deleted;
CREATE INDEX vault_items_changes  ON vault_items (uid, revision, item_id);
CREATE INDEX vault_items_parent   ON vault_items (uid, parent_id) WHERE parent_id IS NOT NULL;
