# DOCUMENTATION ONLY — DO NOT REQUIRE.
# Stubs for methods defined in ext/carray_median_percentile.c.
# See yard-stubs/README.md and yard-stubs/STYLE.md.

class CArray
  # @!group Statistics

  # @overload median(axis: nil, min_count: 0, fill_value: nil, keep_axis: false)
  #   Returns the median of `self` along `axis` (or over all elements
  #   when `axis` is `nil`).
  #
  #   Numeric arrays return a `Float`. A `CA_OBJECT` array answers in
  #   its elements' own terms: the middle element itself, or the
  #   average of two as `(lo + hi) * (1/2)`, so an Integer, Rational or
  #   BigDecimal median is exact (`CA_OBJECT([1, 2]).median` is `3/2`).
  #   Fixlen arrays raise, since no numeric midpoint is defined.
  #
  #   An even number of elements has no middle one, only the average of
  #   two -- so an object array whose elements cannot be averaged (a
  #   column of Strings) has a median at odd length and raises at even.
  #   `percentile(50, method: :lower)` names an element either way.
  #
  #   Masked cells are excluded. Per-axis, each fiber uses only its own
  #   present values; a fully masked fiber reduces to `UNDEF`. If the
  #   count of not-masked cells (per fiber, or over all elements in the
  #   flat form) is below `min_count`, that cell is `fill_value` (or
  #   `UNDEF` when `fill_value` is `nil`).
  #
  #   With `keep_axis: true`, the reduced axis is retained with
  #   length 1 rather than dropped. Along the only axis of a 1-D array
  #   the result is a bare value, as `sum(axis: 0)` is (a one-cell array
  #   with `keep_axis: true`).
  #   @param axis [Integer, nil]
  #   @param min_count [Integer] minimum not-masked count required.
  #   @param fill_value [Object, nil] replacement when the not-masked
  #     count is below `min_count`.
  #   @param keep_axis [Boolean]
  #   @return [Float, CArray, Object]
  #   @raise [CArray::DataTypeError] for fixlen data_type, or for an even
  #     number of elements whose objects cannot be averaged.
  #   @raise [ArgumentError] on negative `min_count`.
  def median(*); end

  # @overload percentile(*p, axis: nil, min_count: 0, fill_value: nil,
  #                      method: :linear, keep_axis: false)
  #   Returns percentile values at each `p` (each in `[0, 100]`)
  #   along `axis` or over all elements.
  #
  #   The form in which `p` is given decides the form of the result.
  #   Below, "one answer" is what one `p` gives: a `Float` (or the
  #   element, for an object array) over all elements, and the reduced
  #   `CArray` along `axis` (a bare value along the only axis of a 1-D
  #   array, as {#median}).
  #
  #   - one Numeric, `percentile(50)`: one answer. A `CScalar` is one
  #     Numeric here, as it is to an operator.
  #   - one `Array`, `percentile([25, 75])`: an `Array` with one answer
  #     per `p`, also when the Array has one element. Use this form when
  #     the number of `p` values is not fixed.
  #   - one `CArray` that is not a `CScalar`, `percentile(ps)`: one `CArray` of shape
  #     `ps.shape + ` the shape of one answer.
  #   - several Numerics, `percentile(25, 75)`: one `CArray` of shape
  #     `[2] + ` the shape of one answer. `r[0, ...]` is the answer for
  #     the first `p`.
  #
  #   An `Array` or a `CArray` cannot be given together with other `p`
  #   values.
  #
  #   `method` picks the interpolation rule between adjacent order
  #   statistics:
  #
  #   - `:linear` (default) — linear interpolation.
  #   - `:lower` — floor to the smaller neighbor.
  #   - `:higher` — ceil to the larger neighbor.
  #   - `:nearest` — round-half-to-even to the nearer neighbor.
  #   - `:midpoint` — arithmetic mean of the two neighbors.
  #
  #   The first three pick an element and the last two compute one, so
  #   only the first three apply to a `CA_OBJECT` array whose elements
  #   have no arithmetic: `:linear` and `:midpoint` raise there, and do
  #   so only when the requested `p` actually falls between two
  #   elements (`percentile(50)` of five Strings still answers).
  #
  #   Numeric arrays produce `Float` results. A `CA_OBJECT` array
  #   answers in its elements' own terms: a pick (`:lower`, `:higher`,
  #   `:nearest`) is the element itself, and `:linear` / `:midpoint`
  #   use the elements' arithmetic with an exact Rational weight, so an
  #   exact element gives an exact answer. Fixlen arrays raise.
  #
  #   Masking, `min_count`, `fill_value`, and `keep_axis` follow the
  #   same rules as {#median}.
  #   @param p [Numeric, Array<Numeric>, CArray] percentile targets in
  #     `[0, 100]`.
  #   @param axis [Integer, nil]
  #   @param min_count [Integer]
  #   @param fill_value [Object, nil]
  #   @param method [Symbol] one of `:linear`, `:lower`, `:higher`,
  #     `:nearest`, `:midpoint`.
  #   @param keep_axis [Boolean]
  #   @return [Float, Object, CArray, Array<Float>, Array<CArray>, Array<Object>]
  #     one answer for one Numeric `p`, an `Array` for an `Array` of `p`,
  #     and a `CArray` for several `p` or a `CArray` of `p`.
  #   @raise [CArray::DataTypeError] for fixlen data_type, or when an
  #     interpolating `method` is asked to interpolate between objects
  #     that have no arithmetic.
  #   @raise [ArgumentError] on empty `p` list, `p` outside `[0, 100]`,
  #     an `Array` or `CArray` of `p` given with other `p` values, a
  #     `CArray` of `p` with masked elements, empty axis, unknown
  #     `method`, or invalid option combinations.
  def percentile(*); end

  # @overload quantile(axis: nil, keep_axis: false, min_count: nil, fill_value: nil)
  #   Returns the five quartile percentiles
  #   `[p0, p25, p50, p75, p100]` — shorthand for
  #   `percentile([0, 25, 50, 75, 100], ...)` with the same keywords.
  #   Accepts no positional arguments. Flat form returns
  #   `Array<Float>` of length 5; per-axis form returns `Array<CArray>`
  #   of length 5, each CArray reduced along `axis`.
  #   @param axis [Integer, nil]
  #   @param keep_axis [Boolean]
  #   @param min_count [Integer, nil] as for {#percentile}.
  #   @param fill_value [Object, nil] as for {#percentile}.
  #   @return [Array<Float>, Array<CArray>]
  #   @raise [ArgumentError] on any positional argument.
  def quantile(*); end

  # @!endgroup
end
