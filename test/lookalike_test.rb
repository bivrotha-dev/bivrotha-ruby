require "minitest/autorun"
require "json"
require "bivrotha"

LOOKALIKE_FIXTURE = [File.expand_path("../testdata/conformance.json", __dir__), File.expand_path("../../conformance.json", __dir__)]
                    .find { |p| File.exist?(p) }

# The lookalike and recommend sections: edge calls, stubbed at the HTTP layer so typed errors are real.
class LookalikeConformanceTest < Minitest::Test
  doc = JSON.parse(File.read(LOOKALIKE_FIXTURE))
  (doc["lookalike"]["cases"] + doc["recommend"]["cases"]).each_with_index do |c, i|
    define_method("test_edge_#{i}_#{c["name"].gsub(/\W+/, "_")}") do
      skip "server SDKs send no visitor token" if c.key?("visitorToken")
      cl = Bivrotha::Client.new(base_url: "http://edge", api_key: "k", sleep: ->(_) {})
      seen = []
      cl.define_singleton_method(:http) do |m, url, payload, _h|
        seen << { "method" => m.to_s.upcase, "path" => url.delete_prefix("http://edge"), "body" => JSON.parse(payload) }
        [c.fetch("status", 200), JSON.generate(c["response"]), ""]
      end
      call = c["call"]
      opts = (call["options"] || {}).transform_keys(&:to_sym)
      run = lambda do
        case call["op"]
        when "lookalike" then cl.lookalike(call["context"], **opts)
        when "recommend" then cl.recommend(**call["body"].transform_keys(&:to_sym))
        else cl.lookalike_score(call["seed"], **opts)
        end
      end
      if c["error"] == true
        assert_raises(ArgumentError) { run.call }
        assert_empty seen
        next
      end
      if c["error"]
        e = assert_raises(Bivrotha::Error) { run.call }
        assert_equal [c["error"]["status"], c["error"]["code"]], [e.status, e.code]
      else
        assert_equal c["result"], run.call
      end
      assert_equal [c["request"]], seen
    end
  end
end
