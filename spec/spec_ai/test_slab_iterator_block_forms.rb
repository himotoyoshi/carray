# The slab iterator's block forms answer as the other iterators' do: each
# returns the iterator, and reduce puts the block's values in :object cells
# unless data_type: is given (it used to convert them to the source's type,
# so a Float answer over an integer array was cut to an Integer).

require "test/unit"
require "carray"

class TestSlabIteratorBlockForms < Test::Unit::TestCase
  def setup
    @a = CA_INT32([[3, 1, 2], [3, 4, 4]])
  end

  def test_each_returns_the_iterator
    it = @a[nil, :>]
    assert_same(it, it.each { |s| s })
    assert_kind_of(Enumerator, it.each)
  end

  def test_reduce_keeps_the_block_values
    r = @a[nil, :>].reduce { |s| s.sum + 0.5 }
    assert_equal("object", r.data_type_name)
    assert_equal([6.5, 11.5], r.to_a)
    assert_equal(@a.blocks(1, 3).reduce { |s| s.sum + 0.5 }.to_a.flatten, r.to_a)
  end

  def test_reduce_takes_data_type
    assert_equal([6.5, 11.5], @a[nil, :>].reduce(data_type: :float64) { |s| s.sum + 0.5 }.to_a)
  end

  def test_reduce_with_init_folds_each_slab
    assert_equal([6, 11], @a[nil, :>].reduce(0) { |acc, x| acc + x }.to_a)
  end
end

# quantile of the slab, block and window iterators refuses an unknown keyword
# with the words the core and the other iterators use.
class TestIteratorQuantileKeywords < Test::Unit::TestCase
  def test_unknown_keyword_is_named
    a = CA_FLOAT64([[1, 2, 3], [4, 5, 6]])
    [a[nil, :>], a.blocks(1, 3), a.windows(0..0, -1..1)].each do |it|
      e = assert_raise(ArgumentError) { it.quantile(min_count: 1) }
      assert_equal "unknown keyword: :min_count", e.message
    end
  end
end
