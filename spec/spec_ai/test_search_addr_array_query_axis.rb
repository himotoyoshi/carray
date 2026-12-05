# frozen_string_literal: true
#
# spec_ai/test_search_addr_array_query_axis.rb
#
# bsearch_addr / search_addr / search_nearest_addr with axis: and an array
# of values.  Each answers with the row-major address in self of the cell
# that bsearch / search / search_nearest locate by its position along the
# axis, in the shape those methods give.

require "test/unit"
require_relative "../../lib/carray"

class TestSearchAddrArrayQueryAxis < Test::Unit::TestCase
  PAIRS = [[:bsearch, :bsearch_addr],
           [:search, :search_addr],
           [:search_nearest, :search_nearest_addr]].freeze

  # The address a position along `axis` stands for: the position times the
  # number of cells one step along the axis covers, plus the address of the
  # first cell of the fiber the output cell was searched in.
  def addresses_from_positions(a, pos, axis, per_fiber_query)
    step = a.shape[(axis + 1)..].inject(1, :*)
    first_cells = a.address[*a.shape.each_index.map { |i| i == axis ? 0 : nil }]
    out = pos.template(:int64)
    CArray.each_index(*pos.shape) do |*idx|
      fiber = per_fiber_query ? idx : idx.each_index.reject { |i| i == axis }.map { |i| idx[i] }
      at = pos[*idx]
      out[*idx] = at.equal?(UNDEF) ? UNDEF : at * step + first_cells[*fiber]
    end
    out
  end

  def test_two_rows_two_values
    m = CA_INT32([[10, 20, 30],
                  [40, 50, 60]])
    q = CA_INT32([30, 50])
    assert_equal [[2, UNDEF], [UNDEF, 4]], m.bsearch_addr(q, axis: 1).to_a
    assert_equal [[2, UNDEF], [UNDEF, 4]], m.search_addr(q, axis: 1).to_a
    assert_equal [[2, 2], [3, 4]], m.search_nearest_addr(CA_INT32([31, 49]), axis: 1).to_a
  end

  def test_first_axis
    m = CA_INT32([[10, 20, 30],
                  [40, 50, 60]])
    assert_equal [[UNDEF, UNDEF, 2], [UNDEF, 4, UNDEF]],
                 m.bsearch_addr(CA_INT32([30, 50]), axis: 0).to_a
  end

  def test_address_reads_the_value_found
    a = CArray.int32(3, 4, 5).seq! * 2
    q = CA_INT32([8, 46, 7])
    addr = a.bsearch_addr(q, axis: 2)          # shape [3, 4, 3]
    assert_equal [3, 4, 3], addr.shape
    CArray.each_index(3, 4, 3) do |i, j, k|
      found = addr[i, j, k]
      assert_equal q[k], a[found] unless found.equal?(UNDEF)
    end
    assert_equal a.bsearch(q, axis: 2).is_masked.to_a, addr.is_masked.to_a
  end

  def test_every_form_of_array_value_matches_the_positions
    rng = Random.new(1)
    [[4, 5], [3, 4, 5], [2, 3, 4, 5]].each do |shape|
      shape.size.times do |axis|
        %i[int32 float64 object].each do |type|
          a = (CArray.int32(*shape).seq! * 2).to_type(type)
          others = shape.each_index.reject { |i| i == axis }.map { |i| shape[i] }
          queries = {
            shared_list: CArray.new(type, [3]),
            list_per_fiber: CArray.new(type, shape.each_with_index.map { |d, i| i == axis ? 2 : d }),
          }
          queries[:one_per_fiber] = CArray.new(type, others) if others.size >= 2
          queries.each do |form, q|
            q.elements.times { |i| q[i] = a[rng.rand(a.elements)] + (rng.rand(4) == 0 ? 1 : 0) }
            q[0] = UNDEF if form == :list_per_fiber
            PAIRS.each do |by_position, by_address|
              pos = a.send(by_position, q, axis: axis)
              got = a.send(by_address, q, axis: axis)
              want = addresses_from_positions(a, pos, axis, form == :one_per_fiber)
              where = "#{by_address} shape=#{shape} axis=#{axis} #{type} #{form}"
              assert_equal want.shape, got.shape, where
              assert_equal want.to_a, got.to_a, where
              assert_equal :int64, got.data_type, where
            end
          end
        end
      end
    end
  end

  def test_address_is_in_the_view_searched
    v = CArray.int32(4, 6).seq![nil, (0..) % 2]   # columns 0, 2, 4
    got = v.bsearch_addr(CA_INT32([2, 14]), axis: 1)
    assert_equal [[1, UNDEF], [UNDEF, UNDEF], [UNDEF, 7], [UNDEF, UNDEF]], got.to_a
    assert_equal 14, v[7]
  end

  def test_tolerance_with_array_value
    f = CA_FLOAT64([[1.0, 2.0],
                    [3.0, 4.0]])
    assert_equal [[1, UNDEF], [UNDEF, 2]],
                 f.search_addr(CA_FLOAT64([2.05, 3.0]), axis: 1, tol: 0.1).to_a
  end

  def test_masked_cells_of_self_are_skipped_by_search
    m = CA_INT32([[10, 20, 30],
                  [40, 50, 60]])
    m[0, 2] = UNDEF
    assert_equal [[UNDEF, UNDEF], [UNDEF, 4]], m.search_addr(CA_INT32([30, 50]), axis: 1).to_a
  end
end
