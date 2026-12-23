DELETE FROM idempotency_keys;
DROP INDEX idx_idempotency_keys_expires_at;
ALTER TABLE idempotency_keys DROP COLUMN expires_at;
