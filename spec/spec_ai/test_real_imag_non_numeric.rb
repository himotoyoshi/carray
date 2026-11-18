require "test/unit"
require "carray"

# real / imag and their writers refuse a fixlen array and a Face, as
# is_real and conj do: their cells are not numbers.  Numeric, boolean and
# object arrays keep their parts.
class TestRealImagNonNumeric < Test::Unit::TestCase

  def partless
    {
      "CATime[D]"      => CArray.time(["2020-01-01", "2021-06-01"]),
      "CATimedelta[D]" => CArray.time(["2020-01-01"]) - CArray.time(["2020-01-01"]),
      "CACategorical"  => ["a", "b", "a"].to_ca.categorize,
      "data_type fixlen" => CA_FIXLEN(["ab", "cd"]),
    }
  end

  def test_a_fixlen_array_and_a_face_are_refused
    partless.each do |what, a|
      %w[real imag].each do |verb|
        e = assert_raise(CArray::DataTypeError, "#{what} #{verb}") { a.send(verb) }
        assert_equal "#{verb}: not defined for #{what}", e.message
      end
      %w[real= imag=].each do |verb|
        e = assert_raise(CArray::DataTypeError, "#{what} #{verb}") { a.copy.send(verb, 0) }
        assert_equal "#{verb}: not defined for #{what}", e.message
      end
    end
  end

  def test_a_lazy_view_is_refused
    e = assert_raise(CArray::DataTypeError) { CA_FIXLEN(["ab"]).lazy.real }
    assert_equal "real: not defined for data_type fixlen", e.message
    e = assert_raise(CArray::DataTypeError) { CA_FIXLEN(["ab"]).lazy.imag }
    assert_equal "imag: not defined for data_type fixlen", e.message
  end

  def test_numbers_keep_their_parts
    assert_equal [1, 2], CA_INT32([1, 2]).real.to_a
    assert_equal [0, 0], CA_INT32([1, 2]).imag.to_a
    assert_equal [true, false], CA_BOOLEAN([true, false]).real.to_a
    assert_equal [false, false], CA_BOOLEAN([true, false]).imag.to_a
    assert_equal [1, 1], CA_OBJECT([1, Complex(1, 2)]).real.to_a
    assert_equal [0, 2], CA_OBJECT([1, Complex(1, 2)]).imag.to_a
    assert_equal [2.0], CA_CMPLX128([1 + 2i]).imag.to_a
  end

end
