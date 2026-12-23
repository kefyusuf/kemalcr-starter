# Integration gate results

Qualification of the combined R1-R2 change set for [issue #10](https://github.com/kefyusuf/kemalcr-starter/issues/10), run on 2026-12-23 against `d29a880` with PostgreSQL 16 and Redis 7 in isolated Docker Compose projects.

| Check | Result |
|---|---|
| Full spec suite, one process, default settings | Pass: 309 examples, 0 failures |
| Format check | Pass |
| Route list against `openapi/openapi.yaml` | Pass: all 44 method and path pairs match. Request and response schemas were not compared |
| Fresh migration, readiness, version, authenticated journey and event processing in the release image | Pass: `scripts/smoke-release` |
| Upgrade from `v0.1.0` | Pass, details below |
| Application rollback to `v0.1.0` on the migrated schema | Pass: sign-in, API key read and product creation work |
| Restore of a pre-upgrade `pg_dump`, then migration | Pass: restored rows were identical |
| SIGTERM during event processing | Pass: exit code 0; nothing lost after restart |
| Duplicate email, organization slug or product SKU | **Fail**: HTTP 500 instead of 409 on `d29a880`; fixed afterwards in [issue #15](https://github.com/kefyusuf/kemalcr-starter/issues/15) |

## Upgrade from v0.1.0

The database was created and filled by the `v0.1.0` release image, then stopped with pending, abandoned and dead-lettered events left behind.

- Migrations 015 and 016 applied in order. A second run was a no-op, and existing rows were unchanged.
- An access token, refresh token, password and API key issued by `v0.1.0` kept working.
- Pending and abandoned events were processed, each with one audit row. The dead-lettered event could be requeued with the operator token only.
- Events stored before the upgrade were not sent to tenant webhooks, as documented in [webhook isolation](../architecture/webhooks.md).
- An existing webhook URL on a private address stopped receiving deliveries, as documented in [webhook egress](webhook-egress.md). Its new events end up in the dead-letter queue.

Rolling back the application restores the old behavior: `v0.1.0` sent a global event to a tenant webhook during this test. Restore a backup instead of running the down migrations if data has to go back.

## Shutdown and recovery

Kemal handles SIGTERM by closing the server and exiting. The publisher does not drain its batch. With 1,500 queued events, the stopped process left 35 claimed and 1,400 pending. After a restart all 1,500 were dispatched, each with exactly one audit row. Claimed events wait for the 30-second stale-claim threshold before they are retried.

## Logging `Channel::ClosedError`

This diagnostic only affected specs. Crystal runs specs in an `at_exit` hook, after the log dispatcher has been closed, so the background publisher failed on its first log line. The application no longer starts that publisher when `KEMAL_ENV=test`; specs drive their own. The release image did not log this error.

## Not covered

- Request and response schemas against the OpenAPI contract
- Successful webhook delivery to a public HTTPS endpoint from the release image
- Load, multiple publishers and dependency restarts
- A published image: the tested image was built locally and not pushed
