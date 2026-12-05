# DOCUMENTATION ONLY — DO NOT REQUIRE.
# Stubs for methods defined in ext/carray_order.c.
# See yard-stubs/README.md and yard-stubs/STYLE.md.

class CArray
  # @!group Sorting and searching

  # @overload project(idx, fill_value: nil, lfill: nil, ufill: nil)
  #   Returns a new array whose elements are taken from `self` at
  #   the positions named by `idx`. `idx` is a CArray of flat
  #   addresses into `self`; the result has the shape of `idx`.
  #
  #   Out-of-range positions are filled with `lfill` (below-range) and
  #   `ufill` (above-range), each defaulting to `fill_value`. Without a
  #   fill, out-of-range positions are masked, and so they are with a
  #   fill of `UNDEF`.
  #
  #   When `self` is a Face (CATime / CATimedelta / CACategorical),
  #   the result is the same Face type, carrying the unit / labels, and a
  #   fill is one of its values (a time for a CATime).
  #   @param idx [CArray] flat addresses, of any shape.
  #   @param fill_value [Object, nil] fill for out-of-range indices at both ends.
  #   @param lfill [Object, nil] fill for indices `< 0`.
  #   @param ufill [Object, nil] fill for indices `>= self.elements`.
  #   @return [CArray] a fresh array shaped like `idx`; a Face of the same
  #     type when `self` is a Face.
  #   @raise [ArgumentError] for a fill a Face can not hold (a label a
  #     categorical does not have).
  #   @raise [IndexError] when `idx` is float, complex, object or boolean.
  def project(idx, fill_value: nil, lfill: nil, ufill: nil); end

  # sort / sort_copy stubs live in yard-stubs/carray_sort.rb (same
  # file split as ext/carray_sort.c <-> ext/carray_order.c).

  # @overload partition(kth, axis: nil, masked_position: :last)
  #   Returns a `CARemap` view of `self` permuted along `axis` so that
  #   the element at fiber-local position `kth` is in its final sorted
  #   place, every element before it is `<=` it, and every element
  #   after it is `>=` it. Order within the two regions is unspecified.
  #   Average `O(n)` per fiber via quickselect.
  #
  #   Without `axis:` (or with `axis: nil`) `self` is flattened and
  #   treated as one fiber, as {#sort} does; the result is 1-D.
  #
  #   Negative `kth` counts from the end of the fiber
  #   (`-self.shape[axis] <= kth < self.shape[axis]`).
  #
  #   Supports numeric (`i8`..`f64`), boolean (as its `0`/`1` value,
  #   `false` < `true`), `CA_FIXLEN` (memcmp lexicographic order), and
  #   `CA_OBJECT` (via `<=>` per pair).
  #
  #   Mask handling matches {#sort}: masked cells are an incomparable
  #   sentinel, excluded from the kth-selection and clustered at
  #   `masked_position:`. A `kth` landing in the masked cluster needs
  #   no selection (unspecified order, same contract as the `<` / `>`
  #   regions); a `kth` landing in the unmasked range selects properly
  #   among unmasked values.
  #
  #   @param kth [Integer] target fiber-local position along `axis`.
  #   @param axis [Integer, nil] `nil` partitions the whole array.
  #   @param masked_position [Symbol] `:last` (default) or `:first`.
  #   @return [CArray] `CARemap` view of `self`.
  #   @raise [ArgumentError] when `kth` is out of range.
  def partition(kth, axis: nil, masked_position: :last); end

  # @overload partition_copy(kth, axis: nil, masked_position: :last)
  #   Returns a fresh entity `CArray` partitioned along `axis` by the
  #   same rule as {#partition}: the shape of `self`, or 1-D when `axis`
  #   is omitted.
  #   Bypasses the `CARemap` scatter layer for cases where an entity
  #   is wanted directly. Same dispatch (numeric / boolean / `CA_FIXLEN` /
  #   `CA_OBJECT`), same `kth` and `masked_position:` semantics.
  #   Masked input delegates to {#partition} + copy.
  #
  #   A Face partitions in its surface order and comes back as the same
  #   Face: one whose storage order is its surface order is selected on its
  #   storage, a fixlen storage by byte order. A Face whose storage order is
  #   not its surface order (e.g. {CACategorical}) raises.
  #
  #   Float NaN policy: NaN cells are pre-partitioned to the tail. If
  #   `kth` falls within the finite slice, quickselect runs over the
  #   finite cells; otherwise the kth cell is already NaN.
  #
  #   @param kth [Integer]
  #   @param axis [Integer, nil] `nil` partitions the whole array.
  #   @param masked_position [Symbol] `:last` (default) or `:first`.
  #   @return [CArray] fresh entity.
  #   @raise [ArgumentError] same conditions as {#partition}, or a Face that
  #     is not orderable by its storage.
  def partition_copy(kth, axis: nil, masked_position: :last); end

  # @overload partition_index(kth, axis: nil, masked_position: :last)
  #   Returns the positions that partition `self` around `kth`: an
  #   int64 `CArray` shaped like `self` (1-D when `axis` is `nil`).
  #   Reading the fibers of `self` at these positions gives what
  #   {#partition} returns, so for a 1-D array `a[a.partition_index(k)]`
  #   is `a.partition(k)`.
  #
  #   `kth`, `axis`, masked cells and the data types taken are as in
  #   {#partition}.
  #   @param kth [Integer] target fiber-local position along `axis`.
  #   @param axis [Integer, nil] `nil` partitions the whole array.
  #   @param masked_position [Symbol] `:last` (default) or `:first`.
  #   @return [CArray] `:int64` positions within each fiber.
  #   @raise [ArgumentError] when `kth` is out of range.
  #   @raise [CArray::DataTypeError] for a complex `data_type`.
  def partition_index(kth, axis: nil, masked_position: :last); end

  # @overload rank_index(axis: nil, descending: false, method: :ordinal, kind: :quick)
  #   Returns each cell's rank among the other cells along `axis`
  #   (`0` = smallest). When `axis` is omitted, `self` is flattened
  #   first (global rank). It is built on the same sort machinery as
  #   `sort_index`, and is its inverse:
  #   `self.rank_index == self.sort_index.sort_index`.
  #
  #   `method:` selects how ties are ranked:
  #
  #   - `:ordinal` (default) — every cell gets a distinct rank; ties
  #     are broken by original position (stable), the earlier cell first
  #     in both directions. This is a total order: no two cells ever
  #     compare equal.
  #   - `:dense` — tied values share one rank (no gaps). Every NaN is
  #     one value and shares one rank, placed after the numbers. Useful
  #     as a `sort_addr` priority key: an `:ordinal` key never ties, so
  #     a lower-priority key after it is never consulted; a `:dense` key
  #     preserves the tie so it is.
  #
  #   `descending:` ranks the largest value `0`; NaN comes after the
  #   numbers in both directions. Tied cells keep their
  #   original order under `:ordinal` and share a rank under `:dense`, so
  #   dense ranks stay without gaps.
  #
  #   Masked cells are excluded from ranking (own cell becomes UNDEF);
  #   `descending:`/`method:` apply to the remaining unmasked cells.
  #   @param axis [Integer, nil]
  #   @param descending [Boolean]
  #   @param method [Symbol] `:ordinal` (default) or `:dense`.
  #   @param kind [Symbol] `:quick` (default) or `:stable`, as for
  #     {#sort_index}; a performance choice only.
  #   @return [CArray] `:int64` ranks, shape == `self.shape`.
  #   @raise [ArgumentError] when `method:` is neither `:ordinal` nor `:dense`.
  def rank_index(axis: nil, descending: false, method: :ordinal, kind: :quick); end

  # @!endgroup

  # @!group Sorting and searching

  # @overload bsearch(val)
  #   Returns the flat address of `val` in `self` via binary search.
  #   `self` must be sorted along its single (flat) axis. Of several
  #   equal cells, the first one's address is returned. Returns
  #   `nil` if `val` is not present. When `val` is a CArray, returns
  #   a CArray of `:int64` addresses (one per element of `val`),
  #   with `UNDEF` at positions where the value is not present.
  #   @param val [Numeric, CArray]
  #   @return [Integer, CArray, nil]
  #   @raise [ArgumentError] if `self` has any masked element.
  # @overload bsearch(val, axis:)
  #   Per-fiber binary search along `axis`. Returns a CArray of
  #   axis-local positions, one per fiber.
  #   @param val [Numeric, CArray]
  #   @param axis [Integer]
  #   @return [CArray]
  def bsearch(val, axis: nil); end

  # @overload bsearch_addr(val)
  #   Equivalent to {#bsearch} when `axis:` is omitted (the flat
  #   case already returns a flat address).
  #   @param val [Numeric, CArray]
  #   @return [Integer, CArray, nil]
  # @overload bsearch_addr(val, axis:)
  #   Per-fiber binary search along `axis`, returning flat addresses
  #   rather than axis-local positions. `val` may be an array, as for
  #   {#bsearch}; the result has the shape {#bsearch} gives for it.
  #   @param val [Numeric, CArray]
  #   @param axis [Integer]
  #   @return [CArray]
  def bsearch_addr(val, axis: nil); end

  # @overload search(val, tol: nil)
  #   Returns the flat address of the first element of `self` equal
  #   to `val`. For float and complex types, `tol:` sets the largest
  #   accepted distance `|cell - val|` (the modulus for a complex array);
  #   without it, a cell within machine epsilon times `|val|` matches. A negative or NaN `tol:` raises
  #   `ArgumentError`. Returns `nil` if no match.
  #
  #   `val` is compared in the type both share, as `self.eq(val)`
  #   compares: an integer array searched with a Float is compared in
  #   float64 (so `3.9` does not match `3`, and `tol:` applies), a pair of
  #   mixed sign is compared by value (`-1` does not find `255`), and an
  #   Integer an integer array cannot hold matches nothing.
  #   The same holds for {#bsearch} and {#search_nearest}. On an
  #   `:object` array a cell matches when it is `==` to `val`, as {#eq}
  #   compares (so `1` matches `1.0`, which {#is_in} does not).
  #
  #   An `UNDEF` `val`, or a masked cell of a CArray `val`, finds
  #   nothing: `nil`, or `UNDEF` in that cell of the result.  The same
  #   holds for {#bsearch} and {#search_nearest}.
  #
  #   `nil` is no value of an array that is not `:object`, so it finds
  #   nothing there; an `:object` array looks for it like any other value.
  #   {#bsearch} and {#search_nearest} need an order or a distance, which
  #   `nil` does not have, and raise.  A `Complex` with an imaginary part
  #   is no value of an integer or float array either: {#search} finds
  #   nothing, and {#bsearch} and {#search_nearest} raise `TypeError`,
  #   since it has no place in the array's order.  One whose imaginary
  #   part is `0` is its real part.
  #
  #   A time array (`CATime`, `CATimedelta`) takes a value of another
  #   unit, a `Time` or a String: when it is off the array's grid the
  #   two are compared in the finer unit, so it matches nothing (and
  #   {#search_nearest} finds the nearest cell).
  #
  #   `self` need not be sorted; this is a linear scan. For sorted
  #   data prefer {#bsearch}.
  #   @param val [Object]
  #   @param tol [Float, nil]
  #   @return [Integer, nil]
  # @overload search(val, tol: nil, axis:)
  #   Per-fiber linear search along `axis`. Returns axis-local
  #   positions.
  #   @return [CArray]
  def search(val, tol: nil, axis: nil); end

  # @overload search_addr(val, tol: nil)
  #   Equivalent to {#search} when `axis:` is omitted.
  #   @return [Integer, nil]
  # @overload search_addr(val, tol: nil, axis:)
  #   Per-fiber linear search along `axis`, returning flat
  #   addresses rather than axis-local positions. `val` may be an
  #   array, as for {#search}; the result has the shape {#search} gives
  #   for it.
  #   @return [CArray]
  def search_addr(val, tol: nil, axis: nil); end

  # @overload search_nearest(val)
  #   Returns the flat address of the element of `self` whose value
  #   is closest to `val`. Of several equally close elements, the one
  #   at the lowest address wins, as {#search} answers the first match
  #   (`[0, 2, 4].search_nearest(1)` is 0). {#locate_nearest_addr}
  #   rounds a position instead, and answers the larger value on a tie.
  #
  #   In an `:object` array the distance is `val.distance(other)` when
  #   `val` answers `#distance`, and `(val - other).abs` when it is a
  #   number. Anything else -- a String, say -- has no distance and
  #   raises `CArray::DataTypeError`; use {#search} or {#bsearch} for an
  #   exact match.
  #   @param val [Object]
  #   @return [Integer, nil]
  #   @raise [CArray::DataTypeError] when `val` is neither a number nor
  #     answers `#distance`.
  # @overload search_nearest(val, axis:)
  #   Per-fiber nearest-value search along `axis`. Returns
  #   axis-local positions.
  #   @return [CArray]
  def search_nearest(val, axis: nil); end

  # @overload search_nearest_addr(val)
  #   Equivalent to {#search_nearest} when `axis:` is omitted.
  #   @return [Integer, nil]
  # @overload search_nearest_addr(val, axis:)
  #   Per-fiber nearest-value search along `axis`, returning flat
  #   addresses rather than axis-local positions. `val` may be an
  #   array, as for {#search_nearest}; the result has the shape
  #   {#search_nearest} gives for it.
  #   @return [CArray]
  def search_nearest_addr(val, axis: nil); end

  # @!endgroup

  # @!group Sorting and searching

  # @overload linear_section(val, axis: nil, method: :binary)
  #   Returns the fractional position of `val` within `self` (treated
  #   as a coordinate axis), interpolating linearly between the two
  #   bracketing samples. The integer part of the returned address is
  #   the index of the lower bracket, the fractional part is the
  #   interpolation weight toward the next sample. Out-of-range `val`
  #   returns NaN. A one-point axis has no segment: `val` equal to the
  #   point is at 0, any other value is out of range.
  #
  #   `self` is coerced to `:float64` if it is not already. When
  #   `axis: nil`, `self` is flattened to 1-D first.
  #
  #   `method:` selects the search backend:
  #   - `:binary` (default) — bisection. `O(log N)` per query.
  #     Assumes an ascending (sorted) axis; returns NaN on
  #     descending data.
  #   - `:linear` — sign-product scan. `O(N)` per query but handles
  #     both ascending and descending monotone axes correctly.
  #
  #   See {#linear_fetch} for the inverse operation (fractional
  #   address to interpolated value).
  #   @param val [Numeric, CArray]
  #   @param axis [Integer, nil]
  #   @param method [Symbol] `:binary` or `:linear`.
  #   @return [Float, CArray]
  #   @raise [ArgumentError] when `method:` is neither `:binary` nor
  #     `:linear`.
  def linear_section(val, axis: nil, method: :binary); end

  # @overload linear_fetch(addr, axis: nil)
  #   Returns the value of `self` (treated as a coordinate axis) at
  #   the fractional position `addr`, interpolating linearly between
  #   the two bracketing samples. The inverse of {#linear_section}.
  #
  #   `self` is coerced to `:float64` if it is not already. When
  #   `axis: nil`, `self` is flattened to 1-D first.
  #
  #   A position with no answer -- out of range, or between samples one
  #   of which is NaN -- gives `nil` for a scalar `addr` and NaN in the
  #   cell of an array result.
  #
  #   Because this half of the pair returns a *value* rather than a
  #   position, a Face axis gets its Face back: `CATime#linear_fetch` /
  #   `CATimedelta#linear_fetch` return a time on the axis's own unit
  #   (rounded to that grid, UNDEF out of range) instead of raw ticks.
  #   @param addr [Float, CArray] fractional position(s) into `self`.
  #   @param axis [Integer, nil]
  #   @return [Float, CArray]
  #   @see file:docs/topics/LinearInterpolation.md
  def linear_fetch(addr, axis: nil); end

  # @overload nlargest(n, axis: nil)
  #   Returns the `n` largest values, largest first. Without `axis:` the
  #   array is read flat; with it, each fiber along `axis` gives its own
  #   `n` and the axis keeps length `n`. A NaN and a masked cell lose to
  #   every value; when fewer cells remain than `n`, the result is
  #   shorter (or, per fiber, ends in UNDEF).
  #
  #   The result is a view of `self`, as {#sort} is: writing to it writes
  #   the cells of `self` it reads. `copy` makes an array of it.
  #   @param n [Integer] how many values, 0 or more.
  #   @param axis [Integer, nil]
  #   @return [CArray]
  #   @raise [ArgumentError] when `n` is negative.
  def nlargest(n, axis: nil); end

  # @overload nsmallest(n, axis: nil)
  #   Returns the `n` smallest values, smallest first. As {#nlargest}
  #   otherwise.
  #   @param n [Integer]
  #   @param axis [Integer, nil]
  #   @return [CArray]
  #   @raise [ArgumentError] when `n` is negative.
  def nsmallest(n, axis: nil); end

  # @overload nlargest_index(n, axis:)
  #   Returns, along `axis`, the axis-local positions of each fiber's `n`
  #   largest values, largest first (`take_along_axis` reads the values
  #   back). `axis:` is required.
  #   @param n [Integer]
  #   @param axis [Integer]
  #   @return [CArray] `:int64` positions.
  #   @raise [ArgumentError] when `axis:` is missing or `n` is negative.
  def nlargest_index(n, axis:); end

  # @overload nsmallest_index(n, axis:)
  #   As {#nlargest_index}, for the `n` smallest values.
  #   @param n [Integer]
  #   @param axis [Integer]
  #   @return [CArray] `:int64` positions.
  #   @raise [ArgumentError] when `axis:` is missing or `n` is negative.
  def nsmallest_index(n, axis:); end

  # @overload sort_by_key(key, axis: nil, masked_position: :last)
  #   Returns `self` reordered by the order of `key` (an array of `self`'s
  #   shape).  Without `axis` the whole array is ordered and the answer is
  #   flat, as {#sort} answers; with `axis` each fiber along it is ordered
  #   and the shape is kept
  #   (`self[key.sort_addr(axis:, masked_position:)]`). The cells whose
  #   key is masked go to the end, or to the front with
  #   `masked_position: :first`.
  #   @param key [CArray] the values to order by.
  #   @param axis [Integer, nil]
  #   @param masked_position [Symbol] `:last` (default) or `:first`.
  #   @return [CArray]
  #   @raise [ArgumentError] when `key`'s shape differs from `self`'s, or
  #     `masked_position:` is neither `:first` nor `:last`.
  def sort_by_key(key, axis: nil, masked_position: :last); end

  # @overload max_by_key(key, axis: nil)
  #   Returns the value of `self` where `key` is largest: one value, or
  #   one per fiber along `axis`. UNDEF where there is no cell to compare.
  #   @param key [CArray] the values to compare, of `self`'s shape.
  #   @param axis [Integer, nil]
  #   @return [Object, CArray]
  #   @raise [ArgumentError] when `key`'s shape differs from `self`'s.
  def max_by_key(key, axis: nil); end

  # @overload min_by_key(key, axis: nil)
  #   As {#max_by_key}, where `key` is smallest.
  #   @param key [CArray]
  #   @param axis [Integer, nil]
  #   @return [Object, CArray]
  #   @raise [ArgumentError] when `key`'s shape differs from `self`'s.
  def min_by_key(key, axis: nil); end

  # @overload take_along_axis(indices, axis: 0)
  #   Returns the values of `self` at axis-local `indices` along `axis`
  #   (`indices` has `self`'s shape except along `axis`), as the
  #   `*_index(axis:)` methods answer them. A masked index reads UNDEF.
  #   @param indices [CArray] integer positions along `axis`.
  #   @param axis [Integer]
  #   @return [CArray]
  def take_along_axis(indices, axis: 0); end

  # @overload put_along_axis(indices, values, axis: 0)
  #   Writes `values` into `self` at axis-local `indices` along `axis`,
  #   the inverse of {#take_along_axis}. A masked index writes nothing.
  #   @param indices [CArray] integer positions along `axis`.
  #   @param values [CArray, Object]
  #   @param axis [Integer]
  #   @return [self]
  def put_along_axis(indices, values, axis: 0); end

  # @overload range
  #   Returns `min..max` of `self` from one pass (`UNDEF..UNDEF` when no
  #   cell takes part).
  #   @return [Range]
  def range; end

  # @!endgroup
end
