require "test/unit"
require "carray"

# A Ruby bound of clip on a numeric array is a real number: true, a String
# or a Complex is refused before it is compared, and true is not read as 1.
class TestClipBoundKind < Test::Unit::TestCase

  def test_a_bound_that_is_not_a_real_number
    f = CArray.float64(3).seq
    [true, false, "x", :x, Complex(1, 0)].each do |b|
      e = assert_raise(TypeError, b.inspect) { f.clip(b, 1) }
      assert_equal "clip: #{b.inspect} (#{b.class}) is not a bound; " \
                   "a bound is a real number or a CArray", e.message
      assert_raise(TypeError, b.inspect) { f.clip(0, b) }
      assert_raise(TypeError, b.inspect) { CA_INT32([1, 5]).clip(nil, b) }
    end
  end

  def test_real_bounds_still_clip
    f = CArray.float64(3).seq
    assert_equal [0.5, 1.0, 1.0], f.clip(0.5, 1).to_a
    assert_equal [0.5, 1.0, 2.0], f.clip(Rational(1, 2), nil).to_a
    assert_equal [0.0, 1.0, 1.0], f.clip(CA_FLOAT64([0, 0, 0]), 1).to_a
    assert_equal ["b", "c"], CA_OBJECT(["a", "z"]).clip("b", "c").to_a
  end

end
