require "minitest/autorun"
require "bivrotha"

class EnvTest < Minitest::Test
  NAMES = %w[API_KEY PROPERTY_ID EDGE_URL API_URL TOKEN ORG API_TOKEN].freeze

  def setup
    @saved = {}
    %w[BIVROTHA_ NET_].each do |p|
      NAMES.each do |n|
        @saved[p + n] = ENV.delete(p + n)
      end
    end
  end

  def teardown
    @saved.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
  end

  def test_new_names_win
    ENV["NET_ORG"] = "old"
    assert_equal "old", Bivrotha.env_default("ORG")
    ENV["BIVROTHA_ORG"] = "new"
    assert_equal "new", Bivrotha.env_default("ORG")
    ENV["NET_API_TOKEN"] = "legacy"
    assert_equal "legacy", Bivrotha.env_default("TOKEN")
  end

  def test_client_reads_shared_variables
    ENV["BIVROTHA_API_KEY"] = "bvk_env"
    c = Bivrotha::Client.new
    assert_equal "bvk_env", c.instance_variable_get(:@key)
    assert_equal Bivrotha::DEFAULT_EDGE_URL, c.instance_variable_get(:@base)
  end

  def test_api_key_prefix_warns_once
    _, err = capture_io { Bivrotha::Client.new(api_key: "bvk_x") }
    assert_equal "", err
    _, err = capture_io { Bivrotha::Client.new(api_key: "bvp_x") }
    assert_equal "bivrotha: api_key: expected a bvk_ secret key\n", err
  end

  def test_org_sent_first_on_management_calls
    ENV["BIVROTHA_ORG"] = "o1"
    c = Bivrotha::Client.new(api_key: "k", token_url: "https://m.invalid/api/oauth/token")
    assert_equal "https://m.invalid/api/v1/catalogs/items/replace?orgId=o1&replaceId=r",
                 c.send(:mgmt, "/catalogs/items/replace", replaceId: "r")
  end

  def test_catalog_changes_effects_and_reason
    c = Bivrotha::Client.new(api_key: "k", token_url: "https://m.invalid/api/oauth/token")
    seen = []
    c.define_singleton_method(:send_request) { |m, u, b = nil, _i = nil| seen << [m, u, b] && { "deleted" => 1 } }
    c.catalog_changes
    c.catalog_changes(catalog: "shop", kind: "price_dropped", after: 3, limit: 50)
    c.catalog_upsert([{ id: "a" }], effects: "all")
    c.catalog_upsert([{ id: "a" }], effects: "profile_only")
    c.catalog_import("https://f/x", effects: "none")
    c.catalog_delete(["a"], reason: "sold")
    assert_equal "https://m.invalid/api/v1/catalogs/changes", seen[0][1]
    assert_equal "https://m.invalid/api/v1/catalogs/changes?catalog=shop&kind=price_dropped&after=3&limit=50", seen[1][1]
    refute seen[2][2].key?(:effects)
    assert_equal "profile_only", seen[3][2][:effects]
    assert_equal({ url: "https://f/x", effects: "none" }, seen[4][2])
    assert_equal "sold", seen[5][2][:reason]
  end
end
