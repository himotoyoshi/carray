require "test/unit"
require "carray"

# A value no time cell can be (a Symbol, a Float, true, any other object)
# matches no cell in eq / ne / count / search, as nil does and as a numeric
# array finds no cell for a value it can not hold.  A String is a time
# written out and an Integer the raw ticks: those are still read, and
# refused when they can not be.
class TestTimeForeignQuery < Test::Unit::TestCase

  def setup
    @t = CArray.time(["2024-01-01", "2024-01-02"])
    @d = @t - @t[0]
  end

  def test_a_value_no_time_can_be_matches_nothing
    [nil, :x, 3.5, true, Object.new].each do |v|
      assert_equal [false, false], @t.eq(v).to_a, v.inspect
      assert_equal [true, true],   @t.ne(v).to_a, v.inspect
      assert_equal 0,              @t.count(v),   v.inspect
      assert_nil   @t.search(v),                  v.inspect
    end
    [:x, 3.5, Time.now].each do |v|
      assert_equal [false, false], @d.eq(v).to_a, v.inspect
      assert_equal 0,              @d.count(v),   v.inspect
    end
  end

  def test_a_string_and_an_integer_are_still_read
    assert_equal [true, false], @t.eq("2024-01-01").to_a
    assert_raise(ArgumentError) { @t.eq("x") }
    assert_raise(TypeError) { @t.eq(5) }
    assert_equal [false, true], @d.eq("1 day").to_a
  end

end
