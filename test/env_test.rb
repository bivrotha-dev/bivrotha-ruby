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
end
