# a[:m, x] is a[a.m(x)] for a predicate m: the answer must be a boolean
# array of the array's shape.  Anything else -- a number, an address list,
# an array of ranks -- is refused rather than read as some other index.

require "test/unit"
require "carray"

class TestIndexMethodAnswer < Test::Unit::TestCase
  def setup
    @a = CA_INT32([[5, 1, 4], [2, 9, 3]])
  end

  def test_predicate_selects
    assert_equal [5, 4, 9], @a[:gt, 3].to_a
    assert_equal [9], @a[:eq, 9].to_a
  end

  def test_predicate_stores
    b = @a.copy
    b[:gt, 3] = 0
    assert_equal [[0, 1, 0], [2, 0, 3]], b.to_a
  end

  def test_keywords_reach_the_method
    a = @a.copy
    def a.above (k: 0) = gt(k)
    assert_equal [5, 9], a[:above, k: 4].to_a
  end

  def test_non_array_answer_is_refused
    %i[sum first ndim to_a].each do |m|
      e = assert_raise(TypeError) { @a[m] }
      assert_match(/\A\[\]: :#{m} returned an object of class /, e.message)
    end
  end

  def test_non_boolean_array_is_refused
    %i[rank_index sort_addr flatten where].each do |m|
      e = assert_raise(TypeError) { @a[m] }
      assert_match(/returned a CArray of data type /, e.message)
    end
  end

  def test_boolean_of_another_shape_is_refused
    a = @a.copy
    def a.flat_gt = flatten.gt(1)
    e = assert_raise(ArgumentError) { a[:flat_gt] }
    assert_match(/shape \[6\].*shape \[2, 3\]/, e.message)
  end

  def test_store_is_gated
    b = @a.copy
    assert_raise(TypeError) { b[:rank_index] = 0 }
    assert_equal @a.to_a, b.to_a
  end
end
