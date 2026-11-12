require "test/unit"
require "carray"

# A view that reads several arrays answers `parents` with all of them, in
# operand order; `parent` is the first.  Stacks and melds do, and so do the
# lazy expressions of two and three operands.
class TestLazyParents < Test::Unit::TestCase

  def setup
    @a = CArray.float64(4).seq!
    @b = CArray.float64(4).seq!(10)
    @c = CArray.float64(4).seq!(100)
  end

  def assert_same_arrays (want, got)
    assert_equal want.size, got.size
    want.zip(got) { |w, g| assert_same w, g }
  end

  def test_a_binary_expression_answers_both_operands
    e = @a.lazy + @b
    assert_kind_of CABinOp, e
    assert_same_arrays [@a, @b], e.parents
    assert_same e.parent, e.parents.first
  end

  def test_a_comparison_answers_both_operands
    e = @a.lazy.lt(@b)
    assert_kind_of CABinCmp, e
    assert_same_arrays [@a, @b], e.parents
    assert_same e.parent, e.parents.first
  end

  def test_a_ternary_expression_answers_the_three_operands
    e = @a.lazy.fma(@b, @c)
    assert_kind_of CATriOp, e
    assert_same_arrays [@a, @b, @c], e.parents
    assert_same e.parent, e.parents.first
  end

  def test_an_operand_that_is_an_expression_is_answered_as_it_is
    inner = @a.lazy + @b
    e = inner * @c
    assert_same_arrays [inner, @c], e.parents
  end

  def test_the_answer_is_a_new_array_each_time
    e = @a.lazy + @b
    e.parents.clear
    assert_equal 2, e.parents.size
  end

  # The chain of single parents ends at a view that has several, and from
  # there `parents` leads on to each of them.
  def test_a_view_of_an_expression_reaches_the_operands_through_its_root
    e = @a.lazy + @b
    v = e[1..2]
    assert_same e, v.root_array
    assert_same_arrays [@a, @b], v.root_array.parents
  end

end
