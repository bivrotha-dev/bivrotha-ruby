require "minitest/autorun"
require "json"
require "bivrotha"

FIXTURE_IDS = [File.expand_path("../testdata/conformance.json", __dir__), File.expand_path("../../conformance.json", __dir__)]

class IdentifiersTest < Minitest::Test
  CASES = JSON.parse(File.read(FIXTURE_IDS.find { |p| File.exist?(p) }))["identifierHelpers"]["cases"]

  CASES.each do |c|
    define_method("test_#{c["name"].gsub(/\W+/, "_")}") do
      ids = Bivrotha::Identifiers
      got = case c["fn"]
            when "normalizeEmail" then ids.normalize_email(c["input"])
            when "normalizePhone" then ids.normalize_phone(c["input"], c["defaultCallingCode"])
            when "hashIdentifier" then ids.hash_identifier(c["kind"], c["input"], c["defaultCallingCode"])
            else ids.scrub_pii(c["input"], allow: c["allow"] || [], deny: c["deny"] || [])
            end
      c["expect"].nil? ? assert_nil(got) : assert_equal(c["expect"], got)
    end
  end
end
