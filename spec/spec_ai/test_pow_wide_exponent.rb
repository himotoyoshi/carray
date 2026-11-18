require "test/unit"
require "carray"

# A float or complex array raised to an Integer beyond int64 answers as for
# the same exponent written as a Float, eager, in place and lazy.
class TestPowWideExponent < Test::Unit::TestCase

  def test_float_and_complex
    f = CA_FLOAT64([0.5, 1, 2, -1])
    [2**70, -(2**70), 2**63, -(2**63) - 1].each do |e|
      want = (f ** e.to_f).to_a
      assert_equal want, (f ** e).to_a, e.to_s
      assert_equal want, f.pow(e).to_a, e.to_s
      assert_equal want, f.copy.pow!(e).to_a, e.to_s
      assert_equal want, (f.lazy ** e).copy.to_a, e.to_s
    end
    assert_equal [0.0, Float::INFINITY], (CA_FLOAT32([0.5, 2]) ** 2**70).to_a
    assert_equal (CA_CMPLX128([0.5, 2]) ** 2.0**70).to_a, (CA_CMPLX128([0.5, 2]) ** 2**70).to_a
  end

  def test_within_int64_is_unchanged
    f = CA_FLOAT64([0.5, 2])
    assert_equal [0.125, 8.0], (f ** 3).to_a
    assert_equal [0.125, 8.0], (f.lazy ** 3).copy.to_a
  end

end
