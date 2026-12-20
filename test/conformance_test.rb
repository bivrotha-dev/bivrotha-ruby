require "minitest/autorun"
require "socket"
require "net/http"
require "bivrotha"
require_relative "mgmt_ops_gen"

FIXTURE = [File.expand_path("../testdata/conformance.json", __dir__), File.expand_path("../../conformance.json", __dir__)]
          .find { |p| File.exist?(p) }
CASES = JSON.parse(File.read(FIXTURE))["server"]["cases"]
LIVE = %w[EDGE_URL PROPERTY_ID PROPERTY_SECRET].to_h { |k| [k, ENV["BV_#{k}"]] }
V7 = /\A\h{8}-\h{4}-7\h{3}-[89ab]\h{3}-\h{12}\z/

# Minimal in-process HTTP edge: scripted status codes, or (live) forward to the real edge.
class FakeEdge
  attr_reader :seen, :port

  def initialize(responses, upstream)
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.addr[1]
    @seen = []
    @thread = Thread.new do
      loop do
        s = @server.accept
        line = s.gets
        h = {}
        while (l = s.gets) && l != "\r\n"
          k, v = l.split(":", 2)
          h[k.downcase] = v.strip
        end
        path = line.split[1]
        raw = s.read(h["content-length"].to_i)
        @seen << [path, h, raw.empty? ? nil : JSON.parse(raw)]
        code, body = responses[@seen.size - 1], "{}"
        if upstream
          up = Net::HTTP::Post.new(URI(upstream + path), h.slice("content-type", "x-bivrotha-property", "x-bivrotha-secret", "idempotency-key"))
          up.body = raw
          r = Net::HTTP.start(up.uri.host, up.uri.port, use_ssl: up.uri.scheme == "https") { |c| c.request(up) }
          code, body = r.code.to_i, r.body.to_s
        end
        s.write("HTTP/1.1 #{code} X\r\ncontent-length: #{body.bytesize}\r\nconnection: close\r\n\r\n#{body}")
        s.close
      end
    end
  end

  def close
    @thread.kill
    @server.close
  end
end

class ConformanceTest < Minitest::Test
  def subset?(want, got)
    return want == got unless want.is_a?(Hash)

    got.is_a?(Hash) && want.all? { |k, v| got.key?(k) && subset?(v, got[k]) }
  end

  modes = ["fake"] + (LIVE.values.all? ? ["live"] : [])
  CASES.each do |c|
    modes.each do |mode|
      next if mode == "live" && !c["live"]

      define_method("test_#{c['name'].gsub(/\W+/, '_')}_#{mode}") do
        live = mode == "live"
        edge = FakeEdge.new(c["responses"], live ? LIVE["EDGE_URL"] : nil)
        begin
          cl = Bivrotha::Client.new(base_url: "http://127.0.0.1:#{edge.port}", api_key: live ? LIVE["PROPERTY_SECRET"] : "k",
                                    property_id: live ? LIVE["PROPERTY_ID"] : nil, sleep: ->(_) {})
          cl.set_consent(c["consent"]) if c["consent"]
          err = nil
          c["calls"].each do |call|
            case call["op"]
            when "track" then cl.track(call["event"], props: call["props"], subject: call["subject"], purpose: call["purpose"])
            when "batch" then cl.batch(call["events"])
            else cl.identify(account_id: call["accountId"], contact: call["contact"])
            end
          rescue Bivrotha::Error => e
            err = e
          end
          seen = edge.seen
          assert_equal c["requests"], seen.size
          if c["errorStatus"]
            assert_equal c["errorStatus"], err&.status
          else
            assert_nil err
          end
          assert_equal 1, seen.map { |_, h, _| h["idempotency-key"] }.uniq.size if c["sameIdempotencyKey"]
          if c["path"]
            assert_equal c["path"], seen[0][0]
            assert_equal "Bearer k", seen[0][1]["authorization"] unless live
          end
          assert_match V7, seen[0][2]["eventId"] if c["uuidv7"]
          assert subset?(c["body"], seen[0][2]), seen[0][2].inspect if c["body"]
          assert_equal c["batchEvents"], seen[0][2]["events"].map { |e| e["eventName"] } if c["batchEvents"]
        ensure
          edge.close
        end
      end
    end
  end

  def test_client_credentials_token_cached
    edge_hits = []
    srv = TCPServer.new("127.0.0.1", 0)
    t = Thread.new do
      loop do
        s = srv.accept
        path = s.gets.split[1]
        h = {}
        while (l = s.gets) && l != "\r\n"
          k, v = l.split(":", 2)
          h[k.downcase] = v.strip
        end
        s.read(h["content-length"].to_i)
        edge_hits << [path, h["authorization"]]
        body = path == "/api/oauth/token" ? '{"access_token":"jwt","expires_in":3600}' : "{}"
        s.write("HTTP/1.1 200 OK\r\ncontent-length: #{body.bytesize}\r\nconnection: close\r\n\r\n#{body}")
        s.close
      end
    end
    base = "http://127.0.0.1:#{srv.addr[1]}"
    cl = Bivrotha::Client.new(base_url: base, client_id: "id", client_secret: "s", token_url: "#{base}/api/oauth/token")
    cl.set_consent(["analytics"])
    2.times { cl.track("e") }
    assert_equal [["/api/oauth/token", nil], ["/v1/events", "Bearer jwt"], ["/v1/events", "Bearer jwt"]], edge_hits
  ensure
    t&.kill
    srv&.close
  end
