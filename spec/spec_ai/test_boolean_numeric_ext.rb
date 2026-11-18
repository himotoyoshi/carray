# Boolean support for the second wave of numeric/order methods, unlocked
# after the discovery family (test_boolean_discovery.rb).  Boolean storage is
# uint8 0/1; each method treats it as its 0/1 numeric value:
#
#   - partition_copy : rides the u8 quickselect, output stays boolean (values
#                      0/1, no arithmetic).  Fixes the asymmetry with
#                      partition_index, which already accepted boolean.
#   - fma / fms      : arithmetic triop; bool op bool promotes to i64 (same
#                      rule as binop `b1 * b2 + b3`), so the result can exceed
#                      1 / reach negative.  fma! / fms! stay unsupported (can't
#                      widen a boolean array in place).
#   - median / percentile / quantile : ride the f64 lane (0/1 -> 0.0/1.0), so
#                      they interpolate and return floats, matching integer
#                      input (numpy allows median but errors on percentile of
#                      bool; CArray is consistent across all three).
#   - search family  : bsearch / search / search_nearest (+ _addr) on a sorted
#                      boolean array; false < true.
#   - accumulate     : accumulate keeps the input data_type, so the running sum
#                      wraps at that type's own width -- int8 wraps at 256, and
#                      boolean, whose values are 0/1, wraps at 2.  The result is
#                      therefore whether an odd number of trues were seen; the
#                      `acc ^= v` lane is that mod-2 addition, not a separate
#                      XOR operation.  `sum` remains the widening
#                      count-of-trues (u64).
#                      An accumulate along an axis keeps boolean so that a
#                      second accumulate along another axis is still mod 2:
#                      folding the axes one by one gives the parity of the
#                      whole.  Folding everything at once has nothing left to
#                      fold into, so it answers as a number, 0 or 1.

require "test/unit"
require "carray"

