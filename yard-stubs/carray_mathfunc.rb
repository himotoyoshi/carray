# DOCUMENTATION ONLY — DO NOT REQUIRE.
# Stubs for the CAMath module functions defined in
# ext/carray_mathfunc.c.  Most CAMath entries (atan2 / hypot / expm1
# / log1p / copysign / logaddexp / nextafter / fmod / min / max) live
# in lib/carray/math.rb and are documented at the source.  This file
# covers only the C-defined module functions, the one-argument ones
# (ext/mkkernel.rb defines them beside the array methods) among them.
# See yard-stubs/README.md and yard-stubs/STYLE.md.

# Namespace for math module functions over CArrays.
#
# A one-argument function (`CAMath.sqrt`, `CAMath.abs`, `CAMath.sign`, ...)
# given a CArray answers through the array's method (`CAMath.abs(a)` is
# `a.abs`).  Given a number, it answers as it answers for an array of that
# number, and returns the one cell as a Ruby value: an Integer in the int64
# range is read as int64, a Float as float64, a Complex as cmplx128, and
# any other number (a larger Integer, a Rational) as an object cell.  So
# `CAMath.abs(-2.5)` is `2.5`, `CAMath.sqrt(-1.0)` is NaN, and
# `CAMath.floor(2.7)` is `2.0`.  A Ruby Array, a Range and an object that
# is not a number are refused with TypeError.
module CAMath
  module_function

  # @overload spherical_to_xyz(r, theta, phi)
  #   Returns three CArrays `[x, y, z]` of cartesian coordinates
  #   converted from spherical coordinates.  All inputs are coerced
  #   to `:float64`; outputs are `:float64`.
  #
  #   `theta` is the polar angle from the `+z` axis in radians;
  #   `phi` is the azimuthal angle in the `xy` plane in radians.
  #   @param r [CArray, Numeric] radial distance.
  #   @param theta [CArray, Numeric] polar angle (radians).
  #   @param phi [CArray, Numeric] azimuthal angle (radians).
  #   @return [Array<CArray>] `[x, y, z]`.
  def spherical_to_xyz(r, theta, phi); end

  # @overload xyz_to_spherical(x, y, z)
  #   Returns three CArrays `[r, theta, phi]` of spherical
  #   coordinates converted from cartesian coordinates.  All inputs
  #   are coerced to `:float64`; outputs are `:float64`.
  #   @param x [CArray, Numeric]
  #   @param y [CArray, Numeric]
  #   @param z [CArray, Numeric]
  #   @return [Array<CArray>] `[r, theta, phi]`.
  #   @raise [RuntimeError] when the build lacks `atan2`.
  def xyz_to_spherical(x, y, z); end

  # @overload lgamma(x)
  #   Returns a `:float64` CArray of `log(|Γ(x)|)` for each element of
  #   `x`.  `x` is coerced to `:float64`.
  #   @param x [CArray, Numeric]
  #   @return [CArray]
  #   @raise [RuntimeError] when the build lacks `lgamma`.
  def lgamma(x); end

  # @!group One-argument functions

  # @overload zero(x)
  #   Returns zero in the type of `x`. The types and the special values are
  #   those of {CArray#zero}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def zero(x); end

  # @overload one(x)
  #   Returns one in the type of `x`. The types and the special values are
  #   those of {CArray#one}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def one(x); end

  # @overload neg(x)
  #   Returns `x` negated. The types and the special values are those of
  #   {CArray#neg}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def neg(x); end

  # @overload abs(x)
  #   Returns the magnitude of `x`. The types and the special values are
  #   those of {CArray#abs}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def abs(x); end

  # @overload abs2(x)
  #   Returns the squared magnitude of `x`. The types and the special values
  #   are those of {CArray#abs2}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def abs2(x); end

  # @overload sign(x)
  #   Returns `-1`, `0` or `1` by the sign of `x`, in the type of `x`. The
  #   types and the special values are those of {CArray#sign}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def sign(x); end

  # @overload square(x)
  #   Returns `x * x`. The types and the special values are those of
  #   {CArray#square}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def square(x); end

  # @overload rcp(x)
  #   Returns the reciprocal `1 / x`, in the type of `x`. The types and the
  #   special values are those of {CArray#rcp}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def rcp(x); end

  # @overload sqrt(x)
  #   Returns the square root of `x`. The types and the special values are
  #   those of {CArray#sqrt}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def sqrt(x); end

  # @overload rsqrt(x)
  #   Returns the reciprocal square root `1 / sqrt(x)`. The types and the
  #   special values are those of {CArray#rsqrt}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def rsqrt(x); end

  # @overload conj(x)
  #   Returns the complex conjugate of `x`. The types and the special values
  #   are those of {CArray#conj}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def conj(x); end

  # @overload arg(x)
  #   Returns the argument (phase angle, in radians) of `x`, in `(-pi, pi]`.
  #   The types and the special values are those of {CArray#arg}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def arg(x); end

  # @overload bit_neg(x)
  #   Returns the complement of `x`: a bitwise NOT for an integer. The types
  #   and the special values are those of {CArray#bit_neg}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def bit_neg(x); end

  # @overload not(x)
  #   Returns the logical negation of a boolean array `x`, as {CArray#not}
  #   does.
  #   @param x [CArray] a boolean array.
  #   @return [CArray]
  #   @raise [CArray::DataTypeError] when `x` is not boolean.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def not(x); end

  # @overload floor(x)
  #   Returns the largest integral value not greater than `x`, in the type
  #   of `x`. The types and the special values are those of {CArray#floor}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def floor(x); end

  # @overload ceil(x)
  #   Returns the smallest integral value not less than `x`, in the type of
  #   `x`. The types and the special values are those of {CArray#ceil}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def ceil(x); end

  # @overload round(x)
  #   Returns `x` rounded to the nearest integral value, half away from
  #   zero, in the type of `x`. The types and the special values are those
  #   of {CArray#round}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def round(x); end

  # @overload trunc(x)
  #   Returns `x` with its fractional part removed, in the type of `x`. The
  #   types and the special values are those of {CArray#trunc}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def trunc(x); end

  # @overload frac(x)
  #   Returns the fractional part of `x`, with the sign of `x`. The types
  #   and the special values are those of {CArray#frac}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def frac(x); end

  # @overload exp(x)
  #   Returns `e` raised to `x`. The types and the special values are those
  #   of {CArray#exp}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def exp(x); end

  # @overload exp2(x)
  #   Returns `2` raised to `x`. The types and the special values are those
  #   of {CArray#exp2}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def exp2(x); end

  # @overload exp10(x)
  #   Returns `10` raised to `x`. The types and the special values are those
  #   of {CArray#exp10}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def exp10(x); end

  # @overload log(x)
  #   Returns the natural logarithm of `x`. The types and the special values
  #   are those of {CArray#log}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def log(x); end

  # @overload log2(x)
  #   Returns the base-2 logarithm of `x`. The types and the special values
  #   are those of {CArray#log2}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def log2(x); end

  # @overload log10(x)
  #   Returns the base-10 logarithm of `x`. The types and the special values
  #   are those of {CArray#log10}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def log10(x); end

  # @overload logb(x)
  #   Returns the exponent of `x` in the floating-point radix, as a
  #   floating-point value. The types and the special values are those of
  #   {CArray#logb}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def logb(x); end

  # @overload sin(x)
  #   Returns the sine of `x`, taken in radians. The types and the special
  #   values are those of {CArray#sin}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def sin(x); end

  # @overload cos(x)
  #   Returns the cosine of `x`, taken in radians. The types and the special
  #   values are those of {CArray#cos}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def cos(x); end

  # @overload tan(x)
  #   Returns the tangent of `x`, taken in radians. The types and the
  #   special values are those of {CArray#tan}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def tan(x); end

  # @overload asin(x)
  #   Returns the arc sine of `x`, in radians. The types and the special
  #   values are those of {CArray#asin}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def asin(x); end

  # @overload acos(x)
  #   Returns the arc cosine of `x`, in radians. The types and the special
  #   values are those of {CArray#acos}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def acos(x); end

  # @overload atan(x)
  #   Returns the arc tangent of `x`, in radians. The types and the special
  #   values are those of {CArray#atan}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def atan(x); end

  # @overload sinh(x)
  #   Returns the hyperbolic sine of `x`. The types and the special values
  #   are those of {CArray#sinh}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def sinh(x); end

  # @overload cosh(x)
  #   Returns the hyperbolic cosine of `x`. The types and the special values
  #   are those of {CArray#cosh}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def cosh(x); end

  # @overload tanh(x)
  #   Returns the hyperbolic tangent of `x`. The types and the special
  #   values are those of {CArray#tanh}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def tanh(x); end

  # @overload asinh(x)
  #   Returns the inverse hyperbolic sine of `x`. The types and the special
  #   values are those of {CArray#asinh}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def asinh(x); end

  # @overload acosh(x)
  #   Returns the inverse hyperbolic cosine of `x`. The types and the
  #   special values are those of {CArray#acosh}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def acosh(x); end

  # @overload atanh(x)
  #   Returns the inverse hyperbolic tangent of `x`. The types and the
  #   special values are those of {CArray#atanh}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def atanh(x); end

  # @overload rad(x)
  #   Returns `x` converted from degrees to radians. The types and the
  #   special values are those of {CArray#rad}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def rad(x); end

  # @overload deg(x)
  #   Returns `x` converted from radians to degrees. The types and the
  #   special values are those of {CArray#deg}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def deg(x); end

  # @overload deg_360(x)
  #   Returns `x`, taken in degrees, wrapped into `[0, 360)`. The types and
  #   the special values are those of {CArray#deg_360}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def deg_360(x); end

  # @overload deg_180(x)
  #   Returns `x`, taken in degrees, wrapped into `(-180, 180]`. The types
  #   and the special values are those of {CArray#deg_180}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def deg_180(x); end

  # @overload rad_2pi(x)
  #   Returns `x`, taken in radians, wrapped into `[0, 2*pi)`. The types and
  #   the special values are those of {CArray#rad_2pi}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def rad_2pi(x); end

  # @overload rad_pi(x)
  #   Returns `x`, taken in radians, wrapped into `(-pi, pi]`. The types and
  #   the special values are those of {CArray#rad_pi}.
  #   @param x [CArray, Numeric]
  #   @return [CArray, Object] a CArray for a CArray, one Ruby value
  #     for a number.
  #   @raise [TypeError] when `x` is neither a CArray nor a number.
  def rad_pi(x); end

  # @!endgroup
end
