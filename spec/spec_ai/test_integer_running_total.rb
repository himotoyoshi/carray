# The running sum and product of an integer array follow the rule of sum and
# prod: int64 for a signed array, uint64 for an unsigned one, and float64 for
# the whole answer when one running value is out of that range (never a
# wrapped value).  The iterators answer as the core does.

require "test/unit"
require "carray"

class TestIntegerRunningTotal < Test::Unit::TestCase
  def assert_answer (type, values, got)
    assert_equal(type, got.data_type_name)
    assert_equal(values, got.to_a)
  end

  def test_signed_and_unsigned_types
    assert_answer("int64",  [100, 200, 300], CA_INT8([100, 100, 100]).cumsum)
    assert_answer("uint64", [200, 400],      CA_UINT8([200, 200]).cumsum)
    assert_answer("int64",  [2, 6, 24],      CA_INT32([2, 3, 4]).cumprod)
    assert_answer("int64",  [[1, 2], [4, 6]], CA_INT32([[1, 2], [3, 4]]).cumsum(axis: 0))
  end

  def test_exact_above_two_pow_53
    big = 2**60
    assert_answer("int64", [big, big + 3], CA_INT64([big, 3]).cumsum)
  end

  def test_out_of_range_answers_float64_for_the_whole_array
    r = CA_INT64([2**62, 2**62]).cumsum
    assert_equal("float64", r.data_type_name)
    assert_in_delta(2.0**63, r[1], 2.0**12)
    assert_equal("float64", CA_UINT64([2**63, 2**63]).cumsum.data_type_name)
    assert_equal("float64", CA_INT64([2**40, 2**40]).cumprod.data_type_name)
  end

  def test_masked_cell_keeps_the_running_value
    m = CA_INT32([1, 2, 3]); m[1] = UNDEF
    assert_answer("int64", [1, 1, 4], m.cumsum)
  end

  def test_other_types_are_unchanged
    assert_equal("float64", CA_FLOAT32([1, 2]).cumsum.data_type_name)
    assert_equal("uint64",  CA_BOOLEAN([true, true]).cumsum.data_type_name)
    assert_equal("cmplx128", CA_CMPLX64([1, 2]).cumsum.data_type_name)
  end

  def test_iterators_answer_as_the_core
    a   = CA_INT32([[1, 2, 3], [4, 5, 6]])
    f   = a.flatten
    cat = CA_OBJECT(%w[x y x y x y]).categorize
    assert_answer("int64", [1, 3, 6, 4, 9, 15], f.segments(lengths: [3, 3]).cumsum)
    assert_answer("int64", [1, 2, 4, 6, 9, 12], f.group_by_category(cat).cumsum)
    assert_answer("int64", [[1, 2, 4], [4, 5, 10]],
                  a[nil, CA_OBJECT(%w[x y x]).categorize].cumsum(axis: :group))
    assert_answer("int64", [[1, 3, 6], [4, 9, 15]], a[nil, :>].cumsum)
  end

  def test_iterators_widen_when_a_running_value_is_out_of_range
    big = CA_INT64([2**62, 2**62, 1, 2])
    assert_equal("float64", big.segments(lengths: [2, 2]).cumsum.data_type_name)
    assert_equal("float64", big.group_by_category(CA_OBJECT(%w[x x y y]).categorize).cumsum.data_type_name)
    exact = CA_INT64([2**60, 3]).segments(lengths: [2]).cumsum
    assert_answer("int64", [2**60, 2**60 + 3], exact)
  end
end
