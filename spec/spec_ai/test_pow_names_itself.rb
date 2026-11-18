require "test/unit"
require "carray"

# A refusal raised under pow names pow, and one raised under ** names **.
class TestPowNamesItself < Test::Unit::TestCase

  def test_the_called_name
    [CA_FLOAT64([1]), CA_INT32([1]), CA_FLOAT64([1]).lazy].each do |a|
      e = assert_raise(TypeError) { a.pow(nil) }
      assert_match(/\Apow: /, e.message, a.class.to_s)
      e = assert_raise(TypeError) { a ** nil }
      assert_match(/\A\*\*: /, e.message, a.class.to_s)
    end
  end

  def test_pow_answers_as_the_operator
    a = CA_FLOAT64([0.5, 2])
    assert_equal (a ** 3).to_a, a.pow(3).to_a
    assert_equal (CA_INT32([3]) ** 1000).to_a, CA_INT32([3]).pow(1000).to_a
    assert_kind_of CABinOp, a.lazy.pow(2)
  end

end
