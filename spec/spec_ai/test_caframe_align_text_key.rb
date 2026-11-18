require "test/unit"
require "carray"

# align reads a Ruby Array reference as values of the key's kind.  For a
# text or categorical key the result's key keeps that kind, and the rows
# match as they do for a CArray reference of the same kind.
class TestCAFrameAlignTextKey < Test::Unit::TestCase

  def keys
    {
      CAString       => CArray.string(["c", "n", "s"]),
      CAFixlenString => CArray.fixlen_string(["c", "n", "s"]),
      CAConstString  => CArray.const_string(["c", "n", "s"]),
      CACategorical  => ["c", "n", "s"].to_ca.categorize,
    }
  end

  def test_the_key_keeps_its_kind_and_the_rows_match
    keys.each do |klass, k|
      f = CAFrame.new("k" => k, "v" => CA_INT32([1, 2, 3]))
      a = f.align("k", ["s", "c", "w"])
      assert_equal klass, a["k"].class, klass.name
      assert_equal ["s", "c", "w"], a["k"].to_a, klass.name
      assert_equal [3, 1, UNDEF], a["v"].to_a, klass.name
    end
  end

  def test_a_nil_reference_value_is_a_masked_key
    f = CAFrame.new("k" => CArray.string(["c", "n"]), "v" => CA_INT32([1, 2]))
    a = f.align("k", ["n", nil])
    assert_equal ["n", UNDEF], a["k"].to_a
    assert_equal [2, UNDEF], a["v"].to_a
  end

  def test_a_categorical_key_keeps_its_labels_and_gains_the_new_values
    f = CAFrame.new("k" => ["c", "n", "s"].to_ca.categorize, "v" => CA_INT32([1, 2, 3]))
    assert_equal ["c", "n", "s", "w"], f.align("k", ["w", "c"])["k"].labels
  end

  def test_a_value_that_is_not_a_string_for_a_text_key_is_refused
    f = CAFrame.new("k" => CArray.string(["c", "n"]), "v" => CA_INT32([1, 2]))
    e = assert_raise(TypeError) { f.align("k", ["c", 1]) }
    assert_match(/\Aalign: /, e.message)
  end

end
