DELETE FROM idempotency_keys;
ALTER TABLE idempotency_keys ADD COLUMN expires_at TIMESTAMPTZ NOT NULL DEFAULT NOW() + INTERVAL '24 hours';
CREATE INDEX idx_idempotency_keys_expires_at ON idempotency_keys (expires_at);
