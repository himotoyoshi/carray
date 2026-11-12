# reduce(init) { |acc, e| ... } folds the present cells of each piece: a
# masked cell, and a cell outside a window, is not passed to the block. A
# piece with no present cell answers init. Each piece folds into its own
# copy of init, so a block that changes acc in place does not carry over
# from one piece into the next.

require "test/unit"
require "carray"

class TestIteratorFoldSkipsMasked < Test::Unit::TestCase
  def setup
    @a = CA_FLOAT64([1, 2, 3, 4])
    @a[1] = UNDEF
    @sum = ->(s, e) { s + e }
  end

  def test_every_member_skips_masked_cells
    c = CA_OBJECT(%w[x y x y]).categorize
    assert_equal [1.0, 7.0], @a.blocks(2).reduce(0, &@sum).to_a
    assert_equal [1.0, 7.0], @a.reshape(2, 2)[nil, :>].reduce(0, &@sum).to_a
    assert_equal [1.0, 7.0], @a.reshape(2, 2).reduce_slab(axis: 1, init: 0, &@sum).to_a
    assert_equal [1.0, 7.0], @a.segments(lengths: [2, 2]).reduce(0, &@sum).to_a
    assert_equal [4.0, 4.0], @a.group_by_category(c).reduce(0, &@sum).to_a
    assert_equal [[1.0], [7.0]],
                 @a.reshape(2, 2)[nil, CA_OBJECT(%w[x x]).categorize].reduce(0, &@sum).to_a
  end

  def test_windows_skip_the_cells_outside
    assert_equal [1.0, 4.0, 7.0, 7.0], @a.windows(-1..1).reduce(0, &@sum).to_a
    b = CA_FLOAT64([1, 2, 3])
    assert_equal [3.0, 6.0, 5.0], b.windows(-1..1).reduce(0, &@sum).to_a
  end

  def test_a_piece_with_no_present_cell_answers_init
    a = CA_FLOAT64([1, 2, 3, 4])
    a[0] = UNDEF
    a[1] = UNDEF
    calls = 0
    r = a.blocks(2).reduce(:none) { |acc, e| calls += 1; e }
    assert_equal [:none, 4.0], r.to_a
    assert_equal 2, calls
  end

  def test_each_piece_folds_into_its_own_init
    a = CA_FLOAT64([1, 2, 3, 4])
    push = ->(acc, e) { acc << e }
    assert_equal [[1.0, 2.0], [3.0, 4.0]], a.blocks(2).reduce([], &push).to_a
    assert_equal [[1.0, 2.0], [3.0, 4.0]], a.reshape(2, 2)[nil, :>].reduce([], &push).to_a
    assert_equal [[1.0, 2.0], [3.0, 4.0]], a.reshape(2, 2).reduce_slab(axis: 1, init: [], data_type: :object, &push).to_a
    assert_equal [[1.0, 2.0], [3.0, 4.0]], a.segments(lengths: [2, 2]).reduce([], &push).to_a
    assert_equal [[1.0, 2.0], [1.0, 2.0, 3.0], [2.0, 3.0, 4.0], [3.0, 4.0]],
                 a.windows(-1..1).reduce([], &push).to_a
    init = []
    a.blocks(2).reduce(init, &push)
    assert_equal [], init
  end
end
