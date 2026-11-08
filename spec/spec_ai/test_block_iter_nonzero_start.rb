require "test/unit"
require_relative "../../lib/carray"

# A tile size is an Integer and the tiles start at index 0; a slice starts
# them elsewhere.  The remainder is covered by a present-only edge tile (ceil
# grid).
class TestCABlockIteratorNonZeroStart < Test::Unit::TestCase

  def test_a_range_tile_size_is_refused
    a = CArray.int32(10).seq
    e = assert_raise(TypeError) { a.blocks(2..4) }
    assert_match(/slice first/, e.message)
    assert_raise(TypeError) { CArray.int32(6, 6).seq.blocks(2..3, 2) }
  end

  def test_1d_sliced_tiles_via_each
    a = CArray.int32(10).seq
    # a[2..9] = [2..9]; tiles [2,3,4], [5,6,7], and the partial edge [8,9,·]
    # yielded as a uniform size-3 tile with the OOB cell masked.
    assert_equal [[2, 3, 4], [5, 6, 7], [8, 9, UNDEF]],
                 a[2..-1].blocks(3).each.map(&:to_a)
  end

  def test_1d_sliced_named_reduction
    a = CArray.int32(10).seq
    # present-only sum: 2+3+4, 5+6+7, 8+9
    assert_equal [9, 18, 17], a[2..-1].blocks(3).sum.to_a
  end

  def test_2d_sliced_first_tile
    a  = CArray.int32(6, 6).seq
    it = a[2..-1, 2..-1].blocks(2, 2)       # 2x2 tiles from (2,2)
    # a[2..5, 2..5] is 4x4 -> a 2x2 tile grid.  First tile covers rows 2-3,
    # cols 2-3: seq row2 = [12..17] -> [14,15]; row3 = [18..23] -> [20,21].
    assert_equal [[14, 15], [20, 21]], it.each.first.to_a
    assert_equal [2, 2], it.mean.shape
  end
end
