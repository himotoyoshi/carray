# DOCUMENTATION ONLY — DO NOT REQUIRE.
# Stubs for the constants of CArray::Limits, which lib/carray/limits.rb
# defines with const_set.  The values written here are the ones of the
# usual widths; the library computes them from the widths of the build.
# See yard-stubs/README.md and yard-stubs/STYLE.md.

class CArray
  # What each numeric data type can hold.
  #
  #     CArray::Limits::INT32_MAX        #  =>  2147483647
  #     CArray::Limits::FLOAT32_EPSILON  #  =>  1.1920928955078125e-07
  #
  # `MIN` and `MAX` bracket the range of every numeric type alike, so for
  # a float type `MIN` is the bottom of the range and not Ruby's
  # `Float::MIN`:
  #
  #     CArray::Limits::FLOAT64_MIN      #  => -1.7976931348623157e+308
  #     Float::MIN                       #  =>  2.2250738585072014e-308
  #
  # Ruby's `Float::MIN`, the smallest positive normal value, is `TINY`
  # here.
  #
  # Only the integer and float types have limits.  A complex type is a
  # pair of floats and is bounded by the limits of its component
  # (`FLOAT32_*` for `:cmplx64`, `FLOAT64_*` for `:cmplx128`).  The
  # boolean, fixlen and object types have no numeric range.
  module Limits
    # The smallest value an `:int8` element holds.
    INT8_MIN = -128

    # The largest value an `:int8` element holds.
    INT8_MAX = 127

    # The smallest value an `:int16` element holds.
    INT16_MIN = -32768

    # The largest value an `:int16` element holds.
    INT16_MAX = 32767

    # The smallest value an `:int32` element holds.
    INT32_MIN = -2147483648

    # The largest value an `:int32` element holds.
    INT32_MAX = 2147483647

    # The smallest value an `:int64` element holds.
    INT64_MIN = -9223372036854775808

    # The largest value an `:int64` element holds.
    INT64_MAX = 9223372036854775807

    # The smallest value a `:uint8` element holds.
    UINT8_MIN = 0

    # The largest value a `:uint8` element holds.
    UINT8_MAX = 255

    # The smallest value a `:uint16` element holds.
    UINT16_MIN = 0

    # The largest value a `:uint16` element holds.
    UINT16_MAX = 65535

    # The smallest value a `:uint32` element holds.
    UINT32_MIN = 0

    # The largest value a `:uint32` element holds.
    UINT32_MAX = 4294967295

    # The smallest value a `:uint64` element holds.
    UINT64_MIN = 0

    # The largest value a `:uint64` element holds.
    UINT64_MAX = 18446744073709551615

    # The step from `1.0` to the next `:float32` value.
    FLOAT32_EPSILON = 1.1920928955078125e-07

    # The largest finite `:float32` value.
    FLOAT32_MAX = 3.4028234663852886e+38

    # The most negative finite `:float32` value, `-FLOAT32_MAX`.
    FLOAT32_MIN = -3.4028234663852886e+38

    # The smallest positive normal `:float32` value.
    FLOAT32_TINY = 1.1754943508222875e-38

    # The step from `1.0` to the next `:float64` value.
    FLOAT64_EPSILON = 2.220446049250313e-16

    # The largest finite `:float64` value.
    FLOAT64_MAX = 1.7976931348623157e+308

    # The most negative finite `:float64` value, `-FLOAT64_MAX`.
    FLOAT64_MIN = -1.7976931348623157e+308

    # The smallest positive normal `:float64` value.
    FLOAT64_TINY = 2.2250738585072014e-308
  end
end
