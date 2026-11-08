require "carray"
require 'rspec-power_assert'

describe "data type limits" do

  # 2026-09-13
  example "signed integer types bracket their range" do

    is_asserted_by { CArray::Limits::INT8_MIN  == -128 }
    is_asserted_by { CArray::Limits::INT8_MAX  ==  127 }
    is_asserted_by { CArray::Limits::INT16_MIN == -32768 }
    is_asserted_by { CArray::Limits::INT16_MAX ==  32767 }
    is_asserted_by { CArray::Limits::INT32_MIN == -2147483648 }
    is_asserted_by { CArray::Limits::INT32_MAX ==  2147483647 }
    is_asserted_by { CArray::Limits::INT64_MIN == -9223372036854775808 }
    is_asserted_by { CArray::Limits::INT64_MAX ==  9223372036854775807 }

  end

  # 2026-09-13
  example "unsigned integer types start at zero" do

    is_asserted_by { CArray::Limits::UINT8_MIN  == 0 }
    is_asserted_by { CArray::Limits::UINT8_MAX  == 255 }
    is_asserted_by { CArray::Limits::UINT16_MAX == 65535 }
    is_asserted_by { CArray::Limits::UINT32_MAX == 4294967295 }
    is_asserted_by { CArray::Limits::UINT64_MAX == 18446744073709551615 }

  end

  # 2026-09-13
  # The limit is the last value the type holds: one step further does
  # not fit, which is the property the constant is claiming.
  example "an integer limit is the last value that fits" do

    a = CArray.int8(1).fill(CArray::Limits::INT8_MAX)
    is_asserted_by { a[0] == 127 }

    b = CArray.uint8(1).fill(CArray::Limits::UINT8_MAX)
    is_asserted_by { b[0] == 255 }

  end

  # 2026-09-13
  example "float64 limits agree with Ruby's own Float constants" do

    is_asserted_by { CArray::Limits::FLOAT64_MAX     == Float::MAX }
    is_asserted_by { CArray::Limits::FLOAT64_MIN     == -Float::MAX }
    is_asserted_by { CArray::Limits::FLOAT64_EPSILON == Float::EPSILON }
    is_asserted_by { CArray::Limits::FLOAT64_TINY    == Float::MIN }

  end

  # 2026-09-13
  # MIN is not Ruby's Float::MIN: it is the bottom of the
  # range, so MIN/MAX bracket a float type the same way they bracket an
  # integer one.  Ruby's Float::MIN is TINY here.
  example "MIN is the bottom of the range, not the smallest positive normal" do

    is_asserted_by { CArray::Limits::FLOAT64_MIN < 0 }
    is_asserted_by { CArray::Limits::FLOAT64_TINY > 0 }
    is_asserted_by { CArray::Limits::FLOAT64_MIN != Float::MIN }

  end

  # 2026-09-13
  example "float32 limits are the binary32 format's" do

    is_asserted_by { CArray::Limits::FLOAT32_MAX     ==  3.4028234663852886e+38 }
    is_asserted_by { CArray::Limits::FLOAT32_MIN     == -3.4028234663852886e+38 }
    is_asserted_by { CArray::Limits::FLOAT32_TINY    ==  1.1754943508222875e-38 }
    is_asserted_by { CArray::Limits::FLOAT32_EPSILON ==  1.1920928955078125e-07 }

  end

  # 2026-09-13
  # EPSILON is the step from 1.0 to the next representable value, so it
  # survives a round trip through the type and half of it does not.
  example "EPSILON is the step above 1.0 in that type" do

    a = CArray.float32(2)
    a[0] = 1.0 + CArray::Limits::FLOAT32_EPSILON
    a[1] = 1.0 + CArray::Limits::FLOAT32_EPSILON / 2
    is_asserted_by { a[0] > 1.0 }
    is_asserted_by { a[1] == 1.0 }

  end

  # 2026-11-08
  # Only integer and float types have limits; a complex type uses its
  # component's FLOAT32_* / FLOAT64_*.
  example "only the integer and float types have limits" do

    names = CArray::Limits.constants.map { |c| c.to_s.sub(/_[A-Z]+\z/, "") }.uniq.sort
    is_asserted_by { names == %w[FLOAT32 FLOAT64 INT16 INT32 INT64 INT8 UINT16 UINT32 UINT64 UINT8] }

  end

end
