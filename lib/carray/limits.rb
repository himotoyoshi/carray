#  What each numeric data type can hold, as constants on CArray::Limits.
#
#      CArray::Limits::INT32_MAX        #  =>  2147483647
#      CArray::Limits::FLOAT32_EPSILON  #  =>  1.1920928955078125e-07
#
#  MIN and MAX bracket the range for every numeric type alike, so for a
#  float type MIN is the bottom of the range, not Ruby's Float::MIN:
#
#      CArray::Limits::FLOAT64_MIN      #  => -1.7976931348623157e+308
#      Float::MIN                       #  =>  2.2250738585072014e-308
#
#  Ruby's Float::MIN is the smallest positive normal, which is TINY here.
#  Code that has to bracket a type without knowing whether it is integer
#  or float reads MIN and MAX and is right either way.
#
#  Only the integer and float types have limits.  A complex type is a
#  pair of floats and is bounded by its component's limits (FLOAT32_* for
#  cmplx64, FLOAT64_* for cmplx128).  boolean, fixlen and object have no
#  numeric range.

class CArray

  module Limits

    #  The integer widths come from the extension rather than from a
    #  table written here, so a platform where a type is not the usual
    #  width is described correctly instead of confidently mis-described.

    {
      int8:  true,  int16:  true,  int32:  true,  int64:  true,
      uint8: false, uint16: false, uint32: false, uint64: false,
    }.each do |type, signed|
      bits = 8 * CArray.sizeof(type)
      name = type.to_s.upcase
      if signed
        const_set(:"#{name}_MIN", -(2 ** (bits - 1)))
        const_set(:"#{name}_MAX", 2 ** (bits - 1) - 1)
      else
        const_set(:"#{name}_MIN", 0)
        const_set(:"#{name}_MAX", 2 ** bits - 1)
      end
    end

    #  float32 and float64 are IEEE-754 binary32 and binary64, and the
    #  four values below follow from the format: with `p` significand
    #  bits (the implicit one included) and `emax` the exponent of the
    #  largest finite value,
    #
    #      EPSILON = 2 ** (1 - p)          the step from 1.0 to the next float
    #      MAX     = (2 - EPSILON) * 2 ** emax
    #      MIN     = -MAX                  every format here is symmetric
    #      TINY    = 2 ** (1 - emax)       the smallest positive normal
    #
    #  All four are exactly representable as a Ruby Float, binary32
    #  included, so nothing is rounded on the way in.  The width is
    #  checked rather than assumed: on a platform where C float or double
    #  is not one of these formats the arithmetic below would be wrong,
    #  and a wrong limit is worse than a missing one.

    {
      float32: [4, 24, 127],
      float64: [8, 53, 1023],
    }.each do |type, (bytes, precision, max_exponent)|
      actual = CArray.sizeof(type)
      unless actual == bytes
        raise "#{type} is #{actual} bytes wide, not the #{bytes * 8}-bit IEEE-754 " \
              "format its limits are derived from"
      end
      name    = type.to_s.upcase
      epsilon = 2.0 ** (1 - precision)
      max     = (2.0 - epsilon) * 2.0 ** max_exponent
      const_set(:"#{name}_EPSILON", epsilon)
      const_set(:"#{name}_MAX",     max)
      const_set(:"#{name}_MIN",     -max)
      const_set(:"#{name}_TINY",    2.0 ** (1 - max_exponent))
    end

  end

end