end

# The management section: /api/v1 on the token URL's host, stubbed at the HTTP layer.
class ManagementConformanceTest < Minitest::Test
  def run_op(cl, call)
    a = cl.aspects
    pick = ->(*ks) { ks.to_h { [_1, call[_1.to_s]] }.compact }
    case call["op"]
    when "aspects.list" then a.list(**pick.(:search, :domain, :sensitivity, :limit, :cursor, :type, :origin))
    when "aspects.all" then a.all(**pick.(:search, :domain, :sensitivity, :limit)).to_a
    when "aspects.get" then a.get(call["key"], depth: call["depth"], types: call["types"], min_weight: call["minWeight"])
    when "aspects.setOverride" then a.set_override(call["key"], call["override"])
    when "aspects.clearOverride" then a.clear_override(call["key"])
    when "paginate"
      q = call["query"].dup
      out = cl.paginate(call["path"], q).to_a
      assert_equal call["query"], q
      out
    when "billing" then cl.billing
    when "tombstone.get" then cl.get_tombstone(call["subject"])
    when "tombstone.lift" then cl.lift_tombstone(call["subject"], reason: call["reason"])
    when "jobs.list" then cl.jobs.list(**pick.(:kind, :status, :limit, :cursor))
    when "jobs.get" then cl.jobs.get(call["id"])
    when "jobs.cancel" then cl.jobs.cancel(call["id"])
    when "jobs.wait" then cl.jobs.wait(call["id"], interval_ms: call.fetch("intervalMs", 2000))
    when "vocabulary.install" then cl.install_vocabulary(call.fetch("version", "v1"), merge: call.fetch("merge", false), pack: call["pack"])
    when "members.tokens" # list, then end one token when the case names it
      out = cl.members_tokens(call["userId"], { "orgId" => call["orgId"] })
      call["revoke"] ? cl.members_revoke_token(call["userId"], call["revoke"], { "orgId" => call["orgId"] }) : out
    when "recommend.bulk.download" then cl.recommend_bulk_download(call["id"])
    else
      raise "no Ruby client method for op #{call['op']}" unless MgmtOps::CALLS.key?(call["op"]) # fail, never skip

      MgmtOps::CALLS[call["op"]].call(cl, call)
    end
  end

  # every field of want is in got (extra response fields are fine)
  def within?(want, got)
    case want
    when Hash then got.is_a?(Hash) && want.all? { |k, v| within?(v, got[k]) }
    when Array then got.is_a?(Array) && got.size == want.size && want.zip(got).all? { |a, b| within?(a, b) }
    else want == got
    end
  end

  DOC = JSON.parse(File.read(FIXTURE))
  (DOC["management"]["cases"] + DOC["jobs"]["cases"]).each_with_index do |c, i|
    define_method("test_management_#{i}_#{c["name"].gsub(/\W+/, "_")}") do
      # OP-12: a case may build the client with the data-space environment, sent next to the org
      admin = c["call"]["adminEnvironment"] ? { org: c["call"]["orgId"], environment: c["call"]["adminEnvironment"] } : {}
      cl = Bivrotha::Client.new(base_url: "http://edge", api_key: "k", token_url: "http://app/api/oauth/token", sleep: ->(_) {}, **admin)
      ex = c["exchanges"].each
      test = self
      cl.define_singleton_method(:http) do |m, url, payload, _h|
        x = ex.next
        u = URI(url)
        test.assert_equal [x["request"]["method"], "app", x["request"]["path"]], [m.to_s.upcase, u.host, u.path]
        test.assert_equal x["request"].fetch("query", {}), URI.decode_www_form(u.query.to_s).to_h
        test.assert_equal x["request"]["body"], JSON.parse(payload) if x["request"].key?("body")
        [x["status"], x["response"].nil? ? "" : JSON.generate(x["response"]), ""]
      end
      if c["error"]
        e = assert_raises(Bivrotha::Error) { run_op(cl, c["call"]) }
        assert_equal [c["error"]["status"], c["error"]["code"]], [e.status, e.code]
        if c["error"]["requiredPlan"]
          assert_kind_of Bivrotha::PlanUpgradeRequired, e
          assert_equal [c["error"]["requiredPlan"], c["error"]["feature"]], [e.required_plan, e.feature]
        end
      else
        got = run_op(cl, c["call"])
        c["result"].nil? ? assert_nil(got) : assert(within?(c["result"], got), "result #{got.inspect}, want #{c['result'].inspect}")
      end
      assert_raises(StopIteration) { ex.next }
    end
  end
