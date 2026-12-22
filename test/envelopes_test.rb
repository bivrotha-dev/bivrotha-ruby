require "minitest/autorun"
require "socket"
require "bivrotha"

FIX = [File.expand_path("../testdata/conformance.json", __dir__), File.expand_path("../../conformance.json", __dir__)]
      .find { |p| File.exist?(p) }
WHOLE = JSON.parse(File.read(FIX))

# One-shot in-process HTTP server: answers every request with status and body, records them.
class OneShot
  attr_reader :seen, :url

  def initialize(status, body)
    @server = TCPServer.new("127.0.0.1", 0)
    @url = "http://127.0.0.1:#{@server.addr[1]}/v1/connectors/envelope"
    @seen = []
    @thread = Thread.new do
      loop do
        s = @server.accept
        s.gets
        h = {}
        while (l = s.gets) && l != "\r\n"
          k, v = l.split(":", 2)
          h[k.downcase] = v.strip
        end
        @seen << [h, s.read(h["content-length"].to_i)]
        s.write("HTTP/1.1 #{status} X\r\ncontent-length: #{body.bytesize}\r\nconnection: close\r\n\r\n#{body}")
        s.close
      end
    end
  end

  def close
    @thread.kill
    @server.close
  end
end

class EnvelopesTest < Minitest::Test
  def env(id) = { "id" => id, "type" => "acme.form.submitted", "occurred_at" => "2026-12-19T10:00:00Z", "person" => { "id" => "acc_1" } }

  def with_server(status, body)
    srv = OneShot.new(status, body)
    yield srv
  ensure
    srv&.close
  end

  def test_signs_the_raw_body_and_returns_the_per_item_results_of_a_batch
    answer = '{"accepted":1,"results":[{"id":"a","status":"accepted","events":1},{"id":"b","status":"ignored","events":0}]}'
    with_server(202, answer) do |srv|
      r = Bivrotha.send_envelopes(srv.url, "whsec", [env("a"), env("b")], now: 1_766_138_400)
      assert_equal %w[accepted ignored], r.map { |x| x["status"] }
      headers, body = srv.seen[0]
      assert_equal 2, JSON.parse(body).size
      assert_equal "application/json", headers["content-type"]
      assert Bivrotha.verify_webhook("whsec", body, headers["x-bivrotha-signature"], now: 1_766_138_400)
    end
  end

  def test_one_envelope_is_posted_as_an_object_and_symbol_keys_work
    with_server(202, '{"accepted":1}') do |srv|
      r = Bivrotha.send_envelopes(srv.url, "s", [{ id: "a", type: "t", occurred_at: "x", person: { id: "p" } }])
      assert_equal "a", JSON.parse(srv.seen[0][1])["id"]
      assert_equal [{ "id" => "a", "status" => "accepted", "events" => 1 }], r
    end
  end

  def test_refuses_an_empty_or_oversized_batch_without_a_request
    with_server(202, "{}") do |srv|
      [[], Array.new(101) { |i| env(i.to_s) }].each do |batch|
        e = assert_raises(Bivrotha::Error) { Bivrotha.send_envelopes(srv.url, "s", batch) }
        assert_equal "too_many", e.code
      end
      assert_empty srv.seen
    end
  end

  WHOLE["signedEnvelopeBatch"]["cases"].each do |c|
    define_method("test_signed_envelope_batch_#{c['name'].gsub(/\W+/, '_')}") do
      with_server(c["status"] || 202, JSON.generate(c["answer"] || {})) do |srv|
        sent = Array.new(c["envelopes"]) { |i| env("e#{i + 1}") }
        if c["error"]
          e = assert_raises(Bivrotha::Error) { Bivrotha.send_envelopes(srv.url, "s", sent) }
          assert_equal c["error"], e.code
        else
          assert_equal c["returns"], Bivrotha.send_envelopes(srv.url, "s", sent)
        end
        assert_empty srv.seen if c.key?("request") && c["request"].nil?
      end
    end
  end

  WHOLE["webhooks"]["cases"].each do |c|
    define_method("test_construct_event_#{c['name'].gsub(/\W+/, '_')}") do
      t = c["now"] + (c["skew"] || 0)
      sig = case c["signature"]
            when "v1" then Bivrotha.sign_webhook(c["secret"], c["body"], t)
            when "v1_overlap"
              "#{Bivrotha.sign_webhook('another', c['body'], t)},v1=#{Bivrotha.sign_webhook(c['secret'], c['body'], t).split(',v1=')[1]}"
            when "bad" then Bivrotha.sign_webhook("another", c["body"], t)
            when "sha256" then "sha256=#{OpenSSL::HMAC.hexdigest('SHA256', c['secret'], c['body'])}"
            end
      seen = c["tamper"] ? "#{c['body']} " : c["body"]
      args = c["bare"] ? [{}, { signature: sig, event: c["event"] }] : [c["headers"], sig ? { signature: sig } : {}]
      call = -> { Bivrotha.construct_event(c["secret"], seen, args[0], strict: c["strict"] == true, now: c["now"], **args[1]) }
      if c["expect"]["error"]
        assert_equal c["expect"]["error"], assert_raises(Bivrotha::Error, &call).code
      else
        ev = call.call
        assert_equal c["expect"]["type"], ev.type
        # assert_equal with a nil expectation fails on current minitest: nil needs assert_nil
        [[c["expect"]["family"], ev.family], [c["expect"]["deliveryId"], ev.delivery_id]].each do |want, got|
          want.nil? ? assert_nil(got) : assert_equal(want, got)
        end
      end
    end
  end

  WHOLE["webhookRotation"]["cases"].each do |c|
    define_method("test_webhook_rotation_#{c['name'].gsub(/\W+/, '_')}") do
      assert_equal c["expect"], Bivrotha.verify_webhook(c["secret"], c["body"], c["header"], now: c["now"])
    end
  end

  def test_sign_webhook_reproduces_a_vector_signature
    c = WHOLE["webhookRotation"]["cases"][0]
    assert_includes c["header"], Bivrotha.sign_webhook(c["secret"], c["body"], c["now"]).split(",v1=")[1]
    assert_equal "t=1797681600,v1=#{c['header'][/v1=(\h+)/, 1]}", Bivrotha.sign_webhook("whsec_new", c["body"], 1_797_681_600)
  end

  def test_verify_rejects_a_stale_tampered_or_missing_header
    h = Bivrotha.sign_webhook("s", "{}", 1000)
    assert Bivrotha.verify_webhook("s", "{}", h, now: 1000)
    refute Bivrotha.verify_webhook("s", "{}", h, now: 1301)
    assert Bivrotha.verify_webhook("s", "{}", h, tolerance: 400, now: 1301)
    refute Bivrotha.verify_webhook("s", "{ }", h, now: 1000)
    refute Bivrotha.verify_webhook("s", "{}", nil, now: 1000)
    refute Bivrotha.verify_webhook("s", "{}", "t=1000", now: 1000)
  end
end
