require "minitest/autorun"
require "tmpdir"
require "bivrotha"

# Client paths with the network replaced: revoke and the offline outbox.
class OfflineTest < Minitest::Test
  class Stub < Bivrotha::Client
    attr_accessor :calls, :down

    def http(method, url, payload, headers)
      (@calls ||= []) << [method, url, payload && JSON.parse(payload), headers]
      raise SocketError, "down" if @down
      [200, '{"revoked":["collection_stopped"]}', ""]
    end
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
