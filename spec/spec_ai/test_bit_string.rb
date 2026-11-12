require "test/unit"
require "carray"

# to_bit_string packs nb bits per element, most significant bit first,
# into a binary String; from_bit_string reads it back.
class TestBitString < Test::Unit::TestCase

  def test_to_bit_string_returns_the_packed_bytes
    s = CA_INT32([5, 3, 1, 7]).to_bit_string(3)
    assert_equal Encoding::BINARY, s.encoding
    assert_equal ["1010110011110000"], s.unpack("B*")
  end

  def test_round_trip
    a = CA_INT32([1, 0, 2, 3, 2])
    s = a.to_bit_string(2)
    assert_equal a.to_a, CArray.from_bit_string(s, 2, data_type: :int32, shape: [5]).to_a
  end

  def test_without_shape_the_padding_bits_become_elements
    s = CA_INT32([1, 0, 2, 3, 2]).to_bit_string(2)
    a = CArray.from_bit_string(s, 2)
    assert_equal :int32, a.data_type
    assert_equal [1, 0, 2, 3, 2, 0, 0, 0], a.to_a
  end

  def test_data_type_and_shape_are_keywords
    s = CA_INT32([1, 0, 2, 3]).to_bit_string(2)
    a = CArray.from_bit_string(s, 2, data_type: :uint8, shape: [2, 2])
    assert_equal :uint8, a.data_type
    assert_equal [[1, 0], [2, 3]], a.to_a
    assert_raise(ArgumentError) { CArray.from_bit_string(s, 2, :uint8, [2, 2]) }
  end

  def test_no_instance_form
    assert_false CArray.int32(4).respond_to?(:from_bit_string)
  end

end
