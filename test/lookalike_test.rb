require "minitest/autorun"
require "json"
require "bivrotha"

LOOKALIKE_FIXTURE = [File.expand_path("../testdata/conformance.json", __dir__), File.expand_path("../../conformance.json", __dir__)]
                    .find { |p| File.exist?(p) }

class LookalikeConformanceTest < Minitest::Test
  JSON.parse(File.read(LOOKALIKE_FIXTURE))["lookalike"]["cases"].each_with_index do |c, i|
    define_method("test_lookalike_#{i}_#{c["name"].gsub(/\W+/, "_")}") do
      cl = Bivrotha::Client.new(base_url: "http://127.0.0.1:1", api_key: "k")
      seen = []
      cl.define_singleton_method(:send_request) do |m, p, b = nil, _i = nil|
        seen << { "method" => m.to_s.upcase, "path" => p, "body" => JSON.parse(JSON.generate(b)) }
        c["response"]
      end
      call = c["call"]
      opts = (call["options"] || {}).transform_keys(&:to_sym)
      run = lambda do
        call["op"] == "lookalike" ? cl.lookalike(call["context"], **opts) : cl.lookalike_score(call["seed"], **opts)
      end
      if c["error"]
        assert_raises(ArgumentError) { run.call }
        assert_empty seen
      else
        assert_equal c["result"], run.call
        assert_equal [c["request"]], seen
      end
    end
  end
end
