# A block given to a method that does not take one never reaches the arrays
# the method builds inside.  `template` fills its result from a block, and
# the C helper behind it is called from many other methods; there it must
# not pick up the caller's block (`a.sort { |x, y| y <=> x }` used to fill
# sort's scratch with the comparator and raise).

require 'test/unit'
require 'carray'

class TestTemplateBlockScope < Test::Unit::TestCase

  def test_template_still_fills_from_its_block
    a = CA_INT32([3, 1, 2])
    assert_equal [0, 10, 20], a.template { |i| i * 10 }.to_a
    assert_equal [7, 7, 7], a.template { 7 }.to_a
  end

  def test_block_is_not_called_by_methods_that_take_none
    a = CA_FLOAT64([[3, 1], [2, 4]])
    %i[sort sort_index sort_addr sort_copy rank_index median
       cumsum cumprod cummax cummin cumcount].each do |m|
      called = false
      expect = a.public_send(m)
      got = a.public_send(m) { |*| called = true; 0 }
      assert_false called, m.to_s
      assert_equal Array(expect.respond_to?(:to_a) ? expect.to_a : expect),
                   Array(got.respond_to?(:to_a) ? got.to_a : got), m.to_s
    end
  end

end
