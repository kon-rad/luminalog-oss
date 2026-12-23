-- No transcript, account ID, raw session ID or timestamps.
CREATE TABLE persona_popularity (
  persona_id text NOT NULL,
  conversation_digest bytea NOT NULL,
  words bigint NOT NULL CHECK (words >= 0),
  PRIMARY KEY (persona_id, conversation_digest)
);
