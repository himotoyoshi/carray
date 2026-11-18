require "test/unit"
require "carray"

# The decimal readers behind CAFrame#infer_types and #cast read the cells of
# an object array of text. A CAString is a Face over such an array; it holds
# no buffer of its own (its copy is a CAString again), so the readers read
# the array it is a view of. They used to read the Face's missing buffer.
class TestTextNumberReadingOnStrings < Test::Unit::TestCase

  def test_infer_on_a_string_array
    assert_equal :int64,   CArray.string(["1", "2"]).__infer_number_type_of_text__
    assert_equal :float64, CArray.string(["1", "2.5", nil]).__infer_number_type_of_text__
    assert_nil CArray.string(["1", "x"]).__infer_number_type_of_text__
  end

  def test_infer_honours_the_mask_and_views
    s = CArray.string(["1", "x"])
    s[1] = UNDEF
    assert_equal :int64, s.__infer_number_type_of_text__
    assert_equal :int64, CArray.string(["7", "8", "x"])[0..1].__infer_number_type_of_text__
  end

  def test_read_on_a_string_array
    a = CArray.string(["1", "2.5", nil]).__read_text_as_number__(:float64)
    assert_equal :float64, a.data_type
    assert_equal [1.0, 2.5, UNDEF], a.to_a
    assert_equal [7, 8], CArray.string(["7", "8"]).__read_text_as_number__(:int32).to_a
  end

  def test_object_array_is_unchanged
    assert_equal :int64, CA_OBJECT(["1", "2"]).__infer_number_type_of_text__
  end
end
