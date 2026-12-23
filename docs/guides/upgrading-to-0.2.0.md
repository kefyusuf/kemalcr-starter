# Upgrading from 0.1.0 to 0.2.0

This upgrade needs a short stop of the application. Old and new instances must not run together: old publishers bypass the new event claims, and old instances cannot read the new idempotency records.

## Before you start

- Back up the database. A backup taken before this upgrade contains idempotency responses in plain text, including API key secrets and session tokens. Protect or delete it accordingly.
- Set `OPERATOR_TOKEN` to a random secret if you use `/events/*` or `/rbac/*`. Without it these routes return 401. Clients send it in the `X-Operator-Token` header. See [operator access](operator-access.md).
- Check that `PASSWORD_PEPPER` is a real secret. It now also protects recorded idempotency responses. Do not change it during the upgrade: existing passwords, sessions and API keys depend on it.
- Move webhook endpoints to public HTTPS addresses on port 443. Deliveries to other addresses fail. See [webhook egress](webhook-egress.md).
- Review clients against the API changes below.

## Upgrade

1. Stop every running instance.
2. Run `./migrate up` from the new image.
3. Start the new version with the same image.
4. Check `/ready` and `/version`, then sign in and create a record.

| Migration | Effect |
|---|---|
| `015_add_event_organization_id` | Adds the owning organization to events. Existing events keep an empty value and are not sent to webhooks |
| `016_scope_processed_events_to_consumer` | Records processed events per consumer. Existing rows are kept |
| `017_expire_idempotency_keys` | Deletes all stored idempotency keys and adds a 24-hour expiry. A request from before the upgrade runs again if it is retried |

## API changes for clients

| Request | 0.1.0 | 0.2.0 |
|---|---|---|
| `/events/*` and `/rbac/*` | Open, or a tenant sign-in | `X-Operator-Token` required, otherwise 401 |
| Duplicate email, organization slug or product SKU | 500 | 409 `REQUEST_CONFLICT` |
| Missing product, webhook or dead letter; unknown route | 500 | 404 `NOT_FOUND` |
| Invalid `limit` or `offset`; text with a NUL character; unknown permission | 500 | 422 `VALIDATION_ERROR` |
| Product update with a negative price, blank name or a status other than `active` or `archived` | Accepted | 422 |
| Registration without a valid email address | Accepted | 422 |
| Checkout with a blank or non-HTTP return URL | Accepted | 422 |
| Organization or membership read without credentials | 403 | 401 |
| Same `Idempotency-Key` for another organization | Replayed the first response | 409 |
| Same `Idempotency-Key` after 24 hours | Replayed the first response | Runs as a new request |

Successful response formats did not change. The OpenAPI file described lists, `/v1/me` and API keys incorrectly in 0.1.0, so regenerate clients that were generated from it.

Webhook bodies have an additional top-level `organization_id`. The signature covers the whole body as before.

## Rollback

1. Stop the new version.
2. Run `./migrate down` once from the new image. It reverts only 017 and deletes the stored idempotency keys. Without this step the old version returns encrypted text to clients that retry a request.
3. Keep migrations 015 and 016. The old version works with them.
4. Start the old version.

The old version also brings back its earlier webhook, operator access and event handling behavior. Restrict those routes and outbound traffic at the network until you upgrade again.

## Test coverage

The [integration gate](integration-gate.md) lists what was tested and what was not. Delivery to a public HTTPS webhook, load, multiple publishers and dependency restarts have not been tested.
