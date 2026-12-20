require "minitest/autorun"
require "bivrotha"

class ErrorTest < Minitest::Test
  def test_parses_api_error_shape
    e = Bivrotha::Error.new(400, '{"error":"invalid_request","message":"bad",' \
                                 '"fields":[{"path":"x","rule":"r"}],"requestId":"rq","docs":"https://d"}')
    assert_equal ["invalid_request", "rq", "https://d"], [e.code, e.request_id, e.docs]
    assert_equal [{ "path" => "x", "rule" => "r" }], e.fields
    assert_match(/bad/, e.message)
    refute e.retryable?
  end

  def test_non_json_body
    e = Bivrotha::Error.new(503, "down")
    assert_equal "http_503", e.code
    assert e.retryable?
  end

  def test_retryable_and_retry_after_come_from_the_body
    e = Bivrotha::Error.new(429, '{"error":"rate_limited","retryable":true,"retryAfter":12}')
    assert e.retryable?
    assert_equal 12, e.retry_after
    refute Bivrotha::Error.new(503, '{"error":"profile_unavailable","retryable":false}').retryable?
    assert Bivrotha::Error.new(400, '{"error":"x","retryable":true}').retryable?
    old = Bivrotha::Error.new(502, '{"error":"upstream_error"}')
    assert old.retryable?
    assert_nil old.retry_after
  end

  # OP-45: a 429 quota_exceeded is never retried and carries its detail; rate_limited is retried.
  def test_quota_exceeded_is_not_retried_but_rate_limited_is
    answers = [
      [429, JSON.generate("error" => "quota_exceeded", "meter" => "accepted_events", "scope" => "plan", "limit" => 100_000,
                          "used" => 100_000, "resetsAt" => "2027-01-01T00:00:00Z", "upgradeUrl" => "https://app.bivrotha.com/billing"),
       "", "1080000"],
      [429, '{"error":"rate_limited","retryable":true,"retryAfter":1}', "", nil],
      [200, "{}", "", nil]
    ]
    calls = 0
    cl = Bivrotha::Client.new(base_url: "http://edge", api_key: "k", sleep: ->(_) {})
    cl.define_singleton_method(:http) { |*_| answers[(calls += 1) - 1] || [200, "{}", "", nil] }
    e = assert_raises(Bivrotha::QuotaExceeded) { cl.lookalike_score("best_customers") }
    assert_kind_of Bivrotha::Error, e
    assert_equal 1, calls
    refute e.retryable?
    assert_equal 1_080_000, e.retry_after
    assert_equal ["accepted_events", "plan", 100_000, 100_000, "2027-01-01T00:00:00Z", "https://app.bivrotha.com/billing"],
                 [e.meter, e.scope, e.limit, e.used, e.resets_at, e.upgrade_url]
    cl.lookalike_score("best_customers")
    assert_equal 3, calls
    refute Bivrotha::Error.new(429, '{"error":"quota_exceeded"}').retryable?
  end
end