end

class JobsWaitTest < Minitest::Test
  def test_wait_times_out_with_job_wait_timeout
    cl = Bivrotha::Client.new(base_url: "http://edge", api_key: "k", token_url: "http://app/api/oauth/token", sleep: ->(_) {})
    cl.define_singleton_method(:http) { |*| [200, '{"id":"j1","status":"running"}', ""] }
    e = assert_raises(Bivrotha::Error) { cl.jobs.wait("j1", timeout_ms: 5, interval_ms: 1) }
    assert_equal [0, "job_wait_timeout"], [e.status, e.code]
  end
end

# CS-33 / F-P53: consent errors and consent get, against an in-process edge with scripted answers.
class ScriptedEdge
  attr_reader :seen, :port

  def initialize(responses)
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.addr[1]
    @seen = []
    @thread = Thread.new do
      loop do
        s = @server.accept
        line = s.gets
        h = {}
        while (l = s.gets) && l != "\r\n"
          k, v = l.split(":", 2)
          h[k.downcase] = v.strip
        end
        raw = s.read(h["content-length"].to_i).to_s
        @seen << { "method" => line.split[0], "path" => line.split[1] }.merge(raw.empty? ? {} : { "body" => JSON.parse(raw) })
        r = responses.shift || { "status" => 200, "body" => {} }
        body = JSON.generate(r["body"])
        extra = (r["headers"] || {}).map { |k, v| "#{k}: #{v}\r\n" }.join
        s.write("HTTP/1.1 #{r['status']} X\r\ncontent-length: #{body.bytesize}\r\n#{extra}connection: close\r\n\r\n#{body}")
        s.close
      end
    end
  end

  def close
    @thread.kill
    @server.close
  end
end

