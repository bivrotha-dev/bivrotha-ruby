# Bivrotha Ruby SDK

Server-side Ruby client for sending consent-gated events to Bivrotha.

## Install

```
gem install bivrotha
```

Ruby 3.1+, no dependencies beyond the standard library.

## Usage

```ruby
require "bivrotha"

bv = Bivrotha::Client.new(base_url: "https://edge.example.com", api_key: ENV["BIVROTHA_API_KEY"])
# or: client_id:/client_secret: (OAuth client credentials), or property_id: with a property secret as api_key

bv.set_consent(%w[analytics]) # nothing is sent until consent is set
bv.track("purchase", props: { total: 42 }, subject: { accountId: "u_1" })
bv.identify(account_id: "u_1", contact: { email: "a@b.com" })
bv.batch([{ event: "view", purpose: "analytics" }, { event: "ad_click", purpose: "advertising" }]) # => 1
```

Only events whose purpose was granted leave the process. Failed requests are retried on 429/5xx with the same idempotency key; other failures raise `Bivrotha::Error` (with `#status`).

Docs: https://bivrotha.com/docs

## Compatibility and support

- Feature support across every SDK: [SDK support matrix](SUPPORT-MATRIX.md). Every mobile SDK passes the same conformance suite (`mobile-conformance.json`: consent gating, batching, retries, UUIDv7 ids, purposes); every server SDK passes `conformance.json`.
- Versioning: semver. Before 1.0 a minor release may change the API and says so in `CHANGELOG.md`; see the [stability promise](STABILITY.md).
- This repository is a read-only mirror of the SDK in the Bivrotha monorepo. Open issues here; changes land upstream and sync automatically.
