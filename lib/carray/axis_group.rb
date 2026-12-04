#  Axis-group reduction surface.  A grid array is classified BY ITS AXIS
#  COORDINATES and reduced per group (grouped reduction over axis coordinates,
#  with no scale-attached axis).  This file holds the value-independent metadata
#  layers; the apply hot path (`[]` type gate + CAGroupIterator + :group
#  reduce driving) is C-level (ext/ca_group_iter.c, ext/carray_access.c).
#
#  The per-axis classifier is CACategorical (carray/categorical.rb): dense
#  integer codes (its storage parent) + a label vocabulary.  A rank-N
#  categorical (an N-D codes map, e.g. a [nlon,nlat] prefecture map) consumes N
#  source axes and collapses them into ONE group axis.  Construction is Ruby
#  (`keys.categorize`); it is not the apply hot path.
#
#  Two metadata layers built here:
#
#    CAAxisGroup    -- spec built by `value.axis_group(cat_or_nil, ...)`: slot
#                    position = axis, a CACategorical slot is a group axis,
#                    nil = band (held) axis.  The value is a SHAPE TEMPLATE only
#                    (rank + axis lengths), value-independent so one spec serves
#                    many arrays.
#    CArray::GroupLabels  -- lazy, factorized label view returned by g.labels.

# ----------------------------------------------------------------------------
#  CAAxisGroup -- value-independent grouping spec.
# ----------------------------------------------------------------------------
class CAAxisGroup

  # Built from CArray#axis_group.  `value` is the shape template; `slots` is the
  # raw slot list (CACategorical or nil per slot).
  def initialize(value, slots)
    ndim  = value.ndim
    shape = value.shape
    meta  = []
    cursor = 0

    slots.each do |slot|
      case slot
      when nil
        if cursor >= ndim
          raise IndexError,
                "axis_group: too many slots for ndim #{ndim}"
        end
        meta << { kind: :band, axis: cursor, len: shape[cursor] }
        cursor += 1
      when CACategorical
        rank = slot.ndim
        if cursor + rank > ndim
          raise IndexError,
                "axis_group: categorical of rank #{rank} at axis #{cursor} " \
                "exceeds ndim #{ndim}"
        end
        consumed = (cursor...cursor + rank).to_a
        consumed.each_with_index do |a, j|
          if slot.shape[j] != shape[a]
            raise IndexError,
                  "axis_group: categorical axis #{j} length #{slot.shape[j]} " \
                  "!= source axis #{a} length #{shape[a]}"
          end
        end
        meta << { kind: :group, axes: consumed, k: slot.labels.size,
                  codes: slot.codes, labels: slot.labels }
        cursor += rank
      else
        raise TypeError,
              "axis_group: slot must be a CACategorical or nil " \
              "(got #{slot.class})"
      end
    end

    unless cursor == ndim
      raise IndexError,
            "axis_group: slots cover #{cursor} of #{ndim} axes; all axes must " \
            "be given explicitly (no trailing omission / implicit nil fill)"
    end

    @ndim           = ndim
    @slot_meta      = meta.freeze
    freeze
  end

  attr_reader :ndim

  # Number of output slots (= number of slots in the spec; each slot is one
  # output axis before any band reduction).
  def nslots
    @slot_meta.size
  end

  # @!visibility private
  def slot_meta
    @slot_meta
  end

  # Build the reduction plan for the kernel.  `fused` is the list of band SLOT
  # positions to fold into the statistic (= integer axes given alongside
  # :group).  Returns
  #   [group_axes, bundles, group_dims, perm, squeeze]
  # where
  #   group_axes : ascending source axes handed to the kernel as the slab.
  #   bundles    : [codes, k, consumed_axes] per effective group slot (slot
  #                order); a fused band slot becomes a k=1 all-zero bundle.
  #   group_dims : the effective group dims (slot order) to reshape the leading
  #                K_total axis into.
  #   perm       : permutation mapping the reshaped layout
  #                [*group_dims, *preserved_band_dims] to slot order.
  #   squeeze    : slot positions (slot order) that are length-1 (fused bands)
  #                to drop after the transpose.
  def reduce_plan(fused)
    fused = Array(fused)
    fused.each do |s|
      m = @slot_meta[s]
      unless m && m[:kind] == :band
        raise IndexError,
              "axis_group reduce: axis #{s} is not a band (held) axis; " \
              "use :group to fold group axes"
      end
    end

    eff_group      = []
    preserved_band = []
    @slot_meta.each_with_index do |m, s|
      if m[:kind] == :group || fused.include?(s)
        eff_group << s
      else
        preserved_band << s
      end
    end

    bundles = eff_group.map do |s|
      m = @slot_meta[s]
      if m[:kind] == :group
        [m[:codes], m[:k], m[:axes]]
      else
        [CArray.int32(m[:len]), 1, [m[:axis]]]
      end
    end

    group_axes = eff_group.flat_map { |s|
      m = @slot_meta[s]
      m[:kind] == :group ? m[:axes] : [m[:axis]]
    }.sort

    group_dims = eff_group.map { |s|
      m = @slot_meta[s]
      m[:kind] == :group ? m[:k] : 1
    }

    gp = eff_group.size
    reshaped_axis = {}
    eff_group.each_with_index      { |s, p| reshaped_axis[s] = p }
    preserved_band.each_with_index { |s, q| reshaped_axis[s] = gp + q }
    perm = (0...@slot_meta.size).map { |s| reshaped_axis[s] }

    [group_axes, bundles, group_dims, perm, fused.sort]
  end

  # ------------------------------------------------------------------------
  #  labels -- coordinate labels in the SAME index space as a reduced result.
  #
  #    g.labels(i, j, k)     -> the block's label tuple (Array); group axis =
  #                             its label, band axis = its integer index.
  #    g.labels(axis: SPEC)  -> a CArray::GroupLabels view in the index space of
  #                             value[g].reduce(axis: SPEC) (lockstep).
  #    g.labels              -> a CArray::GroupLabels view of the full grouped space.
  def labels(*idx, axis: nil)
    unless idx.empty?
      if axis
        raise ArgumentError, "labels: pass either positional index or axis:"
      end
      return full_labels[*idx]
    end
    return full_labels unless axis

    has_group, fused = CAAxisGroup.send(:parse_axis, axis)
    unless has_group
      raise ArgumentError,
            "labels(axis:) needs :group (labels track the grouped result)"
    end
    survivors = (0...@slot_meta.size).reject { |s| fused.include?(s) }
    CArray::GroupLabels.new(survivors.map { |s| axis_vector(s) })
  end

  # Full-space label view (every slot survives, slot order).
  def full_labels
    CArray::GroupLabels.new((0...@slot_meta.size).map { |s| axis_vector(s) })
  end

  # Per-slot label vector descriptor for CArray::GroupLabels.
  #   group slot -> [:names, labels_array]
  #   band slot  -> [:identity, len]
  def axis_vector(s)
    m = @slot_meta[s]
    if m[:kind] == :group
      [:names, m[:labels]]
    else
      [:identity, m[:len]]
    end
  end

  # The keywords a group reduction takes besides axis:.  Checked before the
  # work, so an unknown keyword is refused rather than dropped.
  REDUCE_KEYWORDS = [:axis, :min_count, :fill_value].freeze

  # all / any take axis: only, as the core ones do.
  LOGICAL_REDUCE_KEYWORDS = [:axis].freeze

  # A boolean array carrying value's mask: what a count reads, for a value
  # whose payload the group kernel cannot read.  Called from C.
  private_class_method def self.count_stand_in(value)
    return value if value.boolean? || value.integer? || value.float?
    stand_in = CArray.boolean(*value.shape)
    stand_in.mask = value.mask if value.has_mask?
    stand_in
  end

  # A count of the mask reads every cell of the group, as the core's does.
  MASK_COUNTS = [:count, :count_not_masked, :count_masked].freeze

  # Parse an axis: spec into [has_group, fused_band_slot_positions].
  private_class_method def self.parse_axis(axis)
    has_group = false
    fused = []
    Array(axis).each do |a|
      if a == :group
        has_group = true
      elsif a.is_a?(Integer)
        fused << a
      else
        raise TypeError,
              "axis_group reduce: axis entry must be :group or Integer " \
              "(got #{a.inspect})"
      end
    end
    [has_group, fused]
  end

  # @return [String]
  def inspect
    kinds = @slot_meta.map { |m| m[:kind] == :group ? "g#{m[:k]}" : "band" }
    "#<CAAxisGroup ndim=#{@ndim} slots=[#{kinds.join(', ')}]>"
  end

  # Parts the axis-group iterator reads; not for use outside it.
  private :nslots, :slot_meta, :reduce_plan, :full_labels, :axis_vector
