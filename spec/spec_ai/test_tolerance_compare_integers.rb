require "test/unit"
require "carray"

# is_close / is_equiv between integers answer by the values: the
# difference is exact beyond 2**53, an Integer beyond the array's type is
# compared rather than refused, and arrays of mixed signedness are not
# wrapped into the unsigned type.
class TestToleranceCompareIntegers < Test::Unit::TestCase

  def test_difference_is_exact_beyond_double_precision
    assert_equal [false], CA_INT64([2**62 + 1]).is_close(2**62, 0.5).to_a
    assert_equal [true],  CA_INT64([2**62 + 1]).is_close(2**62, 1).to_a
    assert_equal [false], CA_UINT64([2**64 - 1]).is_close(2**64 - 2, 0.5).to_a
    assert_equal [false], CA_INT64([2**62 + 1]).is_equiv(2**62, 0.0).to_a
    assert_equal [true],  CA_INT64([2**62 + 1]).is_equiv(2**62, 2.0**-62).to_a
    assert_equal [false], CA_INT64([2**62 + 2]).is_equiv(2**62, 2.0**-62).to_a
    assert_equal [true],  CA_INT64([-2**63]).is_close(CA_INT64([2**63 - 1]), 2.0**64).to_a
    assert_equal [false], CA_INT64([-2**63]).is_close(CA_INT64([2**63 - 1]), 2.0**64 - 4096).to_a
  end

  def test_an_integer_beyond_the_type
    assert_equal [false, true], CA_INT32([1, 2**31 - 1]).is_close(2**31, 1).to_a
    assert_equal [false, false], CA_INT32([1, 2**31 - 1]).is_close(2**40, 1).to_a
    assert_equal [true],  CA_INT64([2**63 - 1]).is_close(2**63, 1).to_a
    assert_equal [false], CA_INT64([2**63 - 1]).is_close(2**63, 0.5).to_a
    assert_equal [true, false], CA_UINT64([0, 5]).is_close(-1, 1).to_a
    assert_equal [false, true], CA_UINT64([0, 2**64 - 1]).is_close(2**64, 1).to_a
    assert_equal [true],  CA_INT64([3]).is_close(2**70, Float::INFINITY).to_a
    assert_equal [true, true], CA_BOOLEAN([true, false]).is_close(2**63, 2.0**63).to_a
    assert_equal [true, false, false],
                 CA_INT64([2**63 - 1, 0, -2**63]).is_equiv(2**63, 2.0**-62).to_a
    assert_equal [true, false, true], CA_UINT64([5, 1, 0]).is_equiv(-1, 1.5).to_a
    assert_equal [false, true], CA_BOOLEAN([true, false]).is_equiv(-2**64, 1.0).to_a
  end

  def test_arrays_of_mixed_signedness
    assert_equal [true, false],
                 CA_UINT8([3, 250]).is_close(CA_INT8([-3, 120]), 10).to_a
    assert_equal [true],  CA_UINT32([2**32 - 1]).is_close(CA_INT32([-1]), 2.0**32).to_a
    assert_equal [false], CA_UINT32([2**32 - 1]).is_close(CA_INT32([-1]), 2.0**32 - 1).to_a
    assert_equal [false, true],
                 CA_INT64([-1, 5]).is_close(CA_UINT64([2**64 - 1, 5]), 0.5).to_a
    assert_equal [false, true],
                 CA_INT8([-1, 5]).is_equiv(CA_UINT64([2**64 - 1, 5]), 0.5).to_a
  end

  def test_lazy_answers_as_eager
    cases = [
      [CA_INT64([2**63 - 1, 5]), 2**63, 1],
      [CA_UINT64([0, 5]), -1, 1],
      [CA_UINT8([3, 250]), CA_INT8([-3, 120]), 10],
      [CA_INT64([-1, 5]), CA_UINT64([2**64 - 1, 5]), 0.5],
      [CA_INT64([2**62 + 1, 3]), 2**62, 0.5],
    ]
    cases.each do |a, b, tol|
      [:is_close, :is_equiv].each do |op|
        assert_equal a.send(op, b, tol).to_a, a.lazy.send(op, b, tol).copy.to_a,
                     "#{op} #{a.to_a} #{b.inspect} #{tol}"
      end
    end
  end

  def test_a_masked_cell_stays_masked
    [CA_INT64([1, 2, 3]), CA_INT32([1, 2, 3]), CA_UINT64([1, 2, 3])].each do |a|
      a[1] = UNDEF
      out = a.is_close(2**70, 2.0**71)
      assert_equal [false, true, false], out.is_masked.to_a
      assert_equal [true, true], out.to_a.values_at(0, 2)
    end
  end

end
