# frozen_string_literal: true

require "json"
require "net/http"
require "openssl"
require "uri"
require_relative "webhooks_gen"

module Bivrotha
  # Headers of a Bivrotha webhook delivery.
  WEBHOOK_SIGNATURE_HEADER = "X-Bivrotha-Signature"
  WEBHOOK_EVENT_HEADER = "X-Bivrotha-Event"
  WEBHOOK_DELIVERY_HEADER = "X-Bivrotha-Delivery"
  # The largest clock difference verify_webhook accepts, in seconds.
  DEFAULT_WEBHOOK_TOLERANCE = 300
  # The most envelopes one request carries (the edge answers 400 too_many past it).
  MAX_ENVELOPE_BATCH = 100

  # A verified webhook: type (a deprecated segment_* name already replaced by its successor), family
  # (nil for a type this SDK version does not know), delivery_id and the parsed body (data).
  WebhookEvent = Struct.new(:type, :family, :delivery_id, :data)

  class << self
    # The signature header value for body at unix time t: t=<unix>,v1=<hex hmac-sha256 of "<t>.<body>">.
    def sign_webhook(secret, body, t)
      "t=#{t},v1=#{webhook_mac(secret, "#{t}.#{body}")}"
    end

    # True when header signs body and its timestamp is within tolerance seconds of now (Integer; default
    # the clock). Any v1 may match: while a secret is rotated the header carries one v1 per secret.
    # Verify against the raw body, before any JSON parsing.
    def verify_webhook(secret, body, header, tolerance: DEFAULT_WEBHOOK_TOLERANCE, now: nil)
      tolerance = DEFAULT_WEBHOOK_TOLERANCE unless tolerance&.positive?
      ts = nil
      v1s = []
      header.to_s.split(",").each do |p|
        k, v = p.strip.split("=", 2)
        next if v.nil?

        ts = v if k == "t"
        v1s << v if k == "v1" && !v.empty?
      end
      return false unless ts&.match?(/\A-?\d+\z/) && !v1s.empty?
      return false if ((now || Time.now.to_i) - ts.to_i).abs > tolerance

      want = webhook_mac(secret, "#{ts}.#{body}")
      v1s.map { |v| secure_equal?(v, want) }.any?
    end

    # Verifies a webhook against its raw body and returns a WebhookEvent. Pass the request headers (a
    # Hash, any case), or signature alone with event: naming the type. Raises Bivrotha::Error with code
    # webhook_signature_invalid (401: bad or missing signature, or a timestamp outside the tolerance) or
    # webhook_payload_invalid (400: the body is not JSON). The legacy sha256=<hmac of body> of status
    # subscriptions is accepted. A type this SDK version does not know comes back with a nil family, so a
    # type added later never breaks a receiver; with strict: true it raises webhook_unknown_type instead.
    def construct_event(secret, body, headers = {}, signature: nil, event: nil, delivery_id: nil, strict: false,
                        tolerance: DEFAULT_WEBHOOK_TOLERANCE, now: nil)
      headers = headers.to_h.transform_keys { |k| k.to_s.downcase }
      sig = signature || headers[WEBHOOK_SIGNATURE_HEADER.downcase]
      ok = if sig.to_s.start_with?("sha256=")
             secure_equal?(sig[7..], webhook_mac(secret, body))
           else
             verify_webhook(secret, body, sig, tolerance: tolerance, now: now)
           end
      unless ok
        raise webhook_refusal(401, "webhook_signature_invalid",
                              "webhook signature does not match the body, or its timestamp is outside the tolerance")
      end

      data = begin
        JSON.parse(body)
      rescue JSON::ParserError
        raise webhook_refusal(400, "webhook_payload_invalid", "webhook body is not JSON")
      end
      named = non_empty(headers[WEBHOOK_EVENT_HEADER.downcase]) || event || webhook_type_of(data)
      raise webhook_refusal(400, "webhook_unknown_type", "the webhook names no event type") unless named

      kind = WEBHOOK_SUCCESSORS.fetch(named, named)
      family = WEBHOOK_TYPES[kind]
      raise webhook_refusal(400, "webhook_unknown_type", "unknown webhook event type #{kind}") if family.nil? && strict

      delivery = non_empty(headers[WEBHOOK_DELIVERY_HEADER.downcase]) || delivery_id
      delivery ||= data["id"] if family == "management" && data.is_a?(Hash) && data["id"].is_a?(String)
      WebhookEvent.new(kind, family, delivery, data)
    end

    # Sends 1 to MAX_ENVELOPE_BATCH envelopes (hashes with string or symbol keys) to a connector source
    # (the ingestUrl of POST /integrations), signed with the source's secret. A batch is not atomic:
    # read the per-item results, one per envelope in request order, each a Hash with string keys. A
    # single envelope the consent lane did not keep comes back with "lane" => "anonymous". A refused
    # request (401, 400 too_many) raises Bivrotha::Error; an empty or oversized batch is refused without
    # a request. now is a unix time (default the clock).
    def send_envelopes(ingest_url, secret, envelopes, now: nil)
      envelopes = Array(envelopes)
      if envelopes.empty? || envelopes.size > MAX_ENVELOPE_BATCH
        raise Error.new(400, JSON.generate(error: "too_many",
                                           message: "a batch holds 1 to #{MAX_ENVELOPE_BATCH} envelopes, got #{envelopes.size}"))
      end

      body = JSON.generate(envelopes.size == 1 ? envelopes[0] : envelopes)
      uri = URI(ingest_url)
      req = Net::HTTP::Post.new(uri)
      req["Content-Type"] = "application/json"
      req[WEBHOOK_SIGNATURE_HEADER] = sign_webhook(secret, body, now || Time.now.to_i)
      req.body = body
      res = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https", open_timeout: 30, read_timeout: 30) { |h| h.request(req) }
      raw = res.body.to_s.byteslice(0, 1 << 20).to_s.dup.force_encoding(Encoding::UTF_8).scrub
      status = res.code.to_i
      raise Error.from_response(status, raw) unless status.between?(200, 299)

      answer = begin
        JSON.parse(raw)
      rescue JSON::ParserError
        {} # an unreadable 2xx body is an answer with nothing in it
      end
      answer = {} unless answer.is_a?(Hash)
      return answer["results"] if answer["results"].is_a?(Array)

      first = envelopes[0]
      one = { "id" => first["id"] || first[:id], "status" => "accepted", "events" => answer["accepted"].to_i }
      w = answer["warnings"]
      one.merge!("lane" => "anonymous", "reason" => w[0]["code"]) if w.is_a?(Array) && w[0].is_a?(Hash)
      [one]
    end

    private

    def webhook_refusal(status, code, message) = Error.new(status, JSON.generate(error: code, message: message))

    def non_empty(v) = v.is_a?(String) && !v.empty? ? v : nil

    # The type of a body that carries no X-Bivrotha-Event (journey sends, or a bare signature).
    def webhook_type_of(data)
      return nil unless data.is_a?(Hash)
      return data["type"] if data["type"].is_a?(String)
      return "alert.#{data['status']}" if data["source"] == "bivrotha" && %w[firing resolved].include?(data["status"])
      if data["name"] == "journey.send"
        return data["attributes"].is_a?(Hash) && data["attributes"].key?("reason") ? "journey.message_failed" : "journey.message_sent"
      end
      data["kind"] if data["kind"].is_a?(String) && data.key?("change_id")
    end

    def webhook_mac(secret, msg) = OpenSSL::HMAC.hexdigest("SHA256", secret.to_s, msg)

    # Constant-time for equal lengths (a length difference is not secret: it is not a valid signature).
    def secure_equal?(a, b)
      return false unless a.bytesize == b.bytesize

      a.bytes.zip(b.bytes).reduce(0) { |acc, (x, y)| acc | (x ^ y) }.zero?
    end
  end
end
