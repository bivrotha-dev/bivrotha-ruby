# Changelog

All notable changes to this SDK. Format: [Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions follow [semver](https://semver.org/) (see STABILITY.md).

## [Unreleased]

### Removed

- **Breaking:** flags and experiments: `flag`, `flag_value`, `flag_decision`, `refresh_flags`, `Bivrotha::Flags` and the `flags_ttl:` option.

### Migration

- Feature flags and experiments are no longer part of Bivrotha; use a flag service such as Lucida or any OpenFeature provider. Customers keep sending `$exposure` through `track` if they want it in Bivrotha.

## [0.5.0] - 2026-12-22

The deprecation-notice period and the release-candidate week were waived for this pre-1.0 release; see Migration.

### Added

- Identifier helpers (shared vectors, `identifierHelpers`): `Bivrotha::Identifiers`: `normalize_email`, `normalize_phone`, `hash_identifier`, `scrub_pii`.
- `Bivrotha.send_envelopes(ingest_url, secret, envelopes, now: nil)` (IN-41, IN-P22): sends 1 to `MAX_ENVELOPE_BATCH` (100) signed envelopes to a connector source and returns one result Hash per envelope in order; a single envelope the consent lane did not keep has `"lane" => "anonymous"`. With `Bivrotha.sign_webhook(secret, body, t)` and `Bivrotha.verify_webhook(secret, body, header, tolerance:, now:)` (constant-time, any `v1` may match during a secret rotation).
- Management methods for the rest of the ops the shared conformance file names: region moves (`region_moves_plan`, `region_moves_cancel`), sandbox seed and clear, network agreement and reports, market licenses, ledger and statements, billing profile, portal, plan change, estimate and usage export, org get and update, `properties_promote`, interest settings and aspect coverage. `environment:` (`dev` or `staging`) now also picks the data space of management calls, sent as `?environment=` (OP-12).
- Flag rules: the `known` and `unknown` condition operators (MK-20) match like `exists` and `not_exists`; the shared vectors pin them.

- Exposure epoch (AJ-83): a flag's `epoch` (raised each time an experiment on it starts or resumes) is part of the exposure memory's key, so a new epoch sends each `$exposure` again.
- `SizeEntry` and `set_sizes(subject, sizes)` write the `sizes` preference (PF-72, PF-P40): an entry per garment domain and sizing system; nil `system`, `scale`, `width` and `length` are left out.
- `catalog_changes(catalog:, kind:, after:, limit:)` (`GET /v1/catalogs/changes`), `catalog_import(url, **options)`, `catalog_delete(ids, reason:)` and `effects:` on `catalog_upsert` (`profile_only` or `none` for a history load; `all` sends nothing); `reason: "sold"` logs a delete as a sale (MK-44).
- Every management operation of the shared conformance file as a client method (about 100: `dsr_*`, `rights_*`, `limits_*`, `log_drains_*`, `properties_*`, `property_groups_*`, `operator_access_*`, `connectors_*`, `interests_*`, `requests_*`, `members_*`, `recommend_bulk_*`, `profiles_export`, `profiles_at`, ...), generated from `sdk/go/gen/mgmt_ops.json`; `recommend_bulk_download`, `install_vocabulary(pack:)`, `aspects.list(type:, origin:)`, `aspects.get(types:, min_weight:)`, `lookalike_score(explain:)`.
- `Bivrotha::QuotaExceeded` (an `Error`): a 429 `quota_exceeded` is never retried, even by an older server, and exposes `meter`, `scope`, `limit`, `used`, `resets_at`, `upgrade_url` (OP-45).
- `client.jobs` (`list`, `get`, `cancel`, `wait`): management jobs; `wait` raises `job_wait_timeout`.
- `consent_get(subject)`: stored consent of the person the subject belongs to.
- `get_tombstone` and `lift_tombstone(subject, reason:)`.
- `Error#retry_after` (seconds): a 429 `erase_rate_limited` is raised at once, not retried.
- `alias_batch(pairs, dry_run:)` (`POST /v1/alias/batch`): per-pair status, `observed_at`, 1000 pairs per request; `nil` without personalization consent.
- `Bivrotha.event_id_from(namespace, *parts)`: deterministic UUIDv5 event ids (EV-18); `track(event_id:)` sends one.
- `batch` takes `defaults:` (fields shared by the batch, sent once) and `atomic:`, and returns a `BatchResult` (still `== ` the number sent) with `replayed` and `payload_mismatches`; `receipts.events` give `duplicate_of`, `first_received_at` and `payload_matches` of a duplicate.
- W3C trace context (DX-107): `traceparent:` on `track`, `identify` and batch items, and `with_request(traceparent:)` for the incoming request's header; only a valid value is sent (`Bivrotha.valid_traceparent`).

### Changed

- Warns once when the `api_key` does not start with `bvk_` (`expected a bvk_ secret key`). The key is never printed.

### Fixed

- A subject with only an `accountId` is sent as `{accountId}`; no event id stands in for an anonymous id.

### Migration

- A new one-time warning appears if the API key does not start with `bvk_`; use a secret key to silence it.

## [0.4.1] - 2026-12-19

### Added

- `org:` option (default `BIVROTHA_ORG`) sent as `?orgId` on management calls.

## [0.4.0] - 2026-12-18

### Added

- Aspects: `client.aspects.list/all/get/domains/set_override/clear_override` (`/api/v1/aspects`).
- `paginate(path, query)`: an `Enumerator` over every item of any management list, following
  `nextCursor` lazily and keeping the sort.
- `billing` (with `devLookups {used, limit}`) and `install_vocabulary(version = "v1", merge: false)`.
- Typed errors, subclasses of `Bivrotha::Error`: `PlanUpgradeRequired` (402, `required_plan`,
  `feature`) and `InvalidCursor` (`code == "invalid_cursor"`). A 403 keeps its code
  (`server_only`, `forbidden`), lookalike calls included.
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
- Release workflow publishes to the registry when enabled (see the monorepo `docs/runbooks/sdk-releasing.md`).

### Fixed

- Client credentials go to `token_url:` (default `https://app.bivrotha.com/api/oauth/token`), not the edge.

## [0.1.0]

First release.
