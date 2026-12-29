-- See docs/SYNC.md.
-- Two-way sync (docs/SYNC.md): `rev` only goes up within an account, so a device can ask for "everything after N".
ALTER TABLE documents ADD COLUMN rev INTEGER NOT NULL DEFAULT 0;
-- `pk` is already unique, so existing rows get distinct revisions. No indexed text changes, but the
-- full-text triggers fire on every UPDATE; that only rewrites the same entries.
UPDATE documents SET rev = pk;
-- Not UNIQUE: until the new code is deployed, the old code still inserts rows with rev 0.
CREATE INDEX documents_user_rev ON documents(user_id, rev);

-- One-time sign-in codes for apps. Only the SHA-256 (hex) of the code is stored.
CREATE TABLE app_codes (
  code_hash  TEXT PRIMARY KEY,
  user_id    TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  challenge  TEXT NOT NULL,
  expires_at INTEGER NOT NULL
);
CREATE INDEX app_codes_expiry ON app_codes(expires_at);
