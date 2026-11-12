# DOCUMENTATION ONLY — DO NOT REQUIRE.
# Stubs for methods defined in ext/carray_mask.c.
# See yard-stubs/README.md and yard-stubs/STYLE.md.

class CArray
  # @!group Masking

  # @overload has_mask?
  #   Returns `true` if `self` has a mask array attached. Note that a
  #   present mask may still have every entry set to "not masked".
  #   @return [Boolean]
  def has_mask?; end

  # @overload any_masked?
  #   Returns `true` if at least one element of `self` is masked.
  #   @return [Boolean]
  def any_masked?; end

  # @overload all_masked?
  #   Returns `true` if every element of `self` is masked.
  #   @return [Boolean]
  def all_masked?; end

  # @overload value
  #   Returns a new view that exposes the underlying data of `self`,
  #   bypassing the mask. The returned view itself cannot carry a
  #   mask (`value_array? == true`).
  #
  #   This is a method for peeking at the internal state of an array, and
  #   nothing more. What a masked cell holds is not defined: a computation
  #   leaves there whatever it happens to. Use it on the spot, as in
  #   `a.value.copy`, `a.value[nil, 1].copy` or `a.value[nil, 1] = 2`; do
  #   not keep the view to carry around (`b = a.value`,
  #   `b = a.value[nil, 1]`), do not compute with it, and do not mix it
  #   with other arrays (as an operand, or as a part of {CArray.stack} or
  #   {CArray.meld}). To take the mask off, use {#unmask} or
  #   {#strip_mask} and give the masked cells a value.
  #
  #   A library that handles the mask itself may use `value` on the spot
  #   to hand the stored cells on together with {#mask}, as long as it
  #   reads nothing from the masked ones.
  #
  #   Nothing in a value array is masked, so `unmask` on it does nothing,
  #   while a write that would mask a cell (`UNDEF`, `mask=`)
  #   raises TypeError.
  #
  #   On a Face the data slot is read through the Face. A {CACategorical}
  #   cell excluded by the sentinel code has no label, so its value reads
  #   as `nil` (the codes are in `codes`).
  #   @return [CArray]
  def value; end

  # @overload mask
  #   Returns a new boolean view of the mask state of `self`. Each
  #   element is `true` where `self` is masked and `false` where it is not.
  #   The returned view itself cannot carry a mask.
  #
  #   The mask of a view is a view over its parent's mask: it follows
  #   later changes to the parent's mask, and so does its `dup` or
  #   `clone`, which is another view onto the same parent mask (a write
  #   to it lands in the parent's mask). Use `copy` for a mask of its own.
  #
  #   Returns `0` (Integer) if `self` has no mask array attached. The
  #   `0` stands for a mask with no cell masked: `c.mask = a.mask` makes
  #   no cell of `c` masked, and `a.mask | b.mask` has the cells of
  #   `b.mask` set. `0` is true in Ruby, so use `has_mask?` to ask
  #   whether `self` has a mask.
  #   @return [CArray, Integer]
  def mask; end

  # @overload mask=(new_mask)
  #   Sets the mask array of `self` to `new_mask`. Allocates the mask
  #   array first if `self` does not yet have one. Cannot be called on
  #   a value array or a mask array.
  #
  #   `mask=` replaces the whole mask with `new_mask`. A masked cell of
  #   `new_mask` makes the cell masked, as a masked value does in any
  #   store. To mask the cells where a condition holds, prefer
  #   `self[cond] = UNDEF`. There a masked cell of `cond` selects nothing,
  #   as it does in any index. To clear the mask, assign `false`; to give
  #   the masked cells a value as well, use {#unmask}.
  #   @param new_mask [CArray, Boolean, Integer] mask values. A
  #     non-CArray value is broadcast and stored elementwise; a CArray
  #     of any type is coerced to boolean.
  #   @return [Object] `new_mask`.
  #   @raise [TypeError] if `new_mask` is `nil`.
  def mask=(new_mask); end

  # @overload is_masked
  #   Returns a new boolean CArray of the same shape as `self`, with
  #   `true` at masked positions and `false` elsewhere.
  #   @return [CArray]
  def is_masked; end

  # @overload is_not_masked
  #   Returns a new boolean CArray of the same shape as `self`, with
  #   `true` at not-masked positions and `false` elsewhere.
  #   @return [CArray]
  def is_not_masked; end

  # `unmask` clears a mask by *supplying values*. The value source is
  # either a constant (the positional `fill_value`) or a scan `method:`
  # that derives values from neighbouring valid cells (mask gap-fill).
  # The two are mutually exclusive: passing both raises `ArgumentError`.
  #
  # On a view, the values are written through to the cells it views. A
  # position with no cell behind it -- the place of a masked cell of an
  # index array (`a[i]`), as a join with `view: :full` gives for an
  # unmatched row -- takes no write and stays masked, without an error.
  # `strip_mask` gives a new array, where every masked cell takes a value.
  #
  # A value or `method:` is required: `unmask` with no argument raises
  # `ArgumentError`, as `strip_mask` does. To clear the mask without
  # giving the masked cells a value, assign `mask = false`; what the
  # cells then show is not defined (see {#value}).
  #
  # @overload unmask(fill_value)
  #   Clears the mask state and overwrites the data at previously
  #   masked positions with `fill_value`. Mutates `self`.
  #
  #   `UNDEF` is a special argument: it is no value but "leave the cell
  #   masked", as storing `UNDEF` is, so `unmask(UNDEF)` does nothing. It
  #   is the one argument for which `unmask` leaves the mask in place. It
  #   is accepted so that a computed fill can be passed as it is:
  #   `a.unmask(a.mean)` leaves every cell masked, rather than raising,
  #   when every cell is masked and `a.mean` is `UNDEF`.
  #   @param fill_value [Object] value to store at each previously
  #     masked position, converted as a store into `self` converts it;
  #     `UNDEF` leaves the masked cells masked.
  #   @return [self]
  # @overload unmask(method:, axis: nil)
  #   Fills masked cells in place from neighbouring valid cells along
  #   `axis` (gap-fill), then clears the filled cells' mask. Mutates
  #   `self`. Leading (`:forward`) / trailing (`:backward`) runs of
  #   masked cells with no value to carry, and cells outside the valid
  #   range (`:linear`), stay masked — so a mask may remain.
  #   @param method [Symbol] fill rule:
  #     `:forward` carries the last valid value forward;
  #     `:backward` carries the next valid value backward
  #     (defined for every data_type — numeric, complex, bool, object,
  #     fixlen, and Face); `:linear` interpolates each masked cell
  #     linearly by index from the two bracketing valid cells (numeric
  #     data_type, or a time Face — `CATime` / `CATimedelta` interpolate
  #     through their own `linear_fetch`, so the filled values stay on the
  #     array's unit and are rounded to it). An integer array takes the
  #     nearest integer, half away from zero (`[190, _, _, 341]` fills
  #     `240, 291`). The interpolation runs in float64, so in an int64
  #     array with values beyond 2**53 the filled cells may be off by the
  #     float64 spacing there; the valid cells are not touched.
  #   @param axis [Integer, nil] scan axis (single axis). `nil` flattens.
  #   @return [self]
  # @raise [ArgumentError] if neither a fill value nor `method:` is given,
  #   or if both are.
  def unmask(*, method: nil, axis: nil); end

  # `strip_mask` is the copy form of `unmask`: it returns a new array
  # rather than mutating `self`, supplying values either from a constant
  # `fill_value` or a scan `method:`. The two are mutually exclusive.
  #
  # @overload strip_mask(fill_value)
  #   Returns a new array with the same shape and `data_type` as
  #   `self`, with no mask attached, and `fill_value` substituted at
  #   positions that were masked in `self`. `self` is not modified.
  #
  #   `UNDEF` is a special argument, as for {#unmask}: the copy keeps the
  #   mask, the one argument for which `strip_mask` leaves it in place.
  #   `a.strip_mask(a.mean)` gives a copy still masked everywhere when
  #   every cell is masked and `a.mean` is `UNDEF`.
  #   @param fill_value [Object] value to substitute at masked
  #     positions, converted as a store into `self` converts it;
  #     `UNDEF` leaves them masked.
  #   @return [CArray]
  # @overload strip_mask(method:, axis: nil)
  #   Returns a new array with masked cells filled from neighbouring
  #   valid cells along `axis` (gap-fill). `self` is not modified.
  #   Residual (leading / trailing / out-of-range) masked cells that
  #   cannot be filled stay masked in the returned array.
  #   @param method [Symbol] fill rule: `:forward`,
  #     `:backward` (any data_type), or `:linear` (numeric or a
  #     time Face). See {#unmask} for the full description.
  #   @param axis [Integer, nil] scan axis (single axis). `nil` flattens.
  #   @return [CArray]
  def strip_mask(*, method: nil, axis: nil); end

  # `first` / `last` are the reduction sibling of the `:forward` / `:backward`
  # hold (see {#unmask}): instead of filling a whole fiber they return the one
  # first / last **valid** (unmasked) value. For an unmasked array they
  # degrade to the first / last element. Works for every data_type.
  #
  # @overload first(axis: nil, keep_axis: false)
  #   Returns the first value that is not masked, along `axis`. It is a
  #   reduction like `sum`: it skips masked elements, and it takes `axis:`,
  #   not a count, so `a.first(2)` raises. It is not `Array#first`: on a
  #   masked `a[0]`, `a.first` is the next value that is not masked. The
  #   first `n` elements are `a[0...n]`.
  #
  #   Where every element is masked, or there are none, the result is
  #   UNDEF. To put a default value there, write
  #   `a.first(axis: 0).strip_mask(v)`.
  #   @param axis [Integer, Array<Integer>, nil] the axis or axes to
  #     reduce; `nil` reduces the whole array to a scalar.
  #   @param keep_axis [Boolean] keep the reduced axis as a size-1 axis.
  #   @return [Object, CArray] a scalar for a whole-array reduction (UNDEF
  #     if every element is masked), otherwise a reduced CArray.
  def first(axis: nil, keep_axis: false); end

  # @overload last(axis: nil, keep_axis: false)
  #   Returns the last value that is not masked, along `axis`. It is the
  #   reduction {#first} is, read from the end: it takes `axis:`, not a
  #   count, and it is not `Array#last`. The last `n` elements are
  #   `a[-n..]`.
  #   @param axis [Integer, Array<Integer>, nil] the axis or axes to
  #     reduce; `nil` reduces the whole array to a scalar.
  #   @param keep_axis [Boolean] keep the reduced axis as a size-1 axis.
  #   @return [Object, CArray] a scalar for a whole-array reduction (UNDEF
  #     if every element is masked), otherwise a reduced CArray.
  def last(axis: nil, keep_axis: false); end

  # @overload inherit_mask(*others)
  #   Sets the mask of `self` to the logical OR of the current mask
  #   of `self` and the masks of each array in `others`. Mutates
  #   `self`.
  #   @param others [Array<CArray>] arrays whose mask states are
  #     OR-ed into `self`.
  #   @return [self]
  #   @raise [ArgumentError] if an array in `others` other than a scalar
  #     has a different number of elements from `self`.
  #   @raise [TypeError] if an argument is not a CArray.
  def inherit_mask(*others); end

  # @overload inherit_mask_replace(*others)
  #   Sets the mask of `self` to the logical OR of the masks of the
  #   arrays in `others` only (the current mask of `self` is
  #   discarded, in contrast to {#inherit_mask}). Mutates `self`.
  #   @param others [Array<CArray>] arrays whose mask states form the
  #     new mask of `self`.
  #   @return [self]
  #   @raise [ArgumentError] if an array in `others` other than a scalar
  #     has a different number of elements from `self`.
  def inherit_mask_replace(*others); end

  # @overload count_masked
  #   Returns the total number of masked elements in `self`.
  #   @return [Integer]
  # @overload count_masked(axis:, keep_axis: false, min_count: nil, fill_value: nil)
  #   Returns the per-slice count of masked elements along the given
  #   axis or axes. The result is an int64 CArray with `axis` removed
  #   from `shape` (kept as length 1 with `keep_axis: true`). Naming
  #   every axis without `keep_axis:` returns an Integer, as the form
  #   without `axis:` does. The answer is the same whether or not
  #   `self` has a mask.
  #   @param axis [Integer, Array<Integer>] axis or axes to reduce.
  #   @param keep_axis [Boolean] keep the reduced axes as length 1.
  #   @param min_count [Integer, nil] cells with fewer than this many
  #     elements are UNDEF.  A count of the mask reads every element,
  #     masked or not, so this compares with the slice size.
  #   @param fill_value [Object, nil] value written into UNDEF cells.
  #   @return [CArray, Integer]
  #   @raise [ArgumentError] if an axis is out of range, repeated, or
  #     the axis list is empty.
  def count_masked(*, **); end

  # @overload count_not_masked
  #   Returns the total number of not-masked elements in `self`.
  #   @return [Integer]
  # @overload count_not_masked(axis:, keep_axis: false, min_count: nil, fill_value: nil)
  #   Returns the per-slice count of not-masked elements along the given
  #   axis or axes. The result is an int64 CArray with `axis` removed
  #   from `shape` (kept as length 1 with `keep_axis: true`). Naming
  #   every axis without `keep_axis:` returns an Integer, as the form
  #   without `axis:` does. The answer is the same whether or not
  #   `self` has a mask.
  #   @param axis [Integer, Array<Integer>] axis or axes to reduce.
  #   @param keep_axis [Boolean] keep the reduced axes as length 1.
  #   @param min_count [Integer, nil] cells with fewer than this many
  #     elements are UNDEF.  A count of the mask reads every element,
  #     masked or not, so this compares with the slice size.
  #   @param fill_value [Object, nil] value written into UNDEF cells.
  #   @return [CArray, Integer]
  #   @raise [ArgumentError] if an axis is out of range, repeated, or
  #     the axis list is empty.
  def count_not_masked(*, **); end

  # @!endgroup

  # @!group Masking

  # @overload mask_eq(v)
  #   Returns a copy of `self` with every element equal to `v` masked.
  #   In-place equivalent: `ca[:eq, v] = UNDEF`.
  #
  #   Replaces the removed `maskout(v)` from 2.x.
  #   `v` is compared as {#eq} compares it, by value: `1.5` masks nothing
  #   in an integer array, and `-1` does not mask `255` in a `uint8` one.
  #   @param v [Object] value to mask.
  #   @return [CArray]
  def mask_eq(v); end

  # @overload mask_invalid
  #   Returns a copy of `self` with every NaN or Inf element masked.
  #   For integer or boolean arrays this is a plain copy (no element
  #   is invalid by `is_finite.not` semantics).
  #   In-place equivalent: `ca[:is_invalid] = UNDEF`.
  #   @return [CArray]
  def mask_invalid; end

  # @overload mask_where(key, *args)
  #   Returns a copy of `self` with elements matching the given indexer
  #   predicate masked. Mirrors the indexer key set:
  #
  #   ```ruby
  #   ca.mask_where(:lt, v)      # same as: copy then ca[:lt, v] = UNDEF
  #   ca.mask_where(:is_invalid) # same as: copy then ca[:is_invalid] = UNDEF
  #   ca.mask_where(bool_array)  # same as: copy then ca[bool_array] = UNDEF
  #   ```
  #
  #   At least one argument is required. For in-place mutation use the
  #   indexer idiom directly: `ca[key, *args] = UNDEF`.
  #   @param key [Symbol, CArray] indexer key or boolean condition array.
  #   @param args [Array] additional arguments required by the predicate.
  #   @return [CArray]
  def mask_where(*args); end

  # @!endgroup

  class << self
    # @!group Masking

    # @overload guard_undef(*values, fill_value: UNDEF)
    #   Returns `fill_value` immediately if any element of `values` is
    #   `UNDEF`; otherwise yields all `values` to the block and returns
    #   the block's result.
    #
    #   ```ruby
    #   CArray.guard_undef(a, b) { |x, y| x / y }    # UNDEF if a or b masked
    #   CArray.guard_undef(v, fill_value: 0.0) { |x| Math.sqrt(x) }
    #   ```
    #
    #   @param values [Array<Object>] scalar values to test.
    #   @param fill_value [Object] value returned on short-circuit.
    #     Defaults to `UNDEF`.
    #   @yieldparam values [Array<Object>] the non-UNDEF values.
    #   @yieldreturn [Object] computation result.
    #   @return [Object]
    def guard_undef(*values, fill_value: UNDEF); end

    # @!endgroup
  end
end
