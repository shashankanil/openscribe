-- Two-way sync (docs/SYNC.md). `rev` only goes up within an account, so a device can ask for "everything after N".
-- The Worker from before this migration keeps working on the new schema, so a rollback doesn't need to undo it.
ALTER TABLE documents ADD COLUMN rev INTEGER NOT NULL DEFAULT 0;
-- 1 once a device that sends `baseRev` has written the document. Uploads without `baseRev` can't replace it then.
ALTER TABLE documents ADD COLUMN two_way INTEGER NOT NULL DEFAULT 0;

-- The full-text trigger would re-index every document for this update, which can pass D1's 30 seconds.
-- None of the indexed columns change, so leave the index alone and put the trigger back as it was in 0001.
DROP TRIGGER documents_au;
-- `pk` is unique, so existing rows get distinct revisions. A date from a device with a fast clock would block edits.
UPDATE documents SET rev = pk, updated_at = MIN(updated_at, unixepoch() * 1000);
CREATE TRIGGER documents_au AFTER UPDATE ON documents BEGIN
  INSERT INTO documents_fts (documents_fts, rowid, title, body, summary, transcript, tags, action_items)
  VALUES ('delete', old.pk, old.title, old.body, old.summary, old.transcript, old.tags, old.action_items);
  INSERT INTO documents_fts (rowid, title, body, summary, transcript, tags, action_items)
  VALUES (new.pk, new.title, new.body, new.summary, new.transcript, new.tags, new.action_items);
END;

-- Not UNIQUE: until the new code is deployed, the old code still inserts rows with rev 0.
CREATE INDEX documents_user_rev ON documents(user_id, rev);

-- Tokens issued before this went through an openscribe:// link, which another app could have caught. They were only
-- ever good for uploading, and stay that way. Tokens from a one-time code may also download.
ALTER TABLE app_tokens ADD COLUMN can_read INTEGER NOT NULL DEFAULT 0;

-- One-time sign-in codes for apps. Only the SHA-256 (hex) of the code is stored.
CREATE TABLE app_codes (
  code_hash  TEXT PRIMARY KEY,
  user_id    TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  challenge  TEXT NOT NULL,
  expires_at INTEGER NOT NULL
);
CREATE INDEX app_codes_expiry ON app_codes(expires_at);
