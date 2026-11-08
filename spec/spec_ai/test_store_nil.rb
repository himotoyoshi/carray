require "test/unit"
require "carray"

# nil is not a number: storing it into a numeric or boolean array raises a
# TypeError that names the method and points at UNDEF, which is the value
# that masks a cell.  It used to become NaN (float), 0+0i (complex) or
# false (boolean).  to_type from an object
# array is a reading path where a cell with no number in it is UNDEF, for
# float, integer and complex alike.
class TestStoreNil < Test::Unit::TestCase

  def test_store_raises
    { float64: "a float", float32: "a float", cmplx128: "a complex", cmplx64: "a complex",
      int32: "an integer", uint8: "an integer", boolean: "a boolean" }.each do |t, kind|
      a = CArray.new(t, [2])
      err = assert_raise(TypeError, t.to_s) { a[0] = nil }
      assert_equal "[]=: nil is not a value of #{kind} cell; assign UNDEF to mask the cell", err.message
      err = assert_raise(TypeError, t.to_s) { a.fill(nil) }
      assert_match(/\Afill: nil is not a value/, err.message)
      assert_raise(TypeError, t.to_s) { a[] = [nil, 1] }
      b = CArray.new(t, [2])
      b[0] = UNDEF
      assert_raise(TypeError, t.to_s) { b.strip_mask(nil) }
    end
  end

  def test_object_keeps_nil
    a = CArray.object(2)
    a[0] = nil
    assert_nil a[0]
  end

  def test_to_type_reads_nil_as_undef
    o = CA_OBJECT([nil, "x", 1])
    assert_equal [UNDEF, UNDEF, 1.0], o.to_type(:float64).to_a
    assert_equal [UNDEF, UNDEF, 1],   o.to_type(:int32).to_a
    assert_equal [UNDEF, UNDEF, Complex(1, 0)], o.to_type(:cmplx128).to_a
    assert_equal [Complex(1, 2), Complex(3, 4)],
                 CA_OBJECT(["1+2i", Complex(3, 4)]).to_type(:cmplx128).to_a
  end

  # A value beside the addresses of scatter_*! is stored as a cell is.
  def test_scatter_refuses_nil_and_unreadable_text
    a = CArray.int32(3).seq!(5)
    e = assert_raise(TypeError) { a.scatter_replace!(CA_INT64([0]), nil) }
    assert_match(/\Ascatter_replace!: nil is not a value of an integer cell/, e.message)
    assert_raise(TypeError) { a.scatter_mul!(CA_INT64([0]), nil) }
    assert_raise(ArgumentError) { a.scatter_replace!(CA_INT64([0]), "x") }
    assert_equal [5, 6, 7], a.to_a
    assert_equal [12, 6, 7], a.scatter_replace!(CA_INT64([0]), "12").to_a
    o = CArray.object(2)
    o[] = 1
    assert_equal [nil, 1], o.scatter_replace!(CA_INT64([0]), nil).to_a
    assert_equal ["x", 1], o.scatter_replace!(CA_INT64([0]), "x").to_a
  end

  def test_mask_assign_nil_says_how_to_clear_the_mask
    a = CA_INT32([1, 2, 3])
    a[0] = UNDEF
    e = assert_raise(TypeError) { a.mask = nil }
    assert_match(/mask=: nil is not a mask; to clear the mask, assign false or call unmask/, e.message)
    assert_equal [true, false, false], a.is_masked.to_a
    a.mask = false
    assert_equal [false, false, false], a.is_masked.to_a
  end

end
