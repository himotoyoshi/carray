require "test/unit"
require "carray"

# A one-argument CAMath function given a number answers as it answers for an
# array of that number, and gives the one cell back as a Ruby value.  A
# Ruby Array, a Range and an object that is not a number are refused.  The
# functions written in Ruby (expm1, atan2, hypot, ...) also give a Ruby
# value when no argument is a CArray.
class TestCAMathNumbers < Test::Unit::TestCase

  FLOAT_FUNCTIONS = %i[abs abs2 acos acosh arg asin asinh atan atanh ceil cos
                       cosh deg deg_180 deg_360 exp exp10 exp2 floor frac log
                       log10 log2 logb neg one rad rad_2pi rad_pi rcp round
                       rsqrt sign sin sinh sqrt square tan tanh trunc zero]

  def same (expected, actual, label)
    if expected.is_a?(Float) && expected.nan?
      assert actual.nan?, label
    else
      assert_equal expected, actual, label
    end
  end

  def test_a_float_answers_as_a_float64_array
    [0.5, -2.5, 1.5].each do |x|
      FLOAT_FUNCTIONS.each do |m|
        same CA_FLOAT64([x]).send(m)[0], CAMath.send(m, x), "#{m}(#{x})"
      end
    end
  end

  def test_an_integer_answers_as_an_int64_array
    %i[abs neg sign square sqrt exp2 zero one bit_neg].each do |m|
      same CA_INT64([-3]).send(m)[0], CAMath.send(m, -3), "#{m}(-3)"
    end
    assert_equal 3, CAMath.abs(-3)
    assert_equal(-4, CAMath.bit_neg(3))
  end

  def test_a_complex_answers_as_a_cmplx128_array
    z = Complex(3, 4)
    %i[abs abs2 arg conj sqrt exp].each do |m|
      same CA_CMPLX128([z]).send(m)[0], CAMath.send(m, z), "#{m}(#{z})"
    end
    assert_equal Complex(0.0, 1.0), CAMath.sqrt(Complex(-1, 0))
  end

  def test_other_numbers_are_object_cells
    big = 2**70
    assert_equal big, CAMath.abs(-big)
    assert_equal CA_OBJECT([big]).sqrt[0], CAMath.sqrt(big)
    assert_equal Rational(1, 4), CAMath.square(Rational(1, 2))
  end

  def test_a_domain_error_is_the_array_answer
    assert CAMath.sqrt(-1.0).nan?
    assert_equal(-Float::INFINITY, CAMath.log(0.0))
  end

  def test_an_array_or_a_cscalar_is_not_folded
    assert_equal [2.0, 3.0], CAMath.sqrt(CA_FLOAT64([4, 9])).to_a
    assert_kind_of CScalar, CAMath.abs(CScalar.new(:float64) { -1.0 })
  end

  def test_what_is_not_a_number_is_refused
    e = assert_raise(TypeError) { CAMath.sqrt([1.0]) }
    assert_match(/\Asqrt: a Ruby Array is not an operand/, e.message)
    [1..2, nil, "a", true].each do |v|
      e = assert_raise(TypeError) { CAMath.sqrt(v) }
      assert_match(/\Asqrt: \w+ is not a number or a CArray\z/, e.message)
    end
  end

  def test_a_function_the_type_does_not_have_is_refused_as_for_an_array
    assert_raise(CArray::DataTypeError) { CAMath.bit_neg(0.5) }
    assert_raise(CArray::DataTypeError) { CAMath.not(0.5) }
  end

  def test_the_ruby_functions_give_a_number_for_numbers
    { expm1: [0.5], log1p: [1.0], atan2: [1.0, 2.0], hypot: [3, 4],
      copysign: [2.0, -1], logaddexp: [0.0, 0.0], nextafter: [1.0, 2.0],
      fmod: [5.0, 3] }.each do |m, args|
      r = CAMath.send(m, *args)
      assert_kind_of Float, r, m.to_s
      a = CA_FLOAT64([args[0]])
      assert_equal a.send(m, *args[1..])[0], r, m.to_s
    end
    assert_equal 5.0, CAMath.hypot(3, 4)
  end

  def test_the_ruby_functions_keep_an_array_answer
    assert_kind_of CArray, CAMath.hypot(3, CA_FLOAT64([4]))
    assert_kind_of CScalar, CAMath.hypot(CScalar.new(:float64) { 3.0 }, 4)
    assert_kind_of CScalar, CAMath.expm1(CScalar.new(:float64) { 0.5 })
  end
  def test_min_and_max_give_a_number_for_numbers
    assert_equal 1, CAMath.min(3, 1, 2)
    assert_equal 3, CAMath.max(3, 1, 2)
    assert_equal 2.5, CAMath.min(3, 2.5)
    assert_equal 3.0, CAMath.max(3, 2.5)
    assert_kind_of Float, CAMath.max(3, 2.5)
    assert_equal 5, CAMath.min(5)
    assert_equal 1, CAMath.max(-2**70, 1)
    assert_equal 0.25, CAMath.min(Rational(1, 2), 0.25)
    assert_equal CA_FLOAT64([1.0]).pmin(Float::NAN)[0],
                 CAMath.min(1.0, Float::NAN)
  end

  def test_min_and_max_keep_an_array_answer
    assert_equal [0, -1], CAMath.min(0, CA_INT64([1, -1])).to_a
    assert_kind_of CScalar, CAMath.max(CScalar.new(:int64) { 3 }, 1)
    a = CA_INT64([1, 2])
    assert_not_same a, CAMath.min(a)
  end

  def test_min_and_max_with_an_array_promote_as_pmin_does
    r = CAMath.min(CA_INT64([3, 1]), 2.5)
    assert_equal :float64, r.data_type
    assert_equal [2.5, 1.0], r.to_a
    r = CAMath.max(2.5, CA_INT64([3, 1]))
    assert_equal :float64, r.data_type
    assert_equal [3.0, 2.5], r.to_a
  end

  def test_min_and_max_refuse_what_is_not_a_number
    e = assert_raise(TypeError) { CAMath.min(1, [1]) }
    assert_match(/\Amin: a Ruby Array is not an operand/, e.message)
    e = assert_raise(TypeError) { CAMath.max(1, "a") }
    assert_equal "max: String is not a number or a CArray", e.message
    e = assert_raise(ArgumentError) { CAMath.min }
    assert_equal "min: no operand is given", e.message
    assert_raise(CArray::DataTypeError) { CAMath.max(Complex(1, 2), 1) }
  end
end
