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

This repository is a read-only mirror of the SDK in the Bivrotha monorepo. Open issues here; changes land upstream and sync automatically.
