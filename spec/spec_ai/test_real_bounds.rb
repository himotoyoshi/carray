require "test/unit"
require "carray"
require "bigdecimal"

# The ends of an evenly spaced range (linspace, span, scale) are real
# numbers. A value that only answers to_f (nil, a String, a Time) would be
# read as a number it is not, so it is refused. A Rational or BigDecimal end
# is read as the number it is, and linspace answers in float64 for it as for
# integers.
class TestRealBounds < Test::Unit::TestCase

  NOT_REAL = [nil, "1", Time.at(10), :a]

  def test_linspace_refuses_a_bound_that_is_not_a_real_number
    NOT_REAL.each do |v|
      e = assert_raise(TypeError, v.inspect) { CArray.linspace(0, v, 3) }
      assert_match(/\Alinspace: a bound must be a real number/, e.message)
      assert_raise(TypeError, v.inspect) { CArray.linspace(v, 1, 3) }
    end
    assert_match(/CArray.time_range/,
                 assert_raise(TypeError) { CArray.linspace(0, Time.at(10), 3) }.message)
  end

  def test_linspace_reads_rational_and_bigdecimal_in_float64
    [1r, BigDecimal("1"), 1, 1.0].each do |v|
      a = CArray.linspace(0, v, 3)
      assert_equal :float64, a.data_type, v.inspect
      assert_equal [0.0, 0.5, 1.0], a.to_a
    end
    assert_equal :int32, CArray.linspace(0, 10, 3, data_type: :int32).data_type
  end

  def test_span_and_scale_refuse_a_bound_that_is_not_a_real_number
    NOT_REAL.each do |v|
      assert_raise(TypeError) { CArray.float64(3).scale!(0, v) }
    end
    # A Range of an Integer and a String or a Time cannot be built, so the
    # ranges here are endless or of Strings.
    assert_raise(TypeError) { CArray.float64(3).span!(0..nil) }
    assert_raise(TypeError) { CArray.float64(3).span!(nil..1) }
    assert_match(/\Aspan:/, assert_raise(TypeError) { CArray.float64(3).span(0..nil) }.message)
    assert_match(/\Ascale:/, assert_raise(TypeError) { CArray.float64(3).scale(0, nil) }.message)
    assert_match(/\Aspan!:/, assert_raise(TypeError) { CArray.float64(3).span!("0".."1") }.message)
  end

  def test_span_and_scale_take_real_numbers
    assert_equal [0.0, 0.5, 1.0], CArray.float64(3).span!(0..1r).to_a
    assert_equal [0.0, 0.5, 1.0], CArray.float64(3).scale!(0, BigDecimal("1")).to_a
    assert_equal [0.0, 0.5, 1.0], CArray.float64(3).span(0.0...1.5).to_a
  end
end
