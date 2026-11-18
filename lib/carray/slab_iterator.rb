# CASlabIterator.
#
# Created by the C indexer dispatch when an index uses the `:>` slab-axis
# sigil (e.g. `ca[nil, :>, :>]`).  It is a thin sugar over each_slab /
# map_slab / reduce_slab: `:>` axes become the slab handed to the block;
# the remaining (sliced) axes are the outer iteration space.
#
#   ca[nil, :>].each { |row| ... }       # = ca.each_slab(axis: 1)
#   ca[2..5, :>, :>].map { |slab| ... }  # = ca[2..5,nil,nil].map_slab(axis: [-2,-1])
#
# Surface is intentionally minimal (each / map / reduce); to_a / count /
# size and other Enumerable extras are deferred.
#
# Naming note: distinct from the C-defined `CArray::SlabIterator` engine
# in ext/carray_slab.c -- this is the Ruby-level sigil iterator that
# delegates to each_slab / map_slab / reduce_slab.  Loaded lazily via
# autoload from lib/carray/autoload/autoload_base.rb on first
# `ca[..., :>]` evaluation.

class CASlabIterator < CAIterator
  # Built from C via `CASlabIterator.new(source, slab_axes)`: `source`
  # is the sliced base view (with `:>` axes as full range), `slab_axes` are
  # the positions marked with `:>`.
  def initialize (source, slab_axes)
    @source = source
    @slab_axes = slab_axes
    rdim = source.shape
    @outer_positions = (0...source.ndim).reject { |k| slab_axes.include?(k) }.freeze
    @shape             = @outer_positions.map { |k| rdim[k] }
    @ndim            = @shape.size
    self
  end

  attr_reader :slab_axes

  # @overload each { |slab| ... }
  #   Yields each slab as an inner CArray. Without a block, returns
  #   an `Enumerator`.
  #   @yieldparam slab [CArray]
  #   @return [Enumerator, self]
  def each (&block)
    return to_enum(:each) unless block
    @source.each_slab(axis: @slab_axes, &block)
    self
  end

  # @overload map { |slab| ... }
  #   Returns a new CArray built by applying the block to each slab,
  #   delegating to `map_slab`.
  #   @yieldparam slab [CArray]
  #   @yieldreturn [Object] per-slab result.
  #   @return [CArray]
  def map (&block)
    @source.map_slab(axis: @slab_axes, &block)
  end

  # @overload reduce(data_type: nil) { |slab| ... }
  #   Custom per-slab reduction: the block receives each slab and returns one
  #   value for it.  The values fill an array of the outer shape, in
  #   `:object` cells unless `data_type:` is given, as the other iterators'
  #   `reduce` does.
  #   @yieldparam slab [CArray]
  #   @return [CArray]
  # @overload reduce(init, data_type: nil) { |acc, elem| ... }
  #   Per-slab element fold: each slab's present cells are folded element by
  #   element from a copy of `init` (`init.dup`). A masked cell is not passed;
  #   a slab with none present answers `init`.
  #   @param init [Object] initial accumulator.
  #   @return [CArray]
  def reduce (*args, data_type: nil, &block)
    if args.size > 1
      raise ArgumentError, "reduce: wrong number of arguments (given #{args.size}, expected 0..1)"
    end
    data_type ||= CA_OBJECT
    if args.empty?
      @source.reduce_slab(axis: @slab_axes, data_type: data_type, &block)
    else
      @source.reduce_slab(axis: @slab_axes, init: args[0], data_type: data_type, &block)
    end
  end

  # ---- named reductions -------------------------------------------------
  #
  # A per-slab reduction that folds each slab to one value is exactly the core
  # per-axis reduction over the slab axes, so every reduction is a direct
  # delegation to `source.<op>(axis: slab_axes)`. This inherits the core
  # data type, mask, empty/all-masked (identity vs UNDEF) and epsilon-close
  # contracts unchanged -- there is no separate slab reduction kernel. (Unlike
  # the map / reduce block surface, these are mask-aware: they route through the
  # core reduction, which handles masked sources.)

  # Each reduction below delegates to `source.<op>(axis: slab_axes)`, so it
  # inherits the core data type, mask, empty / all-masked and epsilon-close
  # contracts unchanged.  See {CAIterator} for what each one computes.
  #
  # @!method sum
  #   Per-slab sum.
  #   @return [CArray] one value per slab (shape = {#shape}).
  # @!method accumulate
  #   Per-slab sum kept in the source's own data type, wrapping at its width,
  #   as the core `accumulate` does -- `sum` answers in the type the core
  #   promotes to (float64 for integers).
  #   @return [CArray] one value per slab
  # @!method prod
  #   Per-slab product.
  #   @return [CArray] one value per slab
  # @!method mean
  #   Per-slab arithmetic mean.
  #   @return [CArray] one value per slab
  # @!method min
  #   Per-slab minimum.
  #   @return [CArray] one value per slab
  # @!method max
  #   Per-slab maximum.
  #   @return [CArray] one value per slab
  # @!method variance
  #   Per-slab sample variance (divisor `n - 1`).
  #   @return [CArray] one value per slab
  # @!method stddev
  #   Per-slab sample standard deviation (divisor `n - 1`).
  #   @return [CArray] one value per slab
  # @!method variancep
  #   Per-slab population variance (divisor `n`).
  #   @return [CArray] one value per slab
  # @!method stddevp
  #   Per-slab population standard deviation (divisor `n`).
  #   @return [CArray] one value per slab
  # @!method all
  #   Whether every cell of each slab is true.
  #   @return [CArray] `:boolean`, one value per slab
  # @!method any
  #   Whether any cell of each slab is true.
  #   @return [CArray] `:boolean`, one value per slab
  # @!method minmax
  #   Per-slab minimum and maximum, found in one pass.
  #   @return [Array<CArray>] the pair `[min, max]`
  # @!method min_index
  #   Per-slab position of the minimum, local to the slab axes.
  #   @return [CArray] one index per slab
  # @!method max_index
  #   Per-slab position of the maximum, local to the slab axes.
  #   @return [CArray] one index per slab
  # @!method min_addr
  #   Per-slab flat source address of the minimum -- which source cell holds it.
  #   @return [CArray] one flat address per slab
  # @!method max_addr
  #   Per-slab flat source address of the maximum.
  #   @return [CArray] one flat address per slab
  #
  # Each takes `min_count:` and `fill_value:` and passes them to the core
  # reduction, as the other iterators do; `all` and `any` take neither, as
  # the core ones do not.
  [:sum, :accumulate, :prod, :mean, :min, :max, :variance, :stddev,
   :variancep, :stddevp, :minmax, :min_index, :max_index,
   :min_addr, :max_addr].each do |op|
    class_eval <<~RUBY, __FILE__, __LINE__ + 1
      def #{op} (min_count: nil, fill_value: nil)
        @source.#{op}(axis: @slab_axes, **reduce_options(min_count, fill_value))
      end
    RUBY
  end

  [:all, :any].each do |op|
    class_eval <<~RUBY, __FILE__, __LINE__ + 1
      def #{op} (**kw)
        @source.#{op}(axis: @slab_axes, **CAIterator.send(:reduce_keywords, :#{op}, kw))
      end
    RUBY
  end

  # @!method first
  #   Per-slab first present value, in row-major order over the slab axes;
  #   UNDEF for a slab with none.
  #   @return [CArray] one value per slab
  # @!method last
  #   Per-slab last present value; UNDEF for a slab with none.
  #   @return [CArray] one value per slab
  # @!method nunique
  #   Per-slab number of distinct present values (int64); 0 for a slab with
  #   none.
  #   @return [CArray] one count per slab
  #
  # These take no `min_count:` or `fill_value:`, as the core ones do not.
  [:first, :last, :nunique].each do |op|
    class_eval <<~RUBY, __FILE__, __LINE__ + 1
      def #{op} (**kw)
        @source.#{op}(axis: @slab_axes, **CAIterator.send(:reduce_keywords, :#{op}, kw))
      end
    RUBY
  end

  # @overload count(v = <none>)
  #   Per-slab count, delegating to `source.count(..., axis: slab_axes)`.
  #   No argument counts present (non-masked) cells; `count(UNDEF)` counts
  #   masked cells; `count(v)` counts cells equal to `v`.
  #   @return [CArray] one count per slab
  def count (*args, **kw)
    return count_not_masked(**kw) if args.empty?
    # CABlock / CAWindow shadow #count with a geometry accessor, and @source
    # may be such a view, so dispatch CArray#count explicitly for count(v).
    count_cells(@source, *args, axis: @slab_axes,
                                             **CAIterator.send(:reduce_keywords, :count, kw))
  end

  # @overload count_not_masked
  #   Per-slab count of present (non-masked) cells.
  #   @return [CArray]
  def count_not_masked (**kw)
    @source.count_not_masked(axis: @slab_axes,
                                **CAIterator.send(:reduce_keywords, :count_not_masked, kw))
  end

  # @overload count_masked
  #   Per-slab count of masked cells.
  #   @return [CArray]
  def count_masked (**kw)
    @source.count_masked(axis: @slab_axes,
                            **CAIterator.send(:reduce_keywords, :count_masked, kw))
  end

  # @overload elements
  #   Per-slab cell count (structural, mask-independent). Every slab has the
  #   same shape, so this is a constant array shaped like the outer iteration
  #   space.
  #   @return [CArray]
  def elements
    sz  = @slab_axes.inject(1) { |p, ax| p * @source.shape[ax] }
    # count_not_masked gives the correct output shape (and, unlike bare #count,
    # is not shadowed by CABlock / CAWindow); overwrite with the constant size.
    out = @source.count_not_masked(axis: @slab_axes)
    out[] = sz
    out
  end

  # ---- order statistics (tier 3) ----------------------------------------
  #
  # Core order statistics take a single integer axis, so a single slab axis is
  # delegated directly (fast C path) and a multi-axis slab is folded per slab
  # with reduce_slab (each slab flattened). Masked cells are left out, as in
  # `CArray#median(axis:)`.

  # @overload median(min_count: nil, fill_value: nil)
  #   Per-slab median.
  #   @return [CArray]
  def median (min_count: nil, fill_value: nil)
    opts = reduce_options(min_count, fill_value)
    if @slab_axes.size == 1
      @source.median(axis: @slab_axes[0], **opts)
    else
      @source.reduce_slab(axis: @slab_axes) { |s| s.median(**opts) }
    end
  end

  # @overload percentile(p, min_count: nil, fill_value: nil)
  #   Per-slab percentile(s), in the form `CArray#percentile` returns: one p
  #   gives one CArray, an Array of p an Array of CArrays, and several p
  #   (or a CArray of p) one CArray with the p axes in front.
  #   @return [CArray, Array<CArray>]
  def percentile (*pers, min_count: nil, fill_value: nil)
    opts = reduce_options(min_count, fill_value)
    if @slab_axes.size == 1
      @source.percentile(*pers, axis: @slab_axes[0], **opts)
    else
      list, form = CArray.send(:percentile_arguments, pers)
      answers = list.map { |p| @source.reduce_slab(axis: @slab_axes) { |s| s.percentile(p, **opts) } }
      CArray.send(:percentile_answer, answers, form)
    end
  end

  # @overload quantile
  #   Per-slab five-number summary `[min, Q1, median, Q3, max]` (five CArrays),
  #   as `CArray#quantile`.
  #   @return [Array<CArray>]
  def quantile (*args, min_count: nil, fill_value: nil)
    CAIterator.send(:refuse_quantile_arguments, args)
    opts = reduce_options(min_count, fill_value)
    if @slab_axes.size == 1
      @source.quantile(axis: @slab_axes[0], **opts)
    else
      [0, 25, 50, 75, 100].map { |p|
        @source.reduce_slab(axis: @slab_axes) { |s| s.percentile(p, **opts) }
      }
    end
  end

  # ---- order surface ----------------------------------------------------
  #
  # sort_addr / sort_index lift the core order surface per slab. Core sort takes
  # a single axis, so a one-axis slab delegates straight to the C path (unlike
  # the reductions above, sort does not accept an axis array). A multi-axis slab
  # has no single sort axis, so it raises; sort one axis at a time.

  # @overload sort_addr(masked_position: :last)
  #   Per-slab sort by flat source address. Delegates to
  #   `source.sort_addr(axis: slab_axis, masked_position:)`: source-shaped,
  #   each slab's cells carry the flat source addresses that sort that slab
  #   ascending, the masked cells last (or first with `:first`).
  #   @param masked_position [Symbol] `:last` (default) or `:first`.
  #   @return [CArray] source-shaped int64
  def sort_addr (masked_position: :last)
    @source.sort_addr(axis: single_sort_axis(:sort_addr), masked_position: masked_position)
  end

  # @overload sort_index
  #   Per-slab sort by axis-local index (usable with take_along_axis).
  #   Delegates to `source.sort_index(axis: slab_axis)`: source-shaped, the
  #   axis-local rank order within the slab axis.
  #   @return [CArray] source-shaped int64
  def sort_index
    @source.sort_index(axis: single_sort_axis(:sort_index))
  end

  # ---- weighted (tier 2) ------------------------------------------------
  #
  # Delegated to the core weighted reduction over the slab axes; `weights` has
  # the same shape as the source (one weight per cell). Core wsum / wmean
  # accept multi-axis, so this covers multi-axis slabs directly.

  # @overload wsum(weights, min_count: nil, fill_value: nil)
  #   Per-slab weighted sum, `weights` shaped like the source.
  #   @return [CArray]
  def wsum (weights, min_count: nil, fill_value: nil)
    @source.wsum(weights, axis: @slab_axes, **reduce_options(min_count, fill_value))
  end

  # @overload wmean(weights, min_count: nil, fill_value: nil)
  #   Per-slab weighted mean, `weights` shaped like the source.
  #   @return [CArray]
  def wmean (weights, min_count: nil, fill_value: nil)
    @source.wmean(weights, axis: @slab_axes, **reduce_options(min_count, fill_value))
  end

  # ---- segment scan: within-slab running statistics ---------------------
  #
  # A per-slab running accumulation along the slab axis is exactly the core
  # per-axis cumulative over that axis, so every scan delegates to
  # `source.<op>(axis: slab_axis)`, inheriting the core data type / mask (masked
  # cells hold the running total, output unmasked) contracts unchanged. Each
  # cell is in exactly one slab (a partition), so the running value is
  # well-defined; the surface is uniform with the family even though it
  # coincides with a plain per-axis cumulative. Core scan takes a single axis (a
  # multi-axis running accumulation is ambiguous), so a multi-axis slab raises --
  # scan one axis at a time, like the order surface.

  # @!method cumsum
  #   Per-slab inclusive running sum (float64), source-shaped.
  #   @return [CArray]
  # @!method cumprod
  #   Per-slab inclusive running product (float64), source-shaped.
  #   @return [CArray]
  # @!method cummax
  #   Per-slab inclusive running maximum (source data type), source-shaped.
  #   @return [CArray]
  # @!method cummin
  #   Per-slab inclusive running minimum (source data type), source-shaped.
  #   @return [CArray]
  # @!method cumcount
  #   Per-slab running count of present cells (int64), source-shaped.
  #   @return [CArray]
  [:cumsum, :cumprod, :cummax, :cummin, :cumcount].each do |op|
    class_eval <<~RUBY, __FILE__, __LINE__ + 1
      def #{op}
        @source.#{op}(axis: single_scan_axis(:#{op}))
      end
    RUBY
  end

  # @overload lag(n = 1)
  #   Per-slab value `n` steps earlier along the slab axis (UNDEF where the
  #   slab has none), as `source.lag(n, axis: slab_axis)`: a view of the
  #   source. A multi-axis slab has no single direction to step in, so it
  #   raises, as the scans do.
  #   @return [CArray] source-shaped
  def lag (n = 1)
    @source.lag(n, axis: single_scan_axis(:lag))
  end

  # @overload strip_mask(method:)
  #   Per-slab fill of the masked cells along the slab axis, as
  #   `source.strip_mask(method:, axis: slab_axis)`: `:forward`
  #   or `:backward`. A multi-axis slab raises, as the scans do.
  #   @return [CArray] source-shaped
  def strip_mask (method:)
    CAIterator.send(:hold_backward?, method)
    @source.strip_mask(method: method, axis: single_scan_axis(:strip_mask))
  end

  # @overload rank_index(descending: false, method: :ordinal, kind: :quick)
  #   Per-slab rank of each cell along the slab axis (int64), as
  #   `source.rank_index(axis: slab_axis, ...)`. A multi-axis slab has no
  #   single sort axis, so it raises, as sort_addr does.
  #   @return [CArray] source-shaped
  def rank_index (**kw)
    @source.rank_index(axis: single_sort_axis(:rank_index), **CAIterator.send(:reduce_keywords, :rank_index, kw))
  end

  private

  # The single slab axis for the order surface (core sort takes one integer
  # axis). A multi-axis slab has no single sort axis, so raise.
  # The reduction keywords that were given, for the core call.
  def reduce_options (min_count, fill_value)
    opts = {}
    opts[:min_count]  = min_count  unless min_count.nil?
    opts[:fill_value] = fill_value unless fill_value.nil?
    opts
  end

  def single_sort_axis (op)
    return @slab_axes[0] if @slab_axes.size == 1
    raise ArgumentError,
          "#{op}: a multi-axis slab (axes #{@slab_axes.inspect}) has no single " \
          "sort axis; sort one axis at a time"
  end

  # The single slab axis for a segment scan (core scan takes one integer axis).
  # A multi-axis slab has no single scan axis, so raise.
  def single_scan_axis (op)
    return @slab_axes[0] if @slab_axes.size == 1
    raise ArgumentError,
          "#{op}: a multi-axis slab (axes #{@slab_axes.inspect}) has no single " \
          "scan axis; scan one axis at a time"
  end
end
