# frozen_string_literal: true
#
# SO.4+ — percentile multi-p + method: tests (PROPOSAL_SORT_AXIS rev8).
#
# Pins:
#   - The form p is written in decides the form of the answer: one p gives
#     one answer, an Array of p an Array, and several p (or a CArray of p)
#     one CArray with the p axes in front of the answer's axes
#   - method: 5 NumPy methods (:linear default / :lower / :higher /
#     :nearest / :midpoint), each verified against known sorted input
#   - method validation (unknown method raises)
#   - p validation (any out-of-range raises)
#   - Empty pers raises
#   - SO.4 single-p path remains intact (= backward compat)

require "test/unit"
require "carray"

class TestPercentileSO4Plus < Test::Unit::TestCase

  # ---- Multi-p variadic + axis -----------------------------------------

  def test_multi_p_variadic_1d
    a = CArray.float64(11)
    (0..10).each { |i| a[i] = i.to_f }    # [0..10]
    result = a.percentile(0, 25, 50, 75, 100, axis: 0)
    assert_kind_of(CArray, result)
    assert_equal([5], result.shape)
    [0.0, 2.5, 5.0, 7.5, 10.0].each_with_index do |expected, i|
      assert_in_delta(expected, result[i], 1e-12, "p index #{i}")
    end
  end

  def test_multi_p_variadic_2d
    a = CArray.float64(3, 11).seq
    # Each row = [11i, 11i+1, ..., 11i+10] (sorted ascending already)
    # 25th pct of row i = 11i + 2.5 (linear interp at idx 2.5)
    # 75th pct of row i = 11i + 7.5
    result = a.percentile(25, 75, axis: 1)
    assert_equal([2, 3], result.shape)
    assert_equal([2.5, 13.5, 24.5], result[0, nil].to_a)
    assert_equal([7.5, 18.5, 29.5], result[1, nil].to_a)
  end

  # ---- Array p / CArray p ---------------------------------------------

  def test_array_p_with_axis
    a = CArray.float64(11)
    (0..10).each { |i| a[i] = i.to_f }
    result = a.percentile([25, 50, 75], axis: 0)
    assert_kind_of(Array, result)
    assert_equal(3, result.size)
    assert_in_delta(2.5, result[0], 1e-12)
    assert_in_delta(5.0, result[1], 1e-12)
    assert_in_delta(7.5, result[2], 1e-12)
  end

  def test_carray_p_with_axis
    a = CArray.float64(11)
    (0..10).each { |i| a[i] = i.to_f }
    ps = CArray.float64(3)
    [25, 50, 75].each_with_index { |v, i| ps[i] = v }
    result = a.percentile(ps, axis: 0)
    assert_kind_of(CArray, result)
    assert_equal([3], result.shape)
    assert_in_delta(2.5, result[0], 1e-12)
    assert_in_delta(5.0, result[1], 1e-12)
    assert_in_delta(7.5, result[2], 1e-12)
  end

  # ---- method: 5 variants ----------------------------------------------

  # For input [0..10] (sorted), n=11, p=25 -> f = (n-1)*p/100 = 2.5
  # -> k = 2, r = 0.5
  #   :linear    -> (1-0.5)*2 + 0.5*3 = 2.5
  #   :lower     -> sorted[k] = 2.0
  #   :higher    -> sorted[k+1] = 3.0
  #   :nearest   -> 0.5 ties -> banker's (round to even) -> k=2 (even) -> 2.0
  #   :midpoint  -> (sorted[k] + sorted[k+1]) / 2 = 2.5

  def test_method_linear_default
    a = CArray.float64(11)
    (0..10).each { |i| a[i] = i.to_f }
    assert_in_delta(2.5, a.percentile(25, axis: 0), 1e-12)
    assert_in_delta(2.5, a.percentile(25, axis: 0, method: :linear), 1e-12)
  end

  def test_method_lower
    a = CArray.float64(11)
    (0..10).each { |i| a[i] = i.to_f }
    assert_in_delta(2.0, a.percentile(25, axis: 0, method: :lower), 1e-12)
  end

  def test_method_higher
    a = CArray.float64(11)
    (0..10).each { |i| a[i] = i.to_f }
    assert_in_delta(3.0, a.percentile(25, axis: 0, method: :higher), 1e-12)
  end

  def test_method_nearest_at_half_rounds_to_even
    a = CArray.float64(11)
    (0..10).each { |i| a[i] = i.to_f }
    # p=25 -> r=0.5, k=2 (even) -> idx 2 -> 2.0
    assert_in_delta(2.0, a.percentile(25, axis: 0, method: :nearest), 1e-12)
    # p=75 -> r=0.5, k=7 (odd) -> idx 8 -> 8.0
    assert_in_delta(8.0, a.percentile(75, axis: 0, method: :nearest), 1e-12)
  end

  def test_method_nearest_below_half
    a = CArray.float64(11)
    (0..10).each { |i| a[i] = i.to_f }
    # p=24 -> f = 2.4, k=2, r=0.4 < 0.5 -> idx 2 -> 2.0
    assert_in_delta(2.0, a.percentile(24, axis: 0, method: :nearest), 1e-12)
  end

  def test_method_nearest_above_half
    a = CArray.float64(11)
    (0..10).each { |i| a[i] = i.to_f }
    # p=26 -> f = 2.6, k=2, r=0.6 > 0.5 -> idx 3 -> 3.0
    assert_in_delta(3.0, a.percentile(26, axis: 0, method: :nearest), 1e-12)
  end

  def test_method_midpoint
    a = CArray.float64(11)
    (0..10).each { |i| a[i] = i.to_f }
    assert_in_delta(2.5, a.percentile(25, axis: 0, method: :midpoint), 1e-12)
    # p=30 -> f=3.0 -> k=3, r=0 -> midpoint(sorted[3], sorted[4]) = 3.5
    assert_in_delta(3.5, a.percentile(30, axis: 0, method: :midpoint), 1e-12)
  end

  # ---- multi-p × method combined ---------------------------------------

  def test_multi_p_with_method_lower_2d
    a = CArray.float64(2, 11).seq
    res = a.percentile(25, 75, axis: 1, method: :lower)
    # Row i sorted = [11i, 11i+1, ..., 11i+10]
    # p=25 method=:lower -> idx 2 -> 11i + 2
    # p=75 method=:lower -> idx 7 -> 11i + 7
    assert_equal([[2.0, 13.0], [7.0, 18.0]], res.to_a)
  end

  # ---- validation errors -----------------------------------------------

  def test_unknown_method_raises
    a = CArray.float64(5).seq
    assert_raise(ArgumentError) { a.percentile(50, axis: 0, method: :foo) }
    assert_raise(ArgumentError) { a.percentile(50, axis: 0, method: :inverted_cdf) }
  end

  def test_p_out_of_range_in_multi_p
    a = CArray.float64(5).seq
    # One bad p in the middle of valid ones
    assert_raise(ArgumentError) { a.percentile(25, 150, 75, axis: 0) }
    assert_raise(ArgumentError) { a.percentile(-5, 50, axis: 0) }
  end

  def test_empty_pers_raises
    a = CArray.float64(5).seq
    assert_raise(ArgumentError) { a.percentile([], axis: 0) }
  end

  # ---- backward compat -------------------------------------------------

  def test_single_p_axis_returns_carray
    a = CArray.float64(2, 11)
    11.times { |i| a[0, i] = i.to_f; a[1, i] = 2.0 * i }
    r = a.percentile(50, axis: 1)
    assert_kind_of(CArray, r)
    assert_in_delta(5.0, r[0], 1e-12)
  end

  def test_flat_multi_p
    a = CArray.float64(11)
    (0..10).each { |i| a[i] = i.to_f }
    r = a.percentile(25, 50, 75)
    assert_kind_of(CArray, r)
    assert_equal(:float64, r.data_type_name.to_sym)
    assert_equal([2.5, 5.0, 7.5], r.to_a)
    r = a.percentile([25, 50, 75])
    assert_kind_of(Array, r)
    assert_equal([2.5, 5.0, 7.5], r)
  end

  def test_quantile_flat
    a = CArray.float64(11)
    (0..10).each { |i| a[i] = i.to_f }
    # quantile = percentile([0, 25, 50, 75, 100]), flat -> Array<Float> len 5
    q = a.quantile
    assert_kind_of(Array, q)
    assert_equal(5, q.length)
    [0.0, 2.5, 5.0, 7.5, 10.0].each_with_index do |exp, i|
      assert_in_delta(exp, q[i], 1e-12, "q[#{i}]")
    end
  end

  def test_quantile_per_axis
    # 2-D input, axis: 1 -> Array<CArray> len 5, each shape (rows,)
    a = CArray.float64(3, 11).seq
    q = a.quantile(axis: 1)
    assert_kind_of(Array, q)
    assert_equal(5, q.length)
    q.each { |c| assert_kind_of(CArray, c); assert_equal([3], c.shape.to_a) }
    # Row i sorted = [11i .. 11i+10]; p0=11i, p25=11i+2.5, ..., p100=11i+10
    assert_equal([0.0, 11.0, 22.0], q[0].to_a)
    assert_equal([2.5, 13.5, 24.5], q[1].to_a)
    assert_equal([5.0, 16.0, 27.0], q[2].to_a)
    assert_equal([7.5, 18.5, 29.5], q[3].to_a)
    assert_equal([10.0, 21.0, 32.0], q[4].to_a)
  end

  def test_quantile_per_axis_keep_axis
    a = CArray.float64(3, 11).seq
    q = a.quantile(axis: 1, keep_axis: true)
    assert_equal(5, q.length)
    q.each { |c| assert_equal([3, 1], c.shape.to_a) }
  end

  def test_quantile_positional_rejected
    a = CArray.float64(5).seq
    e = assert_raise(ArgumentError) { a.quantile(50) }
    assert_match(/use percentile\(p\)/, e.message)
  end

  # ---- one p in an Array or a CArray keeps its form ---------------------

  def test_single_p_array_form_stays_an_array
    a = CArray.float64(11)
    (0..10).each { |i| a[i] = i.to_f }
    assert_equal([5.0], a.percentile([50]))
    ps = CArray.float64(1); ps[0] = 50.0
    r = a.percentile(ps)
    assert_kind_of(CArray, r)
    assert_equal([5.0], r.to_a)
    ps = CArray.float64(2, 2); ps[] = [[25, 50], [75, 100]]
    assert_equal([[2.5, 5.0], [7.5, 10.0]], a.percentile(ps).to_a)
  end

  def test_single_p_axis_array_form_stays_an_array
    a = CArray.float64(3, 11).seq
    r = a.percentile([50], axis: 1)
    assert_kind_of(Array, r)
    assert_equal([[5.0, 16.0, 27.0]], r.map(&:to_a))
  end

  def test_listed_and_carray_p_answer_in_one_carray
    a = CArray.float64(3, 11).seq
    ps = CArray.float64(2, 2); ps[] = [[0, 25], [75, 100]]
    r = a.percentile(ps, axis: 1)
    assert_equal([2, 2, 3], r.shape)
    assert_equal([7.5, 18.5, 29.5], r[1, 0, nil].to_a)
    r = a.percentile(25, 75, axis: 1, keep_axis: true)
    assert_equal([2, 3, 1], r.shape)
    m = a.copy; m[0, nil] = UNDEF
    r = m.percentile(25, 75, axis: 1)
    assert_equal([[true, false, false]] * 2, r.is_masked.to_a)
  end

  def test_p_forms_cannot_be_mixed
    a = CArray.float64(5).seq
    assert_raise(ArgumentError) { a.percentile([25], 75) }
    assert_raise(ArgumentError) { a.percentile(25, CA_FLOAT64([75])) }
    p = CA_FLOAT64([25, 75]); p[0] = UNDEF
    assert_raise(ArgumentError) { a.percentile(p) }
  end

  # An object array's interpolation weight is (n-1)*p/100 - k, exactly.
  def test_object_weight_is_exact
    o = CArray.object(5) { |i| Rational(i, 3) }
    assert_equal Rational(2, 5), o.percentile(30)
    assert_equal [Rational(2, 5)], o.reshape(1, 5).percentile(30, axis: 1).to_a
    assert_equal [Rational(2, 5)], o.reshape(1, 5).percentile(30, axis: 1, min_count: 1).to_a
    assert_equal Rational(999, 100), CArray.object(4) { |k| k * 10 }.percentile(33.3)
  end

  # The per-fiber select read a string array through its own pointer, which
  # a Face does not have, and a kept answer left the Face.
  def test_string_array_answers_as_a_string_array
    s = CArray.const_string(%w[ab cd ab ef]).to_string.reshape(2, 2)
    r = s.percentile(50, axis: 1, min_count: 1, method: :lower)
    assert_kind_of CAString, r
    assert_equal %w[ab ab], r.to_a
    x = CArray.const_string(%w[ab cd ab]).to_string
    assert_kind_of CAString, x.median(keep_axis: true)
    assert_kind_of CAString, x.percentile(50, keep_axis: true)
  end

  # A reduction that removes the only axis of a 1-D array is a bare value,
  # as sum(axis: 0) is; keep_axis: keeps it as a one-cell array.
  def test_one_axis_reduces_to_a_bare_value
    f = CArray.float64(5) { |i| i / 4.0 }
    o = CArray.object(5) { |i| Rational(i, 4) }
    [f, o, f.mask_where(CArray.boolean(5) { |i| i == 1 })].each do |a|
      assert_equal a.sum(axis: 0).class, a.median(axis: 0).class
      assert_equal a.sum(axis: 0).class, a.percentile(30, axis: 0).class
      assert_equal [a.sum(axis: 0).class], a.quantile(axis: 0).map(&:class).uniq
      assert_equal [1], a.median(axis: 0, keep_axis: true).shape
      assert_equal [[1]], a.percentile([30, 60], axis: 0, keep_axis: true).map(&:shape).uniq
    end
    assert_equal UNDEF, f.mask_where(CArray.boolean(5) { true }).median(axis: 0)
    x = CArray.const_string(%w[ab cd ab]).to_string
    assert_kind_of CAString, x.median(axis: 0, keep_axis: true)
    assert_equal "ab", x.percentile(50, axis: 0, min_count: 1)
  end

  # Along an axis of more than one, an object array's answer is an array of
  # its own, not a slice of the partitioned copy.
  def test_object_answer_along_an_axis_is_an_array_of_its_own
    o = CArray.object(3, 4) { |i, j| Rational(i + j, 3) }
    assert_equal CArray, o.median(axis: 1).class
    assert_equal [CArray], o.percentile([0, 100], axis: 1).map(&:class).uniq
  end

end
