-- Personas catalogue, per-user favorites and per-user conversation stats in Postgres.
-- No persona data is stored in Firebase.
--
-- `personas` is a shared catalogue (no uid column). Per-user tables enforce row
-- level security on app.uid and are deleted on account deletion.

CREATE TABLE personas (
  id              text PRIMARY KEY,
  name            text NOT NULL,
  tagline         text NOT NULL,
  description     text NOT NULL,
  backstory       jsonb NOT NULL DEFAULT '[]',
  category        text NOT NULL,
  tags            jsonb NOT NULL DEFAULT '[]',
  kind            text NOT NULL,
  gender          text NOT NULL CHECK (gender IN ('female', 'male', 'nonbinary')),
  is_fictional    boolean NOT NULL,
  age_gate        boolean NOT NULL DEFAULT false,
  system_prompt   text NOT NULL,
  opening_line    text NOT NULL,
  image_prompt    text NOT NULL DEFAULT '',
  avatar_url      text,
  thumbnail       text,
  images          jsonb NOT NULL DEFAULT '[]',
  credits         jsonb NOT NULL DEFAULT '[]',
  voice_id        text NOT NULL,
  voice_provider  text NOT NULL DEFAULT 'kokoro',
  review_required boolean NOT NULL DEFAULT false,
  visible         boolean NOT NULL DEFAULT true,
  sort_order      integer NOT NULL DEFAULT 0,
  version         integer NOT NULL DEFAULT 1,
  chat_count      integer NOT NULL DEFAULT 0,
  rating_count    integer NOT NULL DEFAULT 0,
  rating_sum      integer NOT NULL DEFAULT 0,
  created_at      timestamptz NOT NULL DEFAULT now(),
  updated_at      timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX personas_visible_order ON personas (sort_order, id) WHERE visible AND NOT review_required;

CREATE TABLE persona_favorites (
  uid        text NOT NULL,
  persona_id text NOT NULL REFERENCES personas(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (uid, persona_id)
);

CREATE TABLE persona_conversation_stats (
  uid        text NOT NULL,
  chat_id    text NOT NULL,
  persona_id text NOT NULL REFERENCES personas(id) ON DELETE CASCADE,
  rating     integer CHECK (rating IS NULL OR (rating BETWEEN 1 AND 5)),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (uid, chat_id)
);

ALTER TABLE persona_favorites          ENABLE ROW LEVEL SECURITY;
ALTER TABLE persona_conversation_stats ENABLE ROW LEVEL SECURITY;
ALTER TABLE persona_favorites          FORCE ROW LEVEL SECURITY;
ALTER TABLE persona_conversation_stats FORCE ROW LEVEL SECURITY;

CREATE POLICY owner_persona_favorites ON persona_favorites
  USING (uid = current_setting('app.uid', true))
  WITH CHECK (uid = current_setting('app.uid', true));

CREATE POLICY owner_persona_conversation_stats ON persona_conversation_stats
  USING (uid = current_setting('app.uid', true))
  WITH CHECK (uid = current_setting('app.uid', true));
