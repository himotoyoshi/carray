# frozen_string_literal: true
#
# spec_ai/test_min_max_addr_several_axes.rb
#
# max_addr / min_addr with several axes that are not all of them.  The
# answer for each group of cells reduced together is the row-major address
# in self of its largest (smallest) cell.

require "test/unit"
require_relative "../../lib/carray"

class TestMinMaxAddrSeveralAxes < Test::Unit::TestCase
  # Scans the cells of each group in row-major order of the whole array and
  # keeps the first best one, passing over masked cells and NaN.
  def addresses_by_scan(a, axes, largest)
    axes = axes.map { |ax| ax % a.ndim }.sort
    kept = (0...a.ndim).to_a - axes
    kept_shape = kept.map { |ax| a.shape[ax] }
    groups = kept_shape.empty? ? [[]] : kept_shape.map { |d| (0...d).to_a }.inject { |x, y| x.product(y) }.map { |e| [e].flatten }
    ranges = axes.map { |ax| (0...a.shape[ax]).to_a }
    masked = a.has_mask? ? a.is_masked : nil
    found = groups.map do |at|
      best = nil
      best_address = UNDEF
      ranges[0].product(*ranges[1..]).each do |within|
        index = Array.new(a.ndim)
        kept.each_with_index { |ax, k| index[ax] = at[k] }
        axes.each_with_index { |ax, k| index[ax] = within[k] }
        address = a.index2addr(*index)
        next if masked && masked[address]
        value = a[address]
        next if value.is_a?(Float) && value.nan?
        if best.nil? || (largest ? value > best : value < best)
          best = value
          best_address = address
        end
      end
      best_address
    end
    [kept_shape, found]
  end

  def test_two_of_three_axes
    a = CArray.int32(2, 3, 4).seq!
    a[0, 0, 0] = 99
    a[1, 1, 1] = 77
    assert_equal [0, 17], a.max_addr(axis: [1, 2]).to_a
    assert_equal [0, 17, 23], a.max_addr(axis: [0, 2]).to_a
    assert_equal [1, 4, 8], a.min_addr(axis: [0, 2]).to_a
  end

  def test_address_reads_the_value_max_gives
    a = CArray.int32(2, 3, 4).seq!
    a[1, 1, 1] = 77
    assert_equal a.max(axis: [0, 2]).to_a, a.max_addr(axis: [0, 2]).to_a.map { |address| a[address] }
    assert_equal a.min(axis: [1, 2]).to_a, a.min_addr(axis: [1, 2]).to_a.map { |address| a[address] }
  end

  def test_order_of_the_axes_named_does_not_matter
    a = CArray.int32(2, 3, 4).seq!
    a[1, 1, 1] = 77
    assert_equal a.max_addr(axis: [0, 2]).to_a, a.max_addr(axis: [2, 0]).to_a
    assert_equal a.max_addr(axis: [0, 2]).to_a, a.max_addr(axis: [-1, 0]).to_a
  end

  def test_keep_axis
    a = CArray.int32(2, 3, 4).seq!
    kept = a.max_addr(axis: [0, 2], keep_axis: true)
    assert_equal [1, 3, 1], kept.shape
    assert_equal a.max_addr(axis: [0, 2]).to_a, kept.to_a.flatten
  end

  def test_every_set_of_axes_matches_a_scan
    rng = Random.new(7)
    [[3, 4], [2, 3, 4], [2, 3, 4, 5]].each do |shape|
      rank = shape.size
      sets = (1..rank).flat_map { |n| (0...rank).to_a.combination(n).to_a }
      sets += [[rank - 1, 0], [-1, 0]] if rank >= 3
      %i[int32 float64 object].each do |type|
        [false, true].each do |with_mask|
          a = CArray.new(type, shape)
          a.elements.times { |i| a[i] = rng.rand(50) }
          if with_mask
            (a.elements / 4).times { a[rng.rand(a.elements)] = UNDEF }
            a[0, nil, nil] = UNDEF if rank == 3      # one whole group has no cells
          end
          a[rng.rand(a.elements)] = Float::NAN if type == :float64
          sets.each do |axes|
            [[:max_addr, true], [:min_addr, false]].each do |name, largest|
              got = a.send(name, axis: axes.size == 1 ? axes[0] : axes)
              got = got.is_a?(CArray) ? [got.shape, got.to_a.flatten] : [[], [got]]
              assert_equal addresses_by_scan(a, axes, largest), got,
                           "#{name} shape=#{shape} #{type} mask=#{with_mask} axis=#{axes}"
            end
          end
        end
      end
    end
  end

  def test_address_is_in_the_view_reduced
    v = CArray.int32(4, 6, 2).seq![nil, (0..) % 2, nil]    # columns 0, 2, 4
    at = v.max_addr(axis: [0, 2])
    assert_equal v.max(axis: [0, 2]).to_a, at.to_a.map { |address| v[address] }
    t = CArray.int32(2, 3, 4).seq!.transpose(2, 0, 1)
    at = t.min_addr(axis: [0, 1])
    assert_equal t.min(axis: [0, 1]).to_a, at.to_a.map { |address| t[address] }
  end
end
