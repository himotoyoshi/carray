require "carray/methods/discovery_along"

class CArray

  # @overload nunique(axis: nil, keep_axis: false)
  #   Counts the distinct values of `self`. This is the scalar-reduction
  #   member of the value-hash discovery family ({#unique},
  #   {#mask_duplicates}, {#value_counts}): where {#unique} compresses
  #   and {#value_counts} tabulates, `nunique` just counts.
  #
  #   With `axis: nil` (default) it counts distinct values across the
  #   whole array and returns an Integer (with `keep_axis: true`, a
  #   `CA_INT64` CArray with every axis of length 1, as `sum` gives it). With `axis: k` it counts per
  #   fiber along axis `k`, returning a reduced `CA_INT64` CArray
  #   (shape = self.shape with axis `k` removed; `keep_axis: true` keeps
  #   it as a length-1 axis). An Array of axes counts over all of them
  #   together, one count per remaining position; naming every axis
  #   returns an Integer. The shape rule matches other per-axis
  #   reductions such as `sum(axis:)`.
  #
  #   The distinct count has identity 0: an empty array, an all-masked
  #   fiber, or a zero-length axis counts 0 (not UNDEF) — an empty set
  #   has zero distinct values. Masked cells do not participate.
  #
  #   Numeric distinctness follows `==` with the family's two float
  #   special cases: all NaN collapse to a single value and
  #   -0.0 / +0.0 are the same value. For `CA_OBJECT` / `CA_FIXLEN`
  #   distinctness follows Ruby `eql?` / `hash` (which, unlike numeric,
  #   does not collapse distinct NaN objects).
  #
  #   @param axis [Integer, Array<Integer>, nil] axis or axes to count
  #     over; `nil` counts over the whole array.
  #   @param keep_axis [Boolean] keep the reduced axes as length-1 axes
  #     instead of dropping them.
  #   @return [Integer, CArray] Integer for `axis: nil` or every axis
  #     (without `keep_axis:`), otherwise a reduced `CA_INT64` CArray.
  # @overload nunique(along: k)
  #   Returns how many distinct **sub-arrays** `self` holds, comparing
  #   whole sub-arrays rather than cells: `along: k` names the axis
  #   whose index enumerates them, so `z.nunique(along: 0)` counts the
  #   distinct rows of a 2-D array. This is `len(np.unique(z, axis=k))`.
  #
  #   Note the contrast with `axis:`, which names the axis a *fiber runs
  #   along* and counts the distinct values inside each fiber -- one
  #   count per fiber, not one count for the array. The two cannot be
  #   given together.
  #
  #   Sub-arrays holding a masked cell do not participate and are not
  #   counted. `object` arrays are refused, because their cells hold
  #   Ruby references.
  #
  #   @param along [Integer] axis whose index enumerates the sub-arrays.
  #   @return [Integer] the number of distinct sub-arrays.
  def nunique (axis: nil, keep_axis: false, along: nil)
    reject_axis_with_along(axis, along, "nunique")
    return fibers_as_cells(along, "nunique").nunique if along
    # Per-fiber single-pass seen-set hash (C __nunique__), one lane per data type
    # family (numeric widen / NaN collapse, object rb_hash + rb_eql, fixlen
    # byte-hash + memcmp). Masked cells are skipped; the accumulator is a no-op
    # (the distinct count is the interned-key count).
    if axis.nil?
      # Whole-array distinct count: flatten to 1-D and reduce its only axis,
      # then read the single reduced cell as an Integer.
      count = flatten.send(:__nunique__, 0, false)[0]
      keep_axis ? CArray.int64(*([1] * ndim)).fill(count) : count
    else
      axes = Array(axis).map { |a| normalize_axis(a, "nunique") }
      counts = __nunique__(axes, keep_axis)
      # naming every axis reduces to one count, an Integer as sum(axis:) gives
      (axes.size == ndim && ! keep_axis) ? counts[0] : counts
    end
  end

end
