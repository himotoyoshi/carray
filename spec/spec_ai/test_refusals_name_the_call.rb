# A refusal names the method the caller called and says what it takes,
# instead of surfacing an internal NoMethodError or another method's name.

require "test/unit"
require "carray"

class TestRefusalsNameTheCall < Test::Unit::TestCase
  def refusal (klass)
    e = assert_raise(klass) { yield }
    e.message
  end

  # An iterator takes one weight per cell (of the value, a window or a
  # tile); a number is refused by name.  CArray#wsum reads a number as the
  # weight of every cell.
  def test_an_iterator_refuses_one_number_as_its_weights
    a = CA_FLOAT64([1, 2, 3, 4, 5, 6])
    cat = CA_INT8([0, 0, 1, 1, 0, 1]).categorize
    {
      "the value" => [-> { a.segments(offsets: [0, 3]).wsum(2) },
                      -> { a.segments(offsets: [0, 3]).wmean(2.5) },
                      -> { a.group_by_category(cat).wsum(2) },
                      -> { a.group_by_category(cat).wsum(2, axis: 0) },
                      -> { CA_FLOAT64([1, 1, 3, 3]).group_by_run.wmean(2) }],
      "a window"  => [-> { a.windows(-1..1).wsum(2) }],
      "a tile"    => [-> { a.blocks(2).wmean(2) }],
    }.each do |per, calls|
      calls.each do |call|
        assert_match(/one weight per cell of #{per}, not a number/, refusal(TypeError) { call.() })
      end
    end
    assert_equal 42.0, a.wsum(2)
  end

  def test_nil_is_not_a_weight
    [CA_FLOAT64([1, 2]), CA_INT32([1, 2]), CA_OBJECT([1, 2])].each do |a|
      %i[wsum wmean].each do |op|
        assert_equal "#{op}: nil is not a weight; give a number, or a CArray of weights",
                     refusal(TypeError) { a.public_send(op, nil) }, a.data_type_name
      end
    end
  end

  def test_dump_and_save_refuse_what_is_not_a_carray
    frame = CAFrame.new("x" => CA_FLOAT64([1, 2]))
    assert_match(/\ACArray\.dump: CAFrame is not a CArray; keep a CAFrame with Marshal\.dump/,
                 refusal(TypeError) { CArray.dump(frame) })
    assert_match(/\ACArray\.save: CAFrame is not a CArray/,
                 refusal(TypeError) { CArray.save(frame, StringIO.new) })
    assert_equal "CArray.dump: Integer is not a CArray", refusal(TypeError) { CArray.dump(1) }
  end

  # The portable format refuses a member it cannot describe, naming the call
  # that asked for it: Marshal.dump writes that format for a record of an
  # anonymous struct.
  def test_a_serialiser_refusal_names_the_call
    st = CArray.struct { int32 :a; fixlen :s, bytes: 4 }
    r = CARecord.new(st, 2)
    assert_match(/\AMarshal\.dump cannot serialise data_class/, refusal(ArgumentError) { Marshal.dump(r) })
    assert_match(/\ACArray\.dump cannot serialise data_class/, refusal(ArgumentError) { CArray.dump(r) })
    assert_no_match(/Layer 1/, refusal(ArgumentError) { CArray.dump(r) })
  end

  def test_carray_new_with_a_data_class_names_the_call_to_write
    st = CArray.struct { int32 :a }
    msg = refusal(ArgumentError) { CArray.new(st, [2, 3]) }
    assert_match(/\ACArray\.new: .* is a data class, not a data type/, msg)
    assert_include msg, "CARecord.new(#{st.inspect}, 2, 3)"
  end

  def test_locate_nearest_addr_names_itself_for_a_complex_key
    msg = refusal(CArray::DataTypeError) { CA_CMPLX128([1, 2, 3]).locate_nearest_addr(CA_CMPLX128([2])) }
    assert_match(/\Alocate_nearest_addr: a cmplx128 key has no order/, msg)
  end

  def test_a_repeat_count_past_long_names_the_call
    a = CA_FLOAT64([[1, 2], [3, 4]])
    assert_equal "[]: a repeat count #{2**70} is out of range", refusal(RangeError) { a[2**70, :%] }
    assert_equal "[]: a repeat count #{-(2**70)} is out of range", refusal(RangeError) { a[-(2**70), :%] }
  end

  # An Integer beside an integer array keeps the array's type; an op with no
  # kernel for that type is refused the same way, eager or lazy, whatever the
  # Integer is.
  def test_lazy_refuses_an_op_without_a_kernel_as_eager_does
    a = CA_INT32([1, 2])
    [2, 2**70].each do |k|
      eager = refusal(CArray::DataTypeError) { a.atan2(k) }
      lazy  = refusal(CArray::DataTypeError) { a.lazy.atan2(k) }
      assert_equal eager, lazy
    end
    assert_equal a.atan2(2.5).to_a, a.lazy.atan2(2.5).copy.to_a
  end

  # One value over an inclusive range is its start.
  def test_one_value_spans_to_its_start
    assert_equal [2.0], CArray.linspace(2, 3, 1).to_a
    assert_equal [2.0], CArray.linspace(2.0, 3.0, 1).to_a
    assert_equal [2.0], CArray.float64(1).span(2.0..3.0).to_a
    assert_equal [2.0], CArray.float64(1).scale(2.0, 3.0).to_a
    assert_equal [2.0], CArray.float64(1).span(2.0...3.0).to_a
    assert_equal [], CArray.float64(0).span(2.0...3.0).to_a
    assert_equal [2.0, 3.0], CArray.linspace(2, 3, 2).to_a
  end
end
