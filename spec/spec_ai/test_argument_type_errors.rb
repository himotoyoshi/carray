require "test/unit"
require "carray"

# An argument of the wrong kind (a Ruby Array, a String or a Float where a
# CArray or an Integer is taken) is a TypeError, as for stack, concatenate
# and the operators; a non-integer CArray of coordinates is an IndexError,
# as for [] and take_along_axis.
class TestArgumentTypeErrors < Test::Unit::TestCase

  def test_coordinates_of_the_wrong_kind
    a = CArray.int32(3, 4).seq
    [[[0, 1], [1, 2]], [CA_INT64([0]), "x"], [CA_INT64([0]), 1.5], "x", 1.5].each do |idx|
      assert_raise(TypeError, idx.inspect) { a.gather_nd(idx) }
      assert_raise(TypeError, idx.inspect) { a.copy.put_nd(idx, 9) }
    end
  end

  def test_float_coordinates
    a = CArray.int32(3, 4).seq
    assert_raise(IndexError) { a.gather_nd(CA_FLOAT64([[0, 1]])) }
    assert_raise(IndexError) { a.gather_nd([CA_FLOAT64([0]), CA_FLOAT64([1])]) }
    assert_raise(IndexError) { a.copy.put_nd(CA_FLOAT64([[0, 1]]), 9) }
  end

  def test_meld_entries
    a = CArray.int32(3).seq
    e = assert_raise(TypeError) { CArray.meld([a], a) }
    assert_equal "meld: entries must be CArray (got Array)", e.message
    assert_raise(TypeError) { CArray.meld(1) }
  end

  def test_windows_on
    x = CArray.float64(5).seq
    e = assert_raise(TypeError) { x.windows(on: [0, 1, 2, 3, 4]) }
    assert_equal "windows: on: is a CArray of one key per row (got Array)", e.message
    assert_raise(TypeError) { x.windows(on: "x") }
    assert_raise(ArgumentError) { x.windows(on: CArray.float64(4).seq) }
  end

end