class ConsentConformanceTest < Minitest::Test
  DOC = JSON.parse(File.read(FIXTURE))

  def client(edge) = Bivrotha::Client.new(base_url: "http://127.0.0.1:#{edge.port}", api_key: "k", sleep: ->(_) {})

  DOC["consentErrors"]["cases"].each do |c|
    define_method("test_consent_errors_#{c['name'].gsub(/\W+/, '_')}") do
      edge = ScriptedEdge.new(c["responses"].map(&:dup))
      begin
        e = assert_raises(Bivrotha::Error) { client(edge).revoke(c["call"]["subject"], erase: c["call"]["erase"]) }
        assert_equal [c["error"]["status"], c["error"]["code"]], [e.status, e.code]
        assert_includes e.message, c["error"]["message"] if c["error"]["message"]
        assert_equal c["error"]["retryAfter"], e.retry_after if c["error"]["retryAfter"]
        assert_equal c["requests"], edge.seen.size
        assert_equal c["request"], edge.seen[0]
      ensure
        edge.close
      end
    end
  end

  DOC["consentGet"]["cases"].each do |c|
    define_method("test_consent_get_#{c['name'].gsub(/\W+/, '_')}") do
      edge = ScriptedEdge.new([{ "status" => c["status"], "body" => c["response"] }])
      begin
        assert_equal c["result"], client(edge).consent_get(c["call"]["subject"])
        assert_equal [c["request"]], edge.seen
      ensure
        edge.close
      end
    end
  end
end

class EventIdFromConformanceTest < Minitest::Test
  JSON.parse(File.read(FIXTURE))["eventIdFrom"]["cases"].each_with_index do |c, i|
    define_method("test_event_id_from_#{i}_#{c['name'].gsub(/\W+/, '_')}") do
      assert_equal c["expected"], Bivrotha.event_id_from(c["namespace"], *c["parts"])
    end
  end

  def test_namespace_must_be_a_non_empty_string
    assert_raises(ArgumentError) { Bivrotha.event_id_from("", "a") }
  end
end

# DX-107: the traceparent of an event, from the call or the request; invalid values are never sent.
class TraceConformanceTest < Minitest::Test
  JSON.parse(File.read(FIXTURE))["trace"]["cases"].each_with_index do |c, i|
    next if c["sdks"] && !c["sdks"].include?("ruby")

    define_method("test_trace_#{i}_#{c['name'].gsub(/\W+/, '_')}") do
      edge = ScriptedEdge.new([])
      begin
        cl = Bivrotha::Client.new(base_url: "http://127.0.0.1:#{edge.port}", api_key: "k", sleep: ->(_) {})
        cl.set_consent(["analytics"])
        track = -> { cl.track("e", subject: { accountId: "u" }, traceparent: c["traceparent"]) }
        c.key?("requestHeader") ? cl.with_request(traceparent: c["requestHeader"]) { track.call } : track.call
        assert_equal 1, edge.seen.size
        want = c["expect"]["traceparent"]
        want.nil? ? refute(edge.seen[0]["body"].key?("traceparent")) : assert_equal(want, edge.seen[0]["body"]["traceparent"])
      ensure
        edge.close
      end
    end
  end

  def test_request_traceparent_does_not_leak_past_the_block
    edge = ScriptedEdge.new([])
    cl = Bivrotha::Client.new(base_url: "http://127.0.0.1:#{edge.port}", api_key: "k", sleep: ->(_) {})
    cl.set_consent(["analytics"])
    cl.with_request(traceparent: "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01") { cl.track("a") }
    cl.track("b")
    assert_equal [true, false], edge.seen.map { |s| s["body"].key?("traceparent") }
  ensure
    edge.close
  end
end

