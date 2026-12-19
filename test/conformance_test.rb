require "minitest/autorun"
require "socket"
require "net/http"
require "bivrotha"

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
    when "aspects.list" then a.list(**pick.(:search, :domain, :sensitivity, :limit, :cursor))
    when "aspects.all" then a.all(**pick.(:search, :domain, :sensitivity, :limit)).to_a
    when "aspects.get" then a.get(call["key"], depth: call["depth"])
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
    else cl.install_vocabulary(call.fetch("version", "v1"), merge: call.fetch("merge", false))
    end
  end

  DOC = JSON.parse(File.read(FIXTURE))
  (DOC["management"]["cases"] + DOC["jobs"]["cases"]).each_with_index do |c, i|
    define_method("test_management_#{i}_#{c["name"].gsub(/\W+/, "_")}") do
      cl = Bivrotha::Client.new(base_url: "http://edge", api_key: "k", token_url: "http://app/api/oauth/token", sleep: ->(_) {})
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
        c["result"].nil? ? assert_nil(got) : assert_equal(c["result"], got)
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
