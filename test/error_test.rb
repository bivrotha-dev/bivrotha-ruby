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
end