end

# ----------------------------------------------------------------------------
#  CArray::GroupLabels -- lazy, factorized label view.
#
#  Stores one 1-D label vector per surviving output axis (group axis = its
#  categorical labels; band axis = identity 0...len).  Block label tuples are
#  built on demand from the product -- the N-tuple table is NEVER materialised,
#  so storage is linear in the number of axes, not the block count.
# ----------------------------------------------------------------------------
class CArray::GroupLabels

  def initialize(vectors)
    @vectors = vectors          # Array of [:names, array] / [:identity, len]
    @shape   = vectors.map { |kind, data| kind == :names ? data.size : data }
                      .freeze
    freeze
  end

  attr_reader :shape

  # @return [Integer] the number of grouped axes.
  def ndim
    @vectors.size
  end

  # Block label tuple at the given index (length = ndim).
  def [](*idx)
    if idx.size != @vectors.size
      raise IndexError,
            "CArray::GroupLabels: expected #{@vectors.size} indices, got #{idx.size}"
    end
    @vectors.each_with_index.map do |(kind, data), ax|
      i = idx[ax]
      len = (kind == :names) ? data.size : data
      i += len if i < 0
      if i < 0 || i >= len
        raise IndexError, "CArray::GroupLabels: index #{idx[ax]} out of range for axis #{ax}"
      end
      (kind == :names) ? data[i] : i
    end
  end

  # The label vector for output axis k (Array): group labels or the identity
  # range of a band axis.
  def axis(k)
    kind, data = @vectors[k]
    (kind == :names) ? data.dup : (0...data).to_a
  end

  # All per-axis label vectors (the table axis headings).
  def coords
    (0...@vectors.size).map { |k| axis(k) }
  end

  # @return [String]
  def inspect
    "#<CArray::GroupLabels shape=#{@shape.inspect}>"
  end
end

