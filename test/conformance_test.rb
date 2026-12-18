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
