-- An explicit snapshot, independent of library sync. Never store the decryption key.
CREATE TABLE meeting_shares (
    user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    meeting_id TEXT NOT NULL,
    slug TEXT NOT NULL UNIQUE,
    ciphertext TEXT NOT NULL,
    expires_at INTEGER NOT NULL,
    PRIMARY KEY (user_id, meeting_id)
);
CREATE INDEX meeting_shares_expiry ON meeting_shares(expires_at);
