# CArray.full takes its shape as zeros and ones take it, and the value as
# fill_value: (full(2, 3) used to read as a shape of [2] filled with 3,
# where zeros(2, 3) is a shape of [2, 3]).

require "test/unit"
require "carray"

class TestFactoryFull < Test::Unit::TestCase
  def test_shape_as_zeros_takes_it
    assert_equal [2, 3], CArray.full(2, 3, fill_value: 7).shape
    assert_equal [2, 3], CArray.full([2, 3], fill_value: 7).shape
    assert_equal CArray.zeros(2, 3).shape, CArray.full(2, 3, fill_value: 0).shape
    assert_equal [[7, 7, 7], [7, 7, 7]], CArray.full(2, 3, fill_value: 7).to_a
  end

  def test_type_from_the_value_or_given
    assert_equal "int64", CArray.full(2, fill_value: 1).data_type_name
    assert_equal "float64", CArray.full(2, fill_value: 1.5).data_type_name
    assert_equal "float32", CArray.full(2, fill_value: 1, data_type: :float32).data_type_name
  end

  def test_value_is_a_keyword
    assert_raise(ArgumentError) { CArray.full(2, 3) }
    assert_raise(ArgumentError) { CArray.full([2, 3], 7) }
  end
end