class AliasBatchConformanceTest < Minitest::Test
  JSON.parse(File.read(FIXTURE))["alias"]["cases"].each_with_index do |c, i|
    next unless c["call"]["op"] == "aliasBatch"

    define_method("test_alias_batch_#{i}_#{c['name'].gsub(/\W+/, '_')}") do
      edge = ScriptedEdge.new(c["exchanges"].map { |x| { "status" => x["status"], "body" => x["response"] } })
      begin
        cl = Bivrotha::Client.new(base_url: "http://127.0.0.1:#{edge.port}", api_key: "k", sleep: ->(_) {})
        cl.set_consent(c["consent"])
        pairs = c["call"]["pairs"].map { |p| p.transform_keys { |k| k.gsub(/([A-Z])/) { "_#{$1.downcase}" }.to_sym } }
        got = cl.alias_batch(pairs, dry_run: c["call"]["dryRun"] || false)
        c["result"].nil? ? assert_nil(got) : assert_equal(c["result"], got)
        assert_equal(c["exchanges"].map { |x| [x["request"]["method"], x["request"]["path"], x["request"]["body"]] },
                     edge.seen.map { |s| [s["method"], s["path"], s["body"]] })
      ensure
        edge.close
      end
    end
  end

  def test_chunks_of_1000_and_numbers_rows_over_the_whole_list
    row = ->(i) { { "index" => i, "status" => "linked" } }
    edge = ScriptedEdge.new([{ "status" => 200, "body" => { "results" => (0...1000).map(&row), "counts" => { "linked" => 1000 } } },
                             { "status" => 200, "body" => { "results" => [row.(0)], "counts" => { "linked" => 1 } } }])
    cl = Bivrotha::Client.new(base_url: "http://127.0.0.1:#{edge.port}", api_key: "k", sleep: ->(_) {})
    cl.set_consent(["personalization"])
    r = cl.alias_batch((0..1000).map { |i| { anonymous_id: "s#{i}", account_id: "u#{i}", observed_at: Time.at(0) } })
    assert_equal [1000, 1001], [edge.seen[0]["body"]["pairs"].size, r["results"].size]
    assert_equal 1000, r["results"].last["index"]
    assert_equal 1001, r["counts"]["linked"]
    assert_equal "1970-01-01T00:00:00.000Z", edge.seen[0]["body"]["pairs"][0]["observedAt"]
  ensure
    edge.close
  end
end

# EV-20 batch defaults and the receipts of a batch (replayed, payloadMismatches, duplicate details).
class IngestConformanceTest < Minitest::Test
  JSON.parse(File.read(FIXTURE))["ingest"]["cases"].each_with_index do |c, i|
    next unless c["call"]["op"] == "batch"

    define_method("test_ingest_#{i}_#{c['name'].gsub(/\W+/, '_')}") do
      edge = ScriptedEdge.new([])
      begin
        cl = Bivrotha::Client.new(base_url: "http://127.0.0.1:#{edge.port}", api_key: "k", sleep: ->(_) {})
        cl.set_consent(c["consent"])
        cl.batch(c["call"]["events"], defaults: c["call"]["defaults"], atomic: c["call"]["atomic"] || false)
        s = edge.seen[0]
        assert_equal c["request"]["path"], s["path"].split("?")[0]
        assert_equal c["request"]["query"], s["path"].split("?")[1].to_s
        assert_equal c["request"]["defaults"], s["body"]["defaults"] if c["request"].key?("defaults")
      ensure
        edge.close
      end
    end
  end

  def test_batch_carries_the_receipt_details
    body = { "accepted" => 0, "duplicate" => 1, "replayed" => true, "payloadMismatches" => 1,
             "events" => [{ "index" => 0, "status" => "duplicate", "duplicateOf" => "e0", "firstReceivedAt" => "2026-01-01T00:00:00Z",
                            "payloadMatches" => false }] }
    edge = ScriptedEdge.new([{ "status" => 202, "body" => body }])
    cl = Bivrotha::Client.new(base_url: "http://127.0.0.1:#{edge.port}", api_key: "k", sleep: ->(_) {})
    cl.set_consent(["analytics"])
    r = cl.batch([{ event: "a", subject: { accountId: "u" } }])
    assert_equal 1, r
    assert_equal [true, 1], [r.replayed, r.payload_mismatches]
    d = r.receipts.events[0]
    assert_equal ["duplicate", "e0", "2026-01-01T00:00:00Z", false], [d.status, d.duplicate_of, d.first_received_at, d.payload_matches]
  ensure
    edge.close
  end

  def test_nothing_sent_is_not_replayed
    cl = Bivrotha::Client.new(base_url: "http://127.0.0.1:1", api_key: "k")
    r = cl.batch([{ event: "a" }])
    assert_equal [0, false, 0], [r.to_i, r.replayed, r.payload_mismatches]
  end
end
