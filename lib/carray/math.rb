module CAMath

  module_function

  # Module-function front-ends for binop math methods registered on
  # CArray by mkkernel.  A CArray first argument answers through its own
  # method, in its own data_type; any other first argument, and an
  # integer CArray for a function defined only on floats, is taken as
  # float64, so `CAMath.hypot(3, arr)` works.  When no argument is a
  # CArray, the answer is the one cell as a Ruby value
  # (`CAMath.hypot(3, 4)` is `5.0`), as for the one-argument functions
  # defined in C.

  # @overload expm1(x)
  #   Returns `exp(x) - 1` element-wise.  A CArray answers in its own
  #   `data_type` (integer input widens to float64, as {CArray#expm1}
  #   does); any other value is taken as float64.
  #   @param x [CArray, Numeric] input value.
  #   @return [CArray, Numeric] a Ruby number when no argument is a CArray.
  def expm1(x)
    x.is_a?(CArray) ? x.expm1 : number_answer(float_operand(x, "expm1").expm1)
  end

  # @overload log1p(x)
  #   Returns `log(1 + x)` element-wise.  A CArray answers in its own
  #   `data_type` (integer input widens to float64, as {CArray#log1p}
  #   does); any other value is taken as float64.
  #   @param x [CArray, Numeric] input value.
  #   @return [CArray, Numeric] a Ruby number when no argument is a CArray.
  def log1p(x)
    x.is_a?(CArray) ? x.log1p : number_answer(float_operand(x, "log1p").log1p)
  end

  # @overload atan2(y, x)
  #   Returns the element-wise arc tangent of `y / x` with quadrant
  #   selection.
  #   @param y [CArray, Numeric] numerator.
  #   @param x [CArray, Numeric] denominator.
  #   @return [CArray, Numeric] a Ruby number when no argument is a CArray.
  def atan2(y, x); number_answer(float_operand(y, "atan2").atan2(x), y, x); end

  # @overload hypot(x, y)
  #   Returns the element-wise Euclidean distance `sqrt(x^2 + y^2)`.
  #   @param x [CArray, Numeric] first leg.
  #   @param y [CArray, Numeric] second leg.
  #   @return [CArray, Numeric] a Ruby number when no argument is a CArray.
  def hypot(x, y); number_answer(float_operand(x, "hypot").hypot(y), x, y); end

  # @overload copysign(x, y)
  #   Returns `|x|` with the sign of `y`, element-wise.
  #   @param x [CArray, Numeric] magnitude source.
  #   @param y [CArray, Numeric] sign source.
  #   @return [CArray, Numeric] a Ruby number when no argument is a CArray.
  def copysign(x, y); number_answer(float_operand(x, "copysign").copysign(y), x, y); end

  # @overload logaddexp(x, y)
  #   Returns `log(exp(x) + exp(y))` computed to avoid overflow,
  #   element-wise.
  #   @param x [CArray, Numeric] first log-space value.
  #   @param y [CArray, Numeric] second log-space value.
  #   @return [CArray, Numeric] a Ruby number when no argument is a CArray.
  def logaddexp(x, y); number_answer(float_operand(x, "logaddexp").logaddexp(y), x, y); end

  # @overload nextafter(x, y)
  #   Returns the next representable float from `x` toward `y`,
  #   element-wise.
  #   @param x [CArray, Numeric] starting value.
  #   @param y [CArray, Numeric] direction target.
  #   @return [CArray, Numeric] a Ruby number when no argument is a CArray.
  def nextafter(x, y); number_answer(float_operand(x, "nextafter").nextafter(y), x, y); end

  # @overload fmod(x, y)
  #   Returns the C-style `fmod(x, y)` element-wise (sign follows `x`).
  #   @param x [CArray, Numeric] dividend.
  #   @param y [CArray, Numeric] divisor.
  #   @return [CArray, Numeric] a Ruby number when no argument is a CArray.
  def fmod(x, y)
    number_answer((x.is_a?(CArray) ? x : float_operand(x, "fmod")).fmod(y), x, y)
  end

  # A float or complex CArray as it is; anything else as float64.  A Ruby
  # Array is refused, as it is in the other argument.
  def float_operand(x, name)
    return x if x.is_a?(CArray) && (x.float? || x.complex?)
    CArray.send(:refuse_ruby_array, name, "an operand") if x.is_a?(Array)
    CArray.wrap_readonly(x, :float64)
  end
  private_class_method :float_operand

  # The answer out of a function: the one cell as a Ruby value when no
  # operand is a CArray, else out.
  def number_answer(out, *operands)
    operands.any?(CArray) ? out : out[0]
  end
  private_class_method :number_answer

  # A number as a one-cell CArray, as the one-argument functions defined
  # in C take it: an Integer in the int64 range, a Float and a Complex in
  # their own types, any other number as an object cell.  A CArray is
  # returned as it is; anything else is refused.
  def number_operand(x, name)
    return x if x.is_a?(CArray)
    CArray.send(:refuse_ruby_array, name, "an operand") if x.is_a?(Array)
    unless x.is_a?(Numeric)
      raise TypeError, "#{name}: #{x.class} is not a number or a CArray"
    end
    if x.is_a?(Integer) && x.abs >= 2**63
      CScalar.new(:object) { x }
    else
      CArray.cast(x)
    end
  end
  private_class_method :number_operand

  # @overload min(*argv)
  #   Returns the element-wise minimum of the arguments, compared as
  #   {CArray#pmin} compares them: the answer is in the type that `pmin`
  #   gives (`CAMath.min(CA_INT64([3]), 2.5)` is a float64 array of
  #   `2.5`).  A number is taken as the one-argument functions take it.
  #   When no argument is a CArray, the answer is a Ruby number
  #   (`CAMath.min(3, 2.5)` is `2.5`).
  #   @param argv [Array<CArray, Numeric>] operands.
  #   @return [CArray, Numeric] a fresh CArray, or a Ruby number when no
  #     argument is a CArray.
  #   @raise [ArgumentError] when no argument is given.
  #   @raise [TypeError] when an argument is neither a number nor a CArray.
  def min(*argv)
    fold_operands(argv, :pmin, "min")
  end

  # @overload max(*argv)
  #   Returns the element-wise maximum of the arguments, compared as
  #   {CArray#pmax} compares them: the answer is in the type that `pmax`
  #   gives (`CAMath.max(CA_INT64([3]), 2.5)` is a float64 array of
  #   `3.0`).  A number is taken as the one-argument functions take it.
  #   When no argument is a CArray, the answer is a Ruby number
  #   (`CAMath.max(3, 2.5)` is `3.0`).
  #   @param argv [Array<CArray, Numeric>] operands.
  #   @return [CArray, Numeric] a fresh CArray, or a Ruby number when no
  #     argument is a CArray.
  #   @raise [ArgumentError] when no argument is given.
  #   @raise [TypeError] when an argument is neither a number nor a CArray.
  def max(*argv)
    fold_operands(argv, :pmax, "max")
  end

  # The operands of min / max folded left to right with op (pmin or pmax).
  def fold_operands(argv, op, name)
    raise ArgumentError, "#{name}: no operand is given" if argv.empty?
    operands = argv.map { |x| number_operand(x, name) }
    out = operands.drop(1).inject(operands.first) { |acc, x| acc.send(op, x) }
    out = out.copy if operands.size == 1
    number_answer(out, *argv)
  end
  private_class_method :fold_operands

end
