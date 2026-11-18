require "test/unit"
require "carray"

# arange refuses an argument that is not a number before it is used.
class TestArangeArgumentKind < Test::Unit::TestCase

  def test_an_argument_that_is_not_a_number
    [[0, "1"], ["0", 1], [0, 3, "x"], [nil], [0, nil]].each do |args|
      bad = args.find { |v| ! v.is_a?(Numeric) }
      e = assert_raise(TypeError, args.inspect) { CArray.arange(*args) }
      assert_equal "arange: #{bad.inspect} (#{bad.class}) is not a number", e.message
    end
  end

  def test_numbers_still_work
    assert_equal [0, 1, 2], CArray.arange(3).to_a
    assert_equal [0.0, 0.5, 1.0], CArray.arange(0, 1.5, 0.5).to_a
    assert_equal [0, Rational(1, 2)], CArray.arange(0, 1, Rational(1, 2)).to_a
  end

end
