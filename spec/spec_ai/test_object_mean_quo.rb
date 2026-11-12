# frozen_string_literal: true

require "test/unit"
require "bigdecimal"
require_relative "../../lib/carray"

# An object mean, variance and weighted mean divide by the count (or the sum
# of the weights) with quo where the value has it: Integer cells give an
# exact Rational, as median does; Float and BigDecimal cells stay in their
# kind.
class TestObjectMeanQuo < Test::Unit::TestCase
  def setup
    @o = CA_OBJECT([1, 2])
  end

  def test_core
    assert_equal Rational(3, 2), @o.mean
    assert_equal Rational(1, 2), @o.variance
    assert_equal Rational(1, 4), @o.variancep
    assert_in_delta Math.sqrt(0.5), @o.stddev, 1e-15
    assert_equal Rational(3, 2), @o.wmean(CA_OBJECT([1, 1]))
    assert_equal Rational(3, 2), @o.wmean(1)
    assert_equal @o.median, @o.mean
  end

  def test_kinds_are_kept
    assert_equal 1.5, CA_OBJECT([1.0, 2.0]).mean
    assert_kind_of BigDecimal, CA_OBJECT([BigDecimal("1"), BigDecimal("2")]).mean
  end

  def test_axis
    a = CA_OBJECT([[1, 2], [3, 6]])
    assert_equal [2, 4], a.mean(axis: 0).to_a
    assert_equal [Rational(1, 2), Rational(9, 2)], a.variance(axis: 1).to_a
    assert_equal [2, Rational(14, 3)], a.wmean(CA_OBJECT([[1, 1], [1, 2]]), axis: 0).to_a
  end

  def test_iterators
    c = CA_OBJECT(%w[a a b]).categorize
    v = CA_OBJECT([1, 2, 4])
    assert_equal [Rational(3, 2), 4], v.group_by_category(c).mean.to_a
    assert_equal [Rational(3, 2), 4], v.group_by_category(c).wmean(CA_OBJECT([1, 1, 1])).to_a
    assert_equal [Rational(3, 2), 4], v[c].wmean(CA_OBJECT([1, 1, 1]), axis: :group).to_a
    assert_equal [Rational(9, 2), 5], CA_OBJECT([4, 5]).windows(0..1).mean.to_a
    assert_equal Rational(7, 3), CArray.meld(CA_OBJECT([1, 2]), CA_OBJECT([4])).mean
  end

  # The weighted mean of an integer array is float64, also by axis group,
  # whose integer sums divided as integers.
  def test_integer_axis_group_wmean_is_float64
    c = CA_OBJECT(%w[a a b]).categorize
    r = CA_INT32([1, 2, 4])[c].wmean(CA_INT32([1, 1, 1]), axis: :group)
    assert_equal :float64, r.data_type
    assert_equal [1.5, 4.0], r.to_a
    big = CA_INT32([2**20, 2**20, 3])[c].wmean(CA_INT32([2**20, 2**20, 1]), axis: :group)
    assert_equal [2.0**20, 3.0], big.to_a
  end
end
