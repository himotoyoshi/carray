# sort_by_key orders the whole array without an axis, as sort does, and
# each fiber with one.
require "test/unit"
require "carray"

class TestSortByKeyWhole < Test::Unit::TestCase
  A = CA_INT32([[3, 1], [2, 4]])

  def test_without_an_axis_the_answer_is_flat
    assert_equal [1, 2, 3, 4], A.sort_by_key(A).to_a
    assert_equal A.sort.to_a, A.sort_by_key(A).to_a
    assert_equal [4, 3, 2, 1], A.sort_by_key(-A).to_a
  end

  def test_with_an_axis_each_fiber
    assert_equal [[2, 1], [3, 4]], A.sort_by_key(A, axis: 0).to_a
    assert_equal [[1, 3], [2, 4]], A.sort_by_key(A, axis: 1).to_a
  end

  def test_a_masked_key_goes_last
    k = A.copy
    k[0, 0] = UNDEF
    assert_equal [1, 2, 4, 3], A.sort_by_key(k).to_a
  end
end
