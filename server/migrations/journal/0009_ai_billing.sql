-- Values in credits, with enough precision for one cached token.
CREATE TABLE ai_wallet (
  uid text PRIMARY KEY,
  tier text NOT NULL DEFAULT 'free',
  starts bigint NOT NULL DEFAULT 0,
  ends bigint NOT NULL DEFAULT 0,
  event_ms bigint NOT NULL DEFAULT 0,
  allowance numeric(22,12) NOT NULL DEFAULT 0,
  spent numeric(22,12) NOT NULL DEFAULT 0,
  automatic numeric(22,12) NOT NULL DEFAULT 0,
  purchased numeric(22,12) NOT NULL DEFAULT 0,
  legacy boolean NOT NULL DEFAULT false
);
CREATE TABLE ai_grant (
  store_key text PRIMARY KEY,
  uid text NOT NULL REFERENCES ai_wallet ON DELETE CASCADE,
  sku text NOT NULL,
  reason text NOT NULL,
  amount numeric(22,12) NOT NULL,
  at_ms bigint NOT NULL
);
CREATE TABLE ai_hold (
  id uuid PRIMARY KEY,
  uid text NOT NULL REFERENCES ai_wallet ON DELETE CASCADE,
  operation text,
  period bigint NOT NULL,
  included numeric(22,12) NOT NULL,
  extra numeric(22,12) NOT NULL,
  expires timestamptz NOT NULL,
  UNIQUE(uid,operation)
);
CREATE INDEX ai_hold_active ON ai_hold(uid,expires);
CREATE TABLE ai_usage (
  id uuid PRIMARY KEY,
  uid text NOT NULL REFERENCES ai_wallet ON DELETE CASCADE,
  at_ms bigint NOT NULL,
  feature text NOT NULL,
  origin text NOT NULL,
  model text,
  version text NOT NULL,
  measurements jsonb NOT NULL,
  included numeric(22,12) NOT NULL,
  extra numeric(22,12) NOT NULL
);
CREATE INDEX ai_usage_history ON ai_usage(uid,at_ms DESC);
