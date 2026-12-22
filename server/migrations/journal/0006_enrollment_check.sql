-- Encrypted owner check for accounts with no journal ciphertext yet.
ALTER TABLE journal_accounts ADD COLUMN enrollment_check jsonb;
