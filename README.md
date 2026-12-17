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

Failures raise `Bivrotha::Error` with `#status`.

## API

## Compatibility and support

- Feature support across every SDK: [SDK support matrix](SUPPORT-MATRIX.md). Every mobile SDK passes the same conformance suite (`mobile-conformance.json`: consent gating, batching, retries, UUIDv7 ids, purposes); every server SDK passes `conformance.json`.
- Versioning: semver. Before 1.0 a minor release may change the API and says so in `CHANGELOG.md`; see the [stability promise](STABILITY.md).
- This repository is a read-only mirror of the SDK in the Bivrotha monorepo. Open issues here; changes land upstream and sync automatically.
