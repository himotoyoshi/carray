class CArray

  # @overload coordinate(axis: 0)
  #   Returns a writable int64 CArray holding the coordinate ramp
  #   `[0, 1, ..., shape[axis] - 1]` along `axis`, in an open
  #   broadcast shape: size `shape[axis]` on that axis and 1 on
  #   every other axis (e.g. for `(d0, d1, d2)`, `coordinate(axis: 1)`
  #   returns `(1, d1, 1)`).
  #
  #   The result broadcasts against `self` in element-wise ops
  #   without materialising the full shape. For the dense
  #   full-shape grid use
  #   `coordinate(axis: k).broadcast_to(*shape)` or `CArray.meshgrid`.
  #
  #   @param axis [Integer] axis to vary (negative counts from the
  #     end).
  #   @return [CArray] writable int64 CArray; size 1 on every axis
  #     except `axis`, which has size `shape[axis]`.
  def coordinate (axis: 0)
    k = normalize_axis(axis, "coordinate")
    oshape = Array.new(ndim, 1)
    oshape[k] = shape[k]
    CArray.int64(*oshape).seq!
  end

  # @overload coordinates
  #   Returns an Array of +ndim+ coordinate ramps, one per axis, each in
  #   the open broadcast shape of {#coordinate}.
  #   @return [Array<CArray>] one open coordinate ramp per axis.
  # @overload coordinates { |*ramps| ... }
  #   Yields the +ndim+ open coordinate ramps as splat arguments.
  #   @yield [*ramps] the per-axis open coordinate ramps.
  #   @return [Object] the block's return value.
  def coordinates
    list = (0...ndim).map { |k| coordinate(axis: k) }
    block_given? ? yield(*list) : list
  end

end
