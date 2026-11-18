# Complex-component accessors (real / real= / imag / imag= / real? /
# is_real).  Loaded eagerly BEFORE carray/lazy.rb, because lazy.rb takes
# `instance_method(:real)` (and the imag equivalent) at load time -- these
# defs must exist by then.

class CArray

  # complex number
  #
  # ---------------------------------------------------------------------------
  # DO NOT RETIRE real / real= / imag / imag= IN FAVOUR OF THE LAZY FRAMEWORK
  # ---------------------------------------------------------------------------
  #
  # A recurring temptation is to consider these methods redundant now that the
  # lazy substrate provides `c.lazy.real` / `c.lazy.imag` via CAMonOp chains
  # (cast_<float> for real; imag_i + cast_<float> for imag — see
  # lib/carray/lazy.rb).  They are NOT redundant.  The two paths are
  # **complementary** and serve different abstractions:
  #
  #   c.real        (here)          -> CAField:  mutable zero-copy view into
  #                                              the byte slot of complex
  #                                              storage.  Read AND write.
  #   c.lazy.real   (lazy.rb)       -> CAMonOp:  read-only lazy chain node
  #                                              for streaming consumption.
  #
  # The CAField path supports in-place mutation idioms that the lazy framework
  # cannot express:
  #
  #   c = CArray.cmplx128(10)
  #   c.real.seq!(1)        # write 1..10 into real slot, zero-copy
  #   c.imag.seq!(-1,-1)    # write -1..-10 into imag slot
  #   c.real = some_array   # bulk write into real slot
  #
  # These are used by spec/Features/feature_stat_spec.rb and by user code
  # patterns CArray's "byte-slot mutable view" capability is designed to
  # support (= writing to `.real` stores into the real part in place;
  # CAField makes it a zero-copy abstraction available across all
  # CAStride-based view algebra).
  #
  # Architecturally:
  #   - lib/carray/lazy.rb's `real`/`imag` overrides dispatch to CAMonOp
  #     when self is a lazy view, and fall through to the defs here for eager
  #     parents (via `instance_method(:real)` taken at load time).
  #     This file MUST be required before carray/lazy.rb (see carray.rb), and
  #     removing these defs would break the lazy.rb load.
  #
  #   - ext/ca_obj_stride.c recognises `CAField .real/.imag over complex`
  #     as a first-class byte-mismatched reinterpret pattern.  Architectural
  #     commitment is already written into the C layer.
  #
  # Outright deletion is a regression on a documented capability (the lazy
  # framework's read-only chain does not replace the CAField mutable view).
  # ---------------------------------------------------------------------------

  # @overload real
  #   Returns the real part of `self`. For a complex array it is a
  #   mutable {CAField} view of the real-part slot; for a real numeric
  #   array a {CARefer} view of `self`. Writing to either view updates
  #   `self` in place. Each call returns a new view, so freezing one or
  #   giving it attributes does not reach `self` or later calls. For an
  #   object array it is a new array of each cell's `real`, as {#imag} gives
  #   each cell's `imaginary`. Masked cells stay masked.
  #   @return [CArray]
  #   @raise [CArray::DataTypeError] for a fixlen array or a Face (a time,
  #     a duration, a categorical), whose cells are not numbers.
  def real
    refuse_partless("real")
    return send(:real_i) if object?
    if complex?
      case data_type
      when CA_CMPLX64  then field(0, CA_FLOAT32)
      when CA_CMPLX128 then field(0, CA_FLOAT64)
      end
    else
      scalar? ? self : self[]
    end
  end

  # @overload real=(val)
  #   Sets the real-part slot to `val` via {#real}.
  #   @param val [CArray, Numeric] value to broadcast.
  #   @return [Object] `val`.
  #   @raise [CArray::DataTypeError] for a fixlen array or a Face (a time,
  #     a duration, a categorical), whose cells are not numbers.
  def real= (val)
    refuse_partless("real=")
    real[] = val
  end

  # @overload imag
  #   Returns the imaginary part of `self`. For a complex array the
  #   result is a new mutable {CAField} view of the imaginary slot on
  #   each call; writing to it updates `self` in place. For an object array each
  #   cell's `imaginary`; for a real array a fresh independent CArray
  #   filled with 0. Masked cells stay masked.
  #   @return [CArray]
  #   @raise [CArray::DataTypeError] for a fixlen array or a Face (a time,
  #     a duration, a categorical), whose cells are not numbers.
  def imag
    refuse_partless("imag")
    if object?
      return imag_i
    end
    if not complex?
      zero = template { 0 }
      zero.inherit_mask(self) if has_mask?
      return zero
    end
    case data_type
    when CA_CMPLX64  then field(4, CA_FLOAT32)
    when CA_CMPLX128 then field(8, CA_FLOAT64)
    end
  end

  # @overload imag=(val)
  #   Sets the imaginary-part slot to `val` (complex arrays only).
  #   @param val [CArray, Numeric] value to broadcast.
  #   @return [Object] `val`.
  #   @raise [CArray::DataTypeError] when `self` is not a complex array.
  def imag= (val)
    refuse_partless("imag=")
    if complex?
      imag[] = val
    else
      raise CArray::DataTypeError, "not a complex array"
    end
  end

  # @overload real?
  #   Returns whether every element of `self` is real (imaginary
  #   part is zero for complex arrays; always `true` for real
  #   numeric arrays).
  #   @return [Boolean]
  #   @raise [CArray::DataTypeError] when `self` is not a numeric array.
  def real?
    if complex?
      imag.eq(0).all
    elsif numeric? && ! face?
      true
    else
      refuse_non_numeric_realness("real?")
    end
  end

  # @overload is_real
  #   Returns an element-wise boolean CArray marking cells whose
  #   imaginary part is zero (all-true for real numeric arrays).
  #   @return [CArray]
  #   @raise [CArray::DataTypeError] when `self` is not a numeric array.
  def is_real
    if complex?
      imag.eq(0)
    elsif numeric? && ! face?
      self.true
    else
      refuse_non_numeric_realness("is_real")
    end
  end

  # An array whose cells are not numbers (object, fixlen, boolean, a Face)
  # has no real / imaginary parts to answer about.
  private def refuse_non_numeric_realness (verb)
    what = CArray::Inspector.type_label(self)
    what = "data_type #{what}" unless face?
    raise CArray::DataTypeError, "#{verb}: not defined for #{what}"
  end

  # Fixlen cells and a Face's cells are not numbers, so they have no real
  # and imaginary parts.  Boolean cells are the numbers 0 and 1, and an
  # object cell answers for itself.
  private def refuse_partless (verb)
    if face? || ! ( numeric? || boolean? || object? )
      refuse_non_numeric_realness(verb)
    end
  end

end
