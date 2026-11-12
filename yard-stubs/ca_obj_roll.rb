# DOCUMENTATION ONLY — DO NOT REQUIRE.
# Stubs for CARoll and CArray#roll defined in ext/ca_obj_roll.c.
# See yard-stubs/README.md and yard-stubs/STYLE.md.

# Cyclic-shift view of the parent.  Same shape as the parent; each
# axis `k` is rotated by `shift[k]` cells (modulo `parent.shape[k]`).
# All parent cells alias through the view exactly once, so writes
# through the view reach the parent.
#
# `CARoll` is a `typedef` of {CATile}: the class hierarchy places it
# under {CATile}, and the operation table is a copy of `ca_tile_func`
# with the shift-specific slots overridden.
class CARoll < CATile
end

# Mask companion of {CARoll}.
# @private
class CARoll::Mask < CARoll
end

class CArray
  # @!group Views

  # Returns a {CARoll} view of `self` cyclically shifted by
  # `shifts[k]` along each axis `k`.  Positive shifts move cell `i`
  # of the parent to position `i + shift`; negative shifts move it
  # the other way.  Each `shift[k]` is normalised into
  # `[0, self.shape[k])` before use, so any integer is accepted.
  #
  # Give one shift for every axis, as {#shift} takes; write `0` for an axis
  # that does not move (`a.roll(1, 0)` rolls a 2-D array along axis 0).
  #
  # The in-place idiom is `ca[] = ca.roll(...)`; there is no `roll!`.
  # For a non-cyclic translation with a fill value use {#shift}.
  #
  # @overload roll(*shifts)
  #   @param shifts [Array<Integer>] one shift per axis; the count must
  #     equal `self.ndim`.
  #   @return [CARoll]
  #   @raise [ArgumentError] when the number of shifts does not equal
  #     `ndim`.
  def roll(*shifts); end

  # @!endgroup
end
