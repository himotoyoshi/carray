# The real part of an object array is each cell's own real, as its imag is
# each cell's imaginary (it used to return the cells unchanged).

require "test/unit"
require "carray"

class TestObjectRealPart < Test::Unit::TestCase
  def test_real_and_imag_are_a_pair
    o = CA_OBJECT([Complex(1, 2), 3, 2.5, Rational(1, 2)])
    o[3] = UNDEF
    assert_equal [1, 3, 2.5, UNDEF], o.real.to_a
    assert_equal [2, 0, 0, UNDEF], o.imag.to_a
    assert_equal o.real.to_a, o.lazy.real.to_a
  end

  def test_other_types_unchanged
    assert_equal [1.0], CA_CMPLX128([Complex(1, 2)]).real.to_a
    assert_equal [1.0], CA_FLOAT64([1]).real.to_a
  end
end
