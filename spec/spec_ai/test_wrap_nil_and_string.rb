# nil is no data for an array, and a String is the bytes of whole cells.
require "test/unit"
require "carray"

class TestWrapNilAndString < Test::Unit::TestCase

  def test_wrap_refuses_nil
    assert_raise_message(/wrap_readonly: nil is not data/) { CArray.wrap_readonly(nil, :int32) }
    assert_raise_message(/wrap_readonly: nil is not data/) { CArray.wrap_readonly(nil) }
    assert_raise_message(/wrap_writable: nil is not data/) { CArray.wrap_writable(nil, :int32) }
  end

  def test_string_is_the_bytes_of_whole_cells
    assert_equal [1, 2], CArray.wrap_readonly([1, 2].pack("l*"), :int32).to_a
    assert_equal [], CArray.wrap_readonly("", :int32).to_a
    assert_raise_message(/a String of 2 bytes is not a whole number of int32 cells/) do
      CArray.wrap_readonly("12", :int32)
    end
    assert_raise(ArgumentError) { CArray.wrap_readonly("12345", :float64) }
  end
end
