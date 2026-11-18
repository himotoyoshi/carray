# CArray.empty and CArray.new(..., raw: true): arrays allocated without
# the zero fill.  The contents are undefined by contract, so they are not
# asserted, except for :object arrays, which are set to 0 because the
# garbage collector walks them.

require "test/unit"
require "carray"

class TestCArrayEmpty < Test::Unit::TestCase

  # --- CArray.empty takes the shape first, as zeros does

  def test_empty_splat_shape
    a = CArray.empty(2, 3)
    assert_equal [2, 3], a.shape
    assert_equal CA_FLOAT64, a.data_type   # default
  end

  def test_empty_array_shape
    a = CArray.empty([4, 5])
    assert_equal [4, 5], a.shape
  end

  def test_empty_1d_int_arg
    a = CArray.empty(7)
    assert_equal [7], a.shape
  end

  def test_empty_data_type_keyword
    a = CArray.empty(3, 4, data_type: :int64)
    assert_equal CA_INT64, a.data_type
    assert_equal [3, 4], a.shape
    assert_equal CA_INT32, CArray.empty(4, data_type: "int32").data_type
  end

  def test_empty_reads_shape_as_zeros_does
    [[2, 3], [[2, 3]], [7]].each do |args|
      assert_equal CArray.zeros(*args, data_type: :int16).shape,
                   CArray.empty(*args, data_type: :int16).shape
    end
  end

  def test_empty_fixlen_takes_bytes
    a = CArray.empty(3, data_type: :fixlen, bytes: 8)
    assert_equal CA_FIXLEN, a.data_type
    assert_equal 8, a.bytes
    assert_equal [3], a.shape
  end

  def test_empty_object_is_zero_value_init
    a = CArray.empty(3, data_type: :object)
    assert_equal CA_OBJECT, a.data_type
    a.each { |v| assert_equal 0, v }
  end

  def test_caller_fills_then_reads
    a = CArray.empty(5, data_type: :int32)
    a[] = CA_INT32([10, 20, 30, 40, 50])
    assert_equal [10, 20, 30, 40, 50], a.to_a
  end

  # --- refusals

  def test_empty_refuses_the_data_type_first_form
    assert_raise(TypeError) { CArray.empty(:int32, [3]) }
  end

  def test_empty_refuses_a_block
    assert_raise(ArgumentError) { CArray.empty(2, 3) { 1 } }
  end

  def test_empty_refuses_unknown_keyword
    assert_raise(ArgumentError) { CArray.empty(3, type: :int32) }
  end

  def test_empty_refuses_a_shape_that_new_refuses
    assert_raise(ArgumentError) { CArray.empty(-1) }
    assert_raise(ArgumentError) { CArray.empty([]) }
  end

  # --- CArray.new(..., raw: true)

  def test_new_raw_shape_and_type
    a = CArray.new(:int64, [3, 4], raw: true)
    assert_equal CA_INT64, a.data_type
    assert_equal [3, 4], a.shape
  end

  def test_new_raw_false_is_zero_filled
    a = CArray.new(:int32, [5], raw: false)
    assert_equal [0] * 5, a.to_a
  end

  def test_typed_constructor_takes_raw
    a = CArray.int32(4, raw: true)
    assert_equal CA_INT32, a.data_type
    assert_equal [4], a.shape
    assert_equal 6, CArray.fixlen(2, bytes: 6, raw: true).bytes
  end

  def test_new_raw_object_is_zero_value_init
    a = CArray.new(:object, [3], raw: true)
    a.each { |v| assert_equal 0, v }
  end

  def test_new_raw_with_block_fills_every_cell
    assert_equal [1, 1, 1], CArray.new(:int32, [3], raw: true) { 1 }.to_a
    assert_equal [0, 1, 2], CArray.int32(3, raw: true) { |i| i }.to_a
  end

  def test_new_raw_takes_only_true_or_false
    e = assert_raise(ArgumentError) { CArray.new(:int32, [3], raw: 1) }
    assert_equal "new: raw: must be true or false (got 1)", e.message
    e = assert_raise(ArgumentError) { CArray.int32(3, raw: "yes") }
    assert_equal "int32: raw: must be true or false (got \"yes\")", e.message
  end

end
