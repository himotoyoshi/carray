require "test/unit"
require "carray"
require "bigdecimal"

# A scalar on the left of a comparison with an array. Integer, Float and
# BigDecimal coerce and call the array's operator, so they answer
# element-wise, and so does `2 <=> a`. Rational's comparison operators come
# from Comparable, which reads the answer of <=> as one value; the scalar
# coerced from a Rational refuses <=> with an array rather than letting an
# element-wise answer be read as a single truth value.
class TestScalarLeftComparison < Test::Unit::TestCase

  def setup
    @a = CA_INT32([1, 2, 3])
  end

  def test_rational_on_the_left_is_refused
    [:<, :<=, :>, :>=, :<=>].each do |op|
      e = assert_raise(TypeError, op.to_s) { Rational(1, 3).send(op, @a) }
      assert_match(/put the array on the left/, e.message)
    end
  end

  def test_rational_on_the_right_answers_elementwise
    assert_equal [true, true, true], (@a > Rational(1, 3)).to_a
    assert_equal [1, 1, 1], (@a <=> Rational(1, 3)).to_a
    assert_equal [false, true, true], (@a > Rational(3, 2)).to_a
  end

  def test_numeric_on_the_left_still_answers_elementwise
    assert_equal [false, true, true], (1 < @a).to_a
    assert_equal [true, true, true], (0.5 < @a).to_a
    assert_equal [true, true, true], (BigDecimal("0.5") < @a).to_a
    assert_equal [1, 0, -1], (2 <=> @a).to_a
    assert_equal [1, -1, -1], (1.5 <=> @a).to_a
  end

  def test_scalar_with_scalar_is_unchanged
    s = CScalar.new(:int32) { 2 }
    assert_equal [-1], (s <=> CScalar.new(:int32) { 3 }).to_a
    assert_equal [0], (s <=> 2).to_a
  end

  def test_rational_arithmetic_on_the_left_is_unchanged
    assert_equal [Rational(3, 2), Rational(5, 2), Rational(7, 2)], (Rational(1, 2) + @a).to_a
  end
end