class TestBooleanNumericExt < Test::Unit::TestCase

  # ---- partition_copy -----------------------------------------------------

  def test_partition_copy_keeps_boolean
    b = CA_BOOLEAN([true, false, true, true, false])   # 2 falses, 3 trues
    out = b.partition_copy(2)
    assert_equal CA_BOOLEAN, out.data_type
    # kth=2 is the boundary between the false block and the true block
    assert_equal [false, false, true, true, true], out.to_a
    assert_equal true, out[2]   # kth element sits in its final sorted position
  end

  def test_partition_copy_index_consistency
    # partition_index already accepted boolean; partition_copy now matches
    b = CA_BOOLEAN([true, false, true, false, true])
    assert_nothing_raised { b.partition_index(2) }
    assert_nothing_raised { b.partition_copy(2) }
  end

  # ---- fma / fms (i64 promotion) -----------------------------------------

  def test_fma_promotes_to_i64
    a = CA_BOOLEAN([true,  false, true,  true,  false])
    b = CA_BOOLEAN([false, true,  true,  false, true])
    c = CA_BOOLEAN([true,  true,  false, false, true])
    r = a.fma(b, c)                      # a*b + c
    assert_equal CA_INT64, r.data_type
    assert_equal [1, 1, 1, 0, 1], r.to_a
    assert_equal (a * b + c).to_a, r.to_a   # consistent with the binop chain
  end

  def test_fms_reaches_negative
    a = CA_BOOLEAN([true,  false, true,  true])
    b = CA_BOOLEAN([false, true,  true,  false])
    c = CA_BOOLEAN([true,  true,  false, false])
    r = a.fms(b, c)                      # a*b - c
    assert_equal CA_INT64, r.data_type
    assert_equal [-1, -1, 1, 0], r.to_a
  end

  def test_fma_bang_stays_unsupported
    # in-place can't widen a boolean array to i64
    a = CA_BOOLEAN([true, false])
    assert_raise(CArray::DataTypeError) { a.fma!(a, a) }
  end

  # ---- median / percentile / quantile (f64 lane) -------------------------

  def test_median_returns_float
    assert_equal 1.0, CA_BOOLEAN([true, false, true, true, false]).median
    assert_equal 0.5, CA_BOOLEAN([true, false]).median   # even count interpolates
  end

  def test_percentile_returns_float
    b = CA_BOOLEAN([true, false, true, true, false])
    assert_equal 1.0, b.percentile(50)
    assert_equal 0.0, b.percentile(25)
  end

  def test_quantile_five_number_summary
    b = CA_BOOLEAN([true, false, true, true, false])
    assert_equal [0.0, 0.0, 1.0, 1.0, 1.0], b.quantile
  end

  def test_median_per_axis
    m = CA_BOOLEAN([[true, false], [true, true]])
    assert_equal [0.5, 1.0], m.median(axis: 1).to_a
  end

  def test_median_masked_flat
    b = CA_BOOLEAN([true, false, true])
    b[1] = UNDEF
    assert_equal 1.0, b.median   # present values [true, true]
  end

  # ---- search family (sorted boolean, false < true) ----------------------

  def test_bsearch
    s = CA_BOOLEAN([false, false, true, true])
    assert_equal 2, s.bsearch(true)
    assert_not_nil s.bsearch(false)
  end

  def test_search_and_nearest
    s = CA_BOOLEAN([false, false, true, true])
    assert_equal 2, s.search(true)
    assert_equal 2, s.search_nearest(true)
    assert_equal 2, s.bsearch_addr(true)
  end

  # ---- accumulate wraps at the type's width (boolean: mod 2) -------------

  def test_accumulate_parity
    assert_equal 1, CA_BOOLEAN([true]).accumulate
    assert_equal 0, CA_BOOLEAN([true, true]).accumulate           # even
    assert_equal 0, CA_BOOLEAN([true, false, true]).accumulate    # 2 trues, even
    assert_equal 1, CA_BOOLEAN([true, true, true]).accumulate     # 3 trues, odd
  end

  def test_accumulate_keeps_boolean_per_axis
    m = CA_BOOLEAN([[true, true, true], [true, false, false]])
    out = m.accumulate(axis: 1)
    assert_equal CA_BOOLEAN, out.data_type
    assert_equal [true, true], out.to_a   # row0: 3 trues -> 1; row1: 1 true -> 1
  end

  # Folding the axes one at a time is the parity of the whole. Each row here
  # holds an odd number of trues, so the second fold is only a parity when
  # the first one stayed boolean (as numbers the three 1s would add to 3).
  def test_accumulate_along_two_axes
    m = CA_BOOLEAN([[true, false], [true, false], [false, true]])
    assert_equal 1, m.accumulate
    assert_equal 1, m.accumulate(axis: 1).accumulate(axis: 0)
  end

  def test_accumulate_all_masked_identity
    b = CA_BOOLEAN([true, false])
    b[nil] = UNDEF
    assert_equal 0, b.accumulate   # empty fold -> additive identity 0
  end

  def test_sum_stays_widening_count
    # sum is the count-of-trues (u64), distinct from accumulate's parity
    assert_equal 3, CA_BOOLEAN([true, true, true]).sum
  end

  # wsum / wmean weigh a boolean array's cells as 0 / 1: the answer is the
  # one a uint8 array of the same cells gives, in the core and in every
  # iterator.
  def assert_same_as_uint8 (b, label)
    u = b.uint8
    got, want = yield(b), yield(u)
    got  = [got.data_type, got.to_a] if got.is_a?(CArray)
    want = [want.data_type, want.to_a] if want.is_a?(CArray)
    assert_equal want, got, label
  end

  def test_wsum_wmean_read_cells_as_uint8
    b  = CA_BOOLEAN([true, false, true, true, false, true])
    w  = CA_FLOAT64([1, 2, 3, 4, 5, 6])
    wi = CA_INT32([1, 2, 3, 4, 5, 6])
    assert_equal 14, b.wsum(wi)
    assert_equal 14.0, b.wsum(w)
    assert_in_delta 14.0 / 21, b.wmean(w), 1e-15
    b2 = b.reshape(2, 3)
    assert_equal [5, 0, 9], b2.wsum(wi.reshape(2, 3), axis: 0).to_a
    assert_equal CA_INT64, b2.wsum(wi.reshape(2, 3), axis: 0).data_type
    assert_equal 4, b.wsum(1)
  end

  def test_wsum_wmean_masked_cells_left_out
    b = CA_BOOLEAN([true, false, true, true])
    b[2] = UNDEF
    w = CA_FLOAT64([1, 2, 3, 4])
    assert_equal 5.0, b.wsum(w)
    assert_in_delta 5.0 / 7, b.wmean(w), 1e-15
  end

  def test_wsum_wmean_iterators_match_uint8
    m = CA_BOOLEAN([true, false, true, true, false, true])
    m[2] = UNDEF
    cat = CA_INT32([0, 0, 1, 1, 2, 2]).categorize
    [CA_FLOAT64([1, 2, 3, 4, 5, 6]), CA_INT32([1, 2, 3, 4, 5, 6])].each do |w|
      %i[wsum wmean].each do |op|
        assert_same_as_uint8(m, "segments #{op} #{w.data_type}") { |x| x.segments(offsets: [0, 2, 4]).public_send(op, w) }
        assert_same_as_uint8(m, "categorical #{op} #{w.data_type}") { |x| x.group_by_category(cat).public_send(op, w) }
        assert_same_as_uint8(m, "axis group #{op} #{w.data_type}") { |x| x[x.axis_group(cat)].public_send(op, w, axis: :group) }
        assert_same_as_uint8(m, "blocks #{op} #{w.data_type}") { |x| x.blocks(2).public_send(op, w[0..1]) }
        assert_same_as_uint8(m, "windows #{op} #{w.data_type}") { |x| x.windows(0..1).public_send(op, w[0..1]) }
      end
    end
  end
end
