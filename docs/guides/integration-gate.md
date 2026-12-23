# Integration gate results

Qualification of the combined R1-R2 change set for [issue #10](https://github.com/kefyusuf/kemalcr-starter/issues/10), run on 2026-12-23 with PostgreSQL 16 and Redis 7 in isolated Docker Compose projects. The first run used `d29a880`. The upgrade, contract and interruption checks were run on `983229f`, which adds migration 017.

| Check | Result |
|---|---|
| Full spec suite, one process, default settings | Pass: 309 examples, 0 failures |
| Format check | Pass |
| Live requests and responses against `openapi/openapi.yaml` | **Fail** on `983229f`: server errors, missing validation and undocumented responses. Fixed in [issue #19](https://github.com/kefyusuf/kemalcr-starter/issues/19), details below |
| Process killed during idempotent requests | Pass, details below |
| Fresh migration, readiness, version, authenticated journey and event processing in the release image | Pass: `scripts/smoke-release` |
| Upgrade from `v0.1.0` | Pass, details below |
| Application rollback to `v0.1.0` after the down migration of 017 | Pass: sign-in, API key read, product creation and idempotent replay work |
| Restore of a pre-upgrade `pg_dump`, then migration | Pass: restored rows were identical |
| SIGTERM during event processing | Pass: exit code 0; nothing lost after restart |
| Duplicate email, organization slug or product SKU | **Fail**: HTTP 500 instead of 409 on `d29a880`; fixed afterwards in [issue #15](https://github.com/kefyusuf/kemalcr-starter/issues/15) |

## Upgrade from v0.1.0

The database was created and filled by the `v0.1.0` release image, then stopped with pending, abandoned and dead-lettered events left behind.

- Migrations 015, 016 and 017 applied in order. 017 removed the stored idempotency keys as documented. A second run was a no-op, and existing rows were unchanged.
- An access token, refresh token, password and API key issued by `v0.1.0` kept working.
- Pending and abandoned events were processed, each with one audit row. The dead-lettered event could be requeued with the operator token only.
- Events stored before the upgrade were not sent to tenant webhooks, as documented in [webhook isolation](../architecture/webhooks.md).
- An existing webhook URL on a private address stopped receiving deliveries, as documented in [webhook egress](webhook-egress.md). Its new events end up in the dead-letter queue.

Rolling back the application restores the old behavior: `v0.1.0` sent a global event to a tenant webhook during this test. Restore a backup instead of running the down migrations if data has to go back.

## Contract check

All 44 operations of the release image were called with valid requests and with requests that break the documented schema, without credentials and as another tenant. Each status and body was compared with the contract.

The first run found 500 responses for missing resources, unknown routes and invalid paging values, product updates with a negative price, and list responses that differed from the contract. After the fix, 284 requests showed no difference and no server error.

These differences are deliberate:

- `null` in an optional request field counts as a missing field.
- Sign-in and password reset do not check the email format. An unknown address gets the same answer as before.

## Interrupted requests

Organization creation, invitation, API key creation and token refresh were stopped together while their transactions were open.

| Interruption | State after restart | Retry with the same key |
|---|---|---|
| SIGKILL before the commit | Nothing was written | Each operation ran once |
| SIGKILL while PostgreSQL was committing | Each operation was applied once | The recorded response was replayed |
| SIGTERM before the commit | Nothing was written, exit code 0 | Each operation ran once |

A retry within 30 seconds returned 409 until the Redis lock expired. SIGTERM does not wait for running requests, so clients see a closed connection.

## Shutdown and recovery

Kemal handles SIGTERM by closing the server and exiting. The publisher does not drain its batch. With 1,500 queued events, the stopped process left 35 claimed and 1,400 pending. After a restart all 1,500 were dispatched, each with exactly one audit row. Claimed events wait for the 30-second stale-claim threshold before they are retried.

## Logging `Channel::ClosedError`

This diagnostic only affected specs. Crystal runs specs in an `at_exit` hook, after the log dispatcher has been closed, so the background publisher failed on its first log line. The application no longer starts that publisher when `KEMAL_ENV=test`; specs drive their own. The release image did not log this error.

## Not covered

- Successful webhook delivery to a public HTTPS endpoint from the release image
- Load, multiple publishers and dependency restarts
- A published image: the tested image was built locally and not pushed
