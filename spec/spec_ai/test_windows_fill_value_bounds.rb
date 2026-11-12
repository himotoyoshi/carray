# fill_value: is the value of a :fill margin.  Given alone it makes the
# margin :fill; with another bounds: it has nothing to fill and is refused.
require "test/unit"
require "carray"

class TestWindowsFillValueBounds < Test::Unit::TestCase
  def setup
    @a = CA_INT32([1, 2, 3, 4])
  end

  def test_fill_value_alone_is_a_fill_margin
    assert_equal [103, 6, 9, 107], @a.windows(-1..1, fill_value: 100).sum.to_a
    assert_equal :fill, @a.windows(-1..1, fill_value: 100).bounds
    assert_equal [103, 6, 9, 107], @a.windows(-1..1, bounds: :fill, fill_value: 100).sum.to_a
  end

  def test_fill_value_with_another_bounds_is_refused
    %i[skip nearest truncate].each do |b|
      assert_raise_message("windows: fill_value: is for bounds: :fill, not #{b.inspect}") do
        @a.windows(-1..1, bounds: b, fill_value: 100)
      end
    end
  end

  def test_bounds_alone_are_unchanged
    assert_equal [3, 6, 9, 7], @a.windows(-1..1).sum.to_a
    assert_equal :skip, @a.windows(-1..1).bounds
    assert_equal [4, 6, 9, 11], @a.windows(-1..1, bounds: :nearest).sum.to_a
    assert_equal [6, 9], @a.windows(-1..1, bounds: :truncate).sum.to_a
  end
end
