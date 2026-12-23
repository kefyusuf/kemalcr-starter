# Idempotency Architecture

Idempotency currently protects `POST /v1/organizations`, `POST /v1/organizations/:organization_id/invitations`, `POST /v1/auth/refresh`, and `POST /v1/organizations/:organization_id/api-keys`.

## Request Identity

- Idempotent requests are activated only when the `Idempotency-Key` header is present.
- The request scope is derived from the authenticated actor, the HTTP method, and the route scope.
- For `POST /v1/auth/refresh`, actor identity is derived from the refresh token claims before the business operation runs.
- The request fingerprint is a SHA-256 digest of method, route scope, actor identity, organization ID for organization routes, and the normalized JSON body. Reusing a key for another organization is a conflict.

## Request States

| State | What is stored | Same key, same payload | Same key, other payload |
|---|---|---|---|
| New or expired | Nothing, or an expired row | Runs the operation | Runs the operation |
| Running | A Redis lock and an uncommitted row | `409 Conflict` | `409 Conflict` |
| Completed | A committed row with the response | Replays the status and body | `409 Conflict` |
| Failed or interrupted | Nothing | Runs the operation | Runs the operation |

The key, the business change, its outbox event and the recorded response are written in one PostgreSQL transaction. They commit or roll back together, so a retry never repeats a committed change and never finds a half-finished key. This holds for all four endpoints.

Session family revocation after refresh token reuse is written outside that transaction on purpose. It has to survive the rejected request.

## Lock and Recovery

- Redis holds a 30-second lock per key so that a concurrent duplicate gets an immediate `409 Conflict`. Each lock has an owner token, and a request only releases its own lock.
- Correctness does not depend on the lock. If it expires while the first request is still running, a second request waits on the unique key in PostgreSQL and then replays the first response, or runs the operation if the first one rolled back.
- If the process stops during a request, PostgreSQL rolls the transaction back. The Redis lock can block a retry for up to 30 seconds.
- If the connection is lost during the commit, the client cannot know the outcome. A retry with the same key replays the response if the commit succeeded and runs the operation otherwise.

| Dependency | Behavior |
|---|---|
| Redis unavailable | A new key fails closed with `409 Conflict` and nothing is written. A completed key is still replayed |
| PostgreSQL unavailable | The request fails and nothing is written |

## Retention and Confidentiality

- A completed response can be replayed for 24 hours. After that the key counts as new.
- Every application instance removes expired rows at startup and then hourly.
- Responses can contain API key secrets and session tokens, so bodies are encrypted with AES-256-CBC and authenticated with HMAC-SHA256. Keys are derived from `PASSWORD_PEPPER`, and each value is bound to its row.
- If a body cannot be decrypted, for example after `PASSWORD_PEPPER` changed, the request returns `409 Conflict`. The operation is not repeated.
- Encryption protects a leaked database or backup. It does not protect against someone who also has the application secrets.

## Upgrade and Rollback

Stop every old instance, apply migration `017_expire_idempotency_keys`, then start the new version. The migration deletes all stored keys, because older rows hold unencrypted responses with no expiry. A client that retries a pre-upgrade request afterwards runs it again. Backups taken before the upgrade still contain the old rows.

Older versions would return an encrypted body to the client as is. When rolling back, stop the new version and run the down migration, which also deletes the stored keys, before starting the old one.

## Limits

- Only database effects are covered. Webhook delivery and email are at least once.
- An idempotent request uses a second database connection for its permission checks. Allow for this when setting `max_pool_size` in `DATABASE_URL`.
