# ----------------------------------------------------------------------------
#
#  carray/window_iterator.rb
#
#  CAWindowIterator — a rolling (sliding-window) reduction dispatcher, the
#  Window member of the 3.0 iterator family (sibling of CASlabIterator /
#  CACategoricalIterator).  Where a slab iterator folds each non-overlapping
#  slab, a window iterator folds an OVERLAPPING window centred on every anchor
#  cell, so the output is shaped like the source (a rolling result) rather
#  than an outer shape.
#
#      sw = a.windows(-1..1)          # width-3 window per anchor
#      sw.mean                        # rolling mean, shaped like a
#      sw.correlate(kernel)           # bounded cross-correlation
#      sw.convolve(kernel)            # bounded convolution (kernel flipped)
#
#  Engine: build a padded entity once (source copied into the interior, the
#  margins filled by the boundary policy), take its `sliding_windows` view
#  (a pure strided view over the padded buffer), and run a core reduction over
#  the trailing window axes.  One vectorized pass; the named reductions
#  delegate straight to the core reduction, so their data type / mask / empty
#  (ERI) / epsilon contracts are the core's, unchanged.  This replaces the 2.0
#  per-anchor C engine (ext/ca_iter_window.c, retired).
#
#  Boundary policy is chosen at construction with `bounds:`:
#
#      :skip      (default) UNDEF margin; a window near the edge folds only its
#                 in-bounds cells (masked pad cells are skipped by the core
#                 reduction).  Output is reference-shaped.
#      :nearest   edge-replicated margin (the nearest source cell extends
#                 outward).  Output is reference-shaped, margin cells are real.
#      :truncate  no pad; only fully in-bounds anchors are produced, so the
#                 output shrinks to `N_i - w_i + 1` per axis.  Zero-copy (the
#                 source's own sliding_windows view), the valid-convolution
#                 mode.
#
#  How the boundary spectrum lands on the core reduction: with :skip the
#  margin is UNDEF, so `min_count:` (require this many present cells) and
#  `fill_value:` (replace an UNDEF result) — both passed straight through to
#  the core reduction — express the full spectrum from "fold whatever is
#  present" to "full windows only, edges filled".  There is no window-specific
#  strictness option.
#
#  The class name is kept from 2.0 (the concept — a window — is stable);
#  this is the Ruby family member that supersedes the C engine.  Loaded
#  lazily via autoload from
#  lib/carray/autoload_carray.rb the first time `a.windows(...)` is used.
#
# ----------------------------------------------------------------------------

require "carray"

