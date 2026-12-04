# The sum and the product of an integer array are integers: int64 for a
# signed array, uint64 for an unsigned one.  Where a total is out of that
# range the answer is float64 instead -- close, where a wrapped integer would
# not be -- and for an axis: answer the whole array is float64 if any cell
# is.  accumulate is the fold that keeps the array's own type and wraps.
# The iterators answer as the core does.

require "test/unit"
require "carray"

class TestIntegerSumProd < Test::Unit::TestCase
  BIG = 1 << 62

  def test_sum_is_an_integer
    assert_equal 7, CA_INT32([1, 2, 4]).sum
    assert_kind_of Integer, CA_INT8([100, 100, 100]).sum
    assert_equal 300, CA_INT8([100, 100, 100]).sum
    assert_equal 400, CA_UINT8([200, 200]).sum
  end

  def test_sum_is_exact_past_the_float64_mantissa
    assert_equal 2**53 + 2, CA_INT64([2**53, 1, 1]).sum
    assert_equal 2**64 - 1, CA_UINT64([2**63, 2**63 - 1]).sum
  end

  def test_sum_out_of_range_is_float64
    r = CA_INT64([2**63 - 1, 2**63 - 1]).sum
    assert_kind_of Float, r
    assert_equal (2 * (2**63 - 1)).to_f, r
    assert_kind_of Float, CA_UINT64([2**63, 2**63]).sum
    assert_kind_of Float, CA_INT64([-BIG, -BIG, -BIG]).sum
  end

  def test_wrapping_through_zero_is_not_out_of_range
    # the partial totals pass the range, the total does not
    assert_equal BIG, CA_INT64([BIG, BIG, -BIG]).sum
  end

  def test_axis_sum_is_float64_where_any_cell_is_out_of_range
    a = CA_INT32([[1, 2], [3, 4]])
    assert_equal :int64, a.sum(axis: 0).data_type
    assert_equal [4, 6], a.sum(axis: 0).to_a
    b = CA_INT64([[BIG, BIG], [1, 2]])
    r = b.sum(axis: 1)
    assert_equal :float64, r.data_type
    assert_equal [2.0**63, 3.0], r.to_a
    assert_equal :uint64, CA_UINT16([[1, 2]]).sum(axis: 1).data_type
  end

  def test_eight_byte_sums_along_each_axis
    a = CA_INT64([[2**53, 1], [1, 2**53]])
    assert_equal [2**53 + 1, 2**53 + 1], a.sum(axis: 0).to_a
    assert_equal [2**53 + 1, 2**53 + 1], a.sum(axis: 1).to_a
    assert_equal [2**53 + 1, 2**53 + 1], a.sum(axis: -1).to_a
    assert_equal 2**54 + 2, a.sum
    m = a.copy
    m[0, 1] = UNDEF
    assert_equal [2**53, 2**53 + 1], m.sum(axis: 1).to_a
    assert_equal [UNDEF, 2**53 + 1], m.sum(axis: 1, min_count: 2).to_a
    assert_equal [0, 2**53 + 1], m.sum(axis: 1, min_count: 2, fill_value: 0).to_a
    assert_equal 0, CA_INT64([]).sum
    assert_equal [-2**63], [CA_INT64([-2**63]).sum]
    assert_kind_of Float, CA_INT64([-2**63, -1]).sum
  end

  # The exact total, from Ruby Integers, as the answer is expected to be:
  # the integer where it is in range, else close to it as a float.
  def expected_total(cells, unsigned)
    t = cells.reject { |c| c == UNDEF }.sum
    lo, hi = unsigned ? [0, 2**64 - 1] : [-2**63, 2**63 - 1]
    (lo..hi).cover?(t) ? t : t.to_f
  end

  def assert_total_along(a, axis, unsigned)
    r = a.sum(axis: axis)
    rows = a.to_a
    want =
      if axis == 0
        rows.transpose.map { |col| expected_total(col, unsigned) }
      else
        rows.map { |row| expected_total(row, unsigned) }
      end
    want = want.map(&:to_f) if want.any?(Float)
    assert_equal want, r.to_a, "axis #{axis} of #{a.shape.inspect}"
    assert_equal(want.any?(Float) ? :float64 : (unsigned ? :uint64 : :int64), r.data_type)
  end

  # Each walk of the 8-byte sum: the loop interchange (a non-innermost
  # axis of a contiguous source), the short fibers (an innermost axis of
  # few cells), and the fiber walk (a mask, a view).
  def test_eight_byte_sums_on_each_walk
    srand(7)
    big = ->(i) { [2**62, -2**62, 2**53 + 1, 3, -2**61][i % 5] }
    [[16, 64], [100, 3], [5, 7]].each do |shape|
      a = CArray.int64(*shape) { |i| big.(i) }
      [0, 1].each { |ax| assert_total_along(a, ax, false) }
      m = a.copy
      m[a.seq % 3 == 0] = UNDEF
      [0, 1].each { |ax| assert_total_along(m, ax, false) }
      v = a[nil, 1..-1]
      [0, 1].each { |ax| assert_total_along(v, ax, false) }
      u = CArray.uint64(*shape) { |i| [2**63, 2**62, 5, 2**53 + 1][i % 4] }
      [0, 1].each { |ax| assert_total_along(u, ax, true) }
    end
  end

  def test_eight_byte_sums_in_range_on_the_interchange
    a = CArray.int64(16, 64) { |i| i.even? ? 2**58 : -2**58 + 1 }
    r = a.sum(axis: 0)
    assert_equal :int64, r.data_type
    assert_equal a.to_a.transpose.map(&:sum), r.to_a
    t = CArray.int64(64, 16) { |i| 2**59 }.transpose
    assert_equal [2**59 * 64] * 16, t.sum(axis: 1).to_a
  end

  def test_fill_value_with_the_integer_totals
    m = CA_INT64([[2**53, 1], [3, 4]])
    m[1, 0] = UNDEF
    m[1, 1] = UNDEF
    r = m.sum(axis: 1, min_count: 1, fill_value: 9)
    assert_equal :int64, r.data_type
    assert_equal [2**53 + 1, 9], r.to_a
    assert_equal false, r.has_mask?
    assert_equal 9, CA_INT64([]).sum(min_count: 1, fill_value: 9)
    assert_equal [2**53 + 1, UNDEF], m.sum(axis: 1, min_count: 1, fill_value: UNDEF).to_a
    assert_equal [2**53, 9], m.prod(axis: 1, min_count: 1, fill_value: 9).to_a
    b = CA_INT64([[2**62, 2**62], [1, 2]])
    b[1, 0] = UNDEF
    b[1, 1] = UNDEF
    assert_equal [2.0**63, 5.0], b.sum(axis: 1, min_count: 1, fill_value: 5).to_a
    assert_raise(TypeError) { m.sum(axis: 1, min_count: 1, fill_value: "x") }
  end

  # A product the float64 fold settles (small, or far out of range), and
  # one it does not (between 2**53 and the range's end).
  def test_prod_between_the_float_and_the_range
    assert_equal 3**39, CA_INT64([3**20, 3**19]).prod
    assert_equal(-3**39, CA_INT64([-3**20, 3**19]).prod)
    assert_equal(-2**63, CA_INT64([2**62, -2]).prod)
    assert_kind_of Float, CA_INT64([2**62, 2]).prod
    assert_equal 2**63, CA_UINT64([2**62, 2]).prod
    assert_kind_of Float, CA_UINT64([2**63, 2]).prod
    r = CA_INT64([[3**20, 3**19], [2, 3]]).prod(axis: 1)
    assert_equal :int64, r.data_type
    assert_equal [3**39, 6], r.to_a
  end

  def test_prod_of_an_overflow_times_zero_is_zero
    assert_equal 0, CA_INT64([2**40] * 30 + [0]).prod
    r = CA_INT64([[2**40] * 30 + [0], [3**20, 3**19] + [1] * 29]).prod(axis: 1)
    assert_equal [0, 3**39], r.to_a
    r = CA_INT64([[2**40] * 30 + [0], [2**40] * 31]).prod(axis: 1)
    assert_equal :float64, r.data_type
    assert_equal 0.0, r[0]
  end

  def test_prod
    assert_equal 12, CA_INT32([3, 4]).prod
    assert_equal [3, 8], CA_INT32([[1, 2], [3, 4]]).prod(axis: 0).to_a
    r = CA_INT32([2] * 70).prod
    assert_kind_of Float, r
    assert_equal 2.0**70, r
    assert_equal 0, CA_INT64([2**40, 2**40, 0]).prod
  end

  def test_identities_masks_and_keywords
    assert_equal 0, CA_INT32([]).sum
    assert_equal 1, CA_INT32([]).prod
    m = CA_INT32([1, 2, 3])
    m[0] = UNDEF
    assert_equal 5, m.sum
    assert_equal UNDEF, CA_INT32([1]).sum(min_count: 2)
    r = CA_INT32([[1, 2], [3, 4]]).sum(axis: 0, keep_axis: true)
    assert_equal :int64, r.data_type
    assert_equal [[4, 6]], r.to_a
  end

  def test_views_and_lazy
    a = CArray.int32(4, 5).seq
    assert_equal a[nil, 1..3].copy.sum, a[nil, 1..3].sum
    assert_kind_of Integer, a[nil, 1..3].sum
    assert_equal 3 * 20 + a.sum, (a.lazy + 3).sum
  end

  def test_other_types_are_unchanged
    assert_kind_of Float, CA_FLOAT32([1.5, 2.5]).sum
    assert_equal 2, CA_BOOLEAN([1, 1, 0]).sum
    assert_equal :uint64, CA_BOOLEAN([[1, 0]]).sum(axis: 1).data_type
    assert_kind_of Complex, CA_CMPLX128([1, 2]).sum
  end

  def test_accumulate_still_wraps
    assert_equal 44, CArray.int8(300).fill(1).accumulate
  end

  def test_categorical_answers_as_the_core
    v = CA_INT32([1, 2, 3, 4, 5, 6])
    g = v.group_by_category(CA_INT32([0, 1, 0, 1, 0, 1]).categorize)
    assert_equal :int64, g.sum.data_type
    assert_equal [9, 12], g.sum.to_a
    assert_equal [15, 48], g.prod.to_a
    big = CA_INT64([BIG, BIG, 1, 2]).group_by_category(CA_INT32([0, 0, 1, 1]).categorize)
    assert_equal :float64, big.sum.data_type
    assert_equal [2.0**63, 3.0], big.sum.to_a
    exact = CA_INT64([2**53, 1, 1]).group_by_category(CA_INT32([0, 0, 0]).categorize)
    assert_equal [2**53 + 1 + 1], exact.sum.to_a
  end

  def test_categorical_axis_answers_as_the_core
    h = CA_INT32([[1, 2], [3, 4], [5, 6]])
    g = h.group_by_category(CA_INT32([0, 1, 0]).categorize)
    assert_equal :int64, g.sum(axis: 0).data_type
    assert_equal [[6, 8], [3, 4]], g.sum(axis: 0).to_a
    assert_equal [[5, 12], [3, 4]], g.prod(axis: 0).to_a
  end

  # Narrow windows are folded offset by offset; the fold must not wrap where
  # the core would answer float64.
  def test_windows_answer_as_the_core
    m = 2**63
    w = CA_INT64([m - 1, 2, 3, 4, 5]).windows(-1..1)
    assert_equal :float64, w.sum.data_type
    assert_equal [(m + 1).to_f, (m + 4).to_f, 9.0, 12.0, 9.0], w.sum.to_a
    assert_in_delta (m + 1) / 2.0, w.mean[0], 1e3
    assert_equal [2**63 + 2**63, 2**63 + 2**63 + 3, 2**63 + 3].map(&:to_f),
                 CA_UINT64([2**63, 2**63, 3]).windows(-1..1).sum.to_a
    r = CA_INT32([2**31 - 1] * 4).windows(-1..1).prod
    assert_equal :float64, r.data_type
    assert_equal ((2**31 - 1)**3).to_f, r[1]
    assert_equal [2, 6, 6], CA_INT32([1, 2, 3]).windows(-1..1).prod.to_a
    assert_equal [200, 300, 200], CA_INT8([100, 100, 100]).windows(-1..1).sum.to_a
  end

  def test_group_answers_as_the_core
    mon = CA_INT32([0, 1, 0]).categorize
    v = CA_INT32([[1, 2], [3, 4], [5, 6]])
    assert_equal :int64, v[mon, nil].sum(axis: :group).data_type
    assert_equal [[6, 8], [3, 4]], v[mon, nil].sum(axis: :group).to_a
    assert_equal [[5, 12], [3, 4]], v[mon, nil].prod(axis: :group).to_a
    b = CA_INT64([[BIG, 1], [3, 4], [BIG, 6]])
    r = b[mon, nil].sum(axis: :group)
    assert_equal :float64, r.data_type
    assert_equal [[2.0**63, 7.0], [3.0, 4.0]], r.to_a
    e = CA_INT64([[2**53, 1], [3, 4], [1, 6]])
    assert_equal [[2**53 + 1, 7], [3, 4]], e[mon, nil].sum(axis: :group).to_a
  end

  def test_group_with_a_band_answers_as_the_core
    cg = CACategorical.from_codes(CA_UINT8([0, 1, 0]), ["a", "b"])
    g = CA_INT64([[2**60, 1], [2, 3], [4, 5]])[cg, nil]
    r = g.sum(axis: [:group, 1])
    assert_equal :int64, r.data_type
    assert_equal [2**60 + 1 + 4 + 5, 5], r.to_a
    assert_equal [7, 7], g.sum(axis: [:group, 1], min_count: 5, fill_value: 7).to_a
    big = CA_INT64([[2**62, 2**62], [1, 1], [2**62, 1]])[cg, nil].sum(axis: [:group, 1])
    assert_equal :float64, big.data_type
    assert_equal [(3 * 2**62 + 1).to_f, 2.0], big.to_a
    assert_equal [2**60 * 2, 3 * 4], CA_INT64([[2**30, 2**30], [3, 4], [2, 1]])[cg, nil].prod(axis: [:group, 1]).to_a
  end
  # fill_value: on an integer answer: an integer value is taken, one with a
  # fraction is refused, and for a sum or a product one out of the range is a
  # total out of the range, so the answer is float64 where a cell takes it.
  def test_fill_value_on_an_integer_answer
    a = CA_INT32([[1, 2, 3, 4], [5, 6, 7, 8]])
    a[0, nil] = UNDEF
    r = a.sum(axis: 1, min_count: 1, fill_value: 2.0)
    assert_equal [CA_INT64, [2, 26]], [r.data_type, r.to_a]
    [2.7, Float::NAN].each do |f|
      e = assert_raise(ArgumentError) { a.sum(axis: 1, min_count: 1, fill_value: f) }
      assert_match(/\Asum: fill_value .* is not an integer, and the answer is int64\z/, e.message)
    end
    assert_raise(ArgumentError) { a.max(axis: 1, fill_value: 0.5) }
    assert_raise(ArgumentError) { a.blocks(1, 2).sum(min_count: 1, fill_value: 0.5) }

    r = a.sum(axis: 1, min_count: 1, fill_value: 2**70)
    assert_equal [CA_FLOAT64, [2.0**70, 26.0]], [r.data_type, r.to_a]
    r = a.prod(axis: 1, min_count: 1, fill_value: 1e20)
    assert_equal [CA_FLOAT64, [1e20, 1680.0]], [r.data_type, r.to_a]
    b = CA_INT32([1]); b[0] = UNDEF
    assert_equal 2.0**70, b.sum(min_count: 1, fill_value: 2**70)
    assert_equal CA_FLOAT64, a.windows(0..0, 0..1).sum(min_count: 1, fill_value: 2**70).data_type

    # no cell takes the fill: the answer stays int64
    full = CA_INT32([[1, 2], [3, 4]])
    r = full.sum(axis: 1, min_count: 1, fill_value: 2**70)
    assert_equal [CA_INT64, [3, 7]], [r.data_type, r.to_a]
    # min / max answer in the source's type, which cannot hold it
    assert_raise(RangeError) { a.max(axis: 1, fill_value: 2**70) }
  end

  # A meld reduced along another axis puts the answers of its parents
  # together. Where one is out of range and another holds an integer past
  # 2**53, the whole answer is float64.
  def test_meld_along_another_axis_answers_as_the_core
    m = CArray.meld(CA_INT64([[BIG, BIG]]), CA_INT64([[BIG, 1]]))
    [[:sum, m.sum(axis: 1)], [:copy, m.copy.sum(axis: 1)]].each do |label, r|
      assert_equal [CA_FLOAT64, [2.0 * BIG, BIG + 1.0]], [r.data_type, r.to_a], label
    end
    p = CArray.meld(CA_INT64([[2**40, 2**40]]), CA_INT64([[2**53 + 1, 1]]))
    [m, p].each do |x|
      e = x.copy.prod(axis: 1)
      r = x.prod(axis: 1)
      assert_equal [CA_FLOAT64, e.to_a], [r.data_type, r.to_a]
    end
  end

  # A categorical axis: answer puts the answers of the groups together.
  # Where one group is out of range and another holds an integer past 2**53,
  # the whole answer is float64.
  def test_categorical_axis_answer_out_of_range_is_float64
    c = CA_INT8([0, 0, 1, 1]).categorize
    h = CA_INT64([[BIG, BIG], [BIG, 4], [2**53 + 1, 6], [7, 8]])
    r = h.group_by_category(c).sum(axis: 0)
    assert_equal CA_FLOAT64, r.data_type
    assert_equal [[2.0 * BIG, BIG + 4.0], [2.0**53 + 8, 14.0]], r.to_a
    w = CA_INT64([[1, 1], [1, 1], [1, 1], [1, 1]])
    assert_equal r.to_a, h.group_by_category(c).wsum(w, axis: 0).to_a
    q = CA_INT64([[2**40, 2**40], [2**40, 4], [2**53 + 1, 6], [2**60, 8]])
    assert_equal CA_FLOAT64, q.group_by_category(c).prod(axis: 0).data_type
  end

  # The weights of a categorical wsum are checked against the classifier as
  # the float64 path checks them.
  def test_categorical_wsum_refuses_a_mismatch_by_name
    c = CA_INT8([0, 0, 1, 1]).categorize
    v = CA_INT64([[1, 1], [1, 2], [3, 3], [4, 5]])
    e = assert_raise(ArgumentError) { v.group_by_category(c).wsum(v) }
    assert_match(/value\.elements \(8\) != cat\.elements \(4\)/, e.message)
  end

end
