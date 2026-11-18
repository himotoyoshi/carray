# DOCUMENTATION ONLY — DO NOT REQUIRE.
# Stub for CArray#count defined in ext/carray_count.c.
# See yard-stubs/README.md and yard-stubs/STYLE.md.

class CArray
  # @!group Statistics

  # @overload count(axis: nil)
  #   With no value argument, returns the number of present (not-masked)
  #   cells — the arity-0 rung of the dispatch ladder, answering "how
  #   many are there".  Forwards to {#count_not_masked} (which stays as
  #   an explicit, self-documenting named method).
  #
  #   @param axis [Integer, Array<Integer>, nil] reduction axis or
  #     axes; `nil` reduces fully.
  #   @return [Integer, CArray] `Integer` when `axis` is `nil`,
  #     otherwise a `CArray` of int64 with the given axes collapsed.
  #
  # @overload count(v, axis: nil, min_count: 0, fill_value: nil)
  #   Returns the number of cells of `self` that equal `v`, with
  #   mask-aware reduction along `axis`.
  #
  #   `count` is an orthogonal arity-dispatch ladder (like Ruby's
  #   `Array#count`): no argument counts present cells, `count(UNDEF)`
  #   counts masked cells, and `count(v)` counts cells equal to `v`.
  #   Mask-cardinality and value-match are distinct concepts, so the
  #   overloading is unambiguous.
  #
  #   On an `:object` array a cell counts when it is `==` to `v` (so `1`
  #   and `1.0` match), as {#eq} compares; the hash-based family
  #   ({#is_in}, {#value_counts}) uses `eql?` instead, as Ruby's
  #   `Array#uniq` does.
  #
  #   Dispatch:
  #   - no argument: forwards to {#count_not_masked} (present-cell
  #     count).
  #   - `v == UNDEF`: forwards to {#count_masked} (UNDEF is mask-state
  #     vocabulary, not a value).
  #   - `v` is `nil`, a String, a Symbol or another value that is not a
  #     number, on an array that is not `:object` or `:fixlen`: `0`.  It
  #     is no value of such an array, so no cell equals it.  So is a
  #     `Complex` with an imaginary part on an integer or float array.
  #   - `self` is complex: cells equal to `v`, as {#eq} compares.
  #   - `v` is a CArray: broadcasts; each `v[k]` is counted
  #     independently and stacked into a result whose trailing axes
  #     have shape `v.shape`.  Not supported when `self.data_type` is
  #     `:boolean`.
  #   - `self.data_type == :boolean`: `v` must be `true` / `false`, or
  #     the integer literal `1` (= true) / `0` (= false) — boolean
  #     stores 0/1, so `count(1)` == `count(true)`.  Any other value
  #     (`2`, `1.0`, …) raises `TypeError`.
  #   - `self` is numeric, `v` is scalar: `true` and `false` are the
  #     numbers `1` and `0`, as they are to {#eq}.
  #     `v` (a scalar or an array) is compared in the type it and the
  #     array match in, as {#eq} compares: `CA_INT32([1, 2]).count(1.5)`
  #     is `0`, `CA_UINT8([255]).count(-1)` is `0` (-1 is not 255), and an
  #     Integer the array's type cannot hold is counted `0` times.
  #   - `self.data_type == :object`, `v` is scalar: cells equal to `v`
  #     by Ruby `==`, so `count(1)` and `count(1.0)` agree, and `true` /
  #     `false` / `nil` are ordinary values to count.
  #
  #   When `axis` is `nil` (default), reduces over all axes and
  #   returns an `Integer`.  Otherwise reduces along the given
  #   axis / axes and returns a `CArray`.
  #
  #   An empty or fully-masked reduction returns `0`: a count has
  #   identity `0`, so the count over no cells is `0`, not `UNDEF`
  #   (pass `min_count:` to get `UNDEF` below a threshold instead).
  #
  #   `:fixlen` compares the whole cell by `memcmp`, with a short String
  #   query padded out to the cell width -- so a 4-byte cell holding
  #   `"a\0\0\0"` is counted by `count("a")`.
  #
  #   A time array counts by its own values: `CATime` / `CATimedelta`
  #   descend to their storage and reconcile `v` into their unit, so `v`
  #   may be an element of the array, another time array (in any unit that
  #   converts exactly), or a Ruby `Time` / `DateTime`.  A bare storage
  #   number is refused — use `ca.parent.count(n)` to count raw ticks.
  #
  #   @param v [Object, CArray] value (or array of values) to count.
  #     `UNDEF` is treated as a mask-state query.
  #   @param axis [Integer, Array<Integer>, nil] reduction axis or
  #     axes; `nil` reduces fully.
  #   @param min_count [Integer] minimum number of non-masked cells
  #     required per reduced slice; slices below the threshold come
  #     back masked.  Accepted only by the value-argument form
  #     (`count(v)`); the no-argument form accepts `axis:` only.
  #   @param fill_value [Object, nil] replacement for masked output
  #     cells; `nil` leaves them masked.  Value-argument form only.
  #   @return [Integer, CArray]
  #   @raise [TypeError] when `v`'s type does not match the dispatch
  #     rule above.
  #   @raise [CArray::DataTypeError] when `self.data_type` is
  #     `:fixlen` or `:object`.
  def count(*args, axis: nil, min_count: 0, fill_value: nil); end

  # @!endgroup
end
