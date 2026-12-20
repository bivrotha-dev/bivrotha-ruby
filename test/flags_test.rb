require "minitest/autorun"
require "tmpdir"
require "bivrotha"

VECTORS = JSON.parse(File.read([File.expand_path("../testdata/flags-v2-vectors.json", __dir__),
                                 File.expand_path("../../flags-v2-vectors.json", __dir__)].find { |p| File.exist?(p) }))

class FlagsTest < Minitest::Test
  FLAGS = VECTORS["flags"].to_h { |f| [f["key"], f] }

  def test_bucket_and_shared_v2_vectors
    VECTORS["bucket"].each do |b|
      assert_equal b["value"], format("%.12f", Bivrotha::Flags.bucket(b["salt"], b["flag"], b["subject"]))
    end
    VECTORS["cases"].each do |c|
      assert_equal c["expect"], Bivrotha::Flags.evaluate(FLAGS[c["flag"]], c["ctx"]), c["name"]
    end
  end

  def test_rfc3339
    start = Bivrotha::Flags.parse_rfc3339_ms("2026-12-17T10:00:00Z")
    assert_equal 1_797_501_600_000, start
    assert_equal start + (23 * 3_600_000) + 500, Bivrotha::Flags.parse_rfc3339_ms("2026-12-18T10:00:00.500+01:00")
    assert_nil Bivrotha::Flags.parse_rfc3339_ms("2026-13-01T00:00:00Z")
  end
end

# Client paths with the network replaced: flags, revoke and the offline outbox.
class ClientFlagsTest < Minitest::Test
  class Stub < Bivrotha::Client
    attr_accessor :calls, :down, :doc

    def http(method, url, payload, headers)
      (@calls ||= []) << [method, url, payload && JSON.parse(payload), headers]
      raise SocketError, "down" if @down
      return [200, JSON.generate(@doc), "\"e1\""] if url.end_with?("/v1/flags")

      [200, '{"revoked":["collection_stopped"]}', ""]
    end
  end

  def test_flags_sticky_one_exposure
    c = Stub.new(base_url: "https://e", api_key: "s", property_id: "p")
    c.doc = { "environment" => "prod", "flags" => VECTORS["flags"] }
    assert_equal "control", c.flag("checkout", "acct-42")
    assert_nil c.calls
    c.set_consent(%w[analytics personalization])
    v = c.flag("checkout", "acct-42")
    20.times { assert_equal v, c.flag("checkout", "acct-42") }
    assert_equal 1, c.calls.count { |x| x[1].end_with?("/v1/flags") }
    assert_equal 1, c.calls.count { |x| x[1].end_with?("/v1/events") }
    assert_equal "fb", c.flag("missing", "u1", fallback: "fb")
  end

  def test_a_raised_epoch_sends_the_exposure_again_and_the_same_epoch_does_not
    c = Stub.new(base_url: "https://e", api_key: "s", property_id: "p")
    c.set_consent(%w[analytics personalization])
    exposures = -> { c.calls.count { |x| x[1].end_with?("/v1/events") } }
    serve = -> { 2.times { c.flag("checkout", "acct-42") } }
    c.doc = { "environment" => "prod", "flags" => VECTORS["flags"] }
    serve.call
    assert_equal 1, exposures.call
    c.doc = { "environment" => "prod", "flags" => VECTORS["flags"].map { |f| f.merge("epoch" => 1) } }
    c.refresh_flags
    serve.call
    assert_equal 2, exposures.call
    c.refresh_flags
    serve.call
    assert_equal 2, exposures.call
  end

  def test_revoke_and_offline_outbox
    Dir.mktmpdir do |dir|
      c = Stub.new(base_url: "https://e", api_key: "s", offline_dir: dir, max_retries: 0, sleep: ->(_) {})
      c.set_consent(["analytics"])
      c.down = true
      assert c.track("a")
      assert_equal 1, File.readlines(File.join(dir, "bivrotha-outbox.jsonl")).size
      c.down = false
      c.track("b")
      assert_equal 0, c.flush_offline
      assert_equal 3, c.calls.count { |x| x[0] == :post } # a (failed), b, then a replayed
      out = c.revoke("u1", purposes: ["analytics"], erase: true)
      assert_equal ["collection_stopped"], out["revoked"]
      assert_equal({ "subject" => "u1", "purposes" => ["PURPOSE_ANALYTICS"], "erase" => true }, c.calls.last[2])
    end
  end
end