# Rolling (sliding-window) reduction dispatcher — the Window member of the
# iterator family (sibling of `CASlabIterator` / {CABlockIterator} /
# `CACategoricalIterator`).  It folds an overlapping window centred on every
# anchor cell, so the result is shaped like the source rather than reduced.
#
# Obtained from `CArray#windows`, not constructed directly.
#
# @example
#   sw = a.windows(-1..1)     # width-3 window per anchor
#   sw.mean                   # rolling mean, shaped like a
#   sw.correlate(kernel)      # bounded cross-correlation
class CAWindowIterator < CAIterator

  # @overload initialize(source, ranges, bounds: :skip, fill_value: nil)
  #   Builds a window iterator over `source` with a per-axis offset range.
  #   Each `ranges[i]` is a `lo..hi` giving the window's offset span around
  #   an anchor (`a.windows(-1..1)` is a centred width-3 window; `0..2` is
  #   forward-looking).  `bounds:` selects the margin policy (`:skip` /
  #   `:nearest` / `:fill` / `:truncate`).  `fill_value:` is the value of the
  #   `:fill` margin; given without `bounds:`, it makes the margin `:fill`.
  #   `:fill` without `fill_value:` raises, and so does `fill_value:` with
  #   `:skip`, `:nearest` or `:truncate`, which take no fill value.
  #   Over a categorical or a const string, which hold no new value, it has
  #   to be a value some cell already holds.
  #
  #   A CAWindow view is rolled over like any other array.
  #
  #   @param source [CArray] the array to roll over.
  #   @param ranges [Array<Range>] per-axis offset ranges.
  #   @param bounds [Symbol] `:skip` / `:nearest` / `:fill` / `:truncate`.
  #   @param fill_value [Object, nil] the `:fill` margin value.
  #   @raise [ArgumentError] when `fill_value:` is given with a `bounds:`
  #     other than `:fill`.
  #   @raise [ArgumentError] when a categorical or const string source holds
  #     no cell with `fill_value` (raised when the windows are first read).
  # The boundary policies a window takes.
  BOUNDS = [:skip, :nearest, :fill, :truncate].freeze

  def initialize(source, *ranges, bounds: nil, fill_value: nil)
    @source     = source
    @ranges     = ranges.flatten(0)
    # fill_value: without bounds: is bounds: :fill; with any other bounds:
    # it would have nothing to fill, and is refused as window refuses it.
    @bounds     = bounds || (fill_value.nil? ? :skip : :fill)
    @fill_value = fill_value

    unless BOUNDS.include?(@bounds)
      raise ArgumentError,
            "windows: unknown bounds: #{@bounds.inspect} " \
            "(use :skip, :nearest, :fill or :truncate)"
    end
    if @bounds == :fill && @fill_value.nil?
      raise ArgumentError, "windows: bounds: :fill needs fill_value: (the value the cells outside take)"
    end
    if @bounds != :fill && ! @fill_value.nil?
      raise ArgumentError, "windows: fill_value: is for bounds: :fill, not #{@bounds.inspect}"
    end

    unless @ranges.size == @source.ndim
      raise ArgumentError,
            "windows: expected #{@source.ndim} ranges (one per axis), " \
            "got #{@ranges.size}"
    end
    # Each window is read through a view with one axis per anchor and one
    # per cell in the window, twice the source's rank.
    if 2 * @source.ndim > CArray::RANK_MAX
      raise ArgumentError,
            "windows: a rank #{@source.ndim} array would need #{2 * @source.ndim} " \
            "axes for its windows, beyond the limit of #{CArray::RANK_MAX}; " \
            "windows works up to rank #{CArray::RANK_MAX / 2}"
    end
    @ranges = @ranges.each_with_index.map { |r, k| window_offsets(r, k) }

    @sndim  = @source.ndim
    @widths = @ranges.map { |r| r.end - r.begin + 1 }
    @lefts  = @ranges.map { |r| [0, -r.begin].max }   # left margin per axis
    @rights = @ranges.map { |r| [0,  r.end ].max }    # right margin per axis

    # Trailing window axes of the sliding_windows view: [ndim .. 2*ndim-1].
    @window_axes = (@sndim...(2 * @sndim)).to_a

    # Output iteration space (reference-shaped, except :truncate, which keeps
    # only the anchors whose window lies wholly inside the source), and where
    # each axis's first window starts in the buffer the windows are read from.
    # A window that does not cover its own anchor -- `windows(1..2)`, the two
    # cells after this one -- starts further along than the margin allows for,
    # which is what @origins carries.
    rshape = @source.shape
    if @bounds == :truncate
      first  = @ranges.map { |r| [0, -r.begin].max }
      last   = @sndim.times.map { |i| [rshape[i] - 1, rshape[i] - 1 - @ranges[i].end].min }
      @shape = @sndim.times.map { |i| [last[i] - first[i] + 1, 0].max }
      @origins = @ranges.map { |r| [r.begin, 0].max }
    else
      @shape = rshape.dup
      @origins = @sndim.times.map { |i| @lefts[i] + @ranges[i].begin }
    end
    @ndim = @shape.size
    self
  end

  # @overload bounds
  #   Returns the boundary policy symbol.
  #   @return [Symbol]
  attr_reader :bounds

  # ---- padded entity + sliding_windows view -----------------------------
  #
  # The engine: pad the source (:skip -> UNDEF, :nearest -> edge, :fill
  # -> value; :truncate does not pad), then take a sliding_windows view.  Both
  # are kept for one call, so the helpers a reduction runs share one pad and
  # one view, and the next call pads the source as it is then.

  # @overload sliding_view
  #   Returns every window as one array: the anchor axes first ({#shape}),
  #   then one axis per window axis, so `sliding_view[i, nil]` is the window
  #   at anchor `i` of a 1-D source.  The reductions of this iterator are the
  #   core's reductions of this array over the window axes
  #   (`it.mean == it.sliding_view.mean(axis: [1])` for a 1-D source), so a
  #   computation the iterator does not offer can be written on it directly.
  #
  #   A cell outside the source reads as `bounds:` says: UNDEF for `:skip`,
  #   the nearest edge for `:nearest`, `fill_value` for `:fill`.  With
  #   `:truncate` it is a view of the source itself; otherwise it is a view of
  #   a padded copy made from the source as it is at this call, so a write to
  #   it does not reach the source.
  #   @return [CArray]
  def sliding_view
    @sliding_view ||= @shape.include?(0) ? no_windows : anchored_buffer.sliding_windows(*@widths)
  end

  private

  # An axis's offsets as an inclusive Integer range, as Ruby reads the range
  # given (`-1...1` is the offsets -1 and 0).
  def window_offsets(r, k)
    unless r.is_a?(Range) && r.begin.is_a?(Integer) && r.end.is_a?(Integer)
      raise TypeError,
            "windows: axis #{k} takes a Range of Integer offsets, got #{r.inspect}"
    end
    last = r.exclude_end? ? r.end - 1 : r.end
    if last < r.begin
      raise ArgumentError, "windows: axis #{k} offsets #{r.inspect} are empty"
    end
    r.begin..last
  end

  # With no anchors (an empty source, or a :truncate window wider than the
  # source) there is nothing to slide over, and sliding_windows refuses a
  # window wider than its buffer.  The view is then an empty one of the same
  # shape: the source's unit tiles cut to the output and stretched along the
  # window axes, so every reduction answers with an empty array of its type.
  def no_windows
    unit = @source.block_view(*[1] * @sndim)
    cut  = @shape.each_with_index.map { |n, k| n == unit.shape[k] ? nil : 0...n }
    unit = unit[*cut, *[nil] * @sndim] unless cut.all?(&:nil?)
    view = unit.broadcast_to(*(@shape + @widths))
    @source.face? ? view.send(:face_lift, @source) : view
  end

  # The stretch of the padded buffer the windows are taken from: it begins at
  # the first window and holds one window per anchor.  For a window that covers
  # its own anchor and a boundary policy that pads, that is the whole buffer.
  def anchored_buffer
    buffer = padded_entity
    wanted = @ndim.times.map { |k| @origins[k]...(@origins[k] + @shape[k] + @widths[k] - 1) }
    return buffer if wanted.each_with_index.all? { |range, k|
      range.begin.zero? && range.end == buffer.shape[k]
    }
    buffer[*wanted]
  end

  # Build the padded entity (or, for :truncate, the source itself).  Memoised.
  def padded_entity
    @padded_entity ||=
      if @bounds == :truncate
        @source
      else
        pad_source(@source, @lefts, @rights, pad_mode, @fill_value)
      end
  end

  def pad_mode
    case @bounds
    when :skip     then :masked
    when :nearest  then :edge
    when :fill then :fill
    end
  end

  # Private pad helper: build a padded entity from `src` with per-axis
  # (left, right) margins and one of three fill modes.  Not a public
  # CArray#pad -- window construction and convolution use it internally, the
  # escape hatches yield from the padded entity, so users never call it.  A
  # standalone public CArray#pad is a possible future promotion.
  #
  #   :fill  margin cells set to `value` (0 when value is nil).
  #   :edge      margin cells replicate the nearest source edge cell.
  #   :masked    margin cells are UNDEF (masked); reductions skip them.
  #
  # One allocation, the source copied into the interior region, then the
  # margins filled per mode.
  def pad_source(src, lefts, rights, mode, value)
    return pad_face(src, lefts, rights, mode, value) if src.face?
    nd    = src.ndim
    shape = src.shape
    pshape = nd.times.map { |i| shape[i] + lefts[i] + rights[i] }
    pad    = CArray.new(src.data_type, pshape, bytes: src.bytes)

    # Fill the whole buffer first, then overwrite the interior with the source.
    case mode
    when :fill
      pad[] = (value.nil? ? 0 : value)
    when :masked
      pad[] = UNDEF
    when :edge
      # Nothing to fill: every margin cell is written from the source below
      # (a provisional 0 cannot be stored in a fixlen buffer).
    end

    interior = nd.times.map { |i| lefts[i]...(lefts[i] + shape[i]) }
    pad[*interior] = src

    replicate_edges(pad, lefts, rights, shape) if mode == :edge

    pad
  end

  # A Face is padded on its storage and put back on at the end, so the margins
  # hold storage -- UNDEF, a copy of an edge cell, or a `:fill` value the
  # Face has turned into storage -- and the reductions over the windows are
  # the Face's own.  A buffer of the Face's surface type could not take the
  # margin values at all.
  def pad_face(src, lefts, rights, mode, value)
    storage = src.__send__(:face_storage)
    if mode == :fill && !value.nil?
      padded = pad_source(storage, lefts, rights, :fill, margin_storage(src, storage, value))
    else
      padded = pad_source(storage, lefts, rights, mode, value)
    end
    padded.send(:face_lift, src)
  end

  # The storage of a `:fill` margin value.  A Face that holds new values
  # turns the value into storage; one that holds none (a const string's
  # records index a shared pool, a categorical's codes index its labels) can
  # only repeat the storage of a cell that already holds the value.
  def margin_storage(src, storage, value)
    if src.__send__(:holds_new_values?)
      cell = src.__send__(:blank_like, [1])
      cell[0] = value
      return cell.parent[0]
    end
    hit = src.eq(value).where
    if hit.elements == 0
      raise ArgumentError,
            "windows: fill_value #{value.inspect} is not a value of this " \
            "#{src.class}, which can only repeat a value it already holds"
    end
    storage.flatten[hit[0]]
  end

  # Edge-replicate the margins of a padded buffer whose interior already holds
  # the source.  Per axis, the left margin rows copy the first interior row and
  # the right margin rows copy the last; done axis by axis over the whole
  # buffer (including corners, which pick up the replicated neighbours from an
  # earlier axis, matching the standard edge-pad of corners).
  def replicate_edges(pad, lefts, rights, shape)
    pad.ndim.times do |ax|
      lo = lefts[ax]
      hi = lefts[ax] + shape[ax] - 1        # last interior index on this axis
      if lefts[ax] > 0
        src_sel = axis_selector(pad.ndim, ax, lo)          # first interior row
        lefts[ax].times do |m|
          pad[*axis_selector(pad.ndim, ax, m)] = pad[*src_sel]
        end
      end
      if rights[ax] > 0
        src_sel = axis_selector(pad.ndim, ax, hi)          # last interior row
        (hi + 1...pad.shape[ax]).each do |m|
          pad[*axis_selector(pad.ndim, ax, m)] = pad[*src_sel]
        end
      end
    end
  end

  # How many of one axis's window offsets fall inside the source, per anchor.
  # A window away from the edges holds all of them, so the vector is the window
  # width everywhere but the two ends, and only the ends -- at most one window
  # width of cells each -- are counted out.
  def axis_cell_counts(k)
    length = @shape[k]
    first  = @ranges[k].begin
    last   = @ranges[k].end
    counts = CArray.int64(length)
    counts[] = @widths[k]
    truncated_at_the_start = [[-first, 0].max, length].min
    truncated_at_the_end   = [[length - last, 0].max, 0].max
    indices = (0...truncated_at_the_start).to_a | (truncated_at_the_end...length).to_a
    indices.each do |i|
      low  = [first, -i].max
      high = [last, length - 1 - i].min
      counts[i] = [high - low + 1, 0].max
    end
    counts
  end

  # An index list of length `nd` that is `nil` (full range) on every axis
  # except `ax`, which is pinned to `k`.
  def axis_selector(nd, ax, k)
    sel = Array.new(nd)
    sel[ax] = k
    sel
  end

  public

  # ---- named reductions (core delegation, drift zero) -------------------
  #
  # A per-window fold to one value over the trailing window axes is exactly a
  # core per-axis reduction over those axes, so every reduction delegates to
  # `sliding_view.<op>(axis: window_axes, ...)`.  This inherits the core data type,
  # mask, empty / all-masked (identity vs UNDEF) and epsilon-close contracts
  # unchanged.  `min_count:` / `fill_value:` pass straight to the core (the
  # boundary strictness + result fill options).

  # @!method sum(min_count: nil, fill_value: nil)
  #   Rolling sum.
  #   @param min_count [Integer, nil] fewest cells that must be present
  #     for a result; a piece with fewer comes back masked.
  #   @param fill_value [Object, nil] value to put in place of a masked
  #     result instead of leaving it masked.
  #   @return [CArray] reference-shaped (or shrunk, for :truncate)
  # @!method accumulate(min_count: nil, fill_value: nil)
  #   Rolling sum kept in the source's own data type, wrapping at its
  #   width, as the core `accumulate` does -- `sum` answers in the type
  #   the core promotes to (float64 for integers).
  #   @param min_count [Integer, nil] fewest cells that must be present
  #     for a result; a piece with fewer comes back masked.
  #   @param fill_value [Object, nil] value to put in place of a masked
  #     result instead of leaving it masked.
  #   @return [CArray] reference-shaped (or shrunk, for :truncate)
  # @!method prod(min_count: nil, fill_value: nil)
  #   Rolling product.
  #   @param min_count [Integer, nil] fewest cells that must be present
  #     for a result; a piece with fewer comes back masked.
  #   @param fill_value [Object, nil] value to put in place of a masked
  #     result instead of leaving it masked.
  #   @return [CArray] reference-shaped (or shrunk, for :truncate)
  # @!method mean(min_count: nil, fill_value: nil)
  #   Rolling arithmetic mean.
  #   @param min_count [Integer, nil] fewest cells that must be present
  #     for a result; a piece with fewer comes back masked.
  #   @param fill_value [Object, nil] value to put in place of a masked
  #     result instead of leaving it masked.
  #   @return [CArray] reference-shaped (or shrunk, for :truncate)
  # @!method min(min_count: nil, fill_value: nil)
  #   Rolling minimum.
  #   @param min_count [Integer, nil] fewest cells that must be present
  #     for a result; a piece with fewer comes back masked.
  #   @param fill_value [Object, nil] value to put in place of a masked
  #     result instead of leaving it masked.
  #   @return [CArray] reference-shaped (or shrunk, for :truncate)
  # @!method max(min_count: nil, fill_value: nil)
  #   Rolling maximum.
  #   @param min_count [Integer, nil] fewest cells that must be present
  #     for a result; a piece with fewer comes back masked.
  #   @param fill_value [Object, nil] value to put in place of a masked
  #     result instead of leaving it masked.
  #   @return [CArray] reference-shaped (or shrunk, for :truncate)
  # @!method variance(min_count: nil, fill_value: nil)
  #   Rolling sample variance (divisor `n - 1`).
  #   @param min_count [Integer, nil] fewest cells that must be present
  #     for a result; a piece with fewer comes back masked.
  #   @param fill_value [Object, nil] value to put in place of a masked
  #     result instead of leaving it masked.
  #   @return [CArray] reference-shaped (or shrunk, for :truncate)
  # @!method stddev(min_count: nil, fill_value: nil)
  #   Rolling sample standard deviation (divisor `n - 1`).
  #   @param min_count [Integer, nil] fewest cells that must be present
  #     for a result; a piece with fewer comes back masked.
  #   @param fill_value [Object, nil] value to put in place of a masked
  #     result instead of leaving it masked.
  #   @return [CArray] reference-shaped (or shrunk, for :truncate)
  # @!method all
  #   Whether every cell of each rolling is true.
  #   Takes no `min_count:` or `fill_value:`, as the core `all` does not.
  #   @return [CArray] reference-shaped (or shrunk, for :truncate)
  # @!method any
  #   Whether any cell of each rolling is true.
  #   Takes no `min_count:` or `fill_value:`, as the core `any` does not.
  #   @return [CArray] reference-shaped (or shrunk, for :truncate)
  # @!method variancep(min_count: nil, fill_value: nil)
  #   Rolling population variance (divisor `n`).
  #   @param min_count [Integer, nil] fewest cells that must be present
  #     for a result; a piece with fewer comes back masked.
  #   @param fill_value [Object, nil] value to put in place of a masked
  #     result instead of leaving it masked.
  #   @return [CArray] reference-shaped (or shrunk, for :truncate)
  # @!method stddevp(min_count: nil, fill_value: nil)
  #   Rolling population standard deviation (divisor `n`).
  #   @param min_count [Integer, nil] fewest cells that must be present
  #     for a result; a piece with fewer comes back masked.
  #   @param fill_value [Object, nil] value to put in place of a masked
  #     result instead of leaving it masked.
  #   @return [CArray] reference-shaped (or shrunk, for :truncate)
  # @!method minmax(min_count: nil, fill_value: nil)
  #   Rolling minimum and maximum, found in one pass.
  #   @param min_count [Integer, nil] fewest cells that must be present
  #     for a result; a piece with fewer comes back masked.
  #   @param fill_value [Object, nil] value to put in place of a masked
  #     result instead of leaving it masked.
  #   @return [Array<CArray>] the pair `[min, max]`, reference-shaped (or shrunk, for :truncate)
  # @!method min_index(min_count: nil, fill_value: nil)
  #   Rolling position of the minimum, local to the window axes.
  #   @param min_count [Integer, nil] fewest cells that must be present
  #     for a result; a piece with fewer comes back masked.
  #   @param fill_value [Object, nil] value to put in place of a masked
  #     result instead of leaving it masked.
  #   @return [CArray] reference-shaped (or shrunk, for :truncate)
  # @!method max_index(min_count: nil, fill_value: nil)
  #   Rolling position of the maximum, local to the window axes.
  #   @param min_count [Integer, nil] fewest cells that must be present
  #     for a result; a piece with fewer comes back masked.
  #   @param fill_value [Object, nil] value to put in place of a masked
  #     result instead of leaving it masked.
  #   @return [CArray] reference-shaped (or shrunk, for :truncate)
  [:sum, :accumulate, :prod, :mean, :min, :max, :variance, :stddev,
   :variancep, :stddevp, :minmax, :min_index, :max_index].each do |op|
    class_eval <<~RUBY, __FILE__, __LINE__ + 1
      def #{op}(min_count: nil, fill_value: nil)
        folded = @shape.include?(0) ? nil : fold_by_offset(:#{op}, min_count, fill_value)
        return folded unless folded.nil?
        kw = {}
        kw[:min_count]  = min_count  unless min_count.nil?
        kw[:fill_value] = fill_value unless fill_value.nil?
        sliding_view.#{op}(axis: @window_axes, **kw)
      end
    RUBY
  end

  # all / any take no min_count: or fill_value:, as the core ones do not.
  [:all, :any].each do |op|
    class_eval <<~RUBY, __FILE__, __LINE__ + 1
      def #{op}(**kw)
        if kw.empty?
          folded = @shape.include?(0) ? nil : fold_by_offset(:#{op}, nil)
          return folded unless folded.nil?
        end
        sliding_view.#{op}(axis: @window_axes, **CAIterator.send(:reduce_keywords, :#{op}, kw))
      end
    RUBY
  end

  # @!method first
  #   Rolling first present value, in row-major order within the window;
  #   UNDEF for a window with none (the UNDEF margin of `:skip` is not
  #   present, so a window over the edge starts at its first source cell).
  #   @return [CArray] reference-shaped (or shrunk, for :truncate)
  # @!method last
  #   Rolling last present value; UNDEF for a window with none.
  #   @return [CArray] reference-shaped (or shrunk, for :truncate)
  # @!method nunique
  #   Rolling number of distinct present values (int64); 0 for a window with
  #   none.
  #   @return [CArray] reference-shaped (or shrunk, for :truncate)
  #
  # These take no `min_count:` or `fill_value:`, as the core ones do not.
  [:first, :last, :nunique].each do |op|
    class_eval <<~RUBY, __FILE__, __LINE__ + 1
      def #{op}(**kw)
        sliding_view.#{op}(axis: @window_axes, **CAIterator.send(:reduce_keywords, :#{op}, kw))
      end
    RUBY
  end

  # @overload min_addr
  #   Rolling flat SOURCE address of the window minimum — which source cell holds
  #   it, so `source.reshape(source.elements)[sw.min_addr]` are the window minima.
  #   Unlike `min_index` (the position within the window) this indexes back into
  #   the original array. The winner's source cell is the anchor plus its window
  #   offset; with `bounds: :nearest` a winning margin cell resolves to the edge
  #   source cell it replicates, and with `bounds: :fill` (or `fill_value:`)
  #   a winning margin cell has no source address and is a masked result.
  #   @return [CArray] reference-shaped (or shrunk, for :truncate)
  def min_addr(**kw); window_winner_addr(:min_index, kw); end

  # @overload max_addr
  #   Rolling flat source address of the window maximum. See {#min_addr}.
  #   @return [CArray] reference-shaped (or shrunk, for :truncate)
  def max_addr(**kw); window_winner_addr(:max_index, kw); end

  private

  # ---- folding by offset instead of by anchor ---------------------------
  #
  # Delegating to `sliding_view.<op>(axis: window_axes)` folds the window axes,
  # which are the innermost ones, so the core pays its per-fiber setup once per
  # output cell -- about 10 ns, whatever the window holds.  For a 3x3 window
  # that setup is nine tenths of the time.
  #
  # The same fold can be run the other way round: walk the window offsets, and
  # for each one add the whole shifted plane into an accumulator.  Then the
  # setup is paid once per offset rather than once per output cell, and every
  # pass is a straight walk over contiguous memory.  It costs one pass per
  # offset, so it only pays while the window is small; the crossover moves with
  # rank and data type, but stays above width 5 on every axis in every
  # combination measured.
  #
  # What is decided here is the order of the fold and which pad it reads; the
  # arithmetic is the core's elementwise kernel, and the result data type is
  # the core's answer for the same reduction (asked below, so it cannot drift).

  # The in-place elementwise kernel that accumulates one offset, per operation.
  # An operation absent here has no identity to accumulate from and always
  # takes the delegating path.
  OFFSET_FOLD = { :sum  => :add!,  :accumulate => :add!,
                  :prod => :mul!,
                  :min  => :pmin!, :max  => :pmax!,
                  :all  => :and!,  :any  => :or! }.freeze

  # A boolean accumulates as the core's does, by parity, so its kernel is xor.
  def offset_fold_kernel(op)
    return :xor! if op == :accumulate && @source.data_type == CA_BOOLEAN
    OFFSET_FOLD.fetch(op)
  end

  # Widest window this path takes on any one axis.
  OFFSET_FOLD_MAX_WIDTH = 5

  # Runs the fold by offset, or returns nil when this window is not one it can
  # answer for -- in which case the caller delegates as before.
  def fold_by_offset(op, min_count, fill_value = nil)
    return nil unless CArray.__fast_paths_enabled__(:window_fold_by_offset)
    need = CArray.__present_cells_needed_per_result_cell__(op, min_count, 0)
    return nil unless op == :mean || OFFSET_FOLD.key?(op)
    # The elementwise kernels act on a Face's storage; its reductions are its own.
    return nil if @source.face?
    # Fixed-length cells have no elementwise kernels and no neutral value.
    return nil if @source.data_type == CA_FIXLEN
    # An undefined constant margin is a masked one, which a fold must skip.
    return nil if @fill_value.equal?(UNDEF)
    return nil if @widths.any? { |width| width > OFFSET_FOLD_MAX_WIDTH }
    # pmin / pmax let NaN lose, so a window holding only NaN would fold to the
    # neutral value; the core answers NaN there.
    return nil if (op == :min || op == :max) && source_has_nan?
    return nil if neutral_value(op).nil?
    return nil if offset_fold_can_leave_the_range?(op)

    folded = op == :mean ? fold_mean : accumulate_offsets(op)
    folded = mask_empty_windows(folded) if EMPTY_WINDOW_IS_UNDEFINED.include?(op)
    folded = apply_min_count(folded, need)
    # A `fill_value:` on the call replaces a result that came out undefined.
    CArray.__fill_undefined_result_cells__(folded, fill_value, op)
  end

  # The core answers an integer sum or product in int64 / uint64, and in
  # float64 where the total is out of that range; this path accumulates in
  # the answer's type and would wrap instead.  A window of at most
  # OFFSET_FOLD_MAX_WIDTH cells per axis can not take a sum of cells of 4
  # bytes or fewer out of int64, but a sum of 8-byte cells, or a product, can.
  def offset_fold_can_leave_the_range?(op)
    return false unless @source.integer?
    case op
    when :prod                  then true
    when :sum, :mean            then @source.bytes >= 8
    else                             false
    end
  end

  # The mean is the sum over the same offsets, divided by the number of cells
  # each window folded.  A window that folded nothing divides by one here and
  # is masked out by {#mask_empty_windows} after.
  def fold_mean
    counts = window_cell_counts
    divisor = counts
    if counts.is_a?(CArray) && counts.min.zero?
      divisor = counts.copy
      divisor[counts.eq(0)] = 1
    end
    # coerce: the mean's fixed compute type
    sums = accumulate_offsets(:sum).to_type(offset_fold_data_type(:mean))
    # An object mean divides with quo, as the core's does (exact for Integer).
    sums.data_type == CA_OBJECT ? sums.send(:quo_i, divisor) : sums / divisor
  end

  # Walks the window offsets, accumulating each shifted plane into the result.
  def accumulate_offsets(op, base = nil, kernel = nil, data_type = nil)
    base      ||= offset_fold_base(op)
    kernel    ||= offset_fold_kernel(op)
    data_type ||= offset_fold_data_type(op)
    accumulator = nil
    offset_grid.each do |offset|
      plane = base[*@ndim.times.map { |k|
        start = @origins[k] + offset[k]
        start...(start + @shape[k])
      }]
      if accumulator.nil?
        accumulator = CArray.new(data_type, @shape)
        accumulator[] = plane
      else
        accumulator.send(kernel, plane)
      end
    end
    accumulator
  end

  # These have no value to give for a window that folded nothing; the ones not
  # listed answer with their identity, which the accumulation already holds.
  EMPTY_WINDOW_IS_UNDEFINED = [:min, :max, :mean].freeze

  def mask_empty_windows(folded)
    return folded unless windows_can_be_empty?
    folded[window_cell_counts.eq(0)] = UNDEF
    folded
  end

  # Whether any window can come out holding nothing at all.  A masked source
  # can leave one empty anywhere.  Without one, it takes a window that reaches
  # past the array and does not cover its own anchor -- `windows(1..2)` at the
  # far edge -- and the count on an axis falls away towards its ends, so the
  # two ends are the only places to look.
  def windows_can_be_empty?
    return true if @source.has_mask?
    return false if window_cell_counts.is_a?(Integer)
    @ndim.times.any? do |k|
      along = axis_cell_counts(k)
      along[0].zero? || along[@shape[k] - 1].zero?
    end
  end

  def source_has_nan?
    return true if @bounds == :fill && @fill_value.is_a?(Float) && @fill_value.nan?
    return false unless @source.float? || @source.data_type == CA_OBJECT
    @source.is_nan.any
  end

  # A result only where the window held `need` cells (CArray.__present_cells_needed_per_result_cell__).
  def apply_min_count(folded, need)
    return folded if need == 0
    counts = window_cell_counts
    if counts.is_a?(Integer)
      folded[] = UNDEF if counts < need
    else
      folded[counts.lt(need)] = UNDEF
    end
    folded
  end

  # What stands in for a cell the fold must not see: a margin the boundary
  # policy does not fill, or a masked cell of the source.  For sum, prod, all
  # and any that is the operation's identity.  For min and max it is any value
  # that cannot win, and the extreme of the array and its constant margin is
  # one -- so no table of per-type limits is needed.  Nil means there is none
  # to be had (a source masked everywhere), and the caller delegates instead.
  def neutral_value(op)
    @neutral_value ||= {}
    return @neutral_value[op] if @neutral_value.key?(op)
    @neutral_value[op] =
      case op
      when :sum, :accumulate, :mean then 0
      when :prod       then 1
      when :all        then true
      when :any        then false
      when :min        then source_extreme(:max)
      when :max        then source_extreme(:min)
      end
  end

  def source_extreme(op)
    value = @source.send(op)
    return nil if value.equal?(UNDEF)
    return value unless @bounds == :fill
    margin = @fill_value || 0
    margin = margin ? 1 : 0 if @source.boolean?   # the core answers 0 or 1
    [value, margin].public_send(op)
  end

  # The buffer the offsets are read from: the source with its margins filled
  # per the boundary policy, with any masked cell replaced by the neutral value
  # -- an accumulation propagates a mask where the fold would skip it -- and in
  # the type the result is accumulated in.  Adding across two types runs a
  # different kernel from adding within one, and how much slower that is
  # depends on the pair, the working set and the compiler; converting once is
  # one behaviour everywhere.  It costs a buffer in the wider type, which for
  # a `sum` over bytes is the one case where it does not pay.
  def offset_fold_base(op)
    @offset_fold_base ||= {}
    @offset_fold_base[op] ||=
      begin
        padded =
          if @source.has_mask?
            pad_for(@source.strip_mask(neutral_value(op)), neutral_value(op))
          elsif @bounds == :skip
            pad_source(@source, @lefts, @rights, :fill, neutral_value(op))
          else
            padded_entity
          end
        wanted = offset_fold_data_type(op)
        padded.data_type == wanted ? padded : padded.to_type(wanted)
      end
  end

  # Pads `values` the way this window's boundary policy says, with `outside`
  # standing in for the margin where the policy does not fill one.
  def pad_for(values, outside)
    case @bounds
    when :truncate then values
    when :nearest  then pad_source(values, @lefts, @rights, :edge, nil)
    when :fill then pad_source(values, @lefts, @rights, :fill, @fill_value)
    else                pad_source(values, @lefts, @rights, :fill, outside)
    end
  end

  # How many cells each window holds.  With an unmasked source this follows
  # from the geometry: every boundary policy but `:skip` fills its margins with
  # real values, so the count is the whole window and one Integer says it;
  # `:skip` counts the in-bounds offsets, which is separable -- the count on
  # one axis depends on that axis alone.  A masked source has to be counted for
  # real, by accumulating over the same offsets; a cell of a constant margin
  # counts once, whatever its value.
  def window_cell_counts
    return @window_cell_counts unless @window_cell_counts.nil?
    @window_cell_counts =
      if @source.has_mask?
        present = @source.is_not_masked.int64
        present = if @bounds == :fill
                    pad_source(present, @lefts, @rights, :fill, 1)
                  else
                    pad_for(present, 0)
                  end
        accumulate_offsets(:sum, present, :add!, CA_INT64)
      elsif @bounds != :skip
        @widths.inject(:*)
      else
        counts = CArray.int64(*@shape)
        counts[] = 1
        @ndim.times do |k|
          shape = Array.new(@ndim, 1)
          shape[k] = @shape[k]
          counts.mul!(axis_cell_counts(k).reshape(*shape))
        end
        counts
      end
  end

  # The data type the delegating path would have produced, asked of the core
  # itself so the two paths cannot disagree.
  def offset_fold_data_type(op)
    @offset_fold_data_type ||= {}
    @offset_fold_data_type[op] ||=
      CAIterator.send(:core_probe, @source).public_send(op, axis: [1]).data_type
  end

  # Every offset within the window, as a list of per-axis positions into the
  # padded buffer.
  def offset_grid
    @offset_grid ||=
      @widths.map { |width| (0...width).to_a }
             .inject { |grid, axis| grid.product(axis).map { |pair| Array(pair).flatten } }
             .map { |offset| Array(offset) }
  end

  # Source address of the per-anchor winner. The window-local flat index
  # (min_index / max_index) decomposes into per-axis window coordinates; the
  # source coordinate on each axis is anchor + offset + window-coordinate (the
  # offset is the range's begin for a padded margin, 0 for :truncate). A margin
  # winner (coordinate out of bounds) resolves per the boundary policy:
  # :nearest clamps to the edge source cell, :fill / :skip mask the result.
  def window_winner_addr(idx_op, kw = {})
    kw = CAIterator.send(:reduce_keywords, idx_op, kw)
    mi = send(idx_op, **kw.slice(:min_count))           # window-local flat index
    n  = @source.shape
    wstride = Array.new(@sndim); acc = 1
    (@sndim - 1).downto(0) { |i| wstride[i] = acc; acc *= @widths[i] }
    sstride = Array.new(@sndim); acc = 1
    (@sndim - 1).downto(0) { |i| sstride[i] = acc; acc *= n[i] }
    lo = (@bounds == :truncate) ? @origins : @ranges.map(&:begin)
    addr = CArray.int64(*@shape); addr[] = 0
    oob  = CArray.boolean(*@shape); oob[] = 0
    (0...@sndim).each do |i|
      w_i    = (mi.int64 / wstride[i]) % @widths[i]       # window coordinate on axis i
      tshape = Array.new(@sndim, 1); tshape[i] = @shape[i]
      o_i    = CArray.int64(@shape[i]).seq!.reshape(*tshape)   # anchor ramp (broadcasts)
      coord  = o_i + lo[i] + w_i
      if @bounds == :nearest
        coord[coord < 0] = 0
        coord[coord >= n[i]] = n[i] - 1                   # replicate the nearest edge cell
      else
        oob = oob | (coord < 0) | (coord >= n[i])         # margin winner -> no source cell
      end
      addr = addr + coord * sstride[i]
    end
    addr[oob] = UNDEF unless @bounds == :nearest
    addr[mi.is_masked.eq(1)] = UNDEF if mi.has_mask?
    CArray.__fill_undefined_result_cells__(addr, kw[:fill_value])
  end

  public

  # @overload count(v = <none>)
  #   Rolling count over the window.  No argument counts present (non-masked)
  #   cells (the effective tap count, which drops near a :skip edge);
  #   `count(UNDEF)` counts masked cells; `count(v)` counts cells equal to `v`.
  #   @return [CArray]
  def count(*args, **kw)
    return count_not_masked(**kw) if args.empty?
    # The sliding_windows view is a CAStride, so its #count is not shadowed;
    # dispatch CArray#count explicitly anyway, matching the family regularity.
    count_cells(sliding_view, *args, axis: @window_axes,
                                             **CAIterator.send(:reduce_keywords, :count, kw))
  end

  # @overload count_not_masked
  #   Rolling count of present (non-masked) cells -- the denominator of a
  #   renormalizing convolution.
  #   @return [CArray]
  def count_not_masked(**kw)
    sliding_view.count_not_masked(axis: @window_axes,
                                  **CAIterator.send(:reduce_keywords, :count_not_masked, kw))
  end

  # @overload count_masked
  #   Rolling count of masked cells.
  #   @return [CArray]
  def count_masked(**kw)
    sliding_view.count_masked(axis: @window_axes,
                              **CAIterator.send(:reduce_keywords, :count_masked, kw))
  end

  # @overload elements
  #   Window cell count (structural, mask-independent): the constant window
  #   size `Π w_i`, shaped like the output.
  #   @return [CArray]
  def elements
    sz = @widths.inject(1) { |p, w| p * w }
    # count_not_masked gives the correct output shape (and is not shadowed);
    # overwrite with the constant window size.
    out = sliding_view.count_not_masked(axis: @window_axes)
    out[] = sz
    out
  end

  # ---- correlate / convolve ---------------------------------------------
  #
  # A windowed weighted sum: `out[i] = Σ_j window[i][j] · kernel[j]`.  The
  # engine computes cross-correlation (kernel not flipped); convolution flips
  # the kernel (one line).  Both are exposed under their literal names because
  # the flip convention splits by domain (signal processing flips, image / DL
  # does not).  For these, the constant margin default is 0.0 (the value a tap
  # reaching outside the source contributes); override with a :fill fill.

  # @overload correlate(kernel, min_count: nil, fill_value: nil)
  #   Rolling cross-correlation `out[i] = Σ_j a[i+j]·k[j]` (kernel not
  #   flipped).  `kernel` has the shape of one window (`w_1 × ... × w_n`).
  #   @param kernel [CArray] weights shaped like a single window.
  #   @return [CArray]
  def correlate(kernel, min_count: nil, fill_value: nil)
    CArray.send(:refuse_ruby_array, "correlate", "a kernel") if kernel.is_a?(Array)
    unless kernel.shape == @widths
      raise ArgumentError,
            "correlate: kernel shape #{kernel.shape.inspect} != " \
            "window shape #{@widths.inspect}"
    end
    sv = sliding_view
    # Explicit broadcast of the kernel over the anchor axes: reshape to
    # 1 on every anchor axis, kernel width on every window axis (CArray forbids
    # implicit cross-ndim broadcast, so the shape is made explicit).
    kshape = ([1] * @sndim) + @widths
    # The product routes operand promotion through the single-source binop
    # coercion (result_type), so a float kernel over an int source promotes to
    # float instead of truncating the weights. Do not coerce the kernel here.
    prod   = sv * kernel.reshape(*kshape)
    kw = {}
    kw[:min_count]  = min_count  unless min_count.nil?
    kw[:fill_value] = fill_value unless fill_value.nil?
    prod.sum(axis: @window_axes, **kw)
  end

  # @overload convolve(kernel, min_count: nil, fill_value: nil)
  #   Rolling convolution `out[i] = Σ_j a[i-j]·k[j]` (true convolution: the
  #   kernel is flipped on every window axis).  Equals {#correlate} for a
  #   symmetric kernel.
  #   @param kernel [CArray] weights shaped like a single window.
  #   @return [CArray]
  def convolve(kernel, min_count: nil, fill_value: nil)
    CArray.send(:refuse_ruby_array, "convolve", "a kernel") if kernel.is_a?(Array)
    correlate(reverse_all_axes(kernel), min_count: min_count, fill_value: fill_value)
  end

  private

  # Reverse a kernel on every axis (`CArray#flip` with no argument flips all axes at once).
  def reverse_all_axes(kernel)
    kernel.flip
  end

  public

  # ---- order statistics (median / percentile / quantile) ----------------
  #
  # Core per-axis order statistics take a single axis, so a single window
  # axis goes straight to `sliding_view.op(axis: window_axis)`, and several
  # are materialized with the window axes flattened into one.  The UNDEF
  # margin of :skip is left out of each window as any masked cell is.

  # @overload median(min_count: nil, fill_value: nil)
  #   Rolling median.
  #   @return [CArray]
  def median(**kw)
    kw = CAIterator.send(:reduce_keywords, :median, kw)
    order_stat { |view, axis| view.median(axis: axis, **kw) }
  end

  # @overload percentile(p, min_count: nil, fill_value: nil)
  #   Rolling percentile(s), in the form `CArray#percentile` returns: one p
  #   gives one CArray, an Array of p an Array of CArrays, and several p
  #   (or a CArray of p) one CArray with the p axes in front.
  #   @return [CArray, Array<CArray>]
  def percentile(*pers, **kw)
    kw = CAIterator.send(:reduce_keywords, :percentile, kw)
    order_stat { |view, axis| view.percentile(*pers, axis: axis, **kw) }
  end

  # @overload quantile
  #   Rolling five-number summary `[min, Q1, median, Q3, max]` (five CArrays),
  #   as `CArray#quantile`.
  #   @return [Array<CArray>]
  def quantile(*args, **kw)
    CAIterator.send(:refuse_quantile_arguments, args)
    kw = CAIterator.send(:reduce_keywords, :quantile, kw)
    order_stat { |view, axis| view.quantile(axis: axis, **kw) }
  end

  private

  # Drive an order statistic (yielded as `block.call(view, axis)`) through the
  # single-axis / multi-axis dispatch above.
  def order_stat
    sv = sliding_view
    if @window_axes.size == 1
      yield sv, @window_axes[0]
    else
      # Materialize the overlapping windows, flatten the window axes into one,
      # and run a single-axis core order-stat (vectorized; peak O(N·Πw)).
      mat   = sv.copy
      wsize = @widths.inject(1) { |p, w| p * w }
      flat  = mat.reshape(*(@shape + [wsize]))
      yield flat, @sndim              # the flattened window axis
    end
  end

  public

  # ---- weighted (wsum / wmean) ------------------------------------------

  # @overload wsum(weights)
  #   Rolling weighted sum, `weights` shaped like a single window.
  #   @return [CArray]
  #   @raise [TypeError] when `weights` is a number, not one weight per
  #     cell of a window.
  def wsum(weights, **kw)
    kw = CAIterator.send(:reduce_keywords, :wsum, kw)
    weighted(weights) { |sv, w, axis| sv.wsum(w, axis: axis, **kw) }
  end

  # @overload wmean(weights)
  #   Rolling weighted mean, `weights` shaped like a single window.
  #   @return [CArray]
  #   @raise [TypeError] when `weights` is a number, not one weight per
  #     cell of a window.
  def wmean(weights, **kw)
    kw = CAIterator.send(:reduce_keywords, :wmean, kw)
    weighted(weights) { |sv, w, axis| sv.wmean(w, axis: axis, **kw) }
  end

  private

  def weighted(weights)
    CArray.send(:refuse_ruby_array, "wsum/wmean", "a weight array") if weights.is_a?(Array)
    CArray.send(:refuse_scalar_weights, "wsum/wmean", "a window") if weights.is_a?(Numeric)
    unless weights.shape == @widths
      raise ArgumentError,
            "wsum/wmean: weights shape #{weights.shape.inspect} != " \
            "window shape #{@widths.inspect}"
    end
    sv = sliding_view
    # Explicit broadcast of the per-window weights over the anchor axes, then
    # grow to the full view shape (core wsum / wmean take a per-cell weight
    # array shaped like the source, not the reduced-axis vector).
    wshape = ([1] * @sndim) + @widths
    wfull  = weights.reshape(*wshape).broadcast_to(*sv.shape)
    yield sv, wfull, @window_axes
  end

  public

  # ---- generic iteration (escape hatch, slow) ---------------------------
  #
  # `each` yields every window (a per-window materialize -- slow, but the
  # receptacle for statistics not in the named surface).  `reduce` folds each
  # window to one value (a custom rolling reduction), producing a reference-
  # shaped output.  `map` is defined only to raise NotImplementedError with an
  # explanation: overlapping windows make an element-wise scatter-back
  # ill-defined.

  # @overload each { |window| ... }
  #   Yields each anchor's window as a CArray.  Without a block, returns an
  #   Enumerator.  Per-window materialize, slow; use a named reduction or
  #   {#convolve} for speed.
  #   @yieldparam window [CArray]
  #   @return [Enumerator, self]
  def each
    return to_enum(:each) unless block_given?
    sv   = sliding_view
    nils = Array.new(@sndim, nil)      # full window on the trailing axes
    each_anchor_index { |idx| yield sv[*idx, *nils] }
    self
  end

  # @overload reduce { |window| ... }
  #   Custom rolling reduction: the block receives each window (a CArray) and
  #   returns one value per anchor.  The escape hatch for statistics not in the
  #   named surface.
  #   @yieldparam window [CArray]
  #   @return [CArray] reference-shaped (or shrunk, for :truncate)
  # @overload reduce(init) { |acc, elem| ... }
  #   Per-window fiber fold: each window's present cells are folded element
  #   by element from a copy of `init` (`init.dup`). A masked cell and a cell
  #   outside the array (the `:skip` margin) are not passed.
  #   @param init [Object] initial accumulator.
  #   @return [CArray]
  def reduce(*args, data_type: nil, &blk)
    if args.size > 1
      raise ArgumentError, "reduce: wrong number of arguments (given #{args.size}, expected 0..1)"
    end
    raise LocalJumpError, "no block given (yield)" unless blk
    dt   = data_type || CA_OBJECT
    out  = CArray.new(dt, @shape)
    sv   = sliding_view
    nils = Array.new(@sndim, nil)      # full window on the trailing axes
    if args.empty?
      each_anchor_index { |idx| out[*idx] = blk.call(sv[*idx, *nils]) }
    else
      init = args[0]
      each_anchor_index do |idx|
        acc = init.dup
        sv[*idx, *nils].each { |e| acc = blk.call(acc, e) unless UNDEF.equal?(e) }
        out[*idx] = acc
      end
    end
    out
  end

  # @overload map
  #   Not supported for a window iterator: overlapping windows share cells, so
  #   an element-wise transform has no well-defined scatter-back.  Raises
  #   NotImplementedError; use {#reduce} for a custom per-window fold.
  #   @raise [NotImplementedError]
  def map(*)
    raise NotImplementedError,
          "#{self.class} has no map: overlapping windows share cells, so an " \
          "element-wise scatter-back is ill-defined; use reduce for a custom " \
          "per-window fold."
  end

  # @overload sort_addr
  #   Not supported for a window iterator: a window's boundary cells are padding
  #   with no source address, and overlapping windows share cells, so a
  #   per-window sort returning source flat addresses is ill-defined.  Raises
  #   NotImplementedError.  (min_addr / max_addr are fine: the single winning
  #   cell of a window is a real source cell.)
  #   @raise [NotImplementedError]
  def sort_addr(*)
    raise NotImplementedError,
          "#{self.class} has no sort_addr: padded boundary cells have no " \
          "source address and overlapping windows share cells, so a per-window " \
          "sort of source addresses is ill-defined."
  end

  # @!method cumsum
  #   Not supported for a window iterator.  A segment scan writes a per-cell
  #   running sum, which is single-valued only when each cell belongs to
  #   exactly one piece.  Overlapping windows put a cell in many windows, so
  #   there is no single running value.  Raises NotImplementedError, exactly as
  #   {#map} / {#sort_addr} do (min / max reductions stay available: a single
  #   winner is well-defined).
  #   @raise [NotImplementedError]
  # @!method cumprod
  #   Not supported for a window iterator.  A segment scan writes a per-cell
  #   running product, which is single-valued only when each cell belongs to
  #   exactly one piece.  Overlapping windows put a cell in many windows, so
  #   there is no single running value.  Raises NotImplementedError, exactly as
  #   {#map} / {#sort_addr} do (min / max reductions stay available: a single
  #   winner is well-defined).
  #   @raise [NotImplementedError]
  # @!method cummax
  #   Not supported for a window iterator.  A segment scan writes a per-cell
  #   running maximum, which is single-valued only when each cell belongs to
  #   exactly one piece.  Overlapping windows put a cell in many windows, so
  #   there is no single running value.  Raises NotImplementedError, exactly as
  #   {#map} / {#sort_addr} do (min / max reductions stay available: a single
  #   winner is well-defined).
  #   @raise [NotImplementedError]
  # @!method cummin
  #   Not supported for a window iterator.  A segment scan writes a per-cell
  #   running minimum, which is single-valued only when each cell belongs to
  #   exactly one piece.  Overlapping windows put a cell in many windows, so
  #   there is no single running value.  Raises NotImplementedError, exactly as
  #   {#map} / {#sort_addr} do (min / max reductions stay available: a single
  #   winner is well-defined).
  #   @raise [NotImplementedError]
  # @!method cumcount
  #   Not supported for a window iterator.  A segment scan writes a per-cell
  #   running count of present cells, which is single-valued only when each cell belongs to
  #   exactly one piece.  Overlapping windows put a cell in many windows, so
  #   there is no single running value.  Raises NotImplementedError, exactly as
  #   {#map} / {#sort_addr} do (min / max reductions stay available: a single
  #   winner is well-defined).
  #   @raise [NotImplementedError]
  [:cumsum, :cumprod, :cummax, :cummin, :cumcount].each do |op|
    # define_method: a refusal that names itself in its own message
    define_method(op, &Ractor.make_shareable(proc do |*, **|
      raise NotImplementedError,
            "#{self.class} has no #{op}: a segment scan needs each cell to " \
            "belong to exactly one piece, but overlapping windows share cells, " \
            "so a per-cell running value is ill-defined; use reduce for a " \
            "custom per-window fold."
    end))
  end

  # @!method lag(n = 1)
  #   Not supported for a window iterator. A lag writes each cell the value
  #   some steps earlier in its piece, which needs each cell to have one
  #   position in one piece; overlapping windows put a cell in many windows.
  #   Use `source.lag(n, axis:)` for the lag along an axis.
  #   @raise [NotImplementedError]
  def lag(*)
    raise NotImplementedError,
          "#{self.class} has no lag: a cell belongs to many overlapping windows, " \
          "so it has no single position to step back from; use " \
          "source.lag(n, axis:) for the lag along an axis."
  end

  # @!method strip_mask
  #   Not supported for a window iterator: a cell belongs to many overlapping
  #   windows, so it has no single value to be filled with. Use
  #   `source.strip_mask(method:, axis:)` for a fill along an axis.
  #   @raise [NotImplementedError]
  def strip_mask(*, **)
    raise NotImplementedError,
          "#{self.class} has no strip_mask: a cell belongs to many overlapping " \
          "windows, so it has no single fill; use source.strip_mask(method:, axis:) " \
          "for a fill along an axis."
  end

  # @!method rank_index
  #   Not supported for a window iterator: a cell belongs to many overlapping
  #   windows, so it has no single rank. Use `source.rank_index(axis:)` for the
  #   rank along an axis.
  #   @raise [NotImplementedError]
  def rank_index(*, **)
    raise NotImplementedError,
          "#{self.class} has no rank_index: a cell belongs to many overlapping windows, " \
          "so it has no single rank; use source.rank_index(axis:) for the rank along " \
          "an axis."
  end

  private

  # Yield every anchor index (the output iteration space) as an index Array of
  # length `@ndim` (the anchor axes only; callers append the window nils).
  def each_anchor_index
    CArray.each_index(*@shape) do |*idx|
      yield idx
    end
  end

  read_source_per_call :@sliding_view, :@padded_entity, :@neutral_value,
                       :@offset_fold_base, :@window_cell_counts
end


class CArray
  # @overload windows(*ranges, bounds: :skip, fill_value: nil)
  #   Returns a {CAWindowIterator} rolling a per-axis offset window over
  #   `self`.  Each `ranges[i]` is a `lo..hi` offset span (`a.windows(-1..1)`
  #   is a centred width-3 window); `bounds:` selects the margin policy.
  #   @param ranges [Array<Range>] per-axis offset ranges.
  #   @param bounds [Symbol] `:skip` / `:nearest` / `:fill` / `:truncate`.
  #   @param fill_value [Object, nil] constant margin value; alone it makes
  #     the margin `:fill`, and with another `bounds:` it is refused.
  #   @return [CAWindowIterator]
  # @overload windows(on:, before: nil, after: nil, exclude: :lower, by: nil, interval: nil, at: nil)
  #   Returns a {CAKeyWindowIterator}: a window per value bounded by a width
  #   of the key `on` (a time, a duration or a number) instead of a count of
  #   cells.  The window of a value whose key is t holds the values whose
  #   key lies between t - before and t + after; `exclude:` leaves out the
  #   lower end (default, so a value on the boundary of two windows is in
  #   one of them), the upper end, both or neither.  `by:` keeps
  #   each window within the values with the same by keys, and `interval:`
  #   gives the key's grid step for {CAKeyWindowIterator#is_complete}.  A
  #   value whose key is masked, NaN or infinite is in no window and has no
  #   window.  `at:` places the windows at those points of the key instead
  #   of at the values, one answer per point (a grid of points gives
  #   windows on a grid); it cannot be given with `by:`.
  #
  #     temp.windows(on: time, before: "1 hour").mean
  #     temp.windows(on: time, at: hours, after: "3 hours", exclude: :upper).mean
  #   @return [CAKeyWindowIterator]
  # The keywords of a window on a key (on: aside), which an offset window
  # refuses as needing on:.
  KEY_WINDOW_KEYWORDS = %i[before after exclude by interval at].freeze
  private_constant :KEY_WINDOW_KEYWORDS

  def windows(*ranges, on: nil, **key_window)
    unless on.nil?
      unless ranges.empty?
        raise ArgumentError, "windows: give offset ranges or on:, not both"
      end
      given = [:bounds, :fill_value] & key_window.keys
      unless given.empty?
        raise ArgumentError,
              "windows: #{given.map { |k| "#{k}:" }.join(', ')} " \
              "belong to offset windows; a window on a key has no padding " \
              "(a row with no window answers UNDEF)"
      end
      require "carray/key_windows"
      return CAKeyWindowIterator.new(self, on: on, **key_window)
    end
    bounds     = key_window.delete(:bounds)
    fill_value = key_window.delete(:fill_value)
    keyed = key_window.keys & KEY_WINDOW_KEYWORDS
    unknown = key_window.keys - KEY_WINDOW_KEYWORDS
    unless unknown.empty?
      raise ArgumentError,
            "windows: unknown keyword#{unknown.size > 1 ? 's' : ''}: " \
            "#{unknown.map(&:inspect).join(', ')}"
    end
    unless keyed.empty?
      raise ArgumentError,
            "windows: #{keyed.map { |k| "#{k}:" }.join(', ')} " \
            "need on:, the key the widths are measured on"
    end
    CAWindowIterator.new(self, *ranges, bounds: bounds, fill_value: fill_value)
  end
end
