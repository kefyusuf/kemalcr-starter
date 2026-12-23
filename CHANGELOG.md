# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.2.0] - 2026-12-23

This release changes API behavior and needs a stop of all running instances. Follow [Upgrading from 0.1.0 to 0.2.0](docs/guides/upgrading-to-0.2.0.md).

### Security
- Platform operator routes (`/events/*`, `/rbac/*`) require a dedicated `OPERATOR_TOKEN` and stay disabled without it (#3)
- Webhooks receive only events of their own organization (#2)
- Webhook deliveries go only to validated public HTTPS addresses on port 443 and do not follow redirects (#4)
- Recorded idempotency responses are encrypted and deleted after 24 hours. Migration 017 deletes the existing ones (#18)
- An `Idempotency-Key` used in one organization no longer returns its response in another (#18)

### Changed
- Missing resources and unknown routes return 404 `NOT_FOUND`. Invalid paging values, text with NUL characters and unknown permissions return 422 (#20)
- Organization and membership reads without credentials return 401 instead of 403 (#20)
- Product updates, registration emails and checkout return URLs are validated (#20)
- Webhook bodies include `organization_id` (#2)
- The OpenAPI file matches the actual list, profile and API key responses (#20)

### Fixed
- Product, organization, identity and API key changes are saved together with their events, so neither is lost when the other fails (#5, #6, #7)
- Several publishers no longer claim the same event at the same time, and an expired claim cannot overwrite a newer result (#8)
- A repeated event no longer writes its audit record twice (#9)
- Requeued dead letters keep their original event ID (#13)
- Duplicate emails, organization slugs and product SKUs return 409 instead of 500 (#17)
- A retried idempotent request runs once, also when the process stops during the first attempt (#18)

### Added
- `scripts/smoke-release` checks a release image against a freshly migrated database (#16)
- CI runs every spec (#16)

## [0.1.0] - 2026-09-28

### Added
- Multi-tenant identity: register, login, refresh rotation with reuse detection, logout
- Organizations, memberships, invitations, API keys
- RBAC (owner / admin / member) with data-driven role-permission mappings
- Idempotent writes (`Idempotency-Key`) on selected POST endpoints
- Outbox event system: publisher fiber, retry/backoff, dead-letter queue, Redis wake-up
- Password reset (request/confirm) with pluggable email adapter (`console` / `smtp`)
- Outbound webhooks with HMAC-SHA256 signatures and delivery ledger
- Products module as the plug-and-play domain template
- Billing adapter port (`null` / `stripe`) and Stripe signature-verified webhook receiver
- OpenAPI 3.1.0 contract, Docker-first dev/prod images, GitHub Actions CI
- Example scripts under `examples/`

[Unreleased]: https://github.com/kefyusuf/kemalcr-starter/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/kefyusuf/kemalcr-starter/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/kefyusuf/kemalcr-starter/releases/tag/v0.1.0
