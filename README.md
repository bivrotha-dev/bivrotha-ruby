# Bivrotha Ruby SDK

Server-side Ruby client for Bivrotha: consent-gated events, identify with contact tokenisation, and profile reads. Ruby 3.1+, standard library only.

## Install

Not on RubyGems yet. In your Gemfile:

```ruby
gem "bivrotha", git: "https://github.com/bivrotha-dev/bivrotha-ruby"
```

## Usage

```ruby
require "bivrotha"

bv = Bivrotha::Client.new(base_url: "https://edge.bivrotha.com", api_key: ENV["BV_SECRET"], property_id: ENV["BV_PROPERTY"])

bv.set_consent(%w[analytics]) # nothing is sent until consent is set
bv.track("purchase", props: { total: 42 }, subject: { accountId: "u_1" })
bv.identify(account_id: "u_1", contact: { email: "a@b.com" })
bv.batch([{ event: "view", purpose: "analytics" }, { event: "ad_click", purpose: "advertising" }]) # => 1
bv.features("u_1", ["intent"], "personalization")
```

Failures raise `Bivrotha::Error` with `#status`, `#code`, `#fields`, `#request_id`, `#docs` and `#retryable?`.

Errors follow the API shape `{error, message, fields:[{path, rule}], requestId, docs}`; 429 and 5xx are
retried (3 times, jittered backoff, same idempotency key) before the error is raised.

## API

| Method                                                                                              | Edge route                            | Notes                                                                                                                                                                                                                                |
| --------------------------------------------------------------------------------------------------- | ------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `Bivrotha::Client.new(base_url:, api_key:, property_id:)`                                           |                                       | `property_id` set: `api_key` is the property secret, sent as `X-Bivrotha-Property` / `X-Bivrotha-Secret`; or `client_id:` + `client_secret:` for OAuth                                                                               |
| `set_consent(purposes)`                                                                             |                                       | Granted purposes; nothing is sent before this                                                                                                                                                                                        |
| `track(event, props:, subject:, purpose:)`                                                          | `POST /v1/events`                     | `true` if sent, `false` if the purpose is not granted                                                                                                                                                                                |
| `batch(events)`                                                                                     | `POST /v1/batch`                      | Events whose purpose is not granted are dropped; returns the number sent                                                                                                                                                             |
| `batch(events, defaults: nil, atomic: false)`                                                       | `POST /v1/batch`                      | Like above; `defaults:` are fields shared by the batch (sent once). Returns a `BatchResult`: `to_i`/`== n` events sent, `replayed`, `payload_mismatches`, `receipts.events` (`duplicate_of`, `first_received_at`, `payload_matches`) |
| `alias_batch(pairs, dry_run: false)`                                                                | `POST /v1/alias/batch`                | `pairs`: `{ anonymous_id:, account_id:, observed_at: }`; 1000 per request; per-pair status; `nil` without personalization consent                                                                                                    |
| `Bivrotha.event_id_from(ns, *parts)`                                                                | -                                     | Deterministic UUIDv5 id; pass it as `track(..., event_id:)` so a fact reported twice is one event                                                                                                                                    |
| `track(..., traceparent:)`, `with_request(traceparent: header) { ... }`                             | -                                     | W3C trace context on the event; invalid values are never sent                                                                                                                                                                        |
| `identify(account_id:, anonymous_id:, contact:, traits:, purpose:)`                                 | `POST /v1/identify`                   | Email and phone are normalised; the edge tokenises them                                                                                                                                                                              |
| `features(subject, patterns, purpose)`                                                              | `GET /v1/profiles/{subject}/features` |                                                                                                                                                                                                                                      |
| `recommend(slot:, catalog:, subject:, limit:, purpose:, **body)`                                    | `POST /v1/recommend`                  | The one recommend body; extra keywords (`strategy:`, `itemId:`, `candidateIds:`, `filters:`, `rules:`) are sent as-is                                                                                                                |
| `flag(key, subject, segments:, traits:, fallback:)`, `flag_value`, `flag_decision`, `refresh_flags` | `GET /v1/flags`                       | Local evaluation (ruleset v2), re-read every `flags_ttl:` (30 s) with the ETag; needs the `personalization` purpose; one `$exposure` per subject, flag and variant                                                                   |
| `revoke(subject, purposes:, erase:)`                                                                | `POST /v1/consent/revoke`             | Withdraws purposes (all when `nil`); `erase: true` also deletes raw events                                                                                                                                                           |
| `consent_get(subject)`                                                                              | `GET /v1/consent/{subject}`           | Stored consent of the person (all linked ids): `purposes`, `denied`, `answers`, `receipts`                                                                                                                                           |
| `flush_offline`                                                                                     |                                       | With `offline_dir:`, sends that fail transiently wait in an outbox there and replay in order (also after the next successful send)                                                                                                   |
| `token_url:`                                                                                        |                                       | Client-credentials endpoint, default `https://app.bivrotha.com/api/oauth/token`                                                                                                                                                      |

