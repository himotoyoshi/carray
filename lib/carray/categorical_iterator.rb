# ----------------------------------------------------------------------------
#
#  carray/categorical_iterator.rb
#
#  CACategoricalIterator — a per-category reduction dispatcher.  `cat` (a
#  CACategorical) brings the equivalence-class classification; `value` is the
#  payload.  `value.group_by_category(cat)` lays `value` out as a
#  category-contiguous eager copy by gathering it through `cat`'s cached
#  grouping plan (the counting sort lives on the categorical, built once and
#  shared across every payload column) and offers per-category reductions off
#  `cat.reduceat_index` as segment boundaries:
#
#      grp = value.group_by_category(cat)
#      grp.max      # per-category max
#      grp.median   # order statistics share the same surface
#      grp.stddev
#
#  This is the consumer of the group_addr / reduceat_index foundation on
#  CACategorical.  Order statistics (median / percentile / quantile) cannot be
#  scattered — they need every value of a group held together — so the values
#  are materialized into contiguous blocks once, and every reduction (monoid or
#  order-stat) then folds those held blocks.
#
#  Each group is delegated to the same-named CArray reduction over that group's
#  members, so a group result equals `CArray#<reduction>` for those members and
#  the mask contract (empty / all-masked -> identity for sum/prod, UNDEF for
#  ratios) carries through unchanged.  Results are length-k CArrays aligned to
#  `cat.labels`; undefined slots are MASKED cells (never magic floats).  Output
#  data type and the empty / all-masked answer per method:
#
#      elements                     -> int64,      classified cells (incl. masked)
#      count / count_not_masked / count_masked / count(v) -> int64
#      sum                          -> value data type, empty/all-masked = 0 (identity)
#      prod                         -> float64,     empty/all-masked = 1 (identity)
#      max / min                    -> value data type, empty/all-masked = MASKED
#      mean                         -> float64,     empty/all-masked = MASKED
#      median / percentile          -> float64,     empty/all-masked = MASKED
#      variance / stddev (sample, ddof=1) -> float64, fewer than two present
#                                                   values = MASKED
#      all / any                    -> boolean (boolean value data type only)
#      labels                       -> cat.labels
#
#  Generic iteration (the escape hatch for statistics not in the named surface),
#  matching each_slab / reduce_slab: each { |members| ... } yields per category,
#  reduce { |members| ... } / reduce(init) { |acc, e| ... } folds each category
#  to one value (length-k). map (an element-wise group-wise transform back to
#  the source shape) is a later pass -- use reduce for aggregation.
#
#  prod / all / any / count(v) are per-group fallbacks (they delegate to the
#  CArray reduction per category); a fused reduceat for them is a later pass.
#
#  Names (group_by_category / CACategoricalIterator) are provisional; the
#  contract (grouped copy + offsets + labels + per-category reduction) is the
#  ground truth.
#
#  The per-column gather and the segmented reduction both run in Ruby; the
#  counting sort itself (the dominant cost) is a C kernel cached on the
#  categorical, so a wide aggregate pays it once.
#
# ----------------------------------------------------------------------------

require "carray"
require "carray/segment_iterator"

