# & | ^ on a boolean array take true / false, and 1 / 0 as true / false,
# as a store into a boolean array does.  Any other number, and an array of
# numbers, has no truth value for them and is refused.  The eager operator
# and the lazy builder read the operand alike, on either side.

require "test/unit"
require "carray"

class TestBooleanLogicalNumericOperand < Test::Unit::TestCase
  def setup
    @b = CA_BOOLEAN([true, false, true])
  end

  def assert_boolean (expected, r)
    assert_equal CA_BOOLEAN, r.data_type
    assert_equal expected, r.to_a
  end

  def test_one_and_zero_are_true_and_false
    assert_boolean [true, true, true],    @b | 1
    assert_boolean [true, false, true],   @b | 0
    assert_boolean [true, false, true],   @b & 1
    assert_boolean [false, false, false], @b & 0
    assert_boolean [false, true, false],  @b ^ 1
    assert_boolean [true, false, true],   @b ^ 0
  end

  def test_integer_on_the_left
    assert_boolean [true, true, true],    1 | @b
    assert_boolean [false, false, false], 0 & @b
    assert_boolean [false, true, false],  1 ^ @b
  end

  def test_integer_cscalar
    assert_boolean [true, true, true], @b | CArray.wrap_readonly(1, :int32)
  end

  def test_word_forms
    assert_boolean [true, true, true],    @b.or(1)
    assert_boolean [false, false, false], @b.and(0)
    assert_boolean [true, true, true],    @b.bit_or(1)
  end

  def test_other_integer_is_refused
    [-> { @b | 2 }, -> { @b & -1 }, -> { 2 | @b }, -> { @b.and(2) },
     -> { @b | CArray.wrap_readonly(2, :int32) }].each do |f|
      e = assert_raise(CArray::DataTypeError) { f.call }
      assert_match(/true \/ false \/ 1 \/ 0/, e.message)
    end
  end

  def test_numeric_array_is_refused
    i = CA_INT32([1, 0, 1])
    [-> { @b | i }, -> { i | @b }, -> { @b ^ i }].each do |f|
      e = assert_raise(CArray::DataTypeError) { f.call }
      assert_match(/an array of int32/, e.message)
    end
  end

  def test_lazy_reads_alike
    assert_boolean [true, true, true],   (@b.lazy | 1).to_ca
    assert_boolean [true, false, true],  (0 | @b.lazy).to_ca
    assert_raise(CArray::DataTypeError) { (@b.lazy | 2).to_ca }
  end

  def test_kleene_with_one_and_zero
    m = @b.copy
    m[1] = UNDEF
    assert_boolean [true, true, true],    m | 1
    assert_boolean [false, false, false], m & 0
    assert_boolean [true, true, true],    (m.lazy | 1).to_ca
    assert_boolean [false, false, false], (m.lazy & 0).to_ca
  end

  def test_arithmetic_still_promotes
    assert_equal CA_INT64, (@b + 2).data_type
    assert_equal [3, 2, 3], (2 + @b).to_a
    assert_equal [0, 1, 0], (1 - @b).to_a
    assert_equal CA_INT64, (0 + @b).data_type
  end

  def test_mask_of_an_array_without_one
    m = CArray.float64(3)
    m[1] = UNDEF
    x = CArray.float64(3)
    assert_boolean [false, true, false], x.mask | m.mask
    assert_boolean [false, true, false], m.mask | x.mask
    assert_boolean [false, false, false], x.mask & m.mask
  end

  # The in-place forms read the operand as the operators do.
  def test_bang_forms_read_one_and_zero
    assert_boolean [true, false, true],  @b.copy.and!(1)
    assert_boolean [false, false, false], @b.copy.and!(0)
    assert_boolean [true, true, true],    @b.copy.or!(1)
    assert_boolean [false, true, false],  @b.copy.xor!(1)
    e = assert_raise(CArray::DataTypeError) { @b.copy.and!(2) }
    assert_match(/\Aand!: a boolean array takes true \/ false \/ 1 \/ 0/, e.message)
    e = assert_raise(CArray::DataTypeError) { @b.copy.or!(CA_INT32([1, 0, 1])) }
    assert_match(/\Aor!: the other operand of a boolean array is an array of int32/, e.message)
  end

  def test_a_float_has_no_truth_value
    e = assert_raise(CArray::DataTypeError) { @b & 1.0 }
    assert_match(/\A&: a boolean array takes true \/ false \/ 1 \/ 0 as the other operand, got 1.0/, e.message)
    assert_raise(CArray::DataTypeError) { @b.copy.and!(0.0) }
  end
end
