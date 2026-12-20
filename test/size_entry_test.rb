require "minitest/autorun"
require "json"
require "bivrotha"

# The `sizes` preference (PF-72): entries go out under values.sizes, unset keys left out.
class SizeEntryTest < Minitest::Test
  def test_set_sizes_sends_entries_without_unset_keys
    cl = Bivrotha::Client.new(base_url: "http://edge", api_key: "k", sleep: ->(_) {})
    cl.set_consent(["personalization"])
    seen = []
    cl.define_singleton_method(:http) do |m, url, payload, _h|
      seen << { "method" => m.to_s.upcase, "path" => url.delete_prefix("http://edge"), "body" => JSON.parse(payload) }
      [200, "{}", ""]
    end
    assert cl.set_sizes("u1", [
      Bivrotha::SizeEntry.new(domain: "shoes", value: "10.5", system: "us", scale: "mens"),
      Bivrotha::SizeEntry.new(domain: "tops", value: "M")
    ])
    assert_equal "PUT", seen[0]["method"]
    assert_equal({ "values" => { "sizes" => [
      { "domain" => "shoes", "value" => "10.5", "system" => "us", "scale" => "mens" },
      { "domain" => "tops", "value" => "M" }
    ] } }, seen[0]["body"])
  end
end