# A CAIterator over the categories of a CACategorical.  It is a
# CASegmentIterator over a category-sorted copy of the value: the value is
# gathered through the categorical's cached grouping plan, so each category
# is one contiguous segment, and every reduction without `axis:` is the
# segment reduction over that copy (one value per category, in {#labels}
# order). With few categories and a numeric value, the count / sum / min /
# max are read from the values by code instead, and the copy is gathered
# only for the reductions that need it.  This class adds the construction, the labels, and the per-fiber
# form (`axis:`), which classifies each fiber along an axis and keeps the
# other axes.
class CACategoricalIterator < CASegmentIterator

  # value : the payload CArray to reduce, one cell per categorical cell.
  # cat   : the CACategorical carrying the classification.
  #
  # Lays the value out category-contiguous by GATHERING it through the
  # categorical's cached grouping plan (the counting sort lives on `cat`, built
  # once and shared by every payload column and iterator — see
  # CACategorical's grouping-plan note). The plan gives the segment STARTS
  # (reduceat_index) and the group-major permutation (perm[slot] = source index
  # at that grouped slot, = the valid prefix of group_addr); gathering value
  # through perm is the only per-column work. Excluded cells (masked or
  # out-of-vocabulary code) are absent from perm, so they never join a group;
  # the value mask rides the gather into the grouped copy.
  def initialize(value, cat)
    @cat       = cat
    @labels    = cat.labels
    @k         = cat.labels.size
    @source     = value                              # source, kept for #cumsum etc.
    @src_shape = value.shape                        # output shape for #map
    @ndim      = 1                                  # 1-D iterator over k categories
    @shape     = [@k]

    if value.elements == cat.elements
      # Flat classifier path (backward compat): cat classifies every cell of
      # value one-to-one, so eager counting-sort gather is meaningful.  This is
      # what all no-axis reductions consume — case C (all cells collapse into k
      # buckets) plus case B interpreted flatly.
      # category_sizes IS the per-group cell counts (what #elements returns);
      # the segment STARTS are its cached exclusive prefix scan (cat.reduceat_
      # index): offsets[c] = sum of counts[0...c]. Both come off the shared
      # plan, so the counting sort is not repeated here.
      @elements = cat.category_sizes.int64
      nvalid    = counts.sum
      @offsets  = cat.send(:reduceat_index)                # cached segment STARTS (int64[k])
      @bounds   = CArray.segment_offsets(lengths: @elements)  # every boundary (int64[k+1])
      # The group-major source indices (#perm) are taken from the cached
      # group_addr when first asked for.
      @nvalid   = nvalid
      @codes    = cat.codes.reshape(cat.elements)   # flat codes view (map re-walk / weights)
      # Gather value into category-contiguous order via the cached permutation
      # and materialise (the reduceat kernels read the grouped buffer's raw ptr,
      # so it must be a contiguous entity, not the selection view); the value
      # mask rides the gather. Payload-dependent, so this is the only part
      # rebuilt per column. With no classified cell (empty / all-excluded) there
      # is nothing to gather — an empty index into an empty source is out of
      # range — so build the empty grouped buffer directly.
      #
      # With few categories, a numeric value is instead copied as it lies:
      # the count / sum / min / max read it in one pass by code (scattering
      # into one slot per category beats gathering every cell first while
      # the slots stay in cache), and the grouped copy is gathered from it
      # only when a reduction needs the categories contiguous. Either way
      # the iterator holds the values as they were when it was built.
      flat = value.reshape(value.elements)
      if @k <= SCATTER_CATEGORIES_MAX && kernel_reads?(value.data_type)
        @as_built = flat.copy
        @empty    = @as_built[0...0]
      else
        @grouped  = nvalid > 0 ? flat[perm].copy : flat[0...0].copy
        @empty    = @grouped[0...0]       # an empty category is the values' own kind
      end
    else
      # Shape mismatch: only per-fiber axis: dispatch could still work.  With a
      # 1-D value there is no fiber structure to broadcast into, so a mismatch
      # is unrecoverable (preserves the old strict check).  For higher-rank
      # value, defer validation to reduce time — check only that cat.ndim fits
      # one of the 3 axis: cases;
      # A no-axis reduce has no grouped buffer to work from. The reason is
      # recorded here and raised from wherever one is asked for, so what
      # surfaces names the mismatch instead of being whatever NoMethodError
      # the nil produced first.
      mismatch = "group_by_category: value.elements (#{value.elements}) != " \
                 "cat.elements (#{cat.elements})"
      if value.ndim == 1 ||
         ! [1, value.ndim - 1, value.ndim].include?(cat.ndim)
        raise ArgumentError,
              mismatch +
              (value.ndim == 1 ? "" :
                ". For per-fiber reduce use `.sum(axis: k)`; cat.ndim=" \
                "#{cat.ndim} must be 1 (case A), #{value.ndim} (case B), " \
                "or #{value.ndim - 1} (band-only) for h.ndim=#{value.ndim}.")
      end
      @no_flat = mismatch + ". This iterator answers only the per-fiber form, " \
                 "`.<reduce>(axis: k)`."
    end
    self
  end

  # The most categories for which the count / sum / min / max are read by
  # scattering the values by code rather than through the grouped copy.
  SCATTER_CATEGORIES_MAX = 4096

  # @overload labels
  #   Returns the category vocabulary the results are aligned to.
  #   @return [Array]
  attr_reader :labels

  # @overload ngroups
  #   Returns the number of groups (= `labels.size`); the length of every
  #   per-group result CArray the reductions return.
  #   @return [Integer]
  def ngroups
    @k
  end

  # Group-vocabulary alias for {#elements}; reads naturally next to
  # {#ngroups} and mirrors `CACategorical#category_sizes`.
  alias group_sizes elements

  # @overload inspect
  #   Returns a compact one-line summary — the group count, the label
  #   vocabulary, and the per-group cell counts — instead of dumping the
  #   internal grouped/value/codes buffers.
  #   @return [String]
  def inspect
    # An iterator that answers only the per-fiber form has no per-category
    # counts to show. Saying so beats both raising -- inspect is what you
    # reach for when something is already puzzling -- and printing an empty
    # list, which reads as a grouping that classified nothing.
    tail = @elements ? "elements=#{@elements.to_a.inspect}" : "per-fiber only"
    "#<#{self.class} ngroups=#{@k} labels=#{@labels.inspect} #{tail}>"
  end

  # ---- the per-fiber form ---------------------------------------------------
  #
  # These reductions also take `axis:` on a categorical.  Without it each is
  # the CASegmentIterator reduction of the same name, over the category-sorted
  # copy: one value per category, in {#labels} order.
  #
  # @!method accumulate(axis: nil)
  #   @overload accumulate
  #     The per-category form: {CASegmentIterator#accumulate}, one value per category.
  #   @overload accumulate(axis:)
  #     Per-fiber per-category in-type sums along `axis`.  Output shape =
  #     `[K, ...source.shape without axis]`.
  #     @param axis [Integer] reduce axis of the source value.
  #     @return [CArray]
  # @!method count(*args, axis: nil)
  #   @overload count
  #     The per-category form: {CASegmentIterator#count}, one value per category.
  #   @overload count(axis:)
  #     No-arg + axis: = per-fiber per-category count_not_masked (shape [K, ...band]).
  #     `count(v, axis:)` (value equality) and `count(UNDEF, axis:)` are not
  #     implemented; use them without `axis:`.
  #     @param axis [Integer]
  #     @return [CArray]
  # @!method count_masked(axis: nil)
  #   @overload count_masked
  #     The per-category form: {CASegmentIterator#count_masked}, one value per category.
  #   @overload count_masked(axis:)
  #     Not implemented; call it without `axis:`.
  #     @param axis [Integer]
  #     @return [CArray]
  # @!method count_not_masked(axis: nil)
  #   @overload count_not_masked
  #     The per-category form: {CASegmentIterator#count_not_masked}, one value per category.
  #   @overload count_not_masked(axis:)
  #     Per-fiber per-category count of present (non-masked) values along `axis`
  #     (int64, shape [K, ...band]).  Empty cells are `0`.
  #     @param axis [Integer]
  #     @return [CArray]
  # @!method max(axis: nil)
  #   @overload max
  #     The per-category form: {CASegmentIterator#max}, one value per category.
  #   @overload max(axis:)
  #     Per-fiber per-category maxima along `axis` (h's data type, masked where empty).
  #     @param axis [Integer]
  #     @return [CArray]
  # @!method mean(axis: nil)
  #   @overload mean
  #     The per-category form: {CASegmentIterator#mean}, one value per category.
  #   @overload mean(axis:)
  #     Per-fiber per-category means (float64, empty group cells MASKED).
  #     @param axis [Integer]
  #     @return [CArray]
  # @!method min(axis: nil)
  #   @overload min
  #     The per-category form: {CASegmentIterator#min}, one value per category.
  #   @overload min(axis:)
  #     Per-fiber per-category minima along `axis` (h's data type, masked where empty).
  #     @param axis [Integer]
  #     @return [CArray]
  # @!method minmax(axis: nil)
  #   @overload minmax
  #     The per-category form: {CASegmentIterator#minmax}, one value per category.
  #   @overload minmax(axis:)
  #     Per-fiber `[min_ca, max_ca]` along `axis` (each shape [K, ...band], h's data type,
  #     empty group cells MASKED).  Ruby Array of two CArrays, not stacked.
  #     Both come from one kernel run.
  #     @param axis [Integer]
  #     @return [Array<CArray>]
  # @!method prod(axis: nil)
  #   @overload prod
  #     The per-category form: {CASegmentIterator#prod}, one value per category.
  #   @overload prod(axis:)
  #     Per-fiber per-category products (float64, shape [K, ...band]).  Empty
  #     group cells `1.0` (identity).
  #     @param axis [Integer]
  #     @return [CArray]
  # @!method stddevp(axis: nil)
  #   @overload stddevp
  #     The per-category form: {CASegmentIterator#stddevp}, one value per category.
  #   @overload stddevp(axis:)
  #     Per-fiber per-category population stddev (float64, empty group cells MASKED).
  #     @param axis [Integer]
  #     @return [CArray]
  # @!method sum(axis: nil)
  #   @overload sum
  #     The per-category form: {CASegmentIterator#sum}, one value per category.
  #   @overload sum(axis:)
  #     Returns per-category sums per fiber along `axis`.  Cat may be 1-D (case
  #     A, broadcasts across band axes), same rank as source (case B, per-fiber
  #     independent classifier), or one rank less (band-only, constant along
  #     reduce axis).  Output shape = `[K, ...source.shape without axis]`.
  #     @param axis [Integer] reduce axis of the source value.
  #     @return [CArray]
  # @!method wmean(weights, axis: nil)
  #   @overload wmean
  #     The per-category form: {CASegmentIterator#wmean}, one value per category.
  #   @overload wmean(weights, axis:)
  #     Per-fiber per-category weighted mean along `axis`.  Same weights-shape
  #     contract as {#wsum} (weights.shape == source.shape).  Empty cell → MASKED;
  #     a present cell whose weights sum to zero → UNDEF, as CArray#wmean.
  #     @param weights [CArray]
  #     @param axis [Integer]
  #     @return [CArray]
  # @!method wsum(weights, axis: nil)
  #   @overload wsum
  #     The per-category form: {CASegmentIterator#wsum}, one value per category.
  #   @overload wsum(weights, axis:)
  #     Per-fiber per-category weighted sum along `axis`.  `weights` must have
  #     shape == source.shape (rev3 requires explicit broadcast; wrap 1-D or
  #     band-shape weights via `.broadcast_to(*source.shape)` at the call site).
  #     Empty group cell → `0.0` (identity).  Mask contract: cell contributes iff
  #     value AND weight are present.
  #     @param weights [CArray]
  #     @param axis [Integer]
  #     @return [CArray]

  private

  # Both are built with the grouping plan, and only on the flat path; the
  # per-fiber form has neither and must not build a segment's.
  # Group-major source indices = the valid prefix of the cached group_addr.
  # With no classified cell the prefix is empty (and slicing a length-0
  # group_addr would be out of range), so take the empty permutation directly.
  def perm
    if @nvalid && ! @perm
      @perm = @nvalid > 0 ? @cat.group_addr[0...@nvalid] : CArray.int64(0)
    end
    @perm
  end

  def codes
    @codes
  end

  # With few categories the grouped copy is gathered from the values as
  # built, the first time a reduction asks for it.
  def grouped
    if @as_built && ! @grouped
      @grouped = @nvalid > 0 ? @as_built[perm].copy : @as_built[0...0].copy
    end
    super
  end

  def kernel_reads?(data_type = (@as_built || grouped).data_type)
    super(data_type)
  end

  # With few categories the count / sum / min / max come from one pass over
  # the values as built, each cell added to the slot of its code; a cell
  # whose value or code is masked, or whose code names no category, is in
  # no slot, as it is in no segment of the grouped copy.
  def moments
    return @moments if defined?(@moments)
    return super unless @as_built && kernel_reads?
    counts = CArray.int64(@k)
    sums   = CArray.float64(@k)
    mins   = CArray.new(@as_built.data_type, [@k])
    maxs   = CArray.new(@as_built.data_type, [@k])
    @as_built.__send__(:__fiber_scatter_moments__, @codes, 0, @k, counts, sums, mins, maxs)
    @moments = { count: counts, sum: sums, min: mins, max: maxs }
  end

  # Axis-aware count of present cells. Counting how many cells fall in a
  # group does not look at what is in them. An integer or float payload goes
  # through the fused moments kernel, which counts in the same pass that
  # sums. Any other payload -- complex, boolean, object, a Face -- the kernel
  # refuses, for an answer that never depended on the payload, so it is
  # counted from the codes and the value's mask, one group at a time.
  def axis_counts(axis, op)
    h = @source
    return axis_moments(axis, op)[:count] if kernel_reads?(h.data_type)
    axis = checked_axis(axis, op)
    full_c  = resolve_axis_codes(@cat.codes, h.shape, axis)
    band    = h.shape.dup; band.delete_at(axis)
    out     = CArray.int64(*([@k] + band))
    present = h.has_mask? ? h.is_not_masked : nil
    slot    = [nil] * (band.size + 1)
    @k.times do |c|
      # a masked code belongs to no group, and eq yields UNDEF there
      belongs = full_c.eq(c)
      belongs = belongs.strip_mask(false) if belongs.has_mask?
      belongs = belongs & present if present
      slot[0] = c
      # a boolean sums to a count without widening the whole array first
      out[*slot] = belongs.sum(axis: axis)
    end
    out
  end

  # Axis-aware moments (count / sum / min / max) via the fused per-fiber
  # scatter-reduce C kernel.  Returns
  # `{count: <int64>, sum: <float64>, min: <h's type, masked>, max: <h's type, masked>}`,
  # all shape [K, ...band].
  #
  # Read fresh on every call, deliberately.  It used to be kept per axis, and
  # since the rest of the axis: family (prod, the variance family, wsum /
  # wmean) reads the source when asked, half of the family answered about the
  # values as they were and half about the values as they are.  Writing
  # through another view of the source between two calls got you a mean of 2.0
  # beside a variance of 4704.5 for the same cell, which is not a pair any
  # data can produce.  The axis: path materialises nothing else, so holding
  # this one thing was the odd choice; a caller who wants a fused kernel's
  # four answers shares them by keeping the result.
  def axis_moments(axis, op)
    return axis_moments_by_core(axis, op) unless kernel_reads?(@source.data_type)
    h = @source
    axis = checked_axis(axis, op)
    band = h.shape.dup; band.delete_at(axis)
    return band_only_moments(h, axis, band, op) if band_only?(@cat.codes, h.shape, axis)
    codes_h_shape = resolve_axis_codes(@cat.codes, h.shape, axis)
    out_shape     = [@k] + band
    counts        = CArray.int64(*out_shape)
    sums          = CArray.float64(*out_shape)
    mins          = CArray.new(h.data_type, out_shape, bytes: h.bytes)
    maxs          = CArray.new(h.data_type, out_shape, bytes: h.bytes)
    h.__send__(:__fiber_scatter_moments__, codes_h_shape, axis, @k,
               counts, sums, mins, maxs)
    {count: counts, sum: sums, min: mins, max: maxs}
  end

  # The classifier is band-only, as resolve_axis_codes decides it (case A
  # wins when both shapes fit).
  def band_only?(codes, h_shape, axis)
    band = h_shape.dup; band.delete_at(axis)
    !band.empty? && codes.shape == band && codes.shape != [h_shape[axis]]
  end

  # Moments for a band-only classifier. Every cell of a fiber has the same
  # code, so a fiber falls into one group whole: the core's own reductions
  # along the axis answer for it, and each answer is placed in its code's
  # row. A fiber whose code is masked belongs to no group. A group no fiber
  # falls in, or one whose fibers are all masked, has count 0, sum 0.0 and
  # masked min and max, as the fused kernel leaves it. Only the answers the
  # caller reads are computed; each is a pass of its own here, where the
  # kernel had all four from one.
  BAND_ONLY_KEYS = { sum: [:sum], mean: [:sum, :count], min: [:min],
                     max: [:max], minmax: [:min, :max] }.freeze
  Ractor.make_shareable(BAND_ONLY_KEYS)
  private_constant :BAND_ONLY_KEYS

  def band_only_moments(h, axis, band, op)
    nb      = band.inject(1, :*)
    shape   = [@k] + band
    codes   = @cat.codes
    valid   = codes.lt(@k).flatten
    valid   = valid.strip_mask(false) if valid.has_mask?
    addr    = (codes.value.int64.flatten * nb + CArray.int64(nb).seq)[valid]
    out     = {}
    BAND_ONLY_KEYS.fetch(op, [:count]).each do |key|
      res = case key
            when :count then CArray.int64(*shape)
            when :sum   then CArray.float64(*shape)
            else             CArray.new(h.data_type, shape, bytes: h.bytes).tap { |a| a[] = UNDEF }
            end
      per_fiber = case key
                  when :count then h.count_not_masked(axis: axis)
                  when :sum   then h.sum(axis: axis)
                  when :min   then h.min(axis: axis)
                  when :max   then h.max(axis: axis)
                  end
      res.reshape(@k * nb)[addr] = per_fiber.flatten[valid]
      out[key] = res
    end
    out
  end

  # Axis-aware sum: the moments sum is the core fold in float64 (an empty
  # group cell carries identity 0.0).  An integer value's sum is read back in
  # the core's integer type where that is exact, and folded by the core
  # otherwise (integer_total).
  def axis_sum(axis)
    sums = axis_moments(axis, :sum)[:sum]
    return sums unless integer_payload?
    mm = axis_moments(axis, :minmax)
    integer_total(:sum, sums, min: mm[:min], max: mm[:max],
                              count: axis_moments(axis, :mean)[:count]) {
      axis_by_core(axis, :sum)
    }
  end

  # Axis-aware mean: sums / counts (float64); empty group cells (count=0) MASKED.
  # Matches flat #mean per fiber.
  def axis_mean(axis)
    return axis_by_core(axis, :mean) unless kernel_reads?(@source.data_type)
    m   = axis_moments(axis, :mean)
    cnt = m[:count]
    out = m[:sum] / cnt.float64      # count 0 -> NaN
    out[cnt.eq(0)] = UNDEF           # empty / all-masked -> MASKED
    out
  end

  # Axis-aware reduction by masked copy — Ruby-level per-c mask, then delegate
  # to the source's own axis-aware kernel, so the core contract for `op` rides
  # unchanged.  Used by the variance family (a centred two-pass numeric
  # aggregate, hitting the same ε-close kernel per (group, axis) that
  # CArray#variance uses) and by `accumulate` (whose in-type wrapping fold has
  # no float64 moment to read it off).  Order (median / percentile / quantile)
  # is genuinely order-statistical (needs a sort per group) and remains
  # deferred.
  #
  # Cost: K axis-reductions over an h-shaped local (most cells masked away for
  # each c) — bounded by K, typically small.  A fused per-fiber variance
  # kernel is a natural follow-on if bench demands it.
  def axis_by_masked_copy(axis, op, out_data_type = core_reduce_type(op))
    return axis_by_core(axis, op) if @source.face?
    h = @source
    axis = checked_axis(axis, op)
    full_c    = resolve_axis_codes(@cat.codes, h.shape, axis)
    band      = h.shape.dup; band.delete_at(axis)
    out       = CArray.new(out_data_type, [@k] + band)
    slot_idx  = [nil] + [nil] * band.size    # placeholder; c fills slot 0
    codes_bad = full_c.has_mask? ? full_c.is_masked : nil
    @k.times do |c|
      # Boolean of cells that DO belong to group c (with codes present).  On
      # any masked codes cell the codes.eq(c) result carries UNDEF, which
      # naturally reads as "not in group c" for our exclusion purpose.
      in_c = full_c.eq(c)
      exclude = in_c.not
      exclude = exclude | codes_bad if codes_bad
      h_local = h.mask_where(exclude)
      slice = h_local.__send__(op, axis: axis)   # band shape, mask carries n<contract
      slot_idx[0] = c
      out[*slot_idx] = slice
    end
    out
  end

  # The axis: reductions for a value the fused kernels cannot read (boolean,
  # object, a Face): each group's cells are reduced by the core's own
  # reduction along the axis and the answers stacked, so the data type, the
  # refusals and the empty-group answer are the core's -- a time column's mean
  # is a time, its sum is refused, an empty group's sum is the identity.
  # Classified along the axis (case A), a group is its positions on the axis,
  # taken by index; otherwise its cells are kept by masking the rest of a copy.
  # A read-only Face's answers (a const string's records index a pool of
  # their own) cannot be put together, so they are collected as the surface
  # values they are, as the flat form does.  Over a 1-D value each group
  # reduces to one cell, kept as a 1-element array so the answers stack.
  def axis_by_core(axis, op, *args)
    h    = @source
    axis = checked_axis(axis, op)
    flat = (h.ndim == 1)
    groups  = (0...[@k, 1].max).map { |c| group_cells(h, axis, c, @k.zero?) }
    answers = groups.map do |g|
      flat ? g.__send__(op, *args, axis: axis, keep_axis: true)
           : g.__send__(op, *args, axis: axis)
    end
    if answers.first.face? && !answers.first.__send__(:holds_new_values?)
      answers = answers.map { |a| CArray.object(*a.shape) { a.to_a } }
    end
    joined = CArray.send(:integer_total_join_type, answers)
    out = flat ? CArray.concatenate(answers, data_type: joined)
               : CArray.stack(answers, axis: 0, data_type: joined).copy
    @k.zero? ? out[0...0, *([nil] * (out.ndim - 1))].copy : out
  end

  def axis_moments_by_core(axis, op)
    BAND_ONLY_KEYS.fetch(op, [:count]).to_h do |key|
      [key, axis_by_core(axis, key == :count ? :count_not_masked : key)]
    end
  end

  def group_cells(h, axis, c, none)
    codes = @cat.codes
    # Classified along the axis, a group is taken by index; the general way,
    # masking the rest of a copy, gives the same cells.
    if codes.shape == [h.shape[axis]] && CArray.__fast_paths_enabled__(:categorical_group_by_index)
      sel = none ? CArray.boolean(codes.elements) { false } : codes.eq(c)
      sel = sel.strip_mask(false) if sel.has_mask?
      idx = [nil] * h.ndim
      idx[axis] = sel.where
      h[*idx]
    else
      full_c  = resolve_axis_codes(codes, h.shape, axis)
      exclude = none ? CArray.boolean(*h.shape) { true } : full_c.eq(c).not
      exclude = exclude | full_c.is_masked if full_c.has_mask?
      # a copy with the rest masked, which a read-only Face also gives
      h.mask_where(exclude)
    end
  end
  private :axis_by_core, :axis_moments_by_core, :group_cells

  # A running statistic along an axis, for a categorical that classifies the
  # positions along it (case A): each cell holds its group's running value up
  # to it along the axis, per fiber. The answer is the core's, as the flat
  # form's is; the kernel runs when it answers in the core's data type, and
  # otherwise each group's positions are scanned by the core along the axis.
  # Read when called, as the other axis: members are.
  def axis_scan(op, axis)
    h    = @source
    axis = checked_axis(axis, op)
    classified_along!(op, axis)
    answer = core_scan_answer(op)
    by_core = lambda do
      each_group_along(axis, ->(shape) { blank_like(answer, shape) }) do |g|
        g.public_send(op, axis: axis)
      end
    end
    integer = CArray.__fast_paths_enabled__(:segment_scan_kernel) &&
              CAIterator.send(:integer_running?, op, h, answer)
    return by_core.call unless integer || kernel_scans?(op, answer)
    bundle = @k > 0 ? [@cat.codes, @k, [axis]]
                    : [CArray.int64(h.shape[axis]).fill(-1), 1, [axis]]
    out = h.__scan_by_axis_groups__([axis], [bundle], op)
    integer ? CAIterator.send(:integer_running, out, answer, &by_core) : out
  end

  # #lag along an axis (case A): each group's positions along the axis, every
  # other axis kept, lagged along it, so a lag never reaches another group.
  def axis_lag(n, axis)
    axis = checked_axis(axis, :lag)
    classified_along!(:lag, axis)
    each_group_along(axis, ->(shape) { blank_like(@source, shape) }) do |g|
      g.lag(n, axis: axis)
    end
  end

  # #strip_mask(method:) along an axis (case A): each group's positions along
  # the axis filled along it, fiber by fiber.
  def axis_hold(method, axis)
    axis = checked_axis(axis, :strip_mask)
    classified_along!(:strip_mask, axis)
    each_group_along(axis, ->(shape) { blank_like(@source, shape) }) do |g|
      g.strip_mask(method: method, axis: axis)
    end
  end

  # #rank_index along an axis (case A): each group's positions along the axis
  # ranked along it, fiber by fiber.
  def axis_rank_index(axis, **kw)
    axis = checked_axis(axis, :rank_index)
    classified_along!(:rank_index, axis)
    each_group_along(axis, ->(shape) { CArray.int64(*shape) }) do |g|
      g.rank_index(axis: axis, **kw)
    end
  end

  # #map along an axis (case A): the block receives each group's positions
  # along the axis, every other axis kept, and its answer goes back to them.
  def axis_map(axis, data_type, &block)
    axis = checked_axis(axis, :map)
    classified_along!(:map, axis)
    each_group_along(axis, ->(shape) { blank_output(shape, data_type) }, &block)
  end

  # Yields each group's positions along +axis+ as a view of the value and
  # writes the block's answer back to them; a position in no group is UNDEF.
  def each_group_along(axis, blank)
    h   = @source
    out = blank.call(h.shape)
    out[] = UNDEF
    @k.times do |c|
      sel = @cat.codes.eq(c)
      sel = sel.strip_mask(false) if sel.has_mask?
      next if sel.count(true).zero?
      idx = [nil] * h.ndim
      idx[axis] = sel.where
      answer = yield(h[*idx])
      out = CAIterator.send(:widen_for_running, out, answer)
      out[*idx] = surface_for(out, answer)
    end
    out
  end

  # A running value or a transform along an axis follows the positions along
  # it, so the categorical has to classify those positions.
  def classified_along!(op, axis)
    n = @source.shape[axis]
    return if @cat.codes.shape == [n]
    raise ArgumentError,
          "#{op}(axis: #{axis}): needs a categorical that classifies the " \
          "positions along axis #{axis} (shape [#{n}]); got shape " \
          "#{@cat.codes.shape.inspect}"
  end
  private :axis_scan, :axis_lag, :axis_rank_index, :axis_hold, :axis_map, :each_group_along, :classified_along!

  # Axis-aware wsum + wmean fused (single kernel call, both outputs).  Returns
  # [wsum_ca, wmean_ca].  Weights must match source shape exactly (explicit
  # broadcast on the call site for 1-D or band-shape weights).  A cell
  # contributes iff its value AND its weight are present.
  def axis_wsum_wmean(weights, axis, op)
    h = @source
    axis = checked_axis(axis, op)
    unless weights.is_a?(CArray) && weights.shape == h.shape
      raise ArgumentError,
            "#{op}(axis: #{axis}): weights.shape " \
            "#{weights.respond_to?(:shape) ? weights.shape.inspect : weights.class} " \
            "must equal source.shape #{h.shape.inspect}. Wrap 1-D / band-shape " \
            "weights via `.broadcast_to(*source.shape)` before passing."
    end
    return weighted_by_core(weights, axis) unless kernel_reads?(h.data_type)
    codes_h_shape = resolve_axis_codes(@cat.codes, h.shape, axis)
    weights_f64   = weights.data_type == CA_FLOAT64 ? weights : weights.float64
    band          = h.shape.dup; band.delete_at(axis)
    ws_out        = CArray.float64(*([@k] + band))
    wm_out        = CArray.float64(*([@k] + band))
    h.__send__(:__fiber_scatter_wsum_wmean__, codes_h_shape, weights_f64,
               axis, @k, ws_out, wm_out)
    products, unsigned = h.send(:integer_weighted_products, weights) if op == :wsum
    if products
      ws_out = CArray.send(:integer_weighted_total,
                           products.group_by_category(@cat).sum(axis: axis), unsigned)
    end
    [ws_out, wm_out]
  end

  # wsum and wmean of each group by the core: the group's cells of the value
  # and of the weights, each other cell masked, reduced along the axis.
  def weighted_by_core(weights, axis)
    h = @source
    %i[wsum wmean].map do |op|
      answers = (0...[@k, 1].max).map do |c|
        group_cells(h, axis, c, @k.zero?)
          .public_send(op, group_cells(weights, axis, c, @k.zero?), axis: axis)
      end
      out = CArray.stack(answers, axis: 0, data_type: CArray.send(:integer_total_join_type, answers)).copy
      @k.zero? ? out[0...0, *([nil] * (out.ndim - 1))].copy : out
    end
  end
  private :weighted_by_core

  # Axis-aware prod: dedicated kernel (identity 1.0, separate from moments to
  # avoid conflating with sum's zero-identity memset).
  def axis_prod(axis)
    return axis_by_core(axis, :prod) unless kernel_reads?(@source.data_type)
    h = @source
    axis = checked_axis(axis, :prod)
    codes_h_shape = resolve_axis_codes(@cat.codes, h.shape, axis)
    band          = h.shape.dup; band.delete_at(axis)
    out           = CArray.float64(*([@k] + band))
    h.__send__(:__fiber_scatter_prod__, codes_h_shape, axis, @k, out)
    return out unless integer_payload?
    integer_total(:prod, out) { axis_by_core(axis, :prod) }
  end

  # Broadcast `codes` to `h_shape` by the 3-case positional rule.
  # Returns a broadcast view of codes at h_shape (or codes itself for case B).
  # Raises ArgumentError with a message that enumerates all 3 accepted shapes.
  # The axis of an axis: reduction, normalised against the source: a
  # negative axis counts from the end, as everywhere else.
  def checked_axis(axis, op)
    @source.normalize_axis(axis, op.to_s)
  end

  def resolve_axis_codes(codes, h_shape, axis)
    ndim = h_shape.size
    band = h_shape.dup; band.delete_at(axis)
    # Chosen by shape, not by rank. For a 2-D source the case A shape and the
    # band-only shape are both rank 1, so choosing by rank took case A every
    # time and band-only could never be reached there -- while the refusal
    # went on to list the very shape it was refusing among the ones it
    # accepts. When both fit, which a square source makes possible, case A
    # wins: classifying along the reduce axis is the reading that holds at
    # every rank.
    case
    when codes.shape == [h_shape[axis]]                      # case A
      view_shape = Array.new(ndim, 1); view_shape[axis] = h_shape[axis]
      codes.reshape(*view_shape).broadcast_to(*h_shape)
    when codes.shape == h_shape                              # case B
      codes
    when codes.shape == band                                 # band-only
      view_shape = h_shape.dup; view_shape[axis] = 1
      codes.reshape(*view_shape).broadcast_to(*h_shape)
    else
      axis_shape_mismatch!(codes.shape, h_shape, axis, band)
    end
  end

  def axis_shape_mismatch!(cat_shape, h_shape, axis, band)
    # No method name: the one place that resolves this serves sum, mean, min,
    # max, count and the rest alike, and naming one of them would be wrong for
    # the others. The backtrace says which was called.
    raise ArgumentError,
          "group_by_category (axis: #{axis}): cat.shape=#{cat_shape.inspect} " \
          "does not fit any of the 3 accepted forms for h.shape=#{h_shape.inspect}: " \
          "case A cat.shape=[#{h_shape[axis]}], " \
          "case B cat.shape=#{h_shape.inspect}, " \
          "band-only cat.shape=#{band.inspect}."
  end

  # median / percentile along an axis: the core's own order statistic of each
  # group's cells, stacked -- the axis_by_core path, one core call per group.
  def axis_order_stat(axis, op, *args)
    axis_by_core(axis, op, *args)
  end