Errors raise `Bivrotha::Error` (`status`, `code`, `fields`, `request_id`, `retry_after`; a 429 `erase_rate_limited` is raised at once); typed subclasses:
`Bivrotha::PlanUpgradeRequired` (402; `required_plan`, `feature`), `Bivrotha::QuotaExceeded` (429 quota_exceeded, never retried; `meter`, `scope`, `limit`, `used`, `resets_at`, `upgrade_url`) and `Bivrotha::InvalidCursor`
(`code == "invalid_cursor"`). A 403 keeps the server's code, e.g. `server_only`.

## Signed envelopes

```ruby
results = Bivrotha.send_envelopes(ingest_url, source_secret, [{ id: "e1", type: "acme.form.submitted",
                                                              occurred_at: "2026-12-19T10:00:00Z", person: { id: "acc_1" } }])
```

Sends 1 to 100 envelopes (`Bivrotha::MAX_ENVELOPE_BATCH`) to a connector source (the `ingestUrl` of `POST /integrations`), signed with its secret in `X-Bivrotha-Signature`. A batch is not atomic: read the per-item results (`status` accepted, ignored or invalid), one per envelope in request order. A refused request raises `Bivrotha::Error`. `Bivrotha.sign_webhook` and `Bivrotha.verify_webhook(secret, raw_body, header)` sign and check the same header (any `v1` may match while a secret is rotated).

## Management API

Calls `/api/v1` on the host your `token_url:` points at.

```ruby
client.aspects.list(search: "age", domain: "demographics", limit: 50)   # {items, total, nextCursor}
client.aspects.all(domain: "demographics").each { |a| puts a["key"] }   # pages lazily
client.aspects.get("demographics.age_band", depth: 2)                   # + relations, graph
client.aspects.domains
client.aspects.set_override("demographics.age_band", { label: "Age group" })
client.aspects.clear_override("demographics.age_band")

client.paginate("/audiences", { sort: "-createdAt" }).first(10)        # any management list
client.billing["devLookups"]                                            # {used, limit}
client.install_vocabulary("v1", merge: true)
client.jobs.wait(job_id)                                                # also jobs.list / get / cancel
```

Every other management operation is a client method named for the Node call in snake case, for example
`client.dsr_export_link(id, format: "ndjson")`, `client.log_drains_create(...)`, `client.operator_access_approve(id)`,
`client.limits_get(orgId: org)`. Path ids are arguments; the params hash carries the query fields or the JSON body
(a list is comma-joined in a query) and the result is the decoded JSON. `aspects_all_changes` and `profiles_export`
return an Enumerator over every page; `recommend_bulk_download(id)` returns the run's rows. The methods are generated
(`node ../go/gen/gen_mgmt.mjs`) from `../go/gen/mgmt_ops.json`; do not edit `lib/bivrotha/admin_gen.rb`.

## Compatibility and support

- Feature support across every SDK: [SDK support matrix](SUPPORT-MATRIX.md). Every SDK runs the one shared conformance file (`sdk/conformance.json`, `testdata/conformance.json` in this repo): consent gating, batching, retries, UUIDv7 ids, purposes.
- Versioning: semver. Before 1.0 a minor release may change the API and says so in `CHANGELOG.md`; see the [stability promise](STABILITY.md).
- This repository is a read-only mirror of the SDK in the Bivrotha monorepo. Open issues [here](https://github.com/bivrotha-dev/bivrotha-ruby/issues/new?template=sdk.yml); changes land upstream and sync automatically.
