# frozen_string_literal: true

require "test/unit"
require_relative "../../lib/carray"

# The weighted sum of an integer array with integer weights follows the rule
# of sum: int64 (uint64 where values and weights are unsigned), and float64
# where the total is out of that range.
class TestIntegerWsumTotal < Test::Unit::TestCase
  def test_types
    assert_equal 11, CA_INT32([1, 2]).wsum(CA_INT32([3, 4]))
    assert_equal 6, CA_INT32([1, 2]).wsum(2)
    assert_equal 1, CA_INT32([1, 2]).wsum(CA_BOOLEAN([true, false]))
    assert_equal 900, CA_UINT8([200, 100]).wsum(CA_UINT8([3, 3]))
    assert_equal(-3, CA_UINT8([1, 2]).wsum(-1))
    assert_equal 1, CA_UINT8([1, 2]).wsum(CA_INT8([-1, 1]))
  end

  def test_unsigned_total_past_int64
    assert_equal 2**63 + 1, CA_UINT64([2**63, 1]).wsum(CA_UINT64([1, 1]))
  end

  def test_out_of_range_gives_float64
    r = CA_INT32([2**31 - 1] * 4).wsum(CA_INT32([2**31 - 1] * 4))
    assert_kind_of Float, r
    assert_in_delta 4.0 * (2**31 - 1)**2, r, 1e4
    assert_kind_of Float, CA_INT64([2**62, 2**62]).wsum(CA_INT64([1, 1]))
  end

  # A product past 2**64 that cancels out: the total is taken exactly.
  def test_large_products_are_exact
    assert_equal 0, CA_INT64([2**62, -(2**62)]).wsum(CA_INT64([4, 4]))
    assert_equal 1, CA_INT64([2**62, 1, -(2**62)]).wsum(CA_INT64([2**10, 1, 2**10]))
    assert_kind_of Float, CA_INT64([2**62]).wsum(2**63)
  end

  def test_axis_and_mask
    a = CA_INT32([[1, 2], [3, 4]])
    r = a.wsum(CA_INT32([[1, 1], [2, 2]]), axis: 0)
    assert_equal :int64, r.data_type
    assert_equal [7, 10], r.to_a
    assert_equal [7, 10], a.wsum(CA_INT32([1, 2]), axis: 0).to_a
    x = CA_INT32([1, 2, 3])
    x[1] = UNDEF
    assert_equal 4, x.wsum(CA_INT32([1, 1, 1]))
    assert_equal 0, CA_INT32([]).wsum(CA_INT32([]))
    assert_equal UNDEF, CA_INT32([1, 2]).wsum(CA_INT32([1, 1]), min_count: 3)
    assert_equal(-1, CA_INT32([1, 2]).wsum(CA_INT32([1, 1]), min_count: 3, fill_value: -1))
  end

  def test_float_weights_and_wmean_unchanged
    assert_equal 1.5, CA_INT32([1, 2]).wsum(CA_FLOAT64([0.5, 0.5]))
    assert_equal 1.5, CA_INT32([1, 2]).wmean(CA_INT32([1, 1]))
  end
end

# The iterators' weighted sums answer as CArray#wsum does.
class TestIntegerWsumIterators < Test::Unit::TestCase
  def setup
    @v = CA_INT32([2**20, 2**20, 3])
    @w = CA_INT32([2**20, 2**20, 1])
    @cat = CA_OBJECT(%w[a a b]).categorize
  end

  def test_categorical
    r = @v.group_by_category(@cat).wsum(@w)
    assert_equal :int64, r.data_type
    assert_equal [2**41, 3], r.to_a
    assert_equal :float64, @v.group_by_category(@cat).wsum(CA_FLOAT64([1, 1, 1])).data_type
  end

  def test_categorical_axis
    h  = CA_INT32([[1, 2], [3, 4], [5, 6]])
    hw = CA_INT32([[1, 1], [2, 2], [1, 1]])
    c  = CA_OBJECT(%w[a b a]).categorize
    r = h.group_by_category(c).wsum(hw, axis: 0)
    assert_equal :int64, r.data_type
    assert_equal [[6, 8], [6, 8]], r.to_a
  end

  # The products of the axis group were taken in int32 and wrapped.
  def test_axis_group
    r = @v[@cat].wsum(@w, axis: :group)
    assert_equal :int64, r.data_type
    assert_equal [2**41, 3], r.to_a
  end

  def test_segments_and_windows
    r = @v.segments(offsets: CA_INT64([0, 2, 3])).wsum(@w)
    assert_equal :int64, r.data_type
    assert_equal [2**41, 3], r.to_a
    assert_equal :int64, @v.windows(0..1).wsum(CA_INT32([1, 1])).data_type
  end
end
