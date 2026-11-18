# frozen_string_literal: true
#
# CA_BINOP_IPOWER — Float/Complex ** Integer lazy fast path
#
# Pins:
#   - `a.lazy ** Integer` on Float/Complex parent routes to OP_IPOWER
#     (the int64 exponent kept as it is), not OP_POW.
#   - a scalar Integer exponent gives the answer an int64 array exponent
#     gives, eager, lazy and pow!: -2 .. 4 by products, the rest by
#     pow / powf / cpow.
#   - byte parity with eager `a ** Integer` across:
#       * float32 / float64 / cmplx64 / cmplx128
#       * positive / negative / 0 / 1 exponent
#       * masked parent (masked cells preserved)
#       * lazy chain ((a.lazy + b) ** 2)
#   - non-Integer exponent falls back to OP_POW (parity preserved).
#   - Integer parent stays on OP_POW path (mkkernel `power` binop expr
#     already uses op_powi for integer data_type via the `int:` branch).

require "test/unit"
require "carray"

class TestLazyPowIpower < Test::Unit::TestCase
  def setup
    @f64 = CA_FLOAT64([2.0, 3.0, 4.0, 5.0])
    @f32 = CA_FLOAT32([2.0, 3.0, 4.0, 5.0])
    @cmplx = CA_CMPLX128([Complex(1, 1), Complex(2, 0), Complex(0, 3)])
  end

  # --- routing --------------------------------------------------------

  def test_routes_to_op_ipower_for_float_integer
    node = @f64.lazy ** 2
    assert_kind_of CABinOp, node
    assert_equal CABinOp::OP_IPOWER, node.__op_id__
    # right operand is wrapped as int64 CScalar carrying the exponent
    right = node.__binop_right__
    assert_kind_of CScalar, right
    assert_equal CA_INT64, right.data_type
    assert_equal 2, right[0]
  end

  def test_routes_to_op_pow_for_float_float_exponent
    node = @f64.lazy ** 2.5
    assert_kind_of CABinOp, node
    assert_equal CABinOp::OP_POW, node.__op_id__
  end

  # --- correctness parity --------------------------------------------

  def test_f64_positive
    assert_equal((@f64 ** 2).to_a, (@f64.lazy ** 2).to_ca.to_a)
    assert_equal((@f64 ** 3).to_a, (@f64.lazy ** 3).to_ca.to_a)
    assert_equal((@f64 ** 7).to_a, (@f64.lazy ** 7).to_ca.to_a)
  end

  def test_f64_zero_and_one
    assert_equal((@f64 ** 0).to_a, (@f64.lazy ** 0).to_ca.to_a)
    assert_equal((@f64 ** 1).to_a, (@f64.lazy ** 1).to_ca.to_a)
  end

  def test_f64_negative
    expected = (@f64 ** -1).to_a
    actual   = (@f64.lazy ** -1).to_ca.to_a
    expected.each_with_index do |v, i|
      assert_in_delta v, actual[i], 1e-12
    end
  end

  def test_f32
    assert_equal((@f32 ** 2).to_a, (@f32.lazy ** 2).to_ca.to_a)
    assert_equal((@f32 ** 4).to_a, (@f32.lazy ** 4).to_ca.to_a)
  end

  def test_cmplx128
    assert_equal((@cmplx ** 2).to_a, (@cmplx.lazy ** 2).to_ca.to_a)
    assert_equal((@cmplx ** 3).to_a, (@cmplx.lazy ** 3).to_ca.to_a)
  end

  def test_cmplx64
    c = CA_CMPLX64([Complex(1, 1), Complex(2, 0)])
    assert_equal((c ** 2).to_a, (c.lazy ** 2).to_ca.to_a)
  end

  # --- mask propagation ----------------------------------------------

  def test_masked_parent_preserves_mask
    m = CA_FLOAT64([2.0, 3.0, 4.0])
    m.mask = CA_BOOLEAN([0, 1, 0])
    eager_r = m.pow(2)
    lazy_r  = (m.lazy ** 2).to_ca
    assert_equal eager_r.mask.to_a, lazy_r.mask.to_a
    assert_equal eager_r.to_a, lazy_r.to_a
  end

  # --- chain ----------------------------------------------------------

  def test_chain_with_binop_parent
    a = CA_FLOAT64([1.0, 2.0, 3.0])
    b = CA_FLOAT64([2.0, 3.0, 4.0])
    eager_r = (a + b) ** 2
    lazy_r  = ((a.lazy + b) ** 2).to_ca
    assert_equal eager_r.to_a, lazy_r.to_a
  end

  # --- fallback paths ------------------------------------------------

  def test_float_exponent_falls_back_to_op_pow
    # 2.5 is not Integer -> OP_POW path, eager parity expected.
    expected = (@f64 ** 2.5).to_a
    actual   = (@f64.lazy ** 2.5).to_ca.to_a
    expected.each_with_index do |v, i|
      assert_in_delta v, actual[i], 1e-12
    end
  end

  def test_integer_parent_uses_op_pow_path
    # Integer parent + Integer exponent: stays on OP_POW (mkkernel
    # `power` binop's `int:` expr already uses op_powi_<type>).
    ai = CA_INT32([2, 3, 4])
    assert_equal((ai ** 3).to_a, (ai.lazy ** 3).to_ca.to_a)
  end

  # --- eager unaffected ----------------------------------------------

  def test_eager_path_unchanged
    # Sanity: eager dispatch still works (not lazy).
    assert_equal [4.0, 9.0, 16.0, 25.0], (@f64 ** 2).to_a
  end

  # An integer to a negative power is decided by the base alone, so a power
  # whose magnitude overflows does not wrap into a zero divisor, and the
  # magnitude of INT64_MIN is not negated into itself.
  def test_integer_negative_power_does_not_overflow
    base = CA_INT64([2, 1, -1, 3, -1])
    p    = CA_INT64([-64, -5, -3, -2**63, -2**63])
    want = [0, 1, -1, 0, 1]
    assert_equal want, (base ** p).to_a
    assert_equal want, (base.lazy ** p).to_a
    assert_equal [1, 0, 0], (CA_UINT8([1, 2, 255]) ** CA_INT64([-1, -1, -1])).to_a
    assert_raise(ZeroDivisionError) { CA_INT32([0]) ** -1 }
  end
  # An exponent beyond 32 bits is taken by the eager path as by the lazy one,
  # up to the int64 range.
  def test_exponent_beyond_32_bits
    x = CA_FLOAT64([1.0, -1.0, 1.0000001, 0.5])
    [2**31, 2**31 + 1, -(2**31) - 1, 2**62, -(2**63)].each do |k|
      want = (x.lazy ** k).copy.to_a
      assert_equal want, (x ** k).to_a, k.to_s
      y = x.copy
      y.pow!(k)
      assert_equal want, y.to_a, k.to_s
    end
    assert_equal (x ** 2.0**64).to_a, (x ** 2**64).to_a
  end

  # `pow` is the word form of `**` and takes the same integer-exponent node:
  # pow(1e30, 3) and binary exponentiation differ in the last bit.
  def test_pow_word_form_takes_the_integer_exponent_path
    f = CArray.float64(3) { |i| [1e30, 3.0, 2.0][i] }
    assert_equal CABinOp::OP_IPOWER, f.lazy.pow(3).__op_id__
    assert_equal f.pow(3).to_a, f.lazy.pow(3).copy.to_a
    assert_equal (f.lazy ** 3).copy.to_a, f.lazy.pow(3).copy.to_a
    c = CA_CMPLX128([1.1 + 2.3i])
    assert_equal c.pow(5).to_a, c.lazy.pow(5).copy.to_a
  end

  # --- a scalar exponent answers what an array exponent answers --------

  def test_scalar_exponent_is_the_array_exponent
    r = Random.new(7)
    %i[float32 float64 cmplx64 cmplx128].each do |t|
      a = CArray.new(t, [200])
      a.elements.times do |i|
        v = (r.rand - 0.5) * 6
        a[i] = t.to_s.start_with?("c") ? Complex(v, r.rand - 0.5) : v
      end
      a[3] = 0
      a[5] = UNDEF
      [-2, -1, 0, 1, 2, 3, 4, 5, 7, 13, 31, -3, -31, 1000, 2**53 + 1].each do |k|
        want = (a ** CA_INT64([k] * 200)).to_a.map(&:inspect)
        b = a.copy
        b.pow!(k)
        [a ** k, (a.lazy ** k).copy, b].each do |got|
          assert_equal a.data_type, got.data_type, "#{t} ** #{k}"
          assert_equal want, got.to_a.map(&:inspect), "#{t} ** #{k}"
        end
      end
    end
  end

  # Up to the fourth power and down to -2, at most two roundings.
  def test_small_exponents_are_products
    a = CA_FLOAT64([1.1, -2.7, 3.3e-5, 0.0, -0.0])
    sq = a * a
    assert_equal sq.to_a.map(&:inspect), (a ** 2).to_a.map(&:inspect)
    assert_equal (sq * a).to_a.map(&:inspect), (a ** 3).to_a.map(&:inspect)
    assert_equal (sq * sq).to_a.map(&:inspect), (a ** 4).to_a.map(&:inspect)
    assert_equal (1.0 / sq).to_a.map(&:inspect), (a ** -2).to_a.map(&:inspect)
    assert_equal (sq * sq).to_a.map(&:inspect), (a ** CA_FLOAT64([4.0] * 5)).to_a.map(&:inspect)
  end

  def test_scalar_exponent_matches_ruby_pow
    assert_equal 1.0000001 ** 1000, (CA_FLOAT64([1.0000001]) ** 1000)[0]
    assert_equal 1.0000001 ** 1000, (CA_FLOAT64([1.0000001]).lazy ** 1000).copy[0]
    assert_equal 1.0, (CA_FLOAT64([-1.0]) ** (2**53 + 1))[0]
  end
end
