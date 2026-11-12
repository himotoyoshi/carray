# coordinate / coordinates / address answer addresses and coordinates in int64, as
# every other method that answers a position does.
require "test/unit"
require "carray"

class TestCoordinateRampsInt64 < Test::Unit::TestCase
  A = CA_INT32([[3, 1], [2, 4]])

  def test_int64
    assert_equal :int64, A.coordinate(axis: 0).data_type
    assert_equal [:int64, :int64], A.coordinates.map(&:data_type)
    assert_equal :int64, A.address.data_type
    assert_equal [[0, 1], [2, 3]], A.address.to_a
    assert_equal [[0, 1]], A.coordinate(axis: 1).to_a
  end
end

class TestCoordinateRenamed < Test::Unit::TestCase
  def test_the_old_names_are_gone
    a = CA_INT32([1, 2])
    assert_raise(NoMethodError) { a.index(axis: 0) }
    assert_raise(NoMethodError) { a.indices }
  end
end
