# DOCUMENTATION ONLY — DO NOT REQUIRE.
# Stubs for CAWindow and CArray#window defined in ext/ca_obj_window.c.
# See yard-stubs/README.md and yard-stubs/STYLE.md.

# Sliding rectangular view of the parent whose cells may fall outside it.
# In-range cells alias the parent, out-of-range cells take the fill value
# (or are masked).  {CAShift} is the same view expressed as a translation.
class CAWindow < CAView
  # @overload bounds
  #   Returns the boundary rule as a Symbol: `:fill`, `:mask`, `:nearest`,
  #   `:strict` or `:ruby`.  A window made with `fill_value: UNDEF`
  #   answers `:mask`.  A {CAShift} with `roll:` on some axes has a rule
  #   per axis; this answers the rule of axis 0.
  #   @return [Symbol]
  def bounds; end

  # @overload fill_value
  #   Returns the value given to out-of-range cells.  It is fixed when the
  #   window is made; to change it, make the window again.
  #   @return [Object]
  def fill_value; end
end

# Mask companion of {CAWindow}.
# @private
class CAWindowMask < CAWindow
end

class CArray
  # @!group Views

  # Returns a {CAWindow} view of `self` covering `ranges` — one range per
  # axis, which may extend past either end of the parent.  Cells inside the
  # parent alias it, so writes through the view reach the parent; cells
  # outside take `fill_value` (default `0`), and `fill_value: UNDEF` masks
  # them instead.  A write that lands outside the parent has no cell to land
  # in and is discarded; under `fill_value: UNDEF` such a cell stays masked
  # through `unmask` too.
  #
  # A range wider than its axis is how an array is **padded**: `a.window(-1..
  # a.dim0, -1..a.dim1)` puts a one-cell border all round, which is NumPy's
  # `pad` with no allocation (`fill_value:` is its `constant`, `bounds:
  # :nearest` its `edge`).  {#windows} is the different, plural thing: one
  # such window anchored on every cell, folded.
  #
  # Only unit-step ranges are accepted, and each range must run forward, so
  # the `0..-1` end-relative notation cannot be used here.
  #
  # @overload window(*ranges, fill_value: 0, bounds: "fill")
  #   @param ranges [Array<Range, Integer>] one range per axis; the count
  #     must equal `self.ndim`.
  #   @param fill_value [Object] value given to out-of-range cells, written
  #     as a store writes it (a Time for a time array; a CAString's default
  #     is `""`); `UNDEF` masks them instead.
  #   @param bounds [String, Symbol] what an out-of-range index means; a
  #     Symbol says the same as the String, matching {#windows}: `"fill"`
  #     (default) uses `fill_value`, `"nearest"` clamps to the edge cell,
  #     `"ruby"` reads negative indices from the far end, `"strict"` raises.
  #     To mask the cells outside, pass `fill_value: UNDEF`.
  #   @return [CAWindow]
  #   @raise [ArgumentError] when the number of ranges does not equal `ndim`,
  #     when a range has a step other than 1 or runs backwards, or when a
  #     block is passed.
  #   @raise [ArgumentError] when `fill_value:` is given with a `bounds`
  #     other than `"fill"`, or when `bounds` is not a recognised value.
  #   @raise [IndexError] when `bounds` is `"strict"` and a range reaches
  #     outside `self`, or `"ruby"` and a range reaches past the end or
  #     before the first cell counted from the end, or `"nearest"` and a
  #     range takes cells of an axis of length 0.
  def window(*ranges, fill_value: 0, bounds: "fill"); end

  # @!endgroup
end
