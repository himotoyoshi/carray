#  NumPy / Numo-style factory class methods on CArray, kept as a
#  soft compatibility layer.
#
#  carray's own idiom for building arrays is the typed constructor
#  (CArray.float64(3, 3) { 0 }, CArray.new(:int32, [3]), CA_INT32([1, 2,
#  3]) and friends).  The methods below -- zeros / ones / eye / identity
#  / linspace / arange / full / empty -- do the same work under
#  NumPy-flavoured names, so that code ported from NumPy or Numo does not
#  stop at the first line that creates an array:
#
#     np.zeros((3, 3))                -> CArray.zeros([3, 3])
#     np.zeros((3, 3), dtype=np.int32) -> CArray.zeros(3, 3, data_type: :int32)
#     np.full((3, 3), 7)              -> CArray.full([3, 3], 7)
#     np.linspace(0.0, 1.0, 5)        -> CArray.linspace(0.0, 1.0, 5)
#
#  The shape-taking methods accept both the splat form (zeros(3, 3)) and
#  a single Array (zeros([3, 3])).  The element type is given with the
#  `data_type:` keyword, as everywhere else in carray.
#
#  meshgrid lives in lib/carray/methods/meshgrid.rb (autoloaded).

class CArray

  class << self

    # @overload zeros(*shape, data_type: :float64)
    #   Returns a new CArray of the given shape filled with zeros.
    #   Shape accepts both splat Integers and a single Array.
    #   @param shape [Array<Integer>, Array<Array<Integer>>] shape
    #     of the result.
    #   @param data_type [Symbol, String, Integer] element type.
    #   @return [CArray]
    def zeros (*args, data_type: CA_FLOAT64)
      CArray.new(data_type, factory_shape(args)).zero
    end

    # @overload ones(*shape, data_type: :float64)
    #   Returns a new CArray of the given shape filled with ones.
    #   Same shape rules as {zeros}.
    #   @param shape [Array<Integer>, Array<Array<Integer>>]
    #   @param data_type [Symbol, String, Integer] element type.
    #   @return [CArray]
    def ones (*args, data_type: CA_FLOAT64)
      CArray.new(data_type, factory_shape(args)).one
    end

    # @overload eye(n, m = n, k = 0, data_type: :float64)
    #   Returns a 2-D CArray with ones on the `k`-th diagonal and
    #   zeros elsewhere.
    #   @param n [Integer] number of rows.
    #   @param m [Integer] number of columns; defaults to `n`.
    #   @param k [Integer] diagonal offset (positive above the main
    #     diagonal, negative below).
    #   @param data_type [Symbol, String, Integer] element type.
    #   @return [CArray] shape `(n, m)`.
    def eye (n, m = nil, k = 0, data_type: CA_FLOAT64)
      m ||= n
      mat = CArray.new(data_type, [n, m])
      if k >= 0
        count = [n, m - k].min
        start = k
      else
        count = [n + k, m].min
        start = (-k) * m
      end
      if count > 0
        mat[(start..start + (count - 1) * (m + 1)) % (m + 1)] = 1
      end
      mat
    end

    # @overload identity(n, data_type: :float64)
    #   Returns the `n` by `n` identity matrix.
    #   @param n [Integer] matrix size.
    #   @param data_type [Symbol, String, Integer] element type.
    #   @return [CArray] shape `(n, n)`.
    def identity (n, data_type: CA_FLOAT64)
      mat = CArray.new(data_type, [n, n])
      mat[(0..) % (n + 1)] = 1
      mat
    end

    # @overload linspace(x1, x2, n = 100, data_type: nil)
    #   Returns a 1-D CArray of `n` values evenly spaced from `x1`
    #   to `x2` inclusive. The values are computed in float64 with the
    #   step `(x2 - x1) / (n - 1)`. For an integer `data_type` they are
    #   then floored (rounded toward -infinity, not toward zero), so
    #   both endpoints are hit exactly when `x1` and `x2` are
    #   integer-valued.
    #
    #   Without `data_type:`, the result is float64 for real inputs
    #   (integer inputs included) and complex for complex inputs.
    #
    #   @param x1 [Numeric] first value.
    #   @param x2 [Numeric] last value.
    #   @param n [Integer] number of samples.
    #   @param data_type [Symbol, String, Integer, nil] element type.
    #   @return [CArray]
    #   @raise [RangeError] if a value does not fit in `data_type`.
    def linspace (x1, x2, n = 100, data_type: nil)
      raise TypeError, "linspace: n must be an Integer (got #{n.class})" unless n.is_a?(Integer)
      unless data_type
        data_type = guess_data_type_from_values(x1, x2)
        data_type = CA_FLOAT64 if data_type == CA_INT64
      end
      #  span is float-only ("N evenly-spaced integers" is ambiguous --
      #  see basics.rb).  A non-float target goes through a float64
      #  span, then floor + cast.
      float_out = CArray.new(CA_FLOAT64, [n]).span(x1.to_f..x2.to_f)
      return float_out if CArray.data_type_name(data_type) == "float64"
      # to_type masks a cell the type cannot hold; linspace refuses it
      # instead, as arange does.
      # coerce: the type the caller asked for
      out = float_out.floor.to_type(data_type)
      if out.any_masked?
        raise RangeError,
              "linspace: #{x1.inspect}..#{x2.inspect} is out of range for #{out.data_type_name}"
      end
      out
    end

    # @overload arange(stop, data_type: nil)
    #   Returns a 1-D CArray with values `0, 1, ..., stop - 1`.
    #   @param stop [Numeric] exclusive upper bound.
    #   @param data_type [Symbol, String, Integer, nil] element type;
    #     guessed from the arguments when omitted.
    #   @return [CArray]
    # @overload arange(start, stop, data_type: nil)
    #   Returns `start, start + 1, ..., stop - 1`.
    #   @param start [Numeric] inclusive lower bound.
    #   @param stop [Numeric] exclusive upper bound.
    #   @param data_type [Symbol, String, Integer, nil] element type.
    #   @return [CArray]
    # @overload arange(start, stop, step, data_type: nil)
    #   Returns values from `start` to `stop` (exclusive) stepping
    #   by `step`.
    #   @param start [Numeric] inclusive lower bound.
    #   @param stop [Numeric] exclusive upper bound.
    #   @param step [Numeric] spacing.
    #   @param data_type [Symbol, String, Integer, nil] element type.
    #   @return [CArray]
    def arange (*args, data_type: nil)
      case args.size
      when 3
        start, stop, step = *args
      when 2
        start, stop = *args
        step = 1
      when 1
        start = 0
        stop, = *args
        step = 1
      else
        raise ArgumentError, "wrong number of arguments (given #{args.size}, expected 1..3)"
      end
      raise ArgumentError, "step must not be 0" if step == 0
      data_type ||= guess_data_type_from_values(start, stop, step)
      #  The element count comes from the arguments as given, not from
      #  the target data type: arange(0, 1, 0.25, data_type: :int32)
      #  counts four elements from the float step and truncates them on
      #  store.  Integer arguments count exactly (divmod) so that a step
      #  dividing the span evenly does not gain a spurious element
      #  through float rounding.
      span = stop - start
      if span.is_a?(Integer) && step.is_a?(Integer)
        q, r = span.divmod(step)
        n = r.zero? ? q : q + 1
      else
        n = (span.to_f / step).ceil
      end
      n = 0 if n < 0
      CArray.new(data_type, [n]).seq(start, step)
    end

    # @overload full(shape, fill_value, data_type: nil)
    #   Returns a new CArray of the given shape filled with
    #   `fill_value`. `shape` accepts an Integer or an Array of
    #   Integers. Without `data_type:`, the element type is inferred
    #   from `fill_value`.
    #   @param shape [Integer, Array<Integer>]
    #   @param fill_value [Object] value used to fill the array.
    #   @param data_type [Symbol, String, Integer, nil] element type.
    #   @return [CArray]
    def full (shape, fill_value, data_type: nil)
      data_type ||= guess_data_type_from_values(fill_value)
      shape = [shape] unless shape.is_a?(Array)
      CArray.new(data_type, shape).fill(fill_value)
    end

    # @overload empty(data_type, dim, bytes: nil)
    #   Returns a new CArray of `data_type` with the shape `dim`, whose
    #   contents are **undefined**. This is {CArray.new} without the fill:
    #   the arguments are read the same way, and the cost of zeroing the
    #   buffer is not paid. Use it when every cell is written before it is
    #   read; otherwise use `CArray.new`, which zero-fills.
    #
    #   `CA_OBJECT` is the exception: its cells are zero-initialised
    #   anyway, because the garbage collector walks them.
    #
    #   @param data_type [Symbol, String, Integer] element type.
    #   @param dim [Array<Integer>] shape of the new CArray.
    #   @param bytes [Integer, nil] element width, for `:fixlen` only.
    #   @return [CArray]
    #   @raise [ArgumentError] if a block is given -- filling an array is
    #     what `CArray.new` is for.
    # @overload empty(*shape)
    #   (NumPy / Numo compatibility) Returns a float64 CArray of the
    #   given shape whose contents are **undefined**. For another element
    #   type, use the form above.
    #   @param shape [Array<Integer>, Array<Array<Integer>>] shape.
    #   @return [CArray]
    def empty (*args, **options, &block)
      if block
        raise ArgumentError,
              "CArray.empty does not take a block " \
              "(its contents are left undefined); use CArray.new to fill."
      end
      if args.size == 2 and args[1].is_a?(Array)
        return empty_of_data_type(*args, **options)
      end
      unless options.empty?
        raise ArgumentError,
              "CArray.empty(*shape) takes no options; bytes: belongs to " \
              "CArray.empty(data_type, dim)"
      end
      CArray.__alloc_uninit__(CA_FLOAT64, factory_shape(args))
    end

    private

    def guess_data_type_from_values (*values)
      if values.all? {|v| v == true || v == false }
        CA_BOOLEAN
      elsif values.all? { |v| v.is_a?(Integer) }
        CA_INT64
      elsif values.all? { |v| v.is_a?(Float) }
        CA_FLOAT64
      elsif values.all? { |v| v.is_a?(Complex) }
        CA_CMPLX128
      else
        CA_OBJECT
      end
    end

    # Accept both foo(3, 4) and foo([3, 4]).
    def factory_shape (args)
      if args.size == 1 && args.first.is_a?(Array)
        args.first
      else
        args
      end
    end

  end

end
