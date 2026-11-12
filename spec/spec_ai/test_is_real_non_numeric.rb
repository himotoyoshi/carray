# is_real / real? answer for numeric arrays and refuse the others, as is_nan
# refuses them, rather than answering nil.
require "test/unit"
require "carray"

class TestIsRealNonNumeric < Test::Unit::TestCase
  def test_numeric_arrays_answer
    assert_equal [true], CA_INT32([1]).is_real.to_a
    assert_equal true, CA_FLOAT32([1]).real?
    assert_equal [false, true], CA_CMPLX128([Complex(1, 1), 2]).is_real.to_a
    assert_equal false, CA_CMPLX128([Complex(1, 1)]).real?
  end

  def test_other_arrays_are_refused
    { CA_OBJECT([1]) => "data_type object", CA_FIXLEN(["ab"]) => "data_type fixlen",
      CA_BOOLEAN([true]) => "data_type boolean", CArray.string(["a"]) => "CAString" }.each do |a, what|
      assert_raise_message("is_real: not defined for #{what}") { a.is_real }
      assert_raise_message("real?: not defined for #{what}") { a.real? }
    end
  end
end
