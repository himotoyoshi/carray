require "test/unit"
require "carray"

# A value that is no number beside numeric values makes a selection an
# object array: nil, a Time, another object, and true or false (which are
# values of a boolean cell only).  Beside booleans, true and false keep the
# result boolean.
class TestSelectionNonNumberValue < Test::Unit::TestCase

  def setup
    @c = CA_BOOLEAN([true, false, true])
    @i = CA_INT32([1, 2, 3])
    @f = CA_FLOAT64([1, 2, 3])
  end

  def test_true_and_false_beside_numbers_make_object
    r = @c.then_else(@i, true)
    assert_equal CA_OBJECT, r.data_type
    assert_equal [1, true, 3], r.to_a
    r = @c.then_else(false, @f)
    assert_equal CA_OBJECT, r.data_type
    assert_equal [false, 2.0, false], r.to_a
    assert_equal [true, 1, true], @c.then_else(true, 1).to_a
    assert_equal [1, true, 3], CArray.select([@c], [@i], default: true).to_a
  end

  def test_true_and_false_beside_booleans_stay_boolean
    assert_equal CA_BOOLEAN, @c.then_else(true, false).data_type
    r = @c.then_else(CA_BOOLEAN([false, true, false]), true)
    assert_equal CA_BOOLEAN, r.data_type
    assert_equal [false, true, false], r.to_a
  end

  def test_other_values_that_are_no_number
    [nil, :x, Time.at(0), Object.new].each do |v|
      r = @c.then_else(@i, v)
      assert_equal CA_OBJECT, r.data_type, v.inspect
      assert_same v, r[1]
    end
  end

end
