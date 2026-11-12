# frozen_string_literal: true

require "test/unit"
require_relative "../../lib/carray"

# A float64 array and a cmplx64 array meet in cmplx128: cmplx64 has float32
# parts, which would round the float64 values.  A scalar beside an array
# keeps the array's type, so a Float or a float64 CScalar beside a cmplx64
# array stays cmplx64.
class TestFloat64Cmplx64Promotion < Test::Unit::TestCase
  def setup
    @f = CA_FLOAT64([0.1, 0.5])
    @c = CA_CMPLX64([1 + 1i, 0.5])
  end

  def test_operators
    assert_equal CA_CMPLX128, (@f + @c).data_type
    assert_equal CA_CMPLX128, (@c * @f).data_type
    assert_equal 0.1 + 1, (@f + @c)[0].real
  end

  def test_lazy
    assert_equal CA_CMPLX128, (@f.lazy + @c.lazy).copy.data_type
    assert_equal CA_CMPLX128, (@c.lazy - @f).copy.data_type
  end

  def test_three_operands
    assert_equal CA_CMPLX128, @f.fma(@c, @f).data_type
    assert_equal CA_CMPLX128, @c.fma(@c, @f).data_type
    assert_equal CA_CMPLX128,
                 CA_BOOLEAN([true, false]).then_else(@f, @c).data_type
  end

  def test_equality_by_value
    # 0.1 in cmplx64 is the float32 value, which is not the float64 0.1.
    assert_equal [false, true], @f.eq(CA_CMPLX64([0.1, 0.5])).to_a
    assert_equal [false, true], @f.lazy.eq(CA_CMPLX64([0.1, 0.5]).lazy).copy.to_a
  end

  def test_result_type_and_promote_list
    assert_equal CA_CMPLX128, CArray.result_type(@f, @c)
    assert_equal [CA_CMPLX128, CA_CMPLX128],
                 CArray.promote_list([@f, @c]).map(&:data_type)
  end

  def test_scalar_keeps_array_type
    assert_equal CA_CMPLX64, (@c + 0.1).data_type
    assert_equal CA_CMPLX64, (0.1 + @c).data_type
  end

  def test_other_pairs_unchanged
    assert_equal CA_CMPLX64, (CA_FLOAT32([1]) + CA_CMPLX64([1])).data_type
    assert_equal CA_CMPLX128, (@f + CA_CMPLX128([1, 2])).data_type
  end
end
