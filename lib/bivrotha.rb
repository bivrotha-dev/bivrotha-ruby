# frozen_string_literal: true

# Bivrotha server SDK (stdlib only). Mirrors sdk/go: same routes, retries and envelope.
#
# Consent is fail-closed: nothing is sent until set_consent is called, and only
# events whose purpose is granted leave the process.
require "json"
require "net/http"
require "securerandom"
require "uri"

module Bivrotha
  VERSION = "0.1.0"
  DEFAULT_PURPOSE = "analytics"
  # Mirrors the generated map in sdk/go/envelope_gen.go (event.v1 Purpose enum).
  PURPOSES = %w[personalization analytics advertising recommendations measurement research security clean_room]
             .to_h { |p| [p, "PURPOSE_#{p.upcase}"] }.freeze

  # Raised for non-retryable (or exhausted) HTTP failures.
  # code, message, fields, request_id and docs come from the API error shape
  # {error, message, fields:[{path, rule}], requestId, docs}.
  class Error < StandardError
    attr_reader :status, :body, :code, :fields, :request_id, :docs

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
      msg = j["message"] || body.to_s[0, 500]
      super("bivrotha: http #{status} #{@code}: #{msg.to_s.empty? ? @code : msg}")
    end

    def retryable?
      [408, 429].include?(status) || status >= 500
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

  # UUIDv7 (the edge requires v7 event ids).
  def self.uuid7
    b = [Process.clock_gettime(Process::CLOCK_REALTIME, :millisecond)].pack("Q>")[2, 6].bytes + SecureRandom.random_bytes(10).bytes
    b[6] = (b[6] & 0x0f) | 0x70
    b[8] = (b[8] & 0x3f) | 0x80
    h = b.pack("C*").unpack1("H*")
    "#{h[0, 8]}-#{h[8, 4]}-#{h[12, 4]}-#{h[16, 4]}-#{h[20, 12]}"
  end

  class Client
    # property_id set: api_key is a property secret, sent as X-Bivrotha-* headers.
    def initialize(base_url:, api_key: nil, client_id: nil, client_secret: nil, property_id: nil,
                   max_retries: 3, timeout: 10, sleep: ->(s) { Kernel.sleep(s) })
      raise ArgumentError, "api_key or client_id+client_secret required" if blank?(api_key) && (blank?(client_id) || blank?(client_secret))

      @base = base_url.chomp("/")
      @key, @cid, @secret, @property = api_key, client_id, client_secret, property_id
      @retries, @timeout, @sleep = [max_retries, 0].max, timeout, sleep
      @mutex = Mutex.new
      @jwt = nil
      @consent = nil # nil = unset = denied
    end

    # Replaces the granted purposes. Until called, every send is dropped.
    def set_consent(purposes)
      @mutex.synchronize { @consent = purposes.map(&:to_s).freeze }
    end

    # Returns false (nothing on the wire) when the purpose is not consented.
    # The idempotency key is generated once and reused across retries.
    def track(event, props: {}, subject: {}, purpose: DEFAULT_PURPOSE)
      return false unless allowed?(purpose)

      id = Bivrotha.uuid7
      send_request(:post, "/v1/events", envelope(id, event, props, subject, purpose), id)
      true
    end

    # Each item: { event:, props:, subject:, purpose: }. Sends only consented events; returns how many.
    def batch(events)
      items = events.map { |e| e.transform_keys(&:to_s) }.select { |e| allowed?(e["purpose"]) }
                    .map { |e| envelope(Bivrotha.uuid7, e["event"], e["props"], e["subject"], e["purpose"]) }
      send_request(:post, "/v1/batch", { "events" => items }, Bivrotha.uuid7) unless items.empty?
      items.size
    end

    # Sends the normalised raw contact over TLS; the edge tokenises it.
    def identify(account_id: nil, anonymous_id: nil, contact: nil, traits: {}, purpose: DEFAULT_PURPOSE)
      return false unless allowed?(purpose)

      ids = Bivrotha.normalize_contact(contact || {}).map { |k, v| { "kind" => k, "value" => v } }
      id = Bivrotha.uuid7
      send_request(:post, "/v1/identify",
                   envelope(id, "identify", traits, { accountId: account_id, anonymousId: anonymous_id }, purpose, ids), id)
      true
    end

    def features(subject, patterns, purpose)
      q = URI.encode_www_form(names: patterns.join(","), purpose: purpose)
      send_request(:get, "/v1/profiles/#{URI.encode_uri_component(subject)}/features?#{q}")
    end

    # The one recommend body (docs/recommendations.md); extra keywords (strategy:, itemId:, candidateIds:,
    # seenIds:, filters:, rules:, fields:) are sent as-is.
    def recommend(slot: nil, catalog: nil, subject: nil, limit: nil, purpose: nil, **extra)
      body = extra.merge(slot: slot, catalog: catalog, subject: subject, limit: limit, purpose: purpose).compact
      send_request(:post, "/v1/recommend", body)
    end

    def token
      return @key unless blank?(@key)

      @mutex.synchronize do
        return @jwt[0] if @jwt && @jwt[1] - 30 > now

        status, raw = http(:post, "/v1/oauth/token",
                           URI.encode_www_form(grant_type: "client_credentials", client_id: @cid, client_secret: @secret),
                           { "content-type" => "application/x-www-form-urlencoded" })
        raise Error.new(status, "token request failed") if status >= 300

        j = JSON.parse(raw)
        @jwt = [j.fetch("access_token"), now + j.fetch("expires_in")]
        @jwt[0]
      end
    end

    private

    def blank?(v) = v.nil? || v.empty?
    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def allowed?(purpose)
      p = blank?(purpose) ? DEFAULT_PURPOSE : purpose.to_s
      @mutex.synchronize { !@consent.nil? && @consent.include?(p) }
    end

    # Proto-JSON event.v1.Envelope. The scoped id falls back to anonymous/account id, then the event id.
    def envelope(id, name, props, subject, purpose, ids = nil)
      s = (subject || {}).transform_keys(&:to_s)
      purpose = blank?(purpose) ? DEFAULT_PURPOSE : purpose.to_s
      acct = s["accountId"]
      wire = { "propertyIdScoped" => [s["anonymousId"], acct, id].find { |v| !blank?(v) } }
      wire["accountId"] = acct unless blank?(acct)
      wire["identifiers"] = ids unless blank?(ids)
      {
        "eventId" => id, "eventName" => name, "schemaVersion" => 1,
        "occurredAt" => Time.now.utc.strftime("%Y-%m-%dT%H:%M:%S.%LZ"),
        "subject" => wire, "purposes" => [PURPOSES.fetch(purpose, purpose)],
        "attributes" => props || {},
        "provenance" => { "sdk" => "bivrotha-ruby", "sdkVersion" => VERSION }
      }
    end

    def send_request(method, path, body = nil, idem = nil)
      payload = body && JSON.generate(body)
      attempt = 0
      loop do
        last = attempt >= @retries
        begin
          h = @property ? { "x-bivrotha-property" => @property, "x-bivrotha-secret" => @key } : { "authorization" => "Bearer #{token}" }
          h["content-type"] = "application/json" if payload
          h["idempotency-key"] = idem if idem
          status, raw = http(method, path, payload, h)
        rescue SystemCallError, IOError, Timeout::Error, SocketError
          raise if last
        else
          return raw.empty? || status == 204 ? nil : JSON.parse(raw) if status < 300
          raise Error.new(status, raw) if !(status == 429 || status >= 500) || last
        end
        @sleep.call(rand * [5.0, 0.1 * (2**attempt)].min)
        attempt += 1
      end
    end

    def http(method, path, payload, headers)
      uri = URI(@base + path)
      req = (method == :get ? Net::HTTP::Get : Net::HTTP::Post).new(uri, headers)
      req.body = payload if payload
      res = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https",
                                                open_timeout: @timeout, read_timeout: @timeout) { |h| h.request(req) }
      [res.code.to_i, res.body.to_s]
    end
  end
end
