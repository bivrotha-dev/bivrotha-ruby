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
end
