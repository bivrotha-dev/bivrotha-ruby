# Changelog

All notable changes to this SDK. Format: [Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions follow [semver](https://semver.org/) (see STABILITY.md).

## [Unreleased]

### Added

- Lookalikes: `lookalike(context, options)` (`POST /v1/lookalike`) and `lookalikeScore(seed)`
  (`POST /v1/lookalike/score`). Answers are aggregates over at least 50 neighbours; see
  docs/lookalikes.md. Scoring a known user (`accountId`/`userId`) needs a server secret key.

## [0.3.0] - 2026-12-18

### Added

- `Bivrotha::Client.new` reads `BIVROTHA_EDGE_URL`, `BIVROTHA_API_KEY` and
  `BIVROTHA_PROPERTY_ID` when unset (`NET_*` still work); `Bivrotha.env_default(name)`.

- `profile` (include, keys, explain), `get/set/clear_preferences`, `alias` (merge result),
  `event_fate`, `recent_events`, `changes` and `change_stream` (SSE, `names: "legacy"`).
- `features` sends `keys=`; routes come from the generated `Routes` module.
- Local flag evaluation (`flag`, `flag_value`, `flag_decision`, `refresh_flags`; ruleset v2, ETag re-reads), `revoke`, an offline outbox (`offline_dir:`, `flush_offline`).
- `Bivrotha::Error` parses the API error shape: `code`, `fields`, `request_id`, `docs`, `retryable?`.
- README documents every method, its edge route, retries and errors; links to the SDK support matrix and stability promise.
- Release workflow publishes to the registry when enabled (see the monorepo `docs/sdk-releasing.md`).

### Fixed

- Client credentials go to `token_url:` (default `https://app.bivrotha.com/api/oauth/token`), not the edge.

## [0.1.0]

First release.
