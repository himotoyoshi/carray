require "test/unit"
require "carray"

# An offset window refuses a keyword it does not know as unknown, and a
# keyword of a window on a key as needing on:.
class TestWindowsUnknownKeyword < Test::Unit::TestCase

  def test_unknown_and_key_window_keywords
    f = CArray.float64(5).seq
    e = assert_raise(ArgumentError) { f.windows(-1..1, fill: 0) }
    assert_equal "windows: unknown keyword: :fill", e.message
    e = assert_raise(ArgumentError) { f.windows(-1..1, fill: 0, foo: 1) }
    assert_equal "windows: unknown keywords: :fill, :foo", e.message
    e = assert_raise(ArgumentError) { f.windows(-1..1, before: 1) }
    assert_equal "windows: before: need on:, the key the widths are measured on", e.message
  end

  def test_offset_window_keywords_still_work
    f = CArray.float64(5).seq
    assert_equal [1.0, 3.0, 6.0, 9.0, 7.0],
                 f.windows(-1..1, bounds: :fill, fill_value: 0).sum.to_a
  end

end
