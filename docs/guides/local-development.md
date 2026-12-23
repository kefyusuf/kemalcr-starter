# Local Development

## Runtime Model

This project is Docker-first. The default local stack runs:

- the Kemal application
- PostgreSQL
- Redis

## Start the Stack

```sh
docker compose up --build
```

The application is exposed on `http://localhost:3000`.

## Migrations

Run migrations through the app container:

```sh
scripts/migrate up
```

Other supported actions:

- `scripts/migrate down`
- `scripts/migrate reset`
- `scripts/migrate status`

## Tests

Run the full suite with:

```sh
scripts/test
```

The test script applies migrations before running specs.

## Release Smoke Test

Build the release image locally with:

```sh
docker build -f docker/app/Dockerfile --target runtime -t kemalcr-runtime \
  --build-arg APP_BUILD_TIME="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --build-arg APP_GIT_SHA="$(git rev-parse HEAD)" .
```

Then smoke test it:

```sh
scripts/smoke-release kemalcr-runtime
```

The script starts PostgreSQL and Redis, migrates a temporary `kemalcr_smoke` database, checks readiness, registers a user, creates an organization, waits for its audit event and stops the container with SIGTERM. It removes its container and database afterwards. CI runs the same script.

## Environment Variables

Baseline settings live in `.env.example`.

Important values:

- `DATABASE_URL`
- `REDIS_URL`
- `AUTH_LOGIN_THROTTLE_LIMIT`
- `AUTH_REFRESH_THROTTLE_LIMIT`
- `AUTH_THROTTLE_WINDOW_SECONDS`
- `MIGRATIONS_PATH`
- `APP_NAME`
- `APP_VERSION`
- `APP_BUILD_TIME`
- `APP_GIT_SHA`

The release Docker image can bake these values at build time with Docker build args. The `/version` endpoint exposes them so a deployed container can report exactly which build is running.

Authentication throttling is Redis-backed by default. Set either throttle limit to `0` to disable that endpoint's fixed-window limiter during local experiments.

## Current Limitations

- The initial test flow uses the same PostgreSQL database container and truncates tables between repository tests.
- A dedicated test database can be introduced later if isolation requirements increase.
