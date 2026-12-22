# frozen_string_literal: true

# Bivrotha server SDK (stdlib only). Mirrors sdk/go: same routes, retries and envelope.
#
# Consent is fail-closed: nothing is sent until set_consent is called, and only
# events whose purpose is granted leave the process.
require "digest"
require "json"
require "net/http"
require "securerandom"
require "uri"
require_relative "bivrotha/admin"
require_relative "bivrotha/admin_gen"
require_relative "bivrotha/envelopes"
require_relative "bivrotha/flags"
require_relative "bivrotha/identifiers"
require_relative "bivrotha/routes"
require_relative "bivrotha/size_entry"
require_relative "bivrotha/sse"

module Bivrotha
  VERSION = "0.5.0"
  DEFAULT_PURPOSE = "analytics"
  # Client credentials are exchanged at the management app, not the edge (C7).
  DEFAULT_TOKEN_URL = "https://app.bivrotha.com/api/oauth/token"
  DEFAULT_EDGE_URL = "https://edge.bivrotha.com"

  # The variables the CLI, the MCP server and every server SDK share (CLI-1): BIVROTHA_<name>
  # wins; NET_<name> is the deprecated pre-rename spelling. Empty counts as unset.
  def self.env_default(name)
    keys = ["BIVROTHA_#{name}", "NET_#{name}"]
    keys << "NET_API_TOKEN" if name == "TOKEN"
    keys.map { |k| ENV.fetch(k, nil) }.find { |v| v && !v.empty? }
  end
  # Mirrors the generated map in sdk/go/envelope_gen.go (event.v1 Purpose enum).
  PURPOSES = %w[personalization analytics advertising recommendations measurement research security clean_room]
             .to_h { |p| [p, "PURPOSE_#{p.upcase}"] }.freeze

  # Raised for non-retryable (or exhausted) HTTP failures.
  # code, message, fields, request_id and docs come from the API error shape
  # {error, message, fields:[{path, rule}], requestId, docs, retryable, retryAfter}.
  class Error < StandardError
    attr_reader :status, :body, :code, :fields, :request_id, :docs
    # Seconds to wait before trying again: the Retry-After header, else the body's retryAfter; nil when neither.
    attr_accessor :retry_after

    def initialize(status, body)
      j = begin
        JSON.parse(body.to_s)
      rescue JSON::ParserError
        {}
      end
      j = {} unless j.is_a?(Hash)
      @status = status
      @body = body
      @code = (j["error"] || j["code"] || "http_#{status}").to_s
      @fields = Array(j["fields"]).select { |f| f.is_a?(Hash) && f.key?("path") }
      @request_id = j["requestId"]
      @docs = j["docs"]
      @body_retryable = [true, false].include?(j["retryable"]) ? j["retryable"] : nil
      @retry_after = j["retryAfter"].is_a?(Numeric) && j["retryAfter"].positive? ? j["retryAfter"].ceil : nil
      msg = j["message"] || body.to_s[0, 500]
      super("bivrotha: http #{status} #{@code}: #{msg.to_s.empty? ? @code : msg}")
    end

    # The body's retryable when the server sent it, else true for 408, 429 and 5xx.
    def retryable?
      # the hourly erase budget does not refill by retrying; a used-up quota stays used up until resetsAt (OP-45)
      return false if code == "erase_rate_limited" || code == "quota_exceeded"
      return @body_retryable unless @body_retryable.nil?

      [408, 429].include?(status) || status >= 500
    end

    # The one place an HTTP failure becomes an exception; 403 keeps its code (server_only, forbidden).
    def self.from_response(status, body, retry_after = nil)
      e = new(status, body)
      return PlanUpgradeRequired.new(status, body) if e.code == "plan_upgrade_required"
      if status == 429 && e.code == "quota_exceeded"
        e = QuotaExceeded.new(status, body)
        e.retry_after = retry_after.to_i if retry_after.to_s.strip.match?(/\A\d+\z/)
        return e
      end
      return InvalidCursor.new(status, body) if status == 400 && e.fields.any? { |f| f["rule"] == "invalid_cursor" }

      e.retry_after = retry_after.to_i if retry_after.to_s.strip.match?(/\A\d+\z/)
      e
    end
  end

  # 402 plan_upgrade_required: the org's plan lacks `feature`; `required_plan` includes it.
  class PlanUpgradeRequired < Error
    attr_reader :required_plan, :feature

    def initialize(status, body)
      super
      j = JSON.parse(body.to_s)
      @required_plan = j["requiredPlan"]
      @feature = j["feature"]
    end
  end

  # 429 quota_exceeded (OP-45): the plan's quota on `meter` is used up until `resets_at` (RFC 3339). Never
  # retried; `retry_after` is the seconds to the reset, for the caller to decide.
  class QuotaExceeded < Error
    attr_reader :meter, :scope, :limit, :used, :resets_at, :upgrade_url

    def initialize(status, body)
      super
      j = JSON.parse(body.to_s)
      j = {} unless j.is_a?(Hash)
      @meter = j["meter"] if j["meter"].is_a?(String)
      @scope = j["scope"] if j["scope"].is_a?(String)
      @limit = j["limit"] if j["limit"].is_a?(Integer)
      @used = j["used"] if j["used"].is_a?(Integer)
      @resets_at = j["resetsAt"] if j["resetsAt"].is_a?(String)
      @upgrade_url = j["upgradeUrl"] if j["upgradeUrl"].is_a?(String)
    end
  end

  # 400 whose fields carry rule invalid_cursor: pass nextCursor back unchanged, with the same sort.
  class InvalidCursor < Error
    def initialize(status, body)
      super
      @code = "invalid_cursor"
    end
  end

  # Lowercase/trim email, E.164-ish phone. The edge tokenises; nothing is hashed client-side.
  def self.normalize_contact(contact)
    c = contact.transform_keys(&:to_s)
    out = {}
    out["email"] = c["email"].strip.downcase if c["email"] && !c["email"].empty?
    if c["phone"] && !c["phone"].empty?
      d = c["phone"].gsub(/[^\d+]/, "")
      out["phone"] = d.start_with?("+") ? "+#{d[1..].delete('+')}" : d
    end
    out
  end

  # Deterministic event ids (EV-18): the same facts give the same id in every SDK, so a fact reported by
  # two systems (or re-run) is one event. Vectors: sdk/conformance.json, section eventIdFrom.
  module EventId
    DNS_NAMESPACE = ["6ba7b8109dad11d180b400c04fd430c8"].pack("H*")

    # RFC 4122 version 5: SHA-1 of the namespace bytes followed by the name.
    def self.uuid5(namespace, name)
      b = Digest::SHA1.digest(namespace + name.encode(Encoding::UTF_8).b)[0, 16].bytes
      b[6] = (b[6] & 0x0f) | 0x50
      b[8] = (b[8] & 0x3f) | 0x80
      b.pack("C*")
    end

    # A UUIDv5 whose namespace is UUIDv5(DNS namespace, namespace) and whose name is the parts joined with
    # U+001F. Use the ids of the fact itself as the parts: event_id_from("orders", "shop-1", "o-1").
    # Parts must not contain U+001F.
    def event_id_from(namespace, *parts)
      raise ArgumentError, "event_id_from: namespace must be a non-empty string" unless namespace.is_a?(String) && !namespace.empty?

      h = EventId.uuid5(EventId.uuid5(DNS_NAMESPACE, namespace), parts.map(&:to_s).join("\u001F")).unpack1("H*")
      "#{h[0, 8]}-#{h[8, 4]}-#{h[12, 4]}-#{h[16, 4]}-#{h[20, 12]}"
    end
  end
  extend EventId

  # W3C trace context (DX-107). The edge keeps a valid `traceparent` beside the event's receipt and drops an
  # invalid one with a warning, so the SDK sends only values that pass the same check.
  module Trace
    TRACEPARENT = /\A[0-9a-f]{2}-([0-9a-f]{32})-([0-9a-f]{16})-[0-9a-f]{2}\z/

    # The traceparent when it is valid W3C trace context (lowercase hex, version not ff, ids not all zero), else nil.
    def valid_traceparent(value)
      m = value.is_a?(String) ? TRACEPARENT.match(value) : nil
      return nil if m.nil? || value.start_with?("ff-") || m[1].count("0") == 32 || m[2].count("0") == 16

      value
    end
  end
  extend Trace

  # One event of a write's answer: status, and on a duplicate what it repeats (payload_matches is false when
  # the first body stays and yours was ignored; nil when the first body is unknown).
  class Receipt
    def initialize(hash) = @h = hash || {}

    def [](key) = @h[key.to_s]
    def to_h = @h
    def status = @h["status"]
    def reason = @h["reason"]
    def duplicate_of = @h["duplicateOf"]
    def first_received_at = @h["firstReceivedAt"]
    def payload_matches = @h["payloadMatches"]
  end

  # The 202 body of a write route. replayed: every event was a duplicate (a retry of a request that already
  # landed); payload_mismatches: duplicates whose body differs from the first one.
  class Receipts
    def initialize(hash) = @h = hash.is_a?(Hash) ? hash : {}

    def [](key) = @h[key.to_s]
    def to_h = @h
    def replayed = @h["replayed"] == true
    def payload_mismatches = @h["payloadMismatches"].to_i
    def events = Array(@h["events"]).map { |e| Receipt.new(e) }
  end

  # What batch returns: the number of events sent (to_i, and == an Integer) and the edge's receipts.
  class BatchResult
    attr_reader :sent, :receipts

    def initialize(sent, receipts)
      @sent = sent
      @receipts = Receipts.new(receipts)
    end

    def to_i = @sent
    def ==(other) = other.is_a?(Integer) ? @sent == other : (other.is_a?(BatchResult) && sent == other.sent && receipts.to_h == other.receipts.to_h)
    def replayed = receipts.replayed
    def payload_mismatches = receipts.payload_mismatches
  end

  # UUIDv7 (the edge requires v7 event ids).
  def self.uuid7
    b = [Process.clock_gettime(Process::CLOCK_REALTIME, :millisecond)].pack("Q>")[2, 6].bytes + SecureRandom.random_bytes(10).bytes
    b[6] = (b[6] & 0x0f) | 0x70
    b[8] = (b[8] & 0x3f) | 0x80
    h = b.pack("C*").unpack1("H*")
    "#{h[0, 8]}-#{h[8, 4]}-#{h[12, 4]}-#{h[16, 4]}-#{h[20, 12]}"
  end

  class Client
    include Admin
    include AdminGen

    # property_id set: api_key is a property secret, sent as X-Bivrotha-* headers.
    # Unset base_url, api_key and property_id come from BIVROTHA_EDGE_URL, BIVROTHA_API_KEY and
    # BIVROTHA_PROPERTY_ID (NET_* still work), the variables the CLI and MCP server read.
    def initialize(base_url: nil, api_key: nil, client_id: nil, client_secret: nil,
                   property_id: nil, max_retries: 3, timeout: 10,
                   sleep: ->(s) { Kernel.sleep(s) },
                   token_url: DEFAULT_TOKEN_URL, flags_ttl: 30, environment: nil, offline_dir: nil, org: nil)
      base_url ||= Bivrotha.env_default("EDGE_URL") || DEFAULT_EDGE_URL
      api_key ||= Bivrotha.env_default("API_KEY") if blank?(client_id)
      property_id ||= Bivrotha.env_default("PROPERTY_ID")
      @org = org || Bivrotha.env_default("ORG") # sent as ?orgId on management calls
      raise ArgumentError, "api_key or client_id+client_secret required" if blank?(api_key) && (blank?(client_id) || blank?(client_secret))

      # Credential kind by prefix (DX-11): a server SDK takes a bvk_ secret key. Never prints the key.
      warn "bivrotha: api_key: expected a bvk_ secret key" if !blank?(api_key) && !api_key.start_with?("bvk_")
      @base = base_url.chomp("/")
      @key, @cid, @secret, @property = api_key, client_id, client_secret, property_id
      @retries, @timeout, @sleep = [max_retries, 0].max, timeout, sleep
      @mutex = Mutex.new
      @jwt = nil
      @consent = nil # nil = unset = denied
      @token_url = token_url
      # Flags ruleset v2: fetched once, re-read (conditional on the ETag) every flags_ttl seconds.
      @flags_ttl, @env_override = flags_ttl, environment
      @flags = nil # [map, environment, etag, fetched_at]
      @exposed = {}
      # Offline outbox: sends that fail transiently are kept on disk and replayed in order.
      @outbox = offline_dir && File.join(offline_dir, "bivrotha-outbox.jsonl")
      @outbox_mutex = Mutex.new
    end

    # Replaces the granted purposes. Until called, every send is dropped.
    def set_consent(purposes)
      @mutex.synchronize { @consent = purposes.map(&:to_s).freeze }
    end

    # Returns false (nothing on the wire) when the purpose is not consented.
    # The idempotency key is generated once and reused across retries.
    # event_id: a deterministic id (event_id_from) instead of a fresh UUIDv7. traceparent: W3C trace context
    # for this event; sent only when valid, else the request's (with_request) is used.
    def track(event, props: {}, subject: {}, purpose: DEFAULT_PURPOSE, traceparent: nil, event_id: nil)
      return false unless allowed?(purpose)

      id = event_id || Bivrotha.uuid7
      deliver(Routes::EVENTS, envelope(id, event, props, subject, purpose, nil, traceparent), id)
      true
    end

    # Attaches the incoming request's W3C `traceparent` to every event tracked inside the block (on this
    # thread or fiber); a per-event traceparent wins. An invalid header is ignored.
    def with_request(traceparent: nil)
      prev = Thread.current[:bivrotha_traceparent]
      Thread.current[:bivrotha_traceparent] = Bivrotha.valid_traceparent(traceparent)
      yield self
    ensure
      Thread.current[:bivrotha_traceparent] = prev
    end

    # Each item: { event:, props:, subject:, purpose:, traceparent: }. Sends only consented events.
    # defaults: fields the events share, sent once (EV-20): subject, purposes, context, sentAt, consentRef,
    # provenance, test; the edge applies them to each event that lacks them.
    # Returns a BatchResult: to_i / == the number sent, plus replayed and payload_mismatches from the receipts.
    def batch(events, defaults: nil, atomic: false)
      items = events.map { |e| e.transform_keys(&:to_s) }.select { |e| allowed?(e["purpose"]) }
                    .map { |e| envelope(Bivrotha.uuid7, e["event"], e["props"], e["subject"], e["purpose"], nil, e["traceparent"]) }
      return BatchResult.new(0, nil) if items.empty?

      body = { "events" => items }
      body["defaults"] = defaults if defaults
      BatchResult.new(items.size, deliver(Routes::BATCH + (atomic ? "?atomic=1" : ""), body, Bivrotha.uuid7))
    end

    # Joins many anonymous ids to accounts (POST /v1/alias/batch), 1000 pairs per request (longer lists are
    # chunked, `index` counting over the whole list). Pairs: { anonymous_id:, account_id:, observed_at: } with
    # observed_at a Time or RFC 3339 string. Each pair is answered on its own: {"results", "counts", "dryRun"}.
    # dry_run: true changes nothing. Needs personalization consent like alias: nil without it, nothing sent.
    def alias_batch(pairs, dry_run: false, purpose: "personalization")
      return nil unless allowed?(purpose)

      out = { "results" => [], "counts" => %w[merged linked noop denied conflict frozen invalid].to_h { [_1, 0] }, "dryRun" => dry_run }
      pairs.each_slice(1000).with_index do |chunk, n|
        body = { "pairs" => chunk.map { |p| alias_pair(p) } }
        body["dryRun"] = true if dry_run
        r = send_request(:post, Routes::ALIAS_BATCH, body)
        out["results"].concat(r["results"].map { |x| x.merge("index" => x["index"] + n * 1000) })
        (r["counts"] || {}).each { |k, v| out["counts"][k] = out["counts"].fetch(k, 0) + v }
      end
      out
    end

    # Sends the normalised raw contact over TLS; the edge tokenises it.
    def identify(account_id: nil, anonymous_id: nil, contact: nil, traits: {}, purpose: DEFAULT_PURPOSE, traceparent: nil)
      return false unless allowed?(purpose)

      ids = Bivrotha.normalize_contact(contact || {}).map { |k, v| { "kind" => k, "value" => v } }
      id = Bivrotha.uuid7
      deliver(Routes::IDENTIFY,
              envelope(id, "identify", traits, { accountId: account_id, anonymousId: anonymous_id }, purpose, ids, traceparent), id)
      true
    end

    # Withdraws purposes (all when nil) for subject: collection stops and derived data is dropped.
    # erase: true also deletes the subject's raw events, like a deletion request.
    def revoke(subject, purposes: nil, erase: false)
      body = { "subject" => subject }
      body["purposes"] = purposes.map { |p| PURPOSES.fetch(p.to_s, p.to_s) } if purposes
      body["erase"] = true if erase
      send_request(:post, Routes::CONSENT_REVOKE, body, Bivrotha.uuid7)
    end

    # Stored consent of the person the subject belongs to (all linked ids): {"subject", "ids", "found",
    # "purposes", "denied", "answers", "receipts"}.
    def consent_get(subject) = send_request(:get, subject_path(Routes::CONSENT, subject))

    # GET /consent/tombstones: the erase tombstone of a subject (active or lifted).
    def get_tombstone(subject) = send_request(:get, mgmt("/consent/tombstones", subject: subject))

    # DELETE /consent/tombstones: lifts the tombstone; the reason is kept in the audit log.
    def lift_tombstone(subject, reason:) = send_request(:delete, mgmt("/consent/tombstones", subject: subject), { "reason" => reason })

    # Management jobs: list, get, cancel, wait.
    def jobs = Jobs.new(self)

    # Replays the offline outbox in order; stops at the first transient failure. A permanent 4xx
    # drops that entry. Returns how many entries are still waiting.
    def flush_offline
      return 0 unless @outbox && File.exist?(@outbox)

      @outbox_mutex.synchronize do
        items = File.readlines(@outbox).reject { |l| l.strip.empty? }.map { |l| JSON.parse(l) }
        left = []
        items.each_with_index do |it, i|
          send_request(:post, it["path"], it["body"], it["idem"])
        rescue Error => e
          next unless e.retryable?

          left = items[i..]
          break
        rescue SystemCallError, IOError, Timeout::Error, SocketError
          left = items[i..]
          break
        end
        File.write("#{@outbox}.tmp", left.map { |x| "#{JSON.generate(x)}\n" }.join)
        File.rename("#{@outbox}.tmp", @outbox)
        left.size
      end
    end

    # Fetches the flag document now (conditional on the last ETag).
    def refresh_flags
      h = auth_headers
      h["if-none-match"] = @flags[2] if @flags && !blank?(@flags[2])
      status, raw, etag = http(:get, @base + Routes::FLAGS, nil, h)
      if status == 304 && @flags
        @flags = [@flags[0], @flags[1], @flags[2], now]
        return @flags[0]
      end
      raise Error.from_response(status, raw) if status >= 300

      doc = JSON.parse(raw)
      map = (doc["flags"] || []).to_h { |f| [f["key"], f] }
      @flags = [map, doc["environment"], etag, now]
      map
    end

    # {"variant", "value", "exposure", "reason"}. subject should be the account id once known.
    # Without the personalization purpose, or for an unknown flag, the fallback. One $exposure
    # event is logged per subject, flag and variant.
    def flag_decision(key, subject, segments: [], traits: {}, fallback: "control")
      miss = { "variant" => fallback, "value" => fallback, "exposure" => false }
      return miss.merge("reason" => "no_consent") unless allowed?("personalization")

      begin
        refresh_flags if @flags.nil? || now - @flags[3] >= @flags_ttl
      rescue Error, SystemCallError, IOError, Timeout::Error, SocketError, JSON::ParserError
        return miss.merge("reason" => "unknown_flag") if @flags.nil?
      end
      f = @flags[0][key]
      return miss.merge("reason" => "unknown_flag") if f.nil?

      d = Flags.evaluate(f, {
                           "subject" => subject, "personalization" => true, "segments" => segments,
                           "traits" => (traits || {}).transform_keys(&:to_s),
                           "environment" => @env_override || @flags[1],
                           "now" => (Time.now.to_f * 1000).to_i
                         })
      expose(key, d["variant"], subject, f["epoch"].to_i) if d["exposure"] && !blank?(subject)
      d.merge("reason" => d["exposure"] ? "evaluated" : "default")
    end

    def flag(key, subject, **kw) = flag_decision(key, subject, **kw)["variant"]

    # Typed value: fallback without consent, for an unknown flag or a value of another type.
    def flag_value(key, subject, fallback, **kw)
      d = flag_decision(key, subject, **kw)
      v = %w[evaluated default].include?(d["reason"]) ? d["value"] : nil
      return fallback if v.nil?
      return v if fallback.nil?
      return (Flags.bool?(v) ? v : fallback) if Flags.bool?(fallback)
      return (Flags.num?(v) ? v : fallback) if Flags.num?(fallback)

      v.is_a?(fallback.class) ? v : fallback
    end

    def features(subject, patterns, purpose)
      q = URI.encode_www_form(keys: patterns.join(","), purpose: purpose)
      send_request(:get, "#{subject_path(Routes::PROFILE_FEATURES, subject)}?#{q}")
    end

    # The profile document (PRO-1); an unknown subject is {"known" => false}, not an error.
    # include:/keys: narrow it, explain: true adds why each value is there (PRO-4).
    def profile(subject, purpose: "personalization", include: nil, keys: nil, explain: false)
      q = { purpose: purpose, include: include&.join(","), keys: keys&.join(","),
            explain: explain ? "1" : nil }.compact
      path = "#{subject_path(Routes::PROFILE, subject)}?#{URI.encode_www_form(q)}"
      send_request(:get, path) || {}
    rescue Error => e
      raise unless e.status == 404

      { "known" => false }
    end

    def get_preferences(subject)
      send_request(:get, subject_path(Routes::PROFILE_PREFERENCES, subject)) || {}
    end

    # Stated preferences (PREF-1); nil as a value clears that key. Needs personalization.
    def set_preferences(subject, values)
      return false unless allowed?("personalization")

      send_request(:put, subject_path(Routes::PROFILE_PREFERENCES, subject), { values: values },
                   SecureRandom.uuid)
      true
    end

    # Sets the `sizes` preference: the person's sizes per garment domain and sizing system.
    def set_sizes(subject, sizes)
      set_preferences(subject, { sizes: sizes.map { |s| s.respond_to?(:to_h) ? s.to_h : s } })
    end

    def clear_preferences(subject)
      send_request(:delete, subject_path(Routes::PROFILE_PREFERENCES, subject)) || {}
    end

    # Joins an anonymous id to an account at login (ID-2) and says what happened:
    # {"profileId", "merged", "accountWasKnown", "eventsMoved"}. nil without consent;
    # a shared-device clash raises Error 409 identity_conflict.
    def alias(anonymous_id, account_id, purpose: DEFAULT_PURPOSE)
      return nil unless allowed?(purpose)

      send_request(:post, Routes::ALIAS, { anonymousId: anonymous_id, accountId: account_id })
    end

    # Did it arrive: {"event" => {"id", "status", "reason", ...}}.
    def event_fate(event_id)
      send_request(:get, Routes::EVENT_FATE.sub("{id}", URI.encode_uri_component(event_id)))
    end

    # Newest events of the property in any lane, by status and subject (P0-3).
    def recent_events(status: nil, subject: nil, limit: nil)
      q = URI.encode_www_form({ status: status, subject: subject, limit: limit }.compact)
      send_request(:get, q.empty? ? Routes::EVENTS : "#{Routes::EVENTS}?#{q}")
    end

    # Profile changes after `after` (PRO-10): {"changes" => [...], "next"}.
    # names: "legacy" returns segment_* kinds.
    def changes(after: nil, subject: nil, limit: nil, names: nil)
      q = URI.encode_www_form({ after: after, subject: subject, limit: limit,
                                names: names }.compact)
      send_request(:get, "#{Routes::PROFILE_CHANGES}?#{q}")
    end

    # Follows the SSE change stream, yielding each change, reconnecting from the last id with
    # jittered backoff until stop.call is true. 4xx other than 429 raises Error.
    def change_stream(after: nil, subject: nil, names: nil, stop: -> { false })
      backoff = 1.0
      until stop.call
        q = URI.encode_www_form({ after: after, subject: subject, names: names }.compact)
        uri = URI("#{@base}#{Routes::PROFILE_CHANGES_STREAM}?#{q}")
        begin
          Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https",
                                              open_timeout: @timeout,
                                              read_timeout: [@timeout, 90].max) do |h|
            get = Net::HTTP::Get.new(uri, auth_headers.merge("accept" => "text/event-stream"))
            h.request(get) do |res|
              code = res.code.to_i
              raise Error.from_response(code, res.body.to_s) if code >= 400 && code < 500 && code != 429
              next if code >= 300

              parser = SSE.new
              res.read_body do |chunk|
                parser.feed(chunk).each do |ev|
                  next unless ev["event"] == "change"

                  ch = JSON.parse(ev["data"])
                  after = ev["id"].empty? ? ch["id"].to_s : ev["id"]
                  backoff = 1.0
                  yield ch
                end
                break if stop.call
              end
            end
          end
        rescue SystemCallError, IOError, Timeout::Error, SocketError
          nil # reconnect below
        end
        break if stop.call

        @sleep.call(backoff / 2 + rand * backoff)
        backoff = [backoff * 2, 30.0].min
      end
    end

    # Mints a visitor token (PRO-6) for the anonymous visitor this server served; the browser
    # sends it as X-Bivrotha-Visitor to read or change only that visitor's profile.
    # Returns {"token", "header", "subject", "expiresAt"}. ttl_seconds: 60 to 2592000 (nil = 24h).
    def visitor_token(subject, ttl_seconds: nil)
      body = { subject: subject, ttlSeconds: ttl_seconds }.compact
      send_request(:post, Routes::VISITOR_TOKENS, body)
    end

    # Who or what set each preference value (stated, inferred or network), newest first.
    def preference_history(subject, limit: 100)
      path = subject_path(Routes::PREFERENCE_HISTORY, subject)
      send_request(:get, "#{path}?limit=#{Integer(limit)}")
    end

    # Account or group profile (PRO-12): traits merge, members: replaces the list,
    # add_members: / remove_members: change it. Members are { subject:, role: }.
    def set_group(group_id, kind: nil, traits: nil, members: nil, add_members: nil,
                  remove_members: nil)
      body = { kind: kind, traits: traits, members: members, addMembers: add_members,
               removeMembers: remove_members }.compact
      send_request(:put, Routes::GROUP.sub("{group}", URI.encode_uri_component(group_id)), body)
    end

    # The group rolled up from its members' consent-gated documents (default purpose analytics).
    def get_group(group_id, purpose: nil, after: nil, limit: nil)
      q = URI.encode_www_form({ purpose: purpose, after: after, limit: limit }.compact)
      path = Routes::GROUP.sub("{group}", URI.encode_uri_component(group_id))
      send_request(:get, q.empty? ? path : "#{path}?#{q}")
    end

    # The one recommend body (docs/recommendations.md); extra keywords (strategy:, itemId:, candidateIds:,
    # candidates:, seenIds:, filters:, rules:, fields:) are sent as-is. candidates: [{id:, brand:, size:,
    # category:, price: (number or {amount:, currency:})}]; the response's "removed" lists [{id, reason}]
    # for candidates left out.
    def recommend(slot: nil, catalog: nil, subject: nil, limit: nil, purpose: nil, **extra)
      body = extra.merge(slot: slot, catalog: catalog, subject: subject, limit: limit, purpose: purpose).compact
      send_request(:post, Routes::RECOMMEND, body)
    end

    # What visitors like this one went on to do (POST /v1/lookalike, docs/lookalikes.md): aggregates
    # over >= 50 similar past visitors, never ids. Works from `context` alone; nothing is attached for you.
    def lookalike(context = nil, subject: nil, consent: nil, scope: nil, outcomes: nil, explain: nil)
      send_request(:post, Routes::LOOKALIKE, { subject: subject, context: context, consent: consent, scope: scope,
                                               outcomes: outcomes, explain: explain }.compact)
    end

    # Similarity to a seed (segment, audience, list, "best_customers"): {"score", "percentile"}.
    def lookalike_score(seed, subject: nil, context: nil, explain: nil)
      raise ArgumentError, "seed is required" if blank?(seed)

      send_request(:post, Routes::LOOKALIKE_SCORE, { seed: seed, subject: subject, context: context, explain: explain }.compact)
    end

    # Management API (EV-10, REC-3): the host the token URL points at, like the py SDK.
    def delete_events(subject: nil, event_id: nil, from: nil, to: nil, event_name: nil, dry_run: false)
      raise ArgumentError, "subject, event_id or a time range required" if [subject, event_id, from, to].all? { blank?(_1) }

      send_request(:delete, mgmt("/events", subject: subject, eventId: event_id, from: from, to: to,
                                            eventName: event_name, propertyId: @property,
                                            dryRun: dry_run ? "true" : nil), nil, Bivrotha.uuid7)
    end

    # Full refund when amount (a decimal string) is nil.
    def refund(event_id, reason, amount: nil, currency: nil)
      body = { eventId: event_id, reason: reason, amount: amount, currency: currency }.compact
      send_request(:post, mgmt("/events/refunds"), body, Bivrotha.uuid7)
    end

    def refunds(event_id: nil) = send_request(:get, mgmt("/events/refunds", eventId: event_id))

    # PUT /catalogs/items in chunks of 1000. mode "replace" over more than one chunk uses a replace
    # session: nothing is deleted until commit; a failed chunk aborts it. effects "profile_only" or "none"
    # (MK-44) stores the items without letting their changes start journeys (a history load); "all" or nil sends nothing.
    def catalog_upsert(items, catalog: "default", mode: "upsert", effects: nil)
      return { "upserted" => 0 } if items.empty?

      url = mgmt("/catalogs/items")
      rid = nil
      rid = send_request(:post, mgmt("/catalogs/items/replace"), { catalog: catalog }, Bivrotha.uuid7)["replaceId"] if mode == "replace" && items.size > 1000
      upserted, deleted = 0, nil
      begin
        items.each_slice(1000) do |chunk|
          body = { catalog: catalog, mode: mode, items: chunk, replaceId: rid }.compact
          body[:effects] = effects if %w[profile_only none].include?(effects.to_s)
          r = send_request(:put, url, body, Bivrotha.uuid7) || {}
          upserted += r.fetch("upserted", 0)
          deleted = r.fetch("deleted", deleted)
        end
        deleted = send_request(:post, mgmt("/catalogs/items/replace/commit"), { catalog: catalog, replaceId: rid }, Bivrotha.uuid7)["deleted"] if rid
      rescue StandardError
        begin
          send_request(:delete, mgmt("/catalogs/items/replace", replaceId: rid)) if rid
        rescue StandardError
          nil
        end
        raise
      end
      deleted.nil? ? { "upserted" => upserted } : { "upserted" => upserted, "deleted" => deleted }
    end

    # POST /catalogs/items/import (RC-27): queues an import of the file at url; the options (catalog, format,
    # compression, mode, replaceId, maxRejects, effects) are posted as given.
    def catalog_import(url, **options) = send_request(:post, mgmt("/catalogs/items/import"), { url: url, **options }, Bivrotha.uuid7)

    # DELETE /catalogs/items by ids, in chunks of 1000. reason "sold" (MK-44) logs each delete as a sale, which
    # starts the journeys whose entry is a sold change; the default "removed" starts none.
    def catalog_delete(ids, catalog: "default", reason: nil)
      deleted = 0
      ids.each_slice(1000) do |chunk|
        body = { catalog: catalog, ids: chunk }
        body[:reason] = "sold" if reason.to_s == "sold"
        deleted += (send_request(:delete, mgmt("/catalogs/items"), body, Bivrotha.uuid7) || {}).fetch("deleted", 0)
      end
      { "catalog" => catalog, "deleted" => deleted }
    end

    # GET /catalogs/changes (MK-44): what the catalog log detected (created, price_dropped, back_in_stock, sold, ...),
    # oldest first. Page with after; nextAfter is set while more follow. Only the options given are sent.
    def catalog_changes(catalog: nil, kind: nil, after: nil, limit: nil)
      send_request(:get, mgmt("/catalogs/changes", { catalog: catalog, kind: kind, after: after, limit: limit }.compact))
    end

    # Every item of a management list ("/audiences", "/aspects", ...) as a lazy Enumerator, fetched page
    # by page until nextCursor is null. The query (sort, limit, search, filter[field]) is kept, not mutated.
    def paginate(path, query = {})
      Enumerator.new do |y|
        q = query.dup
        loop do
          page = send_request(:get, mgmt(path, q)) || {}
          (page.values_at("items", "rows", "members", "nodes", "profiles").compact.first || []).each { y << _1 }
          nxt = page["nextCursor"] || page["next"] # profile export answers `next`
          break if blank?(nxt)

          q = q.merge("cursor" => nxt)
        end
      end
    end

    # The aspect catalogue: list, all, get, domains, set_override, clear_override.
    def aspects = Aspects.new(self)

    # GET /billing: plan, period, usage and devLookups {used, limit}.
    def billing = send_request(:get, mgmt("/billing"))

    # POST /schemas/vocabulary -> {vocabulary, events: [{eventName, status, error?}]}. merge: true also adds
    # the vocabulary's missing optional fields to events the org already registered.
    # pack: installs one named pack (core, app_lifecycle, live_commerce, marketplace).
    def install_vocabulary(version = "v1", merge: false, pack: nil)
      send_request(:post, mgmt("/schemas/vocabulary", version: version, merge: merge ? "true" : nil, pack: pack))
    end

    # The rows of a done bulk run, read from the NDJSON of its result link (no credential is sent to it).
    # Raises Error code bulk_not_done while the run has no link.
    def recommend_bulk_download(id)
      run = recommend_bulk_get(id)
      raise Error.new(409, JSON.generate({ "error" => "bulk_not_done", "message" => "run #{id} is #{run['status']}" })) if blank?(run["resultUrl"])

      status, raw = http(:get, run["resultUrl"], nil, {})
      raise Error.new(status, "bulk results: HTTP #{status}") if status >= 300

      raw.each_line.reject { _1.strip.empty? }.map { JSON.parse(_1) }
    end

    def token
      return @key unless blank?(@key)

      @mutex.synchronize do
        return @jwt[0] if @jwt && @jwt[1] - 30 > now

        status, raw = http(:post, @token_url,
                           URI.encode_www_form(grant_type: "client_credentials", client_id: @cid, client_secret: @secret),
                           { "content-type" => "application/x-www-form-urlencoded" })
        raise Error.new(status, "token request failed") if status >= 300

        j = JSON.parse(raw)
        @jwt = [j.fetch("access_token"), now + j.fetch("expires_in")]
        @jwt[0]
      end
    end

    private

    def mgmt(path, q = {})
      # `environment:` selects the data space (prod is the default and is not sent); a per-call value wins.
      q = { orgId: @org, environment: (@env_override unless @env_override == "prod") }.merge(q).reject { |_, v| blank?(v) }
      url = "#{@token_url.split("/api/oauth/token").first.chomp("/")}/api/v1#{path}"
      q.empty? ? url : "#{url}?#{URI.encode_www_form(q)}"
    end

    def subject_path(route, subject) = route.sub("{subject}", URI.encode_uri_component(subject))

    def blank?(v) = v.nil? || (v.respond_to?(:empty?) && v.empty?)

    def auth_headers
      @property ? { "x-bivrotha-property" => @property, "x-bivrotha-secret" => @key } : { "authorization" => "Bearer #{token}" }
    end

    # AJ-83: the epoch is raised when an experiment on the flag starts or resumes; a new one sends again
    def expose(key, variant, subject, epoch = 0)
      k = "#{key}\0#{variant}\0#{subject}\0#{epoch}"
      return if @exposed.key?(k) || !allowed?(DEFAULT_PURPOSE)

      @exposed[k] = true
      @exposed.shift if @exposed.size > 50_000 # bounded: forget the oldest; readouts dedupe
      track("$exposure", props: { "flag" => key, "variant" => variant }, subject: { anonymousId: subject })
    rescue Error, SystemCallError, IOError, Timeout::Error, SocketError
      nil # an exposure must never break the caller's request
    end

    # POST with retries; with offline_dir set a transient failure is kept on disk (with its
    # idempotency key, so a replay never double-counts) instead of raised.
    def deliver(path, body, idem)
      begin
        answer = send_request(:post, path, body, idem)
      rescue Error, SystemCallError, IOError, Timeout::Error, SocketError => e
        raise if @outbox.nil? || (e.is_a?(Error) && !e.retryable?)

        @outbox_mutex.synchronize do
          File.open(@outbox, "a") { |f| f.puts(JSON.generate({ "path" => path, "body" => body, "idem" => idem })) }
        end
        return
      end
      flush_offline
      answer
    end
    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def allowed?(purpose)
      p = blank?(purpose) ? DEFAULT_PURPOSE : purpose.to_s
      @mutex.synchronize { !@consent.nil? && @consent.include?(p) }
    end

    # Proto-JSON event.v1.Envelope.
    def alias_pair(pair)
      p = pair.transform_keys(&:to_s)
      at = p["observed_at"] || p["observedAt"]
      out = { "anonymousId" => p["anonymous_id"] || p["anonymousId"], "accountId" => p["account_id"] || p["accountId"] }
      out["observedAt"] = at.respond_to?(:utc) ? at.utc.strftime("%Y-%m-%dT%H:%M:%S.%LZ") : at unless at.nil?
      out
    end

    def envelope(id, name, props, subject, purpose, ids = nil, traceparent = nil)
      s = (subject || {}).transform_keys(&:to_s)
      purpose = blank?(purpose) ? DEFAULT_PURPOSE : purpose.to_s
      acct = s["accountId"]
      # The anonymous id only when there is one: with accountId alone the edge stores the event under the
      # account, and an event id never stands in for a subject.
      wire = {}
      wire["propertyIdScoped"] = s["anonymousId"] unless blank?(s["anonymousId"])
      wire["accountId"] = acct unless blank?(acct)
      wire["identifiers"] = ids unless blank?(ids)
      tp = Bivrotha.valid_traceparent(traceparent) || Thread.current[:bivrotha_traceparent]
      {
        "eventId" => id, "eventName" => name, "schemaVersion" => 1,
        "occurredAt" => Time.now.utc.strftime("%Y-%m-%dT%H:%M:%S.%LZ"),
        "subject" => wire, "purposes" => [PURPOSES.fetch(purpose, purpose)],
        "attributes" => props || {},
        "provenance" => { "sdk" => "bivrotha-ruby", "sdkVersion" => VERSION }
      }.merge(tp ? { "traceparent" => tp } : {})
    end

    def send_request(method, path, body = nil, idem = nil)
      payload = body && JSON.generate(body)
      attempt = 0
      loop do
        last = attempt >= @retries
        wait = 0
        begin
          h = auth_headers
          h["content-type"] = "application/json" if payload
          h["idempotency-key"] = idem if idem
          status, raw, _etag, retry_after = http(method, path.start_with?("http://", "https://") ? path : @base + path, payload, h)
        rescue SystemCallError, IOError, Timeout::Error, SocketError
          raise if last
        else
          return raw.empty? || status == 204 ? nil : JSON.parse(raw) if status < 300

          err = Error.from_response(status, raw, retry_after)
          raise err if !err.retryable? || last

          wait = err.retry_after || 0
        end
        @sleep.call([wait, rand * [5.0, 0.1 * (2**attempt)].min].max)
        attempt += 1
      end
    end

    def http(method, url, payload, headers)
      uri = URI(url)
      klass = { get: Net::HTTP::Get, put: Net::HTTP::Put, delete: Net::HTTP::Delete }
              .fetch(method, Net::HTTP::Post)
      req = klass.new(uri, headers)
      req.body = payload if payload
      res = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https",
                                                open_timeout: @timeout, read_timeout: @timeout) { |h| h.request(req) }
      [res.code.to_i, res.body.to_s, res["etag"].to_s, res["retry-after"]]
    end
  end

  # Aspects (/api/v1/aspects) through a Client's management helper.
  class Aspects
    def initialize(client) = @c = client

    # One page: {items, total, nextCursor}.
    # type: one value type or a list (comma-joined); origin: "org" keeps only the org's own aspects.
    def list(search: nil, domain: nil, sensitivity: nil, limit: nil, cursor: nil, type: nil, origin: nil)
      req(:get, "/aspects", { search: search, domain: domain, sensitivity: sensitivity, limit: limit, cursor: cursor,
                              type: type.is_a?(Array) ? type.join(",") : type, origin: origin })
    end

    # Every matching aspect, paged lazily.
    def all(search: nil, domain: nil, sensitivity: nil, limit: nil)
      @c.paginate("/aspects", { search: search, domain: domain, sensitivity: sensitivity, limit: limit }.compact)
    end

    # One aspect with relations {out, in} and graph {nodes, edges} (depth 1 or 2).
    # types narrows the relation kinds, min_weight the edges.
    def get(key, depth: nil, types: nil, min_weight: nil)
      req(:get, "/aspects/#{URI.encode_uri_component(key)}", { depth: depth, types: types.is_a?(Array) ? types.join(",") : types, minWeight: min_weight })
    end

    def domains = req(:get, "/aspects/domains")

    # override: {disabled?, label?, purposes?, explicitConsent?} (nil resets a field).
    def set_override(key, override) = req(:put, "/aspects/#{URI.encode_uri_component(key)}/override", {}, override)

    def clear_override(key) = req(:delete, "/aspects/#{URI.encode_uri_component(key)}/override")

    private

    def req(method, path, q = {}, body = nil) = @c.send(:send_request, method, @c.send(:mgmt, path, q), body)
  end

  # Long-running management operations (imports, exports, bulk requests): /jobs.
  class Jobs
    def initialize(client) = @c = client

    # One page, newest first: {"items", "total", "nextCursor"}; pass nextCursor back as cursor.
    def list(kind: nil, status: nil, limit: nil, cursor: nil)
      req(:get, "/jobs", { kind: kind, status: status, limit: limit, cursor: cursor })
    end

    def get(id) = req(:get, "/jobs/#{URI.encode_uri_component(id)}")

    # Cancels a queued or running job; 409 conflict when it has already ended.
    def cancel(id) = req(:post, "/jobs/#{URI.encode_uri_component(id)}/cancel")

    # Polls until the job has ended and returns it (succeeded, failed or cancelled: check "status").
    # Raises Error code job_wait_timeout (status 0) after timeout_ms; the job keeps running.
    def wait(id, timeout_ms: 300_000, interval_ms: 2000)
      until_at = Process.clock_gettime(Process::CLOCK_MONOTONIC) + (timeout_ms / 1000.0)
      loop do
        job = get(id)
        return job unless %w[queued running].include?(job["status"])

        left = until_at - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        raise Error.new(0, JSON.generate({ "error" => "job_wait_timeout", "message" => "job #{id} is still #{job['status']}" })) if left <= 0

        @c.instance_variable_get(:@sleep).call([interval_ms / 1000.0, left].min)
      end
    end

    private

    def req(method, path, q = {}) = @c.send(:send_request, method, @c.send(:mgmt, path, q))
  end
end
