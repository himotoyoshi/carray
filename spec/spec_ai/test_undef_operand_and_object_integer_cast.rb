# UNDEF as an operand, and object Integers cast to an integer type.
#
# - UNDEF is a mark, not a value: as the operand of an operator, a bang, a
#   lazy expression, a triop or a pick by order it is refused as nil is
#   (TypeError, and ArgumentError for pmax and its kin), in an array of any
#   data type.  A masked CScalar is the masked value to compute with: every
#   cell of the result is masked, with the type any other scalar of that type
#   gives.
# - UNDEF asks the mask in a categorical's eq / ne / count, as it does in
#   CArray#eq and on the other Faces.
# - An object Integer cast with to_type keeps the C conversion (its low bytes),
#   whatever its size; one wider than 64 bits used to raise with Ruby's
#   internal "bignum too big to convert into `long'".

require 'test/unit'
require 'carray'

class TestUndefOperandAndObjectIntegerCast < Test::Unit::TestCase

  def masked_all?(c)
    c.has_mask? && c.count_masked == c.elements
  end

  def masked_scalar(a)
    s = CScalar.new(a.data_type)
    s[0] = UNDEF
    s
  end

  ARRAYS = [CA_INT8([1, 2]), CA_UINT8([1, 2]), CA_INT32([1, 2]), CA_INT64([1, 2]),
            CA_FLOAT32([1, 2]), CA_FLOAT64([1, 2]), CA_CMPLX128([1, 2]),
            CA_BOOLEAN([true, false]), CA_OBJECT([1, 2])]

  def test_undef_operand_is_refused_as_nil_is
    ARRAYS.each do |a|
      name = a.data_type_name
      { "+" => ->(v) { a + v }, "*" => ->(v) { a * v }, "-" => ->(v) { a - v },
        "/" => ->(v) { a / v }, "lazy +" => ->(v) { (a.lazy + v).copy },
        "fma" => ->(v) { a.fma(v, 1) }, "fma 2" => ->(v) { a.fma(1, v) } }.each do |op, f|
        assert_raise(TypeError, "#{name} #{op}") { f.(UNDEF) }
        assert_raise(TypeError, "#{name} #{op} nil") { f.(nil) } unless a.data_type == CA_OBJECT
      end
    end
  end

  def test_undef_operand_in_a_bang_is_refused
    a = CA_INT32([1, 2])
    assert_raise(TypeError) { a.add!(UNDEF) }
    assert_raise(TypeError) { CA_INT8([1, 2]).mul!(UNDEF) }
    assert_raise(TypeError) { CA_FLOAT64([1, 2]).add!(UNDEF) }
    assert_equal [1, 2], a.to_a
    assert_false a.has_mask?
  end

  def test_undef_operand_in_logic_is_refused
    b = CA_BOOLEAN([true, false])
    %i[& | ^ and or xor and!].each do |op|
      assert_raise(TypeError, op.to_s) { b.public_send(op, UNDEF) }
      assert_raise(TypeError, op.to_s) { b.public_send(op, nil) }
    end
    assert_raise(TypeError) { b.lazy & UNDEF }
    assert_raise(TypeError) { CA_INT32([1, 2]) & UNDEF }
  end

  def test_undef_operand_in_a_pick_by_order_is_refused
    ARRAYS.each do |a|
      next if a.complex?
      %i[pmax pmin maximum minimum].each do |op|
        assert_raise(ArgumentError, "#{a.data_type_name} #{op}") { a.public_send(op, UNDEF) }
      end
    end
    assert_raise(ArgumentError) { CA_FLOAT64([1, 2]).lazy.pmax(UNDEF).copy }
  end

  def test_undef_operand_on_fixlen_is_refused_as_other_operands
    f = CA_FIXLEN(%w[a b], bytes: 1)
    assert_raise(TypeError) { f + UNDEF }
    assert_raise(TypeError) { f + nil }
    assert_raise(CArray::DataTypeError) { f + "a" }
  end

  # A masked CScalar is the masked scalar to compute with.
  def test_a_masked_cscalar_masks_every_cell
    ARRAYS.each do |a|
      next if a.data_type == CA_OBJECT
      s = masked_scalar(a)
      r = a + s
      assert_equal (a + a).data_type, r.data_type, a.data_type_name
      assert masked_all?(r), a.data_type_name
      assert masked_all?((a.lazy + s).copy), a.data_type_name
      next if a.complex? || a.data_type == CA_BOOLEAN
      assert masked_all?(a.pmax(s)), a.data_type_name
    end
    a = CA_INT32([1, 2])
    a.add!(masked_scalar(a))
    assert masked_all?(a)
    b = CA_BOOLEAN([true, false])
    s = masked_scalar(b)
    assert_equal [UNDEF, false], (b & s).to_a
    assert_equal [true, UNDEF], (b | s).to_a
    assert_equal [UNDEF, UNDEF], (b ^ s).to_a
  end

  # What UNDEF still does beside an array: it asks the mask in eq / ne /
  # count, finds nothing in search / is_in, and marks a cell where it is
  # written.
  def test_undef_still_asks_and_marks
    a = CA_FLOAT64([1, 2, 3]); a[1] = UNDEF
    assert_equal [false, true, false], a.eq(UNDEF).to_a
    assert_equal [true, false, true], a.ne(UNDEF).to_a
    assert_equal 1, a.count(UNDEF)
    assert_equal 1, a[:eq, UNDEF].elements
    assert_nil a.search(UNDEF)
    assert_equal [false, UNDEF, false], a.is_in([UNDEF]).to_a
    assert_raise(ArgumentError) { a < UNDEF }
    c = a.copy
    c[0] = UNDEF
    assert_equal 2, c.count_masked
    assert_equal [1.0, UNDEF, 3.0], CA_BOOLEAN([true, false, true]).then_else(a, UNDEF).to_a
  end

  def test_categorical_eq_undef_asks_the_mask
    c = CArray.string(["a", nil, "c"]).categorize
    assert_equal [false, true, false], c.eq(UNDEF).to_a
    assert_equal [true, false, true], c.ne(UNDEF).to_a
    assert !c.eq(UNDEF).has_mask?
    assert_equal 1, c.count(UNDEF)
    assert_equal c.count_masked, c.count(UNDEF)
    s = CArray.string(["a", nil, "c"])
    assert_equal s.eq(UNDEF).to_a, c.eq(UNDEF).to_a
    assert_equal s.count(UNDEF), c.count(UNDEF)
  end

  def test_categorical_eq_label_is_unchanged
    c = CArray.string(["a", nil, "c"]).categorize
    assert_equal [true, UNDEF, false], c.eq("a").to_a
    assert_equal 1, c.count("a")
    assert_equal 0, c.count("z")
  end

  def test_object_integer_to_type_keeps_the_low_bytes
    assert_equal [1, 44], CA_OBJECT([1, 300]).to_type(:int8).to_a
    assert_equal [1, 255], CA_OBJECT([1, -1]).to_type(:uint8).to_a
    assert_equal [1, 0], CA_OBJECT([1, 2**70]).to_type(:int32).to_a
    assert_equal [5], CA_OBJECT([2**70 + 5]).to_type(:uint8).to_a
    assert_equal [-2**63], CA_OBJECT([2**63]).to_type(:int64).to_a
    assert_equal [-1], CA_OBJECT([2**64 - 1]).to_type(:int64).to_a
    assert_equal [2**64 - 1], CA_OBJECT([-1]).to_type(:uint64).to_a
    assert_equal [5], CA_OBJECT([-(2**64) + 5]).to_type(:uint64).to_a
  end

  def test_object_integer_to_type_agrees_with_the_integer_cast
    o = CA_OBJECT([300, -1, 2**40 + 7])
    i = CA_INT64([300, -1, 2**40 + 7])
    %i[int8 uint8 int16 uint16 int32 uint32].each do |t|
      assert_equal i.to_type(t).to_a, o.to_type(t).to_a, t.to_s
    end
  end

  def test_object_integer_store_and_view_still_refuse
    assert_raise(RangeError) { CA_OBJECT([2**70]).as_type(:int32).copy }
    assert_raise(RangeError) { a = CArray.int32(1); a[] = CA_OBJECT([2**70]) }
    assert_raise(RangeError) { a = CArray.int8(1); a[] = CA_OBJECT([300]) }
  end

  def test_object_unreadable_cell_still_masks
    assert_equal [1, UNDEF], CA_OBJECT([1, nil]).to_type(:int32).to_a
    assert_equal [1, UNDEF], CA_OBJECT([1, "x"]).to_type(:int64).to_a
  end

  # An object Integer other than 0 / 1, wide or not, is no value of a
  # boolean cell: to_type makes the cell UNDEF, as it does for a value an
  # integer cell can not hold, and a read through as_type refuses it.
  def test_a_wide_object_integer_is_refused_as_a_boolean_as_any_other
    [2**70, -2**64, 2**40, 2].each do |v|
      assert_equal [UNDEF], CA_OBJECT([v]).to_type(:boolean).to_a
      e = assert_raise(CArray::DataTypeError) { CA_OBJECT([v]).as_type(:boolean).copy }
      assert_match(/can't cast object '#{v}' to <boolean>/, e.message)
    end
    assert_equal [false, true], CA_OBJECT([0, 1]).to_type(:boolean).to_a
  end

  def test_object_number_past_an_integer_type_is_missing_as_a_float_cell_is
    require "bigdecimal"
    assert_equal [UNDEF], CA_OBJECT([1e30]).to_type(:int64).to_a
    assert_equal [UNDEF], CA_OBJECT([3.0e9]).to_type(:int32).to_a
    assert_equal [UNDEF], CA_OBJECT([Rational(2**70)]).to_type(:int32).to_a
    assert_equal [UNDEF], CA_OBJECT([BigDecimal("1e30")]).to_type(:int64).to_a
    assert_equal [UNDEF], CA_OBJECT([Complex(300, 0)]).to_type(:int8).to_a
    v = [127.9, -128.9, 128.0, 255.9, -0.9, 256.0, -1.0]
    %i[int8 uint8].each do |t|
      assert_equal CA_FLOAT64(v).to_type(t).to_a, CA_OBJECT(v).to_type(t).to_a, t.to_s
    end
    assert_equal [44], CA_OBJECT([300]).to_type(:int8).to_a
  end
end