# Let the C [] type gate (ext/ca_group_iter.c) recognise these classes without
# a kind_of on every index.  Registered once on first load of this file, which
# happens either eagerly (a `axis_group` / CAAxisGroup call) or lazily from the C
# gate itself the first time it meets a fixlen-surface CArray index (see
# ca_argv_has_group).  CACategorical is the classifier, so it must be defined
# before the register call.
# CAGroupIterator (C-defined in ext/ca_group_iter.c) — the reduction dispatcher
# returned by the `[]` group gate. Its scatterable reductions (sum / prod / mean
# / min / max / variance / stddev / variancep / stddevp / count /
# count_not_masked / all / any) bind in C to one driver; the rest of the common
# iterator surface that composes cheaply from those is added here.
# CAGroupIterator subclasses CAIterator, but the class itself is created in
# C, so the reopening below carries no superclass for YARD to read.
# @!parse class CAGroupIterator < CAIterator; end
class CAGroupIterator
  # @!method labels(*index, axis: nil)
  #   Returns the coordinate labels of the result, in the index space of
  #   a reduced result, as {CAAxisGroup#labels} returns them for the
  #   grouping of this iterator.
  #   @param index [Array<Integer>] the index of one block; given, the
  #     answer is that block's label tuple.
  #   @param axis [Object, nil] the axes a reduction is to run over; given,
  #     the labels are those of that reduction's result.
  #   @return [CArray::GroupLabels, Array]

  # The shape one value per piece comes back in: a group slot contributes its
  # category count, a band slot its length, in slot order. The base declares
  # these and every other member answers them; this one inherited the readers
  # without anything ever setting the ivars, so it answered nil -- which the
  # base's own rule calls out as the one thing a member must not do ("a clean
  # NotImplementedError, never a wrong answer").
  def shape
    spec.send(:slot_meta).map { |m| m[:kind] == :group ? m[:k] : m[:len] }
  end

  def ndim
    spec.send(:nslots)
  end

  # @overload inspect
  #   Returns a one-line summary -- the result shape and the grouping --
  #   instead of the source array the iterator reads.
  #   @return [String]
  def inspect
    "#<#{self.class} shape=#{shape.inspect} #{spec.inspect}>"
  end

  # The C dispatcher every reduction shares takes keywords only, so the
  # value-equality and masked forms the base declares -- count(v), count(UNDEF)
  # -- arrived as "wrong number of arguments", which reads as a method that
  # does not take one rather than one whose engine has no such fold. Both are
  # composed here instead, out of folds the engine does have.
  # They are in a module in front of the engine's own count, all and any,
  # which they reach with super; so are the reductions below that choose
  # between the engine and the core.
  module ComposedFolds

    # @overload count
    #   Per-group count of present (non-masked) cells.
    # @overload count(UNDEF)
    #   Per-group count of masked cells, as {#count_masked}.
    # @overload count(v)
    #   Per-group count of cells equal to `v`.
    #   @return [CArray]
    def count(*args, **kw)
      if args.empty?
        return core_counts?(kw) ? reduce_by_core(:count, kw) : super(**kw)
      end
      if args.size > 1
        raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0..1)"
      end
      v = args.first
      return count_masked(**kw) if v.equal?(UNDEF)
      # eq leaves a masked cell UNDEF, so the sum leaves it out and its
      # min_count: counts the present cells, as the core count(v) does
      regroup(source.eq(v).int64, spec).sum(**kw).int64
    end

    # @overload all(skip_masked: true)
    #   Per-group `all` over a boolean payload. With `skip_masked: false` the
    #   fold is three-valued, as `CArray#all` folds it: a group is `UNDEF`
    #   when a masked cell could change it.
    #   @param skip_masked [Boolean]
    #   @return [CArray]
    def all(skip_masked: true, **kw)
      skip_masked = CArray.send(:bool_arg, skip_masked, "skip_masked", "all")
      boolean_payload!(:all)
      r = core_counts?(kw) ? reduce_by_core(:all, kw) : super(**kw)
      skip_masked ? r : kleene_settle(:all, r, count_masked(**kw))
    end

    # @overload any(skip_masked: true)
    #   Per-group `any` over a boolean payload; `skip_masked:` as for {#all}.
    #   @param skip_masked [Boolean]
    #   @return [CArray]
    def any(skip_masked: true, **kw)
      skip_masked = CArray.send(:bool_arg, skip_masked, "skip_masked", "any")
      boolean_payload!(:any)
      r = core_counts?(kw) ? reduce_by_core(:any, kw) : super(**kw)
      skip_masked ? r : kleene_settle(:any, r, count_masked(**kw))
    end

    # @overload count_not_masked
    #   Per-group count of present (non-masked) cells.
    #   @return [CArray]
    def count_not_masked(**kw)
      core_counts?(kw) ? reduce_by_core(:count_not_masked, kw) : super(**kw)
    end

    private

    # Whether a count or all / any of each group is taken from the core, as
    # the other reductions of a payload the engine does not read are. The
    # engine answers these for every payload; with the fast paths off (a
    # development build run with CARRAY_GENERAL_PATH set) the core does --
    # except for a band folded into the count, which has no route but the
    # engine.
    def core_counts?(kw)
      return false if CArray.__fast_paths_enabled__(:axis_group_count_kernel)
      has_group, fused = CAAxisGroup.send(:parse_axis, kw[:axis])
      has_group && fused.empty?
    end
  end
  prepend ComposedFolds

  # Per-group classified cell count (mask-independent) = count on the
  # mask-stripped value, so every classified cell is counted regardless of the
  # value mask (unlike count / count_not_masked, which count present cells).
  def elements(**kw)
    regroup(source.value, spec).count(**kw)
  end

  # Per-group count of value-masked cells = elements - count_not_masked.
  def count_masked(**kw)
    has_group, = CAAxisGroup.send(:parse_axis, kw[:axis])
    return source.count_masked(**kw) unless has_group
    check_reduce_keywords(:count_masked, kw)
    plain = { axis: kw[:axis] }
    finish_reduction(:count_masked, kw,
                                   elements(**plain) - count_not_masked(**plain))
  end

  # The scatter kernel reads an integer or float payload, and answers there
  # as the core does. Any other payload -- boolean, complex, object, a Face --
  # is reduced group by group by the core, through the composite categorical,
  # so the data type, the Face and a refusal are the core's: a boolean's sum
  # is uint64, a time column's minimum a time, its sum refused.
  CArray.send(:define_named_methods, ComposedFolds,
              [:sum, :accumulate, :prod, :mean, :min, :max,
               :variance, :stddev, :variancep, :stddevp],
              :scatter_or_core, super_block: true)

  # The scatter kernel is the block (super).
  private def scatter_or_core(op, args, kw)
    unless args.empty?
      raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 0)"
    end
    has_group, fused = CAAxisGroup.send(:parse_axis, kw[:axis])
    if ! has_group || kernel_reads_value?(fused)
      out = yield(**kw)
      return out unless has_group && [:sum, :prod].include?(op) && integer_payload?
      integer_total(op, out, kw, fused)
    else
      reduce_by_core(op, kw)
    end
  end

  private def integer_payload?
    source.integer? && ! source.face?
  end

  # An integer payload's sum or product is the core's: int64 (uint64 for an
  # unsigned one), and float64 where it is out of that range.  The scatter
  # kernel folds in float64, which is exact while every partial total stays
  # below 2**53: for a sum, the largest magnitude in a group times its count
  # bounds the partial totals; for a product of integers, the partial products
  # only grow in magnitude (until a factor 0 makes them 0), so the answer
  # bounds them.  Within the bound the answer is read back in the core's
  # integer type; beyond it each group is folded by the core.  With a band
  # folded into the statistic, the answer is the per-group answer (axis:
  # :group) folded over those bands by the core, which a sum or a product
  # allows in either order.
  private def integer_total(op, out, kw, fused)
    limit = CASegmentIterator::EXACT_IN_FLOAT64
    exact = if op == :sum
              plain = { axis: kw[:axis] }
              (max(**plain).float64.abs.pmax(min(**plain).float64.abs) *
               count_not_masked(**plain).float64).lt(limit).all
            else
              out.abs.lt(limit).all
            end
    return out.to_type(CAIterator.send(:core_probe, source).public_send(op, axis: 1).data_type) if exact
    return reduce_by_core(op, kw) if fused.empty?
    per_group = public_send(op, axis: :group)
    finish_reduction(op, kw, per_group.public_send(op, axis: fused))
  end

  # Per-group [min, max] pair (matching CArray#minmax).
  def minmax(**kw)
    [min(**kw), max(**kw)]
  end

  # @overload min_index
  # @overload max_index
  #   Not provided for a group iterator: a group preserves source order, so a
  #   within-group index is weak (the members are not laid out in a private
  #   axis to index into). Use `min_addr` / `max_addr` for the winner's flat
  #   source address, which indexes back into the original array. Raises
  #   NotImplementedError.
  #   @raise [NotImplementedError]
  def min_index(*)
    raise NotImplementedError,
          "CAGroupIterator has no min_index: a group preserves source order, so " \
          "a within-group index is weak; use min_addr for the winner's flat " \
          "source address (it indexes back into the original array)."
  end

  def max_index(*)
    raise NotImplementedError,
          "CAGroupIterator has no max_index: a group preserves source order, so " \
          "a within-group index is weak; use max_addr for the winner's flat " \
          "source address (it indexes back into the original array)."
  end

  # Weighted sum: group-sum of value*weight. `weights` is a per-cell CArray in
  # the source layout (same shape as value); the product carries the combined
  # value|weight mask, so masked cells drop out. Empty group -> 0 (identity).
  # No weighted kernel needed -- it is a plain group-sum of a derived array.
  # An integer value with integer weights multiplies in a type that holds
  # every product, so the total is CArray#wsum's.
  def wsum(weights, **kw)
    products, unsigned = source.send(:integer_weighted_products, weights)
    return regroup(source * weights, spec).sum(**kw) unless products
    CArray.send(:integer_weighted_total, regroup(products, spec).sum(**kw), unsigned)
  end

  # Weighted mean = Sum(v*w) / Sum(w), both over the combined present-set. The
  # `value*0 + weights` denominator carries the same value|weight mask, so its
  # group-sum is Sum(w) over exactly the cells value*weight used. An empty group
  # (no present pair) and a group whose weights sum to zero are UNDEF, as
  # CArray#wmean leaves both.
  def wmean(weights, **kw)
    has_group, = CAAxisGroup.send(:parse_axis, kw[:axis])
    return source.wmean(weights, **kw) unless has_group
    check_reduce_keywords(:wmean, kw)
    plain = { axis: kw[:axis] }
    products, unsigned = source.send(:integer_weighted_products, weights)
    prod = products || source * weights
    num  = regroup(prod, spec).sum(**plain)
    num  = CArray.send(:integer_weighted_total, num, unsigned) if products
    den  = regroup(source * 0 + weights, spec).sum(**plain)
    cnt  = regroup(prod, spec).count_not_masked(**plain)
    # No present pair is UNDEF (an empty group), set on the denominator so
    # the division never meets an empty group's 0 / 0.
    den  = den.copy
    den[cnt.eq(0).or(den.eq(0))] = UNDEF
    # min_count: counts the present pairs, as the core wmean does.
    pairs = regroup(prod, spec)
    # An integer value's weighted mean is float64, as the core's is; an
    # object one divides with quo (exact for Integer).
    quotient = if num.data_type == CA_OBJECT then num.send(:quo_i, den)
               elsif num.integer?            then num.float64 / den
               else                               num / den
               end
    pairs.finish_reduction(:wmean, kw, quotient)
  end

  # ---- segment scan: within-group running statistics ---------------------
  #
  # The per-element-emit siblings of the scatter reductions. Unlike a reduction
  # (which collapses the group axes), a scan preserves the source shape: each
  # cell holds the running statistic of its group up to and including that cell,
  # in row-major position order along the grouped axes (per band). Excluded /
  # source-masked cells are UNDEF (they join no running total). All five route
  # through the shared scan_op dispatcher, driving the fused C kernel
  # __scan_by_axis_groups__ (ext/ca_axis_group.c) with peak O(k) extra. A scan
  # cannot fold a band into the statistic (that would collapse an axis), so it
  # accepts only axis: :group; without :group each delegates to the value's
  # same-named scan.

  # @overload cumsum(axis: :group)
  #   Per-group inclusive running sum (float64), source-shaped. Without :group
  #   delegates to the plain value cumsum.
  #   @return [CArray]
  def cumsum(**kw)
    scan_op(:cumsum, kw)
  end

  # @overload cumprod(axis: :group)
  #   Per-group inclusive running product (float64), source-shaped. float64 like
  #   cumsum since the product grows. Without :group delegates to value cumprod.
  #   @return [CArray]
  def cumprod(**kw)
    scan_op(:cumprod, kw)
  end

  # @overload cummax(axis: :group)
  #   Per-group inclusive running maximum, source-shaped, in the source data type
  #   (extrema do not grow magnitude, so the data type is preserved). The first
  #   member of a group emits its own value. Without :group delegates to value
  #   cummax.
  #   @return [CArray]
  def cummax(**kw)
    scan_op(:cummax, kw)
  end

  # @overload cummin(axis: :group)
  #   Per-group inclusive running minimum, source-shaped, in the source data type.
  #   Without :group delegates to value cummin.
  #   @return [CArray]
  def cummin(**kw)
    scan_op(:cummin, kw)
  end

  # @overload cumcount(axis: :group)
  #   Per-group 1-based within-group ordinal (int64), source-shaped: the first
  #   member of a group is 1, the next 2, ... (a running count of the group's
  #   members up to and including the cell). Without :group delegates to the
  #   plain value cumcount (also a 1-based cumulative count of present cells).
  #   @return [CArray]
  def cumcount(**kw)
    scan_op(:cumcount, kw)
  end

  # @overload lag(n = 1, axis: :group)
  #   Per-group value `n` steps earlier, counting a group's members in
  #   row-major position order along the grouped axes (per band), as the
  #   scans do; UNDEF where the group has none, so a lag never reaches
  #   another group. Without :group it is the value's own `lag` along an
  #   axis. A negative `n` looks ahead.
  #   @return [CArray] source-shaped
  def lag(n = 1, axis: nil)
    has_group, fused = CAAxisGroup.send(:parse_axis, axis)
    return source.lag(n, axis: axis) unless has_group
    unless fused.empty?
      raise ArgumentError,
            "axis_group lag: folding a band into a lag (axis: [:group, k]) " \
            "is not supported; a lag preserves the source shape"
    end
    scan_by_core(:lag, n)
  end

  # @overload strip_mask(method:, axis: :group)
  #   Per-group fill of the masked cells, counting a group's members in
  #   row-major position order along the grouped axes (per band), as the
  #   scans do: `:forward` or `:backward`, never across
  #   into another group. Without :group it is the value's own
  #   `strip_mask(method:, axis:)`.
  #   @return [CArray] source-shaped
  def strip_mask(method:, axis: nil)
    has_group, fused = CAAxisGroup.send(:parse_axis, axis)
    return source.strip_mask(method: method, axis: axis) unless has_group
    CAIterator.send(:hold_backward?, method)
    unless fused.empty?
      raise ArgumentError,
            "axis_group strip_mask: folding a band into a fill (axis: [:group, k]) " \
            "is not supported; a fill preserves the source shape"
    end
    scan_by_core(:strip_mask, method: method)
  end

  # @overload rank_index(axis: :group, descending: false, method: :ordinal, kind: :quick)
  #   Per-group rank of each cell among its group's members (int64, `0` the
  #   smallest; per band), as `CArray#rank_index` ranks them; a cell in no group is
  #   UNDEF. Without :group it is the value's own `order`.
  #   @return [CArray] source-shaped
  def rank_index(axis: nil, **kw)
    has_group, fused = CAAxisGroup.send(:parse_axis, axis)
    return source.rank_index(axis: axis, **kw) unless has_group
    unless fused.empty?
      raise ArgumentError,
            "axis_group rank_index: folding a band into a rank (axis: [:group, k]) " \
            "is not supported; a rank preserves the source shape"
    end
    scan_by_core(:rank_index, **kw)
  end

  # ---- materialize path: order statistics + generic iteration ------------
  #
  # These need every member of a group held together, so (unlike the scatter
  # reductions) they materialize. Every grouping -- one or several group slots,
  # rank-1 or rank-N categoricals, with or without band (held) axes -- routes
  # through one composite categorical over the group block (composite_layout).
  # Two shapes follow from whether band axes are present:
  #
  #   - FLAT (no band axes): the whole value is grouped through the composite
  #     categorical in one pass; a length-K result reshapes to the group-slot k
  #     dims (slot order).
  #   - BAND (band axes present): the group block is materialised one band
  #     position at a time (peak = O(group-block size), never a whole-array
  #     grouped copy), each block's length-K result written into the group-slot
  #     subspace of a slot-order output.
  #
  # Folding a band INTO an order statistic (axis: [:group, k]) gathers a band
  # axis and a group axis into one statistic -- a different operation -- and
  # remains a follow-up.

  # @overload median
  #   Per-group median (float64), any grouping. See {#percentile}.
  #   @return [CArray]
  def median(**kw)
    order_stat(:median, [], kw)
  end

  # @overload percentile(*pers)
  #   Per-group percentile(s) (float64), any grouping, with p in the forms
  #   `CArray#percentile` takes and the answer in the form p was written in.
  #   @return [CArray, Array<CArray>]
  def percentile(*pers, **kw)
    CAIterator.send(:percentile_in_form, pers) { |p| order_stat(:percentile, [p], kw.dup) }
  end

  # @overload quantile
  #   Per-group five-number summary `[min, Q1, median, Q3, max]`, any grouping.
  #   @return [Array<CArray>]
  def quantile(*args, **kw)
    CAIterator.send(:refuse_quantile_arguments, args)
    order_stat(:quantile, [], kw)
  end

  # @overload first(axis: :group)
  #   Per-group first present value, in row-major position order along the
  #   grouped axes (per band); UNDEF for a group with none. Without :group it
  #   is the value's own `first`.
  #   @return [CArray]
  # @overload last(axis: :group)
  #   Per-group last present value; UNDEF for a group with none.
  #   @return [CArray]
  # @overload nunique(axis: :group)
  #   Per-group number of distinct present values (int64); 0 for a group with
  #   none.
  #   @return [CArray]
  #
  # These take no `min_count:` or `fill_value:`, as the core ones do not. A
  # group is gathered whole, so folding a band into one (axis: [:group, k]) is
  # not supported, as for the order statistics.
  CArray.send(:define_named_methods, self, [:first, :last, :nunique], :group_position)

  private def group_position(op, **kw)
    has_group, fused = CAAxisGroup.send(:parse_axis, kw[:axis])
    return source.public_send(op, **kw) unless has_group
    unless fused.empty?
      raise NotImplementedError,
            "axis_group: folding a band into #{op} (axis: [:group, k]) is not " \
            "supported; #{op} gathers every member of a group"
    end
    unknown = kw.keys - [:axis]
    unless unknown.empty?
      raise ArgumentError,
            "#{op}: unknown keyword#{unknown.size > 1 ? "s" : ""}: " +
            unknown.map(&:inspect).join(", ")
    end
    composite_order(op, [])
  end

  # @overload sort_addr(axis: nil, masked_position: :last)
  #   Per-group sorted flat source addresses (group-major). Any grouping (single
  #   or composite group slots, rank-1 or rank-N, flat or band-preserving) is
  #   supported; with no :group it is a plain value.sort_addr. The masked
  #   cells of a group come last, or first with `masked_position: :first`.
  #   @param masked_position [Symbol] `:last` (default) or `:first`.
  #   @return [CArray]
  def sort_addr(axis: nil, masked_position: :last)
    has_group, _ = CAAxisGroup.send(:parse_axis, axis)
    return source.sort_addr(masked_position: masked_position) unless has_group
    ccat, _kd, gslots, bslots, gaxes = composite_layout
    if bslots.empty?
      return source.group_by_category(ccat).sort_addr(masked_position: masked_position)
    end
    composite_band_sort_addr(ccat, gslots, bslots, gaxes, masked_position)
  end

  # @overload each { |members| ... }
  #   Yields each group's members (a CArray). A flat grouping yields per group
  #   (composite category); a band-preserving grouping yields per (band position,
  #   composite category), band-major then group order. Without a block returns
  #   an Enumerator.
  def each(&block)
    ccat, _kd, gslots, bslots, gaxes = composite_layout
    return source.group_by_category(ccat).each(&block) if bslots.empty?
    return to_enum(:each) unless block
    each_band_block(ccat, gslots, bslots, gaxes) { |_vi, _oi, _co, gi| gi.each(&block) }
    self
  end

  # @overload map(data_type: nil) { |members| ... }
  #   Group-wise element-wise transform back to a source-shaped array. Excluded
  #   cells (in no group) are UNDEF. Any grouping (single or composite, flat or
  #   band-preserving).
  #   @return [CArray]
  def map(data_type: nil, &block)
    raise LocalJumpError, "no block given (yield)" unless block
    ccat, _kd, gslots, bslots, gaxes = composite_layout
    return source.group_by_category(ccat).map(data_type: data_type, &block) if bslots.empty?
    out = nil
    each_band_block(ccat, gslots, bslots, gaxes) do |val_idx, _oi, _co, gi|
      result = gi.map(data_type: data_type, &block)
      out ||= blank_of(result, source.shape)
      out[*val_idx] = result
    end
    out || (data_type ? CArray.new(data_type, source.shape) : blank_of(source, source.shape))
  end

  # @overload reduce { |members| ... }
  # @overload reduce(init) { |acc, elem| ... }
  #   Custom per-group reduction (dual form). Output shape = slot order (each
  #   group slot -> its k, each band slot -> its length). Any grouping (single or
  #   composite, flat or band-preserving).
  #   @return [CArray]
  def reduce(*args, data_type: nil, &block)
    if args.size > 1
      raise ArgumentError, "reduce: wrong number of arguments (given #{args.size}, expected 0..1)"
    end
    raise LocalJumpError, "no block given (yield)" unless block
    ccat, kdims, gslots, bslots, gaxes = composite_layout
    if bslots.empty?
      return source.group_by_category(ccat).reduce(*args, data_type: data_type, &block)
                  .reshape(*kdims)
    end
    dt = data_type || CA_OBJECT
    out_shape = spec.send(:slot_meta).map { |m| m[:kind] == :group ? m[:k] : m[:len] }
    out = CArray.new(dt, out_shape)
    each_band_block(ccat, gslots, bslots, gaxes) do |_vi, out_idx, _co, gi|
      out[*out_idx] = gi.reduce(*args, data_type: dt, &block).reshape(*kdims)
    end
    out
  end

  protected

  # min_count: masks a group with fewer contributing cells (present cells,
  # or every cell for a count of the mask); fill_value: then fills the masked
  # cells -- as a core reduction does with each.  Protected: wmean finishes
  # through the iterator over its products.
  def finish_reduction(op, kw, result)
    need = CArray.__present_cells_needed_per_result_cell__(op, kw[:min_count], 0)
    if need > 0
      counts = if CAAxisGroup::MASK_COUNTS.include?(op.to_sym)
                 elements(axis: kw[:axis])
               else
                 count_not_masked(axis: kw[:axis])
               end
      if result.is_a?(CArray)
        result[counts.lt(need)] = UNDEF
      elsif counts < need
        result = UNDEF
      end
    end
    CArray.__fill_undefined_result_cells__(result, kw[:fill_value], op.to_sym)
  end

  private

  # An unknown keyword is refused before the work is done.
  def check_reduce_keywords(op, kw)
    allowed = [:all, :any].include?(op.to_sym) ? CAAxisGroup::LOGICAL_REDUCE_KEYWORDS : CAAxisGroup::REDUCE_KEYWORDS
    unknown = kw.keys - allowed
    unless unknown.empty?
      raise ArgumentError,
            "#{op}: unknown keyword#{unknown.size > 1 ? "s" : ""}: " +
            unknown.map(&:inspect).join(", ")
    end
    CArray.__present_cells_needed_per_result_cell__(op, kw[:min_count], 0)
    nil
  end

  # The same grouping over another value.
  def regroup(value, spec)
    self.class.send(:build_for, value, spec)
  end

  # Build the composite categorical over the group block (the sub-array spanning
  # every group axis). Each group slot -- rank-1 or rank-N -- contributes its
  # per-axis codes; the slot codes are broadcast into the group-block rank (size
  # at the slot's own axes, 1 elsewhere) and combined into one composite code in
  # slot order: code = sum_i code_i * (product of k of later slots). A cell
  # excluded by ANY slot (masked code) is masked in the composite, so it joins no
  # group (the mask propagates through the broadcast arithmetic). Returns
  # [ccat, kdims, group_slots, band_slots, group_axes], where ccat is a rank-1
  # CACategorical over the flattened group block (k = product of the slots' k,
  # synthetic integer labels) and kdims is the per-group-slot k in slot order
  # (the shape a length-K result reshapes to). This is the classification the C
  # scatter kernel computes on the fly, materialised once so the order
  # statistics / iterate / sort_addr can hold each group's members together.
  # Whether a payload folds with all / any is the core's call, not this
  # engine's. The engine counts any non-zero numeric cell as true, which made
  # the group the one member of the family that answered where CArray#all and
  # every sibling refuse -- so `data.all` and `data[g].all(axis: :group)` on
  # the same float array disagreed about whether the question was even
  # askable. Asking a one-cell array of the same data type lets the core's own
  # refusal through, unworded by us.
  def boolean_payload!(op)
    probe = CAIterator.send(:core_probe, source)
    probe.public_send(op) if probe
    nil
  end

  def composite_layout
    gslots = spec.send(:slot_meta).select { |m| m[:kind] == :group }
    bslots = spec.send(:slot_meta).select { |m| m[:kind] == :band }
    gaxes  = gslots.flat_map { |m| m[:axes] }.sort
    shape  = source.shape
    gb_rank = gaxes.size
    kdims   = gslots.map { |m| m[:k] }
    place   = Array.new(gslots.size, 1)                 # place value per slot
    (gslots.size - 2).downto(0) { |i| place[i] = place[i + 1] * gslots[i + 1][:k] }
    comp = nil
    groups = kdims.inject(1, :*)
    gslots.each_with_index do |m, i|
      target = Array.new(gb_rank, 1)
      m[:axes].each { |a| target[gaxes.index(a)] = shape[a] }
      term = m[:codes].reshape(*target)
      # The composite code has to reach the last group in the codes' type.
      term = term.int64 if groups > CACategorical::MAX_LABELS[term.data_type]
      term = term * place[i] if place[i] != 1
      comp = comp.nil? ? term : comp + term
    end
    gb_size = gaxes.map { |a| shape[a] }.inject(1, :*)
    ccat = CACategorical.from_codes(comp.reshape(gb_size),
                                    CArray.int32(groups).seq!)
    [ccat, kdims, gslots, bslots, gaxes]
  end

  # With no band axis the group block is the whole value, grouped in one
  # pass. With the fast paths off it goes through the band loop instead,
  # which then has one position.
  def whole_block?(bslots)
    bslots.empty? && CArray.__fast_paths_enabled__(:axis_group_whole_block)
  end

  # Iterate the band positions of a band-preserving grouping. For each band
  # position it yields the group block grouped by the composite categorical,
  # together with two indices: val_idx (source order -- nil across the group
  # axes, the band coordinate at each band axis -- selecting the group block and
  # placing a source-shaped result) and out_idx (slot order -- nil across the
  # group slots, the band coordinate at each band slot -- placing a slot-shaped
  # result), plus the raw band coordinates. Only one group block's grouped copy
  # is alive at a time (peak = O(group-block size); no whole-array grouped copy).
  # Band positions run row-major over the band slots (slot order).
  def each_band_block(ccat, gslots, bslots, gaxes)
    shape  = source.shape
    ndim   = shape.size
    nslots = spec.send(:slot_meta).size
    band_slot_pos = []
    spec.send(:slot_meta).each_with_index { |m, s| band_slot_pos << s if m[:kind] == :band }
    blens = bslots.map { |m| m[:len] }
    blens.inject(1, :*).times do |t|
      coords = Array.new(bslots.size)
      rem = t
      (bslots.size - 1).downto(0) { |j| coords[j] = rem % blens[j]; rem /= blens[j] }
      val_idx = Array.new(ndim)
      gaxes.each { |a| val_idx[a] = nil }
      bslots.each_with_index { |m, j| val_idx[m[:axis]] = coords[j] }
      out_idx = Array.new(nslots)                       # nil across group slots
      band_slot_pos.each_with_index { |s, j| out_idx[s] = coords[j] }
      yield val_idx, out_idx, coords, source[*val_idx].group_by_category(ccat)
    end
  end

  # Dispatch a segment scan (cumsum / cumprod / cummax / cummin / cumcount). No
  # :group -> the value's same-named scan; axis: :group -> per-group running
  # statistic via the fused scan kernel. Folding a band into a scan (axis:
  # [:group, k]) would collapse an axis, so it is rejected (a scan preserves the
  # source shape).
  def scan_op(op, kw)
    has_group, fused = CAAxisGroup.send(:parse_axis, kw[:axis])
    unless has_group
      unless source.respond_to?(op)
        raise NotImplementedError, "axis_group scan: value has no ##{op}"
      end
      return source.public_send(op, **kw)
    end
    unless fused.empty?
      raise ArgumentError,
            "axis_group scan: folding a band into a scan (axis: [:group, k]) " \
            "is not supported; a scan preserves the source shape"
    end
    answer = CAIterator.send(:core_probe, source).public_send(op)
    integer = CArray.__fast_paths_enabled__(:axis_group_scan_kernel) &&
              CAIterator.send(:integer_running?, op, source, answer)
    return scan_by_core(op) unless integer || kernel_scans?(op)
    group_axes, bundles, = spec.send(:reduce_plan, [])
    out = source.__scan_by_axis_groups__(group_axes, bundles, op)
    integer ? CAIterator.send(:integer_running, out, answer) { scan_by_core(op) } : out
  end

  # Whether the scatter kernels read this payload: an integer or a float,
  # not a Face. They answer there in the core's data types. With the fast
  # paths off (a development build run with CARRAY_GENERAL_PATH set) each
  # group is reduced by the core instead -- except a band folded into the
  # statistic (+fused+), which has no route but the kernel.
  #
  # With no band axis the core groups the whole value in one pass, which is
  # faster than the kernel for every group size (1M cells on an M2 Max: 7.5
  # to 12.5 ms against 15 ms), so the kernel is taken only with a band.
  def kernel_reads_value?(fused = [])
    return false if source.face? || ! (source.integer? || source.float?)
    return true unless fused.empty?
    return false if spec.send(:slot_meta).none? { |m| m[:kind] == :band }
    CArray.__fast_paths_enabled__(:axis_group_reduce_kernel)
  end

  # Whether the scan kernel gives the core's answer: it reads an integer,
  # float, boolean or object payload (not a complex, not a Face), and answers cumsum / cumprod in
  # float64 (an object in object), cummax / cummin in the payload's data type
  # and cumcount in int64 -- not the core's answer for a boolean's running sum.
  def kernel_scans?(op)
    return false unless CArray.__fast_paths_enabled__(:axis_group_scan_kernel)
    return false if source.face? || source.complex? || source.data_type == CA_FIXLEN
    return true if source.object? || op == :cumcount
    core = CAIterator.send(:core_probe, source).public_send(op).data_type
    kernel = [:cumsum, :cumprod].include?(op) ? CA_FLOAT64 : source.data_type
    core == kernel
  end

  # A scan the kernel does not answer as the core does: each group block is
  # grouped through the composite categorical, whose scans are the core's.
  def scan_by_core(op, *args, **kw)
    ccat, _kd, gslots, bslots, gaxes = composite_layout
    return source.group_by_category(ccat).public_send(op, *args, **kw) if whole_block?(bslots)
    out = nil
    each_band_block(ccat, gslots, bslots, gaxes) do |val_idx, _oi, _co, gi|
      result = gi.public_send(op, *args, **kw)
      out ||= blank_of(result, source.shape)
      out = CAIterator.send(:widen_for_running, out, result)
      out[*val_idx] = result
    end
    out || blank_of(source, source.shape)
  end

  # A reduction of a payload the scatter kernel does not read, group by
  # group through the composite categorical. Folding a band into the
  # statistic needs the kernel.
  def reduce_by_core(op, kw)
    _, fused = CAAxisGroup.send(:parse_axis, kw[:axis])
    unless fused.empty?
      raise ArgumentError,
            "axis_group #{op}: folding a band into the statistic " \
            "(axis: [:group, k]) is not supported for a #{source.class} of " \
            "data type #{source.data_type_name}"
    end
    check_reduce_keywords(op, kw)
    finish_reduction(op, kw, composite_order(op, []))
  end

  # An array of +shape+ of the same kind as +model+ -- its data type, or its
  # Face -- with every cell UNDEF. A Face that holds no new value cannot be
  # written cell by cell, so its values are held in an object array.
  def blank_of(model, shape)
    out = if model.face? && !model.__send__(:holds_new_values?)
            CArray.new(CA_OBJECT, shape)
          else
            model.__send__(:blank_like, shape)
          end
    out[] = UNDEF
    out
  end

  # Dispatch an order statistic (median / percentile / quantile). No :group ->
  # plain value reduction; :group -> per-group order statistics via the composite
  # materialize. Folding a band into an order statistic (axis: [:group, k])
  # gathers a group axis and a band axis into one statistic, a different
  # operation, and remains a follow-up.
  def order_stat(op, args, kw)
    has_group, fused = CAAxisGroup.send(:parse_axis, kw[:axis])
    return source.public_send(op, *args, **kw) unless has_group
    unless fused.empty?
      raise NotImplementedError,
            "axis_group: folding a band into an order statistic (axis: [:group, k]) " \
            "is not supported; order statistics gather every member of a group"
    end
    check_reduce_keywords(op, kw)
    res = composite_order(op, args)
    if op == :quantile
      res.map { |r| finish_reduction(op, kw, r) }
    else
      finish_reduction(op, kw, res)
    end
  end

  # Per-group order statistic over the composite grouping. A flat grouping (no
  # band axes) reduces the whole value through the composite categorical and
  # reshapes the length-K result to the group-slot k dims (slot order). A
  # band-preserving grouping runs the per-band-block materialize: output shape =
  # slot order (each group slot -> its k, each band slot -> its length), each
  # band position's length-K result written into the group-slot subspace.
  # quantile emits five outputs. Empty / all-masked groups are UNDEF cells
  # (inherited from the categorical engine).
  def composite_order(op, args)
    ccat, kdims, gslots, bslots, gaxes = composite_layout
    nout = (op == :quantile) ? 5 : 1
    if whole_block?(bslots)
      res = source.group_by_category(ccat).public_send(op, *args)
      return nout == 1 ? res.reshape(*kdims) : res.map { |r| r.reshape(*kdims) }
    end
    out_shape = spec.send(:slot_meta).map { |m| m[:kind] == :group ? m[:k] : m[:len] }
    outs = nil
    each_band_block(ccat, gslots, bslots, gaxes) do |_vi, out_idx, _co, gi|
      results = gi.public_send(op, *args)
      results = [results] unless results.is_a?(Array)    # quantile answers five
      # each output takes the kind the categorical answered in
      outs ||= results.map { |r| blank_of(r, out_shape) }
      results.each_with_index { |r, q| outs[q][*out_idx] = r.reshape(*kdims) }
    end
    outs ||= Array.new(nout) { blank_of(source, out_shape) }
    nout == 1 ? outs[0] : outs
  end

  # Per-band-block sorted flat source addresses. Every band position contributes
  # the same nvalid = ccat.category_sizes.sum classified cells (the group
  # classification does not depend on the band position), so the output is a
  # regular length nband*nvalid int64: band positions row-major (slot order),
  # each holding that block's addresses composite-group-major (split by
  # ccat.category_sizes), each group ascending by value. A group-block-local sort
  # address is lifted to the full flat source address by base + sum over the
  # group axes of coord * row-major-stride, base being the band coordinates'
  # contribution; the per-axis ramps are broadcast into the group-block rank.
  # Masked values sort to the tail of their group (as CArray#sort). Peak stays
  # O(group-block size) -- one block's grouped copy at a time.
  def composite_band_sort_addr(ccat, gslots, bslots, gaxes, masked_position)
    shape   = source.shape
    strides = Array.new(shape.size)
    acc = 1
    (shape.size - 1).downto(0) { |a| strides[a] = acc; acc *= shape[a] }
    gb_rank  = gaxes.size
    gb_shape = gaxes.map { |a| shape[a] }
    gb_size  = gb_shape.inject(1, :*)
    nvalid   = ccat.category_sizes.int64.sum.to_i
    nband    = bslots.map { |m| m[:len] }.inject(1, :*)
    out = CArray.int64(nband * nvalid)
    cursor = 0
    each_band_block(ccat, gslots, bslots, gaxes) do |_vi, _oi, coords, gi|
      base = bslots.each_with_index.inject(0) { |s, (m, j)| s + coords[j] * strides[m[:axis]] }
      addr_block = CArray.int64(*gb_shape)
      addr_block[] = base
      gaxes.each_with_index do |a, p|
        target = Array.new(gb_rank, 1)
        target[p] = shape[a]
        addr_block = addr_block + (CArray.int64(shape[a]).seq! * strides[a]).reshape(*target)
      end
      local = gi.sort_addr(masked_position: masked_position)   # into the group block
      out[cursor...cursor + nvalid] = addr_block.reshape(gb_size)[local]
      cursor += nvalid
    end
    out
  end

  # lag and strip_mask(method:) give the source's values moved or held in
  # place, so the result shows the source's attributes, as CArray#lag and
  # CArray#strip_mask(method:) do.
  prepend(Module.new do
    def lag(*args, **keywords) = source.__send__(:carry_attrs, super)
    def strip_mask(**keywords) = source.__send__(:carry_attrs, super)
  end)
end

require "carray/categorical"
CArray.send(:register_axis_group_classes, CACategorical, CAAxisGroup)

class CArray

  # ------------------------------------------------------------------------
  #  CArray#axis_group(cat_or_nil, ...) -- build an CAAxisGroup spec.
  #
  #  Slot position = source axis.  A CACategorical slot consumes cat.ndim source
  #  axes (rank-1 = one axis, rank-N = several axes collapsed into one group
  #  axis); a nil slot is a band (held) axis.  ALL axes must be given
  #  explicitly -- the rank-sum must equal self.ndim, trailing omission / nil
  #  fill is forbidden (explicit > implicit).  The value is used as a
  #  shape TEMPLATE only (its data is never read).
  def axis_group(*slots)
    CAAxisGroup.new(self, slots)
  end
end
