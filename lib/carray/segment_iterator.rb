# ----------------------------------------------------------------------------
#
#  carray/segment_iterator.rb
#
#  CASegmentIterator -- reductions over consecutive segments of a flat
#  sequence.  The pieces are contiguous runs of a held, contiguous copy
#  (`grouped`), cut at the boundaries in @bounds (every boundary, k+1) and
#  @offsets (the starts, k, the form the reduceat kernels read).  Each
#  reduction is the core reduction lifted to the piece.
#
#  CACategoricalIterator is this iterator over a category-sorted copy: it
#  builds `grouped` by a counting sort and adds the labels and the
#  per-fiber (axis:) form.  A segment iterator has no axis: form; the
#  hooks at the bottom say so where a reduction is asked for one.
#
# ----------------------------------------------------------------------------

require "carray"

# A CAIterator over consecutive segments of a flat sequence, built by
# {CArray#segments}.  Segment `c` is the cells `offsets[c]...offsets[c + 1]`
# of the value read in flatten order, and each reduction answers one value
# per segment -- the core reduction of the same name, lifted to the segment,
# with the core's data types and its answer for an empty or all-masked
# segment.  The pieces never overlap, so {#map} and the running scans are
# available too.
#
# The iterator holds a copy of the covered cells, taken at construction.
# Cells outside `offsets[0]...offsets[-1]` belong to no segment: they are
# UNDEF in {#map} and in the scans.
class CASegmentIterator < CAIterator

  # value   : the CArray whose segments are reduced, read in flatten order.
  # offsets : the k+1 boundaries (segment c spans offsets[c]...offsets[c+1]),
  # lengths : or the k lengths, the segments then starting at cell 0.
  #
  # Takes a copy of the cells the segments cover, so the reductions answer
  # about the values as they were at construction.  Cells before offsets[0]
  # or from offsets[-1] on belong to no segment.
  def initialize(value, offsets: nil, lengths: nil)
    kw = {}
    kw[:offsets] = offsets unless offsets.nil?
    kw[:lengths] = lengths unless lengths.nil?
    bounds = CArray.__segment_boundaries_from_lengths_or_offsets__("segments", **kw)
    origin, finish = bounds[0], bounds[-1]
    if origin < 0 || finish > value.elements
      raise ArgumentError,
            "segments: the segments span #{origin}...#{finish}, " \
            "outside the #{value.elements} elements of the value"
    end
    @source     = value
    @src_shape = value.shape
    @k         = bounds.elements - 1
    @ndim      = 1
    @shape     = [@k]
    @origin    = origin
    @bounds    = bounds - origin                     # every boundary, from 0
    @offsets   = @bounds[0...-1].copy                # the starts, for the kernels
    @elements  = @k > 0 ? (@bounds[1..-1] - @bounds[0...-1]) : CArray.int64(0)
    @grouped   = finish > origin ? value.reshape(value.elements)[origin...finish].copy
                                 : value.reshape(value.elements)[0...0].copy
    @empty     = @grouped[0...0]          # an empty segment is the values' own kind
  end

  # @overload inspect
  #   Returns a one-line summary: the number of segments and their lengths.
  #   @return [String]
  def inspect
    "#<#{self.class} segments=#{@k} elements=#{@elements.to_a.inspect}>"
  end

  # @overload each { |members| ... }
  #   Yields each segment's members in order, as a CArray slice of the held
  #   copy; an empty segment yields an empty array.  Without a block, returns
  #   an Enumerator.
  #   @yieldparam members [CArray]
  #   @return [Enumerator, self]
  def each
    return to_enum(:each) unless block_given?
    @k.times { |c| yield segment_slice(c) }
    self
  end

  # @overload elements
  #   Returns the number of cells in each segment, masked or not. The
  #   CAIterator count-family member — `CArray#elements` (structural,
  #   mask-independent) lifted per segment.
  #   @return [CArray]
  def elements
    # A copy, like every other member that reads off a memo: the memo is the
    # iterator's own state, and handing out the array itself lets a caller
    # write into it and change what the iterator answers from then on. This
    # one invites it -- the docs point at its prefix sum for splitting a
    # column apart, which reads as scratch.
    counts.copy
  end

  # @overload count_not_masked
  #   Returns the per-segment count of present (non-masked) values as int64
  #   — the denominator the value reductions actually divide by.  Equals
  #   {#elements} unless the value carries a mask.  A count is always defined,
  #   so an empty segment is `0` (never masked).
  #   @return [CArray]
  def count_not_masked(axis: nil)
    return axis_counts(axis, :count_not_masked) if axis
    m = moments
    m ? m[:count].copy : per_segment(CA_INT64) { |s| s.count_not_masked }
  end

  # @overload count(v = <none>)
  #   Per-segment count, mirroring `CArray#count` per segment. No argument
  #   returns {#count_not_masked} (present cells); `count(UNDEF)` returns
  #   {#count_masked}; `count(v)` counts cells whose value equals `v`.
  #   @return [CArray] length-k int64
  def count(*args, axis: nil)
    if axis
      return count_not_masked(axis: axis) if args.empty?
      raise NotImplementedError,
            "#{self.class}#count(v, axis:) is not implemented — " \
            "value-equality count is available without axis:."
    end
    return count_not_masked if args.empty?
    # Delegate per segment to CArray#count (handles count(UNDEF) -> masked count and
    # count(v) alike, with core's exact data type equality). The segment slice is a
    # CABlock, whose own #count is the block geometry accessor, so dispatch
    # CArray#count explicitly. (Not fused: a value-equality reduceat would have
    # to reproduce core's cross-type / out-of-range equality exactly.)
    per_segment(CA_INT64) { |s| count_cells(s, *args) }
  end

  # @overload count_masked
  #   Returns the per-segment count of masked (missing) values as int64.
  #   Empty segments are `0`.
  #   @return [CArray]
  def count_masked(axis: nil)
    if axis
      raise NotImplementedError,
            "#{self.class}#count_masked(axis:) is not implemented — " \
            "call it without axis:."
    end
    m = moments
    m ? counts - m[:count] : per_segment(CA_INT64) { |s| s.count_masked }
  end

  # @overload sum
  #   Returns per-segment sums in the data type `CArray#sum` answers in: int64
  #   for a signed integer value (uint64 for an unsigned one), float64 when a
  #   sum is out of that range, and float64 for a float value.  `accumulate`
  #   is the same fold kept in the value's own type.  An empty or fully-masked
  #   segment sums the empty set, which is the additive identity `0`
  #   (unmasked) — the same contract as `CArray#sum` on an empty / all-masked
  #   array.
  #   @return [CArray]
  def sum(axis: nil)
    return axis_sum(axis) if axis
    m = moments
    if integer_payload?
      return per_segment_total(:sum) unless m
      return integer_total(:sum, m[:sum], min: m[:min], max: m[:max], count: m[:count]) {
        per_segment_total(:sum)
      }
    end
    return per_segment(core_reduce_kind(:sum)) { |s| s.sum } unless m
    m[:sum].copy                    # the moments sum IS the core fold (empty -> 0.0)
  end

  # @overload accumulate
  #   Returns per-segment sums folded in the value's own data type, wrapping at
  #   its width, as the core `accumulate` does.  This is the exact in-type fold:
  #   `sum` reads its answer off a float64 moment and casts back, so it loses
  #   the low bits of a wide integer payload and does not wrap.  An empty or
  #   fully-masked segment accumulates the empty set, the additive identity `0`
  #   (unmasked).
  #   @return [CArray]
  def accumulate(axis: nil)
    return axis_by_masked_copy(axis, :accumulate, core_reduce_type(:accumulate)) if axis
    per_segment(core_reduce_kind(:accumulate)) { |s| s.accumulate }
  end

  # @overload max
  #   Returns per-segment maxima in the value data type.  Empty segments are
  #   MASKED.
  #   @return [CArray]
  def max(axis: nil)
    return axis_moments(axis, :max)[:max] if axis
    m = moments
    m ? m[:max].copy : per_segment(core_reduce_kind(:max)) { |s| s.max }
  end

  # @overload min
  #   Returns per-segment minima in the value data type.  Empty segments are
  #   MASKED.
  #   @return [CArray]
  def min(axis: nil)
    return axis_moments(axis, :min)[:min] if axis
    m = moments
    m ? m[:min].copy : per_segment(core_reduce_kind(:min)) { |s| s.min }
  end

  # @overload mean
  #   Returns per-segment means as float64.  Empty segments are MASKED.
  #   @return [CArray]
  def mean(axis: nil)
    return axis_mean(axis) if axis
    m = moments
    return per_segment(core_reduce_kind(:mean)) { |s| s.mean } unless m
    cnt = m[:count]
    out = m[:sum] / cnt.float64      # count 0 -> NaN, masked next
    out[cnt.eq(0)] = UNDEF           # empty / all-masked category -> MASKED
    out
  end

  # @overload median
  #   Returns per-segment medians as float64.  Empty segments are MASKED.
  #   @return [CArray]
  def median(axis: nil)
    return axis_order_stat(axis, :median) if axis
    percentile(50.0)
  end

  # @overload percentile(p)
  #   Returns the per-segment `p`-th percentile as float64 (`p` in 0..100,
  #   `:linear` interpolation, matching `CArray#percentile`).  Empty segments
  #   are MASKED.  Order statistics need every value of a segment held together —
  #   this is the reduceat that only the eager grouped copy can serve.
  #   Several p are taken in every form `CArray#percentile` takes, and
  #   answered in the form p was written in (ReductionCountAndFill reads
  #   them, one p at a time).
  #   @param p [Numeric] percentile in 0..100.
  #   @return [CArray, Array<CArray>]
  def percentile(p, axis: nil)
    return axis_order_stat(axis, :percentile, p) if axis
    unless kernel_reads?
      return per_segment(core_reduce_kind(:percentile, p)) { |s| s.percentile(p) }
    end
    # The kernel takes a Float; read p as CArray#percentile does, rather
    # than let to_f turn nil or a String into 0.
    unless p.is_a?(Numeric) or p.is_a?(CScalar)
      raise ArgumentError, "percentile: p must be Numeric in [0,100] (got #{p.inspect})"
    end
    out = CArray.float64(@k)
    grouped.send(:__reduceat_percentile__, @offsets, p.to_f, out)
    out
  end

  # @overload quantile
  #   Returns the per-segment five-number summary `[min, Q1, median, Q3, max]`
  #   as five length-k float64 CArrays (matching `CArray#quantile`): the
  #   percentiles at 0 / 25 / 50 / 75 / 100. Empty / all-masked segments are
  #   MASKED. For a single fraction q in 0..1 use `percentile(q * 100)`.
  #   @param axis [Integer, nil] as for {#percentile}.
  #   @return [Array<CArray>]
  def quantile(*args, axis: nil, **kw)
    CAIterator.send(:refuse_quantile_arguments, args)
    # min_count: / fill_value: are those of percentile, which takes them.
    return percentile([0, 25, 50, 75, 100], axis: axis, **kw) unless kw.empty?
    return CArray.__name_errors_after_method__(:quantile) { [0, 25, 50, 75, 100].map { |p| percentile(p, axis: axis) } } if axis
    unless kernel_reads?
      return CArray.__name_errors_after_method__(:quantile) { [0, 25, 50, 75, 100].map { |p| percentile(p) } }
    end
    outs = Array.new(5) { CArray.float64(@k) }
    grouped.send(:__reduceat_quantile__, @offsets, *outs)
    outs
  end

  # @overload variance
  #   Returns per-segment SAMPLE variance (ddof=1) as float64.  Matches
  #   `CArray#variance` per segment: a segment with fewer than two present
  #   values is MASKED, n>=2 is the sample variance.
  #   @return [CArray]
  def variance(axis: nil)
    return axis_by_masked_copy(axis, :variance) if axis
    m = moments
    return per_segment(core_reduce_kind(:variance)) { |s| s.variance } unless m
    centred_variance(m, 1)
  end

  # The kernel divides the centred sum of squares by count - ddof once, as
  # the core reduction does; scaling the sample variance by (n-1)/n instead
  # rounds twice and lands an ulp away.
  def centred_variance(m, ddof)
    cnt   = m[:count]
    means = m[:sum] / cnt.float64    # per-segment mean (garbage where the count
    out   = CArray.float64(@k)       #   is too small; the kernel masks those)
    grouped.send(:__reduceat_variance__, @offsets, means, cnt, out, ddof)
    out
  end
  private :centred_variance

  # @overload stddev
  #   Returns per-segment SAMPLE standard deviation (ddof=1) as float64.
  #   Matches `CArray#stddev` per segment (fewer than two present values
  #   MASKED).
  #   @return [CArray]
  def stddev(axis: nil)
    return axis_by_masked_copy(axis, :stddev) if axis
    m = moments
    return per_segment(core_reduce_kind(:stddev)) { |s| s.stddev } unless m
    variance.sqrt                    # sqrt propagates the n<2 mask
  end

  # @overload prod
  #   Returns per-segment products in the data type `CArray#prod` answers in:
  #   int64 for a signed integer value (uint64 for an unsigned one), float64
  #   when a product is out of that range, and float64 for a float value. An
  #   empty / fully-masked segment is `1` (the multiplicative identity).
  #   Single-pass reduceat for numeric values; per-segment fallback otherwise.
  #   @return [CArray]
  def prod(axis: nil)
    return axis_prod(axis) if axis
    if integer_payload?
      return per_segment_total(:prod) unless kernel_reads?
      out = CArray.float64(@k)
      grouped.send(:__reduceat_prod__, @offsets, out)
      return integer_total(:prod, out) { per_segment_total(:prod) }
    end
    return per_segment(core_reduce_kind(:prod)) { |s| s.prod } unless kernel_reads?
    out = CArray.float64(@k)
    grouped.send(:__reduceat_prod__, @offsets, out)
    out
  end

  # @overload all(skip_masked: true)
  #   Returns the per-segment `all` as boolean (matching `CArray#all`): true
  #   iff every present value is truthy (empty segment -> true, vacuously).
  #   The value data type must be boolean, as for `CArray#all`. With
  #   `skip_masked: false` the fold is three-valued, as `CArray#all` folds
  #   it: a segment is `UNDEF` when a masked cell could change it.
  #   @param skip_masked [Boolean]
  #   @return [CArray]
  def all(axis: nil, skip_masked: true)
    fold_all_any(:all, axis, skip_masked)
  end

  # @overload any(skip_masked: true)
  #   Returns the per-segment `any` as boolean (matching `CArray#any`): true
  #   iff some present value is truthy (empty segment -> false). The value
  #   data type must be boolean, as for `CArray#any`. With
  #   `skip_masked: false` the fold is three-valued, as for {#all}.
  #   @param skip_masked [Boolean]
  #   @return [CArray]
  def any(axis: nil, skip_masked: true)
    fold_all_any(:any, axis, skip_masked)
  end

  private def fold_all_any(op, axis, skip_masked)
    skip_masked = CArray.send(:bool_arg, skip_masked, "skip_masked", op.to_s)
    if axis
      unless skip_masked
        raise NotImplementedError,
              "#{self.class}##{op}(axis:, skip_masked: false) is not implemented " \
              "-- call it without axis:."
      end
      return axis_by_core(axis, op)
    end
    aa = all_any
    r = aa ? aa[op] : per_segment(CA_BOOLEAN) { |s| s.public_send(op) }
    skip_masked ? r : kleene_settle(op, r, count_masked)
  end

  # @overload first
  #   Returns the first present value of each segment, in the value's data
  #   type (matching `CArray#first`).  A segment with no present value is
  #   UNDEF.
  #   @return [CArray]
  def first(axis: nil)
    return axis_by_core(axis, :first) if axis
    edge_values(:first)
  end

  # @overload last
  #   Returns the last present value of each segment, in the value's data
  #   type (matching `CArray#last`).  A segment with no present value is
  #   UNDEF.
  #   @return [CArray]
  def last(axis: nil)
    return axis_by_core(axis, :last) if axis
    edge_values(:last)
  end

  # @overload nunique
  #   Returns the number of distinct present values in each segment as int64,
  #   with the distinctness of `CArray#nunique` (every NaN is one value,
  #   -0.0 is 0.0).  A segment with no present value counts 0.
  #   @return [CArray]
  # Coding every cell costs the same for every cell, and the segment-by-
  # segment way the same for every segment, so long segments are faster one
  # by one: from an average of about 100 cells (1M cells on an M2 Max).
  NUNIQUE_KERNEL_MAX_LENGTH = 100

  def nunique(axis: nil)
    return axis_by_core(axis, :nunique) if axis
    if ! CArray.__fast_paths_enabled__(:segment_nunique) ||
       grouped.elements >= NUNIQUE_KERNEL_MAX_LENGTH * @k
      return per_segment(CA_INT64) { |s| s.nunique }
    end
    out = CArray.int64(@k)
    return out if grouped.elements.zero?
    # Each cell's value becomes a code, so a distinct (segment, value) pair is
    # a distinct int64 key; the keys' segments, counted, are the answer.
    values = grouped.categorize
    width  = [values.labels.size, 1].max
    keys   = CArray.segment_index(offsets: @bounds) * width + values.codes.int64
    owners = keys.unique / width
    return out if owners.elements.zero?
    counts = owners.bincount
    out[0...counts.elements] = counts
    out
  end

  # ---- tier 2 (fused / population / position) ------------------------------

  # @overload minmax
  #   Returns the per-segment `[min, max]` pair (each a length-k CArray in the
  #   value data type; empty segments MASKED), matching `CArray#minmax`. Both come
  #   from one moments pass.
  #   @return [Array<CArray>]
  def minmax(axis: nil)
    if axis
      # take both off one pass rather than asking min and max separately,
      # which would run the kernel twice now that nothing is kept between
      # calls -- this is the "keep the result" the axis: family expects
      m = axis_moments(axis, :minmax)
      return [m[:min], m[:max]]
    end
    [min, max]
  end

  # @overload variancep
  #   Per-segment POPULATION variance (ddof=0) as float64, matching
  #   `CArray#variancep`: empty / all-masked -> MASKED, single value -> 0.0
  #   (NaN when that value is a NaN or an infinity).
  #   Derived from the sample variance (variancep = variance * (n-1) / n), so it
  #   reuses the centred two-pass kernel with no extra walk.
  #   @return [CArray]
  def variancep(axis: nil)
    return axis_by_masked_copy(axis, :variancep) if axis
    m = moments
    return per_segment(core_reduce_kind(:variancep)) { |s| s.variancep } unless m
    centred_variance(m, 0)               # one value: 0.0, or NaN for a NaN or an infinity
  end

  # @overload stddevp
  #   Per-segment POPULATION standard deviation (ddof=0) as float64.
  #   @return [CArray]
  def stddevp(axis: nil)
    return axis_by_masked_copy(axis, :stddevp) if axis
    m = moments
    return per_segment(core_reduce_kind(:stddevp)) { |s| s.stddevp } unless m
    variancep.sqrt
  end

  # @overload min_index
  #   Per-segment index of the minimum — the position within the
  #   segment's members (source order) — matching `CArray#min_index` per segment.
  #   Empty / all-masked segments are MASKED. Single-pass fused reduceat for
  #   numeric values; per-segment fallback otherwise.
  #   @return [CArray] length-k int64
  def min_index
    am = arg_minmax
    am ? am[:min].copy : per_segment(CA_INT64) { |s| s.min_index }
  end

  # @overload max_index
  #   Per-segment index of the maximum. See {#min_index}.
  #   @return [CArray] length-k int64
  def max_index
    am = arg_minmax
    am ? am[:max].copy : per_segment(CA_INT64) { |s| s.max_index }
  end

  # @overload min_addr
  #   Per-segment flat source address of the minimum — which cell of the source
  #   value holds it, matching `CArray#min_addr` per segment. Unlike {#min_index}
  #   (the position within the segment) this indexes back into the original array
  #   (`value.reshape(value.elements)[grp.min_addr]`). Empty segments MASKED.
  #   @return [CArray] length-k int64
  def min_addr
    segment_addr(min_index)
  end

  # @overload max_addr
  #   Per-segment flat source address of the maximum. See {#min_addr}.
  #   @return [CArray] length-k int64
  def max_addr
    segment_addr(max_index)
  end

  # @overload sort_addr
  #   Per-segment sort by flat source address. Returns a length-nvalid
  #   (= `elements.sum`) int64 CArray of the flat SOURCE addresses that sort each
  #   segment's members, segment by segment: part `c` holds segment `c`'s
  #   source addresses in ascending-value order, parts concatenated in
  #   order. So `value.reshape(value.elements)[grp.sort_addr]` yields
  #   the values segment by segment, sorted within each, and splitting by the
  #   {#elements} prefix sum gives per-segment. Excluded cells (in no segment) are
  #   omitted. A masked value sorts to the tail of its segment (as `CArray#sort`
  #   sends masked cells to the end), so with a mask the first address is the
  #   minimum but the last is the masked cell, not the maximum.
  #
  #   Unlike {#min_index} / {#max_index} (positions within a segment), this
  #   indexes back into the original array; only the source-address form is
  #   offered, mirroring {#min_addr}.
  #   With `masked_position: :first` the masked cells come first instead.
  #   @param masked_position [Symbol] `:last` (default) or `:first`.
  #   @return [CArray] length-nvalid int64
  def sort_addr(masked_position: :last)
    out = CArray.int64(grouped.elements)
    @k.times do |c|
      lo, hi = @bounds[c], @bounds[c + 1]
      next unless hi > lo
      # View-local sort order of the segment (0..size-1), lifted to grouped
      # slots, then mapped back to source addresses via perm.
      out[lo...hi] = perm[grouped[lo...hi].sort_addr(masked_position: masked_position) + lo]
    end
    out
  end

  # @overload wsum(weights)
  #   Per-segment weighted sum, matching `CArray#wsum`: an integer value with
  #   integer weights gives an integer total, others float64. `weights` is
  #   a per-cell weight CArray in the source order (same elements as the value).
  #   Empty / all-masked segment -> 0 (the additive identity). A cell is
  #   skipped iff its value OR its weight is masked (core's contract).
  #   @param weights [CArray]
  #   @return [CArray]
  #   @raise [TypeError] when `weights` is a number (one weight on every
  #     cell is `w * sum`).
  def wsum(weights, axis: nil)
    CArray.send(:refuse_scalar_weights, "wsum", "the value") if weights.is_a?(Numeric)
    return axis_wsum_wmean(weights, axis, :wsum)[0] if axis
    if weights.is_a?(CArray)
      products, unsigned = @source.send(:integer_weighted_products, weights)
      if products
        total = scatter_weights(products, false).segments(offsets: @bounds).sum
        return CArray.send(:integer_weighted_total, total, unsigned)
      end
    end
    kernel = kernel_reads?
    wg = scatter_weights(weights, kernel)
    return kernel_weighted(wg)[0] if kernel
    fold_weighted(:wsum, wg, 0.0) { |v, ws| v.wsum(ws) }
  end

  # @overload wmean(weights)
  #   Per-segment weighted mean as float64, matching `CArray#wmean`. An empty
  #   segment, and one whose weights sum to zero, is masked.
  #   @param weights [CArray]
  #   @return [CArray]
  #   @raise [TypeError] when `weights` is a number (one weight on every
  #     cell gives {#mean}).
  def wmean(weights, axis: nil)
    CArray.send(:refuse_scalar_weights, "wmean", "the value") if weights.is_a?(Numeric)
    return axis_wsum_wmean(weights, axis, :wmean)[1] if axis
    kernel = kernel_reads?
    wg = scatter_weights(weights, kernel)
    return kernel_weighted(wg)[1] if kernel
    fold_weighted(:wmean, wg, UNDEF) { |v, ws| v.wmean(ws) }
  end

  # @overload reduce { |members| ... }
  #   Custom per-segment reduction (the escape hatch for statistics not in the
  #   named surface), mirroring `CArray#reduce_slab`. The block receives each
  #   segment's members (a CArray) and returns one value per segment.
  #   @yieldparam members [CArray]
  #   @return [CArray] length-k
  # @overload reduce(init) { |acc, elem| ... }
  #   Per-segment fold: each segment's present members are folded element
  #   by element from a copy of `init` (`init.dup`). A masked member is not
  #   passed; a segment with none present answers `init`.
  #   @param init [Object] initial accumulator.
  #   @return [CArray] length-k
  def reduce(*args, data_type: nil, &blk)
    if args.size > 1
      raise ArgumentError, "reduce: wrong number of arguments (given #{args.size}, expected 0..1)"
    end
    raise LocalJumpError, "no block given (yield)" unless blk
    dt = data_type || CA_OBJECT
    if args.empty?
      per_segment(dt) { |s| blk.call(s) }
    else
      init = args[0]
      per_segment(dt) { |s|
        acc = init.dup
        s.each { |e| acc = blk.call(acc, e) unless UNDEF.equal?(e) }
        acc
      }
    end
  end

  # @overload map(data_type: nil) { |members| ... }
  #   Segment-wise element-wise transform, mirroring `CArray#map_slab`. The block
  #   receives each segment's members and returns either a same-length CArray
  #   (scattered back cell for cell) or a scalar (broadcast over the segment's
  #   cells). Returns a NEW CArray shaped like the source `value`; the original
  #   is not modified (`value[] = grp.map { ... }` for in-place). Excluded cells
  #   (in no segment) are UNDEF in the result.
  #
  #   The result has the value's data type, or `data_type:` when it is given.
  #   A Face value gives a result of the same Face; a read-only Face (a
  #   categorical, a const string), which cannot be written cell by cell,
  #   gives an object array of its surface values.
  #
  #   `axis:` is for a categorical group-by whose categorical classifies the
  #   positions along that axis: the block receives each category's positions
  #   along it, every other axis kept. A segment iterator has no axis: form.
  #   @yieldparam members [CArray]
  #   @return [CArray] shaped like the source value
  def map(data_type: nil, axis: nil, &block)
    raise LocalJumpError, "no block given (yield)" unless block
    return axis_map(axis, data_type, &block) if axis
    # Apply the block per segment, assembled in grouped (segment-contiguous)
    # order: a same-length result scatters cell for cell, a scalar broadcasts.
    scatter_segments(->(shape) { blank_output(shape, data_type) }, &block)
  end

  # ---- segment scan: within-segment running statistics ------------------
  #
  # The per-element-emit siblings of the reductions: unlike a reduction (which
  # collapses each segment to one value) a scan preserves the source shape,
  # each cell holding its segment's running statistic up to and including that
  # cell, in source (row-major) order.  A segment is a partition (each cell is
  # in at most one segment), so the running value is single-valued.
  # A cell in no segment is UNDEF.  A masked cell inside a segment holds the
  # running value, as `CArray#cumsum` does.
  #
  # Each answers as the core scan of the same name does over the segment: the
  # data type is the core's (`cumsum` of a boolean is uint64, of an integer
  # float64), a Face keeps its Face (`cummin` of a time column is a time), and
  # a scan the core refuses (`cumsum` of a time column) raises in the core's
  # words.  When the fused C kernel __scan_by_axis_groups__ answers in that data
  # type, it runs with the whole source as a single grouped axis and the
  # segment of each cell (#codes) as the single bundle, emitting in source
  # order; otherwise each segment is scanned by the core and scattered back.

  # @!method cumsum
  #   Per-segment inclusive running sum, source-shaped.
  #   @return [CArray]
  # @!method cumprod
  #   Per-segment inclusive running product, source-shaped.
  #   @return [CArray]
  # @!method cummax
  #   Per-segment inclusive running maximum, source-shaped.
  #   @return [CArray]
  # @!method cummin
  #   Per-segment inclusive running minimum, source-shaped.
  #   @return [CArray]
  # @!method cumcount
  #   Per-segment 1-based within-segment ordinal (int64), source-shaped.
  #   @return [CArray]
  CArray.send(:define_named_methods, self,
              [:cumsum, :cumprod, :cummax, :cummin, :cumcount], :segment_scan)

  private def segment_scan(op, axis: nil)
    axis ? axis_scan(op, axis) : scan(op)
  end

  # @overload lag(n = 1)
  #   Returns the value `n` steps earlier within each segment, source-shaped,
  #   as `CArray#lag` does along an axis. A cell whose segment has no value
  #   `n` steps back is UNDEF, so a lag never reaches into the segment before;
  #   a cell in no segment is UNDEF. A negative `n` looks ahead.
  #   @param n [Integer]
  #   @return [CArray]
  def lag(n = 1, axis: nil)
    unless n.is_a?(Integer)
      raise TypeError, "lag: n must be an Integer (got #{n.class})"
    end
    return axis_lag(n, axis) if axis
    out = blank_like(@source, @src_shape)
    out[] = UNDEF
    m = grouped.elements
    return out if m.zero?
    # The copy is in segment order, so one shift moves every segment; the
    # cells it brought across a segment boundary are then cut.
    lagged = grouped.lag(n)
    lagged = out.data_type == CA_OBJECT && lagged.face? ?
               CArray.object(m) { lagged.to_a } : lagged.copy
    unless n.zero?
      seg   = CArray.segment_index(offsets: @bounds)
      start = @bounds[seg]
      pos   = CArray.int64(m).seq! - start
      lagged[n > 0 ? pos.lt(n) : pos.ge(@bounds[seg + 1] - start + n)] = UNDEF
    end
    out.reshape(@source.elements)[perm] = lagged
    out
  end

  # @overload strip_mask(method:)
  #   Returns the values with each masked cell filled from its segment, as
  #   `CArray#strip_mask(method:)` fills a 1-D array: `:forward`
  #   carries the segment's last present value forward, `:backward`
  #   (`:backward`) its next one back. A fill never reaches across into another
  #   segment, so a masked cell with nothing to carry in its segment stays
  #   masked; a cell in no segment is UNDEF. The value is not modified.
  #   @param method [Symbol] `:forward` or `:backward`.
  #   @return [CArray] source-shaped
  def strip_mask(method:, axis: nil)
    backward = CAIterator.send(:hold_backward?, method)
    return axis_hold(method, axis) if axis
    if @source.face? && ! face_output?
      return scatter_segments(->(shape) { blank_like(@source, shape) }) { |s| s.strip_mask(method: method) }
    end
    out = blank_like(@source, @src_shape)
    out[] = UNDEF
    m = grouped.elements
    return out if m.zero?
    # For each cell, the present cell its value comes from: the nearest one at
    # or before it (forward) or at or after it (backward), kept when it lies
    # in the cell's own segment.
    slot = CArray.int64(m).seq!
    slot[grouped.is_masked] = backward ? m : -1 if grouped.has_mask?
    seg = CArray.segment_index(offsets: @bounds)
    if backward
      source = slot.flip.cummin.flip
      found  = source.lt(@bounds[seg + 1])
    else
      source = slot.cummax
      found  = source.ge(@bounds[seg])
    end
    filled = grouped[source.pmin(m - 1).pmax(0)].copy
    filled[found.not] = UNDEF
    out.reshape(@source.elements)[perm] = filled
    out
  end

  # @overload rank_index(descending: false, method: :ordinal, kind: :quick)
  #   Returns each cell's rank among the members of its segment, source-shaped
  #   int64, as `CArray#rank_index` ranks a 1-D array: `0` is the smallest, ties
  #   are broken by position (`:ordinal`) or share a rank (`:dense`), and
  #   `descending:` reverses the order. A masked cell, and a cell in no
  #   segment, is UNDEF.
  #   @return [CArray]
  def rank_index(axis: nil, descending: false, method: :ordinal, kind: :quick)
    descending = CArray.send(:bool_arg, descending, "descending", "rank_index")
    return axis_rank_index(axis, descending: descending, method: method, kind: kind) if axis
    out = CArray.int64(*@src_shape)
    out[] = UNDEF
    # The keywords are checked by the core, on no cells, so a segment
    # iterator refuses what CArray#rank_index refuses.
    CArray.int64(0).rank_index(descending: descending, method: method, kind: kind)
    # The core ranks every value once, so the order and the ties are its own.
    # Ranked in the asked direction, so tied cells keep their order either way.
    ranks = grouped.rank_index(method: :dense, kind: kind, descending: descending)
    m = grouped.elements
    return out if m.zero?
    seg     = CArray.segment_index(offsets: @bounds)
    present = ranks.is_not_masked
    # One key per cell, segment first and a masked cell last in its segment;
    # a stable sort keeps tied cells in their order.
    key     = seg * (m + 1) + ranks.strip_mask(m)
    sorted  = key.sort_index(kind: :stable)
    first   = @bounds[seg[sorted]]           # where each sorted cell's segment starts
    local   = CArray.int64(m)
    if method == :dense
      skey = key[sorted]
      step = CArray.int64(m)
      step[] = 1
      step[1..-1] = skey[1..-1].ne(skey[0...-1]).int64 if m > 1
      run = step.cumsum.int64
      local[sorted] = run - run[first]
    else
      local[sorted] = CArray.int64(m).seq! - first
    end
    local[present.not] = UNDEF
    out.reshape(@source.elements)[perm] = local
    out
  end

  private

  # The contiguous copy every reduction works from. On a CACategoricalIterator
  # it does not exist when the classifier does not line up cell-for-cell with the value;
  # such an iterator answers the per-fiber form only, and says so here rather
  # than letting a nil surface as whatever NoMethodError it reaches first.
  def grouped
    @grouped || raise(ArgumentError, @no_flat)
  end

  # Per-segment cell counts, alongside #grouped and unavailable for the same
  # reason.
  def counts
    @elements || raise(ArgumentError, @no_flat)
  end

  # A segment scan. When the axis-group scan kernel answers in the core's data
  # type, it runs with the whole value as one grouped axis and the flat codes
  # as the single bundle; it emits in source order, so the flat result
  # reshapes straight back to the source shape. Otherwise each segment is
  # scanned by the core and scattered back.
  #
  # With no segment at all the kernel has no group to size, so it is given
  # one that no cell belongs to: every cell comes back UNDEF, as it does when
  # there are segments and a cell is in none of them.
  def scan(op)
    CArray.__name_errors_after_method__(op) { scan_answered(op) }
  end

  def scan_answered(op)
    # An empty Face has no cell to ask the core about, and nothing to scan.
    if @source.face? && @source.elements.zero?
      return op == :cumcount ? CArray.int64(*@src_shape) : blank_output(@src_shape)
    end
    answer = core_scan_answer(op)
    by_core = -> { scatter_segments(->(shape) { blank_like(answer, shape) }, widen: true) { |s| s.public_send(op) } }
    integer = CArray.__fast_paths_enabled__(:segment_scan_kernel) &&
              CAIterator.send(:integer_running?, op, @source, answer)
    return by_core.call unless integer || kernel_scans?(op, answer)
    bundle = @k > 0 ? [codes, @k, [0]]
                    : [CArray.int64(@source.elements).fill(-1), 1, [0]]
    out = scan_source.reshape(@source.elements)
                     .__scan_by_axis_groups__([0], [bundle], op)
                     .reshape(*@src_shape)
    integer ? CAIterator.send(:integer_running, out, answer, &by_core) : out
  end

  # The core's scan of one cell of the value: the scan answers in its data
  # type and Face. A scan the core refuses raises here, in the core's words.
  def core_scan_answer(op)
    (@core_scan_answer ||= {})[op] ||= CAIterator.send(:core_probe, @source).public_send(op)
  end

  # Whether the axis-group scan kernel gives the core's answer. It reads
  # an integer, float, boolean or object payload (not a complex, not a Face),
  # and answers cumsum / cumprod in float64 (an
  # object stays an object), cummax / cummin in the value's data type and
  # cumcount in int64 -- which is not the core's answer for every data type
  # (the core counts a boolean's running sum in uint64).
  def kernel_scans?(op, answer)
    return false unless CArray.__fast_paths_enabled__(:segment_scan_kernel)
    return false if @source.face? || answer.face? || @source.complex? || @source.data_type == CA_FIXLEN
    kernel_type =
      case op
      when :cumcount         then CA_INT64
      when :cumsum, :cumprod then @source.data_type == CA_OBJECT ? CA_OBJECT : CA_FLOAT64
      else @source.data_type
      end
    answer.data_type == kernel_type
  end

  # Applies the block to each segment's members in grouped order and scatters
  # the answers back to the source cells; a cell in no segment is UNDEF.
  # +blank+ builds an empty array of a given shape that can hold the answers.
  # +widen+ is for the scans: an integer running total out of range answers
  # in float64, and the result follows it. A map keeps the type it was given.
  def scatter_segments(blank, widen: false)
    out = blank.call(@src_shape)
    out[] = UNDEF
    return out if grouped.elements.zero?
    transformed = blank.call([grouped.elements])
    @k.times do |c|
      lo, hi = @bounds[c], @bounds[c + 1]
      next unless hi > lo
      answer = yield(grouped[lo...hi])
      transformed = CAIterator.send(:widen_for_running, transformed, answer) if widen
      transformed[lo...hi] = surface_for(transformed, answer)
    end
    out = CAIterator.send(:widen_for_running, out, transformed) if widen
    out.reshape(@source.elements)[perm] = transformed
    out
  end

  # A blank array for #map: of +data_type+ when one is given, otherwise of the
  # same kind as the value.
  def blank_output(shape, data_type = nil)
    data_type ? CArray.new(data_type, shape) : blank_like(@source, shape)
  end

  # An answer as +out+ can hold it. A Face goes into an object array as its
  # surface values; stored as it is, the object array would receive its
  # storage bytes.
  def surface_for(out, answer)
    return answer unless out.data_type == CA_OBJECT && answer.is_a?(CArray) && answer.face?
    answer.to_a
  end

  # A blank array of +shape+ of the same kind as +model+: its data type, or its
  # Face. A Face that holds no new value cannot be written cell by cell, so its
  # values are held as the surface objects they are.
  def blank_like(model, shape)
    if model.face? && !model.__send__(:holds_new_values?)
      CArray.new(CA_OBJECT, shape)
    else
      model.__send__(:blank_like, shape)
    end
  end

  # The values as they were when the iterator was built, in source order.
  # Every no-axis reduction works from the contiguous copy taken then; the
  # scans read @source, so a write through the source between two calls used to
  # be visible to a cumsum and not to a sum, off one iterator.
  #
  # Rebuilt rather than copied a second time: @perm is exactly the classified
  # cells and @grouped holds their values and their masks, which is everything
  # a scan reads -- a cell classified by nothing is skipped on its code, before
  # its value is looked at. So this costs nothing until a scan asks for it, and
  # nothing at all for an iterator that never scans.
  def scan_source
    @scan_source ||=
      begin
        snap = @source.template
        snap.reshape(snap.elements)[perm] = grouped
        snap
      end
  end


  # Permutation: perm[slot] = the source index whose value sits at that grouped
  # slot, read by #map / #sort_addr / the *_addr reductions.  A segment's copy
  # is the source range itself, so this is a run of consecutive indices, built
  # the first time it is asked for.  (A CACategoricalIterator sets it at
  # construction: the valid prefix of the categorical's cached sort_addr.)
  def perm
    @perm ||= CArray.int64(grouped.elements).seq!(@origin)
  end

  # The segment each source cell belongs to, -1 for a cell outside every
  # segment.  Read by #map, the scans and the weighted reductions; built the
  # first time one of them asks, since the reductions do not need it.
  def codes
    @codes ||= begin
      c = CArray.int64(@source.elements).fill(-1)
      if grouped.elements > 0
        c[@origin...(@origin + grouped.elements)] =
          CArray.segment_index(offsets: @bounds)
      end
      c
    end
  end

  # Lay a per-cell weight array out in segment-contiguous order (same layout as
  # @grouped), so wsum / wmean can pair each segment's values with its weights.
  # Weights are coerced to float64 and gathered through the same permutation
  # as the values, which carries the weight mask and leaves out the excluded
  # cells, so wg lines up with @grouped.
  # The weighted kernel reads float64 weights; the per-segment fallback hands
  # them to the core as they are, so an object weight stays exact.
  def scatter_weights(weights, as_float64 = true)
    CArray.send(:refuse_ruby_array, "wsum/wmean", "a weight array") if weights.is_a?(Array)
    layout = grouped                  # raises where only the axis: form answers
    unless weights.elements == codes.elements
      raise ArgumentError,
            "wsum/wmean: weights.elements (#{weights.elements}) != " \
            "value.elements (#{codes.elements})"
    end
    wf = as_float64 ? weights.float64 : weights
    wf = wf.reshape(wf.elements)
    # An empty index into an empty source is out of range, so take the empty
    # layout directly.
    layout.elements > 0 ? wf[perm].copy : wf[0...0].copy
  end

  # Map a per-segment index to the flat source address via the
  # permutation (grouped slot -> source index). The min/max sits at grouped slot
  # offsets[c] + local_index[c]; perm carries it back to the source. Empty
  # segments (masked local index) stay masked.
  def segment_addr(local_index)
    out = CArray.int64(@k)
    @k.times do |c|
      out[c] = local_index.is_masked[c] ? UNDEF
                                        : perm[@offsets[c] + local_index[c]]
    end
    out
  end

  # Fused per-segment weighted sum + weighted mean (one C pass over the grouped
  # copy, weights in segment order). Returns [wsum, wmean]; wmean is masked where a
  # segment has no present (value AND weight) pair. Numeric value data types only.
  def kernel_weighted(wg)
    ws = CArray.float64(@k)
    wm = CArray.float64(@k)
    grouped.send(:__reduceat_wsum_wmean__, @offsets, wg, ws, wm)
    [ws, wm]
  end

  # Per-segment weighted fallback for the value data types the kernel does not
  # read (object): delegate each segment to CArray#wsum / #wmean, answering in
  # the data type the core answers in. Empty segments take the given identity.
  def fold_weighted(op, wg, empty)
    out = CArray.new(core_reduce_type(op, CA_FLOAT64([[1.0]])), [@k])
    @k.times do |c|
      lo, hi = @bounds[c], @bounds[c + 1]
      out[c] = hi > lo ? yield(grouped[lo...hi], wg[lo...hi]) : empty
    end
    out
  end

  # The value at the first or last present cell of each segment, UNDEF for a
  # segment with none.  Every segment's position is found at once: for each
  # grouped slot, the nearest present slot at or after it (a running minimum
  # taken from the end) or at or before it (a running maximum), read at the
  # segment's first or last slot and kept when it falls inside the segment.
  # A read-only Face cannot take UNDEF cell by cell, so its answers are
  # collected segment by segment, as its other reductions are.
  #
  # The running minimum or maximum costs the same for every cell, and the
  # segment-by-segment way the same for every segment, so long segments
  # are faster one by one: from an average of about 300 cells for :first
  # and 2000 for :last (1M cells on an M2 Max).
  EDGE_KERNEL_MAX_LENGTH = { first: 300, last: 2000 }.freeze

  def edge_values(op)
    n = grouped.elements
    if n.zero? || (@source.face? && ! face_output?) || ! CArray.__fast_paths_enabled__(:segment_edge_kernel) ||
       n >= EDGE_KERNEL_MAX_LENGTH.fetch(op) * @k
      return per_segment(core_reduce_kind(op)) { |s| s.public_send(op) }
    end
    slot = CArray.int64(n).seq!
    if grouped.has_mask?
      slot[grouped.is_masked] = (op == :first) ? n : -1
    end
    lo, hi = @bounds[0...-1], @bounds[1..-1]
    if op == :first
      nearest = slot.flip.cummin.flip
      at = nearest[lo.pmin(n - 1)]
    else
      nearest = slot.cummax
      at = nearest[(hi - 1).pmax(0)]
    end
    found = at.ge(lo) & at.lt(hi)
    out = grouped[at.pmin(n - 1).pmax(0)].copy
    out[found.not] = UNDEF
    # A reduction carries no attributes, a picked value included.
    grouped.__send__(:drop_carried_attrs, out)
  end

  # The members of segment `c` as a CArray slice of the grouped copy.  An empty
  # segment (zero-width segment) yields the shared empty array — a zero-length
  # slice cannot be taken directly, and an empty array carries the same reduction
  # contract we want (identity for sum, UNDEF for ratios).
  def segment_slice(c)
    g = grouped                       # raises for a per-fiber-only iterator
    lo, hi = @bounds[c], @bounds[c + 1]
    hi > lo ? g[lo...hi] : @empty
  end

  # Single-pass reduceat moments (count / sum / min / max per segment), computed
  # once over the grouped copy and cached — the whole point of the eager copy is
  # that one scatter is followed by cheap single-pass reductions with no
  # per-segment views.  Nil for a non-numeric value data type (complex / object /
  # bool), where the monoid reductions fall back to per_segment.
  # numeric value data types the C moments kernel handles (int8..float64); bool /
  # complex / object fall back to per_segment.
  MONOID_TYPES = %i[int8 uint8 int16 uint16 int32 uint32
                    int64 uint64 float32 float64].freeze

  # Whether the C reduceat and scatter kernels read a value of +data_type+:
  # a numeric one, with the fast paths on.  They are a faster way to the
  # core's answer for each group; a development build run with
  # CARRAY_GENERAL_PATH set reduces every group by the core instead, which
  # is how the two are compared.
  def kernel_reads?(data_type = grouped.data_type)
    MONOID_TYPES.include?(data_type) && CArray.__fast_paths_enabled__(:segment_reduce_kernel)
  end

  def moments
    return @moments if defined?(@moments)
    @moments =
      if kernel_reads?
        dt     = grouped.data_type
        counts = CArray.int64(@k)
        sums   = CArray.float64(@k)
        mins   = CArray.new(dt, [@k])
        maxs   = CArray.new(dt, [@k])
        grouped.send(:__reduceat_moments__, @offsets, counts, sums, mins, maxs)
        { count: counts, sum: sums, min: mins, max: maxs }
      end
  end

  # Single-pass fused per-segment argmin / argmax (min_index / max_index),
  # cached. Nil for a non-numeric value data type (fall back to per_segment).
  def arg_minmax
    return @arg_minmax if defined?(@arg_minmax)
    @arg_minmax =
      if kernel_reads?
        mn = CArray.int64(@k)
        mx = CArray.int64(@k)
        grouped.send(:__reduceat_argminmax__, @offsets, mn, mx)
        { min: mn, max: mx }
      end
  end

  # Single-pass fused per-segment boolean all / any, cached. Nil unless the
  # value data type is boolean (fall back to per_segment, which raises like
  # CArray#all on a non-boolean).
  def all_any
    return @all_any if defined?(@all_any)
    @all_any =
      if grouped.data_type == CA_BOOLEAN && CArray.__fast_paths_enabled__(:segment_all_any_kernel)
        a = CArray.boolean(@k)
        o = CArray.boolean(@k)
        grouped.send(:__reduceat_all_any__, @offsets, a, o)
        { all: a, any: o }
      end
  end

  # The data type the core reduction `op` promotes this value to.  Asked of the
  # core itself -- a one-cell reduction of the value's type -- rather than
  # restated here, so a per-segment answer cannot drift from `CArray#<op>`
  # (`sum` on an integer promotes, `accumulate` stays, `min` / `max` keep the
  # type but a boolean widens, `prod` on an object stays an object).  A payload
  # the core refuses to fold this way raises here, with the core's own error.
  # Probes the core with a one-cell array of the value's data type and takes
  # the answer's. Asks @source rather than the grouped copy, which has the same
  # data type but does not exist on an iterator that answers only the
  # per-fiber form -- and `accumulate(axis:)`, the one axis: member that needs
  # this, is exactly the case that would have found it missing.
  def core_reduce_type(op, *args)
    kind = core_reduce_kind(op, *args)
    kind ? kind.data_type : CA_OBJECT
  end

  # The core's answer itself for the one-cell probe, or nil for a Face with no
  # cell to probe.  Its class is the one the per-segment answers come in, which
  # for a Face need not be the values' own (a CATime's spread is a CATimedelta).
  def core_reduce_kind(op, *args)
    memo = (@core_reduce_kind ||= {})
    return memo[[op, args]] if memo.key?([op, args])
    probe = CAIterator.send(:core_probe, @source)
    memo[[op, args]] = probe && probe.public_send(op, *args, axis: 1)
  end

  # Whether an output can be built by lifting one. A Face is filled by writing
  # surface values into storage, so this needs a Face that can be written
  # into; another -- a const string's records index a shared pool, a
  # categorical's codes index a vocabulary -- has no blank form to fill.
  def face_output?
    @source.face? && @source.__send__(:holds_new_values?)
  end

  # Whether the value is an integer array, whose sum and product the core
  # answers in int64 / uint64 (float64 past that range).
  def integer_payload?
    @source.integer? && ! @source.face?
  end

  # Below 2**53 every integer is a float64, and a float64 total of integers
  # whose partial totals stay below it is exact.
  EXACT_IN_FLOAT64 = 2.0 ** 53

  # The core's sum or product of an integer value, from a fused kernel's
  # float64 answer +out+.  The kernel's answer is exact while every partial
  # total stays below 2**53.  For a sum, the largest magnitude in a piece
  # times its count bounds the partial totals; for a product of integers, the
  # partial products only grow in magnitude (until a factor 0 makes them 0),
  # so the answer bounds them.  Within the bound the answer is read back in
  # the core's integer type; beyond it, the block answers piece by piece
  # through the core.
  def integer_total(op, out, min: nil, max: nil, count: nil)
    exact = if op == :sum
              (max.float64.abs.pmax(min.float64.abs) * count.float64).lt(EXACT_IN_FLOAT64).all
            else
              out.abs.lt(EXACT_IN_FLOAT64).all
            end
    exact ? out.to_type(core_reduce_type(op)) : yield
  end

  # An integer value's sum or product, each segment folded by the core: the
  # answers are integers, or floats where one is out of range, and the output
  # is float64 if any of them is.
  def per_segment_total(op)
    answers = Array.new(@k) { |c| segment_slice(c).public_send(op) }
    type = answers.all?(Integer) ? core_reduce_type(op) : CA_FLOAT64
    out = CArray.new(type, [@k])
    answers.each_with_index { |v, c| out[c] = v }
    out
  end

  # Build a length-k typed output by folding each segment's members with the
  # given reduction block.  Fallback path (order statistics, and monoids on a
  # non-numeric value data type): each segment is delegated to the same CArray
  # reduction, so the per-segment result matches `CArray#<reduction>` over that
  # segment's members — the mask carries the "insufficient present data" contract
  # with no extra code (an all-masked segment reduces like an empty one; identity-bearing
  # reductions return their identity, ratios return UNDEF).
  def per_segment(kind)
    data_type = kind.is_a?(CArray) ? kind.data_type : kind
    out = if kind.nil?
            CArray.new(CA_OBJECT, [@k])
          elsif ! (kind.is_a?(CArray) && kind.face?)
            bytes = if kind.is_a?(CArray) then kind.bytes
                    elsif data_type == @source.data_type then @source.bytes
                    else 0 end
            CArray.new(data_type, [@k], bytes: bytes)
          elsif kind.__send__(:holds_new_values?)
            # the core answered in a Face, so the output is one too:
            # CATime#min hands back a CATime::Element, which only a CATime
            # has anywhere to put
            kind.__send__(:blank_like, [@k])
          else
            # a Face that holds no new value cannot be filled, so its answers are collected
            # as the surface objects they already are
            CArray.new(CA_OBJECT, [@k])
          end
    # A member the core refuses for this Face still refuses: the segment slice is
    # the Face, so the refusal comes from there, in the core's own words.
    @k.times { |c| out[c] = yield(segment_slice(c)) }
    out
  end

  # ---- no axis: form -------------------------------------------------------

  def axis_by_core(*)
    raise NotImplementedError, "#{self.class} has no axis: form"
  end

  def axis_by_masked_copy(*)
    raise NotImplementedError, "#{self.class} has no axis: form"
  end

  def axis_counts(*)
    raise NotImplementedError, "#{self.class} has no axis: form"
  end

  def axis_mean(*)
    raise NotImplementedError, "#{self.class} has no axis: form"
  end

  def axis_moments(*)
    raise NotImplementedError, "#{self.class} has no axis: form"
  end

  def axis_order_stat(*)
    raise NotImplementedError, "#{self.class} has no axis: form"
  end

  def axis_scan(*)
    raise NotImplementedError, "#{self.class} has no axis: form"
  end

  def axis_lag(*)
    raise NotImplementedError, "#{self.class} has no axis: form"
  end

  def axis_rank_index(*)
    raise NotImplementedError, "#{self.class} has no axis: form"
  end

  def axis_hold(*)
    raise NotImplementedError, "#{self.class} has no axis: form"
  end

  def axis_map(*)
    raise NotImplementedError, "#{self.class} has no axis: form"
  end

  def axis_prod(*)
    raise NotImplementedError, "#{self.class} has no axis: form"
  end

  def axis_sum(*)
    raise NotImplementedError, "#{self.class} has no axis: form"
  end

  def axis_wsum_wmean(*)
    raise NotImplementedError, "#{self.class} has no axis: form"
  end

  # The present cells per segment a weighted reduction counts: those whose
  # value and weight are both present, as CArray#wsum / #wmean count them.
  def present_pair_count(weights, axis)
    if axis
      paired = @source.copy
      paired[weights.is_masked] = UNDEF if weights.has_mask?
      return paired.group_by_category(@cat).count_not_masked(axis: axis)
    end
    both = grouped.is_not_masked & scatter_weights(weights).is_not_masked
    both.int32.segments(offsets: @bounds).sum      # one pass, unlike count(true)
  end

  # min_count: and fill_value: on a value reduction, as a core reduction
  # takes them: a segment with fewer than min_count present values is
  # UNDEF, and fill_value then fills the UNDEF cells, those min_count made
  # and those the reduction answers for an empty segment.  Each reduction
  # is left to answer as it does; this only masks and fills its result.
  # A weighted reduction counts the cells whose value and weight are both
  # present.
  module ReductionCountAndFill
    REDUCTIONS = %i[sum accumulate max min minmax mean median percentile
                    variance stddev variancep stddevp prod wsum wmean
                    min_index max_index min_addr max_addr
                    count count_not_masked count_masked].freeze

    # A count of the mask reads every cell of the segment, as the core's does.
    def self.mask_count?(op, args)
      op == :count_not_masked || op == :count_masked ||
        (op == :count && (args.empty? || args[0].equal?(UNDEF)))
    end

    CArray.send(:define_named_methods, self, REDUCTIONS, :reduce_counted, super_block: true)

    # The segment reduction already leaves an empty segment as the core does,
    # so only a min_count asking for more is applied here.  The reduction the
    # member is made of is the block (super).
    private def reduce_counted(op, args, kw, &block)
      if op == :percentile
        return CAIterator.send(:percentile_in_form, args) { |p|
          reduce_counted_one(op, [p], kw.dup, &block)
        }
      end
      reduce_counted_one(op, args, kw, &block)
    end

    private def reduce_counted_one(op, args, kw)
      min_count  = kw.delete(:min_count)
      fill_value = kw.delete(:fill_value)
      need = CArray.__present_cells_needed_per_result_cell__(op, min_count, 0)
      result = yield(*args, **kw)
      return result if need == 0 && fill_value.nil?
      if need > 0
        present = if op == :wsum || op == :wmean
                    present_pair_count(args[0], kw[:axis])
                  elsif ReductionCountAndFill.mask_count?(op, args)
                    if kw[:axis]
                      raise NotImplementedError,
                            "#{self.class}##{op}(axis:, min_count:) is not implemented"
                    end
                    elements
                  else
                    count_not_masked(**kw)
                  end
        short = present.lt(need)
      end
      if short
        (result.is_a?(Array) ? result : [result]).each { |r| r[short] = UNDEF }
      end
      CArray.__fill_undefined_result_cells__(result, fill_value, op.to_sym)
    end
  end
  prepend ReductionCountAndFill


  # lag and strip_mask(method:) give the source's values moved or held in
  # place, so the result shows the source's attributes, as CArray#lag and
  # CArray#strip_mask(method:) do.
  prepend(Module.new do
    def lag(*args, **keywords) = @source.__send__(:carry_attrs, super)
    def strip_mask(**keywords) = @source.__send__(:carry_attrs, super)
  end)
end


class CArray
  # @overload segments(offsets:)
  #   Returns a {CASegmentIterator} that reduces `self` segment by segment,
  #   segment `c` being the cells `offsets[c]...offsets[c + 1]` in flatten
  #   order.  Cells outside `offsets[0]...offsets[-1]` belong to no segment.
  #
  #     data.segments(offsets: [0, 2, 2, 5]).sum   # one sum per segment
  #
  #   @param offsets [CArray, Array<Integer>] `k + 1` non-decreasing
  #     boundaries within `0..elements`.
  #   @return [CASegmentIterator]
  # @overload segments(lengths:)
  #   The same from the `k` segment lengths, the first segment starting at
  #   cell 0.
  #   @param lengths [CArray, Array<Integer>] one count per segment.
  #   @return [CASegmentIterator]
  # @raise [ArgumentError] for decreasing or empty offsets, a negative or
  #   masked length, segments reaching outside `self`, or unless exactly one
  #   of `offsets:` and `lengths:` is given.
  def segments(offsets: nil, lengths: nil)
    CASegmentIterator.new(self, offsets: offsets, lengths: lengths)
  end
end
