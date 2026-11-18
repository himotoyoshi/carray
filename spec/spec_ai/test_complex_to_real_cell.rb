require "test/unit"
require "carray"

# A Complex with an imaginary part, written to a real cell, is refused with
# a RangeError that names the method; an exact zero imaginary part reads as
# the real value, as Complex#to_f takes it.
class TestComplexToRealCell < Test::Unit::TestCase

  def test_an_imaginary_part_is_refused
    f = CArray.float64(3)
    i = CArray.int32(3)
    e = assert_raise(RangeError) { f[0] = Complex(1, 2) }
    assert_equal "[]=: (1+2i) has an imaginary part; a float cell takes a real number", e.message
    e = assert_raise(RangeError) { i[] = Complex(1, 2) }
    assert_equal "[]=: (1+2i) has an imaginary part; an integer cell takes a real number", e.message
    e = assert_raise(RangeError) { f.fill(Complex(1, 2)) }
    assert_match(/\Afill: /, e.message)
    assert_raise(RangeError) { f[0] = Complex(1, 0.0) }
  end

  def test_an_exact_zero_imaginary_part
    f = CArray.float64(2)
    f[0] = Complex(1, 0)
    assert_equal 1.0, f[0]
    i = CArray.int32(2)
    i[0] = Complex(3, 0)
    assert_equal 3, i[0]
  end

end