end


class CArray
  # @overload group_by_category(cat)
  #   Returns a {CACategoricalIterator} that reduces `self` (the payload)
  #   per category of `cat`.  Requires `self.elements == cat.elements`.
  #   @param cat [CACategorical] the classifier.
  #   @return [CACategoricalIterator]
  #   @raise [TypeError] when `cat` is not a CACategorical.
  #   @raise [ArgumentError] when element counts differ.
  def group_by_category(cat)
    unless cat.is_a?(CACategorical)
      raise TypeError,
            "group_by_category: expects a CACategorical (got #{cat.class}); " \
            "classify the values first with .categorize"
    end
    CACategoricalIterator.new(self, cat)
  end

  # @overload group_by_run
  #   Segments `self` into maximal runs of consecutive non-masked cells and
  #   returns a {CACategoricalIterator} that reduces each run as one category,
  #   ordered by position.  The run boundary is the mask: a masked cell belongs
  #   to no run and breaks any run across it.  State what separates runs (the
  #   "background") by masking before the call — e.g. `ca.mask_where(:le, 0)`
  #   makes non-positive cells background without mutating `ca`.  A series with
  #   no present cell yields zero groups rather than raising.  1-D only.
  #
  #   ```ruby
  #   prec = CA_FLOAT64([1,2,2,2,0,0,0,2,1,2,0,0,0,3,2,3,2,1,0,0,0])
  #   grp  = prec.mask_where(:le, 0).group_by_run
  #   grp.sum     # => [7.0, 5.0, 11.0]   per-run accumulation
  #   grp.count   # => [4, 3, 5]          per-run length
  #   grp.each { |members| ... }          # each run as a CArray
  #   ```
  #
  #   The run categories are labelled by their 0-based run index, so
  #   `grp.labels` is `[0, 1, ...]` in position order.
  #
  #   @return [CACategoricalIterator] one category per run, in order.
  #   @raise [ArgumentError] when `self` is not 1-D.
  def group_by_run
    raise ArgumentError, "group_by_run: 1-D only (got #{ndim}-D)" unless ndim == 1
    if elements == 0
      code = CArray.int64(0)
    else
      present = is_not_masked
      edge    = present & present.shift(1).not   # rising edge = run start
      # a boolean cumsum counts in uint64, exactly
      code    = edge.cumsum.int64 - 1               # 0-based run index per cell
      code[present.not] = UNDEF                  # masked cells join no run
    end
    # categorize turns the dense run indices into the run categories: it derives
    # the label vocabulary and folds an all-masked (dry) series to zero groups
    # on its own, so no explicit run count is needed here. code is monotonic (a
    # cumsum), so categorize's first-appearance order is already run order and
    # sort_labels would be a no-op.
    group_by_category(code.categorize)
  end
end
