require "minitest/autorun"
require "bivrotha"

class SSETest < Minitest::Test
  def test_parses_split_chunks
    p = Bivrotha::SSE.new
    assert_empty p.feed("event: change\nid: 7\nda")
    evs = p.feed("ta: {\"a\":1}\n\n: ping\n\nevent: change\r\ndata: x\r\n\r\n")
    assert_equal [{ "event" => "change", "id" => "7", "data" => "{\"a\":1}" },
                  { "event" => "change", "id" => "", "data" => "x" }], evs
  end
end
