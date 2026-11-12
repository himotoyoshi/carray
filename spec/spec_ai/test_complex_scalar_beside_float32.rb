# frozen_string_literal: true

require "test/unit"
require_relative "../../lib/carray"

# A Complex scalar beside a float32 array gives cmplx64: the array keeps its
# width, as it does beside a Float.  Beside any other non-complex array a
# Complex gives cmplx128.
class TestComplexScalarBesideFloat32 < Test::Unit::TestCase
  def setup
    @f = CA_FLOAT32([1, 2])
    @z = Complex(1, 1)
  end

  def test_operators
    assert_equal CA_CMPLX64, (@f + @z).data_type
    assert_equal CA_CMPLX64, (@z * @f).data_type
    assert_equal CA_CMPLX64, (@f ** @z).data_type
    assert_equal [2 + 1i, 3 + 1i], (@f + @z).to_a
  end

  def test_lazy
    assert_equal CA_CMPLX64, (@f.lazy + @z).copy.data_type
    assert_equal CA_CMPLX64, (@z - @f.lazy).copy.data_type
  end

  def test_three_operands_and_result_type
    assert_equal CA_CMPLX64, @f.fma(@z, @f).data_type
    assert_equal CA_CMPLX64, CA_BOOLEAN([true, false]).then_else(@f, @z).data_type
    assert_equal CA_CMPLX64, CArray.result_type(@f, @z)
  end

  def test_other_arrays_take_cmplx128
    assert_equal CA_CMPLX128, (CA_FLOAT64([1]) + @z).data_type
    assert_equal CA_CMPLX128, (CA_INT32([1]) + @z).data_type
    assert_equal CA_CMPLX64, (CA_CMPLX64([1]) + @z).data_type
    assert_equal CA_CMPLX128, CArray.result_type(CA_INT32([1]), @z)
  end
end
