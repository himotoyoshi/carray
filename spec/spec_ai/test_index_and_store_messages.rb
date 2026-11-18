# A key that is not an index, and an Integer that does not fit the cell,
# are refused in a message that starts with the method that was called.

require "test/unit"
require "carray"

class TestIndexAndStoreMessages < Test::Unit::TestCase
  def message
    yield
    flunk "no exception"
  rescue => e
    [e.class, e.message]
  end

  def test_a_key_that_is_not_an_index
    a = CArray.int32(3, 3)
    assert_equal [IndexError, "[]: 1.5 is not an index for axis 0"], message { a[1.5, 0] }
    assert_equal [IndexError, "[]=: 1.5 is not an index for axis 1"], message { a[0, 1.5] = 1 }
    assert_equal [IndexError, "[]: 1.5 is not an index for axis 0"], message { CArray.int32(3)[1.5] }
  end

  def test_a_symbol_that_is_not_an_index
    cls, msg = message { CArray.int32(3)[:x] }
    assert_equal IndexError, cls
    assert_match(/\A\[\]: symbol :x has no meaning as an index /, msg)
    cls, msg = message { CArray.int32(3)[:x] = 1 }
    assert_match(/\A\[\]=: symbol :x/, msg)
  end

  def test_an_index_of_a_data_type_that_is_not_an_index
    a = CArray.int32(3, 3)
    assert_match(/\A\[\]: a selector of data type float64 is not allowed/,
                 message { CArray.int32(3)[CA_FLOAT64([1])] }[1])
    assert_match(/\A\[\]: an index of data type float64 is not allowed for axis 0/,
                 message { a[CA_FLOAT64([1]), 0] }[1])
  end

  def test_an_integer_that_does_not_fit_the_cell
    a = CArray.int8(2)
    assert_equal [RangeError, "[]=: 300 is out of range for int8"], message { a[0] = 300 }
    assert_equal [RangeError, "fill: 300 is out of range for int8"], message { a.fill(300) }
    assert_equal [RangeError, "[]=: -1 is out of range for uint8"], message { CArray.uint8(1)[0] = -1 }
  end

  def test_a_second_rubber_marker
    a = CArray.int32(2, 3, 4)
    assert_equal [IndexError, "[]: only one rubber marker (false or :~) may stand in an index"],
                 message { a[:~, 0, :~] }
    assert_equal [IndexError, "[]: only one rubber marker (false or :~) may stand in an index"],
                 message { a[false, nil, false] }
    assert_equal [2], a[false, 0, 0].shape
  end

  def test_repeat_counts_and_templates
    a = CArray.int32(3, 3)
    assert_equal [ArgumentError, "[]: a repeat count must be 1 or more (got 0)"], message { a[0, :%] }
    assert_equal [ArgumentError, "[]: 3 :% given for an array of 2 axes (one :% stands for each axis of the array)"],
                 message { a[:%, :%, :%] }
    # a single :% names one axis; the flat view of self is a[nil]
    assert_equal [ArgumentError, "[]: 1 :% given for an array of 2 axes (one :% stands for each axis of the array)"],
                 message { a[:%] }
    assert_equal [ArgumentError, "[]=: 1 :% given for an array of 2 axes (one :% stands for each axis of the array)"],
                 message { a[:%] = 1 }
    cls, msg = message { a[CA_INT64([0, 1]), :%] }
    assert_equal ArgumentError, cls
    assert_match(/\A\[\]: a template of 1 axes for an array of 2 axes/, msg)
    assert_equal [3, 3, 2], a[:%, :%, 2].shape
  end

  def test_the_entry_names_itself
    a = CArray.int32(3, 3)
    assert_match(/\A\[\]: newaxis \(:_\) requires full per-axis indexing/, message { a[:_, 0] }[1])
    assert_match(/\A\[\]=: assignment through a slab iterator/, message { a[0, :>] = 1 }[1])
    assert_equal [IndexError, "[]: a String names a member, and only a struct array has members"], message { a["x"] }
    assert_equal [IndexError, "elem_fetch: 3 indices given for a carray of ndim 2"], message { a.elem_fetch([0, 1, 2]) }
  end

  def test_a_value_with_no_number_in_it
    assert_equal [TypeError, "[]=: :x (Symbol) is not a value of an integer cell"],
                 message { CArray.int32(2)[0] = :x }
    assert_equal [TypeError, "[]=: :x (Symbol) is not a value of a float cell"],
                 message { CArray.float64(2)[0] = :x }
    assert_equal [TypeError, "[]=: \"x\" (String) is not a value of a complex cell"],
                 message { CArray.cmplx128(2)[0] = "x" }
    t = CArray.time(["2020-01-01", "2020-01-02"])
    assert_equal [TypeError, "[]=: nil is not a value of a time cell; assign UNDEF to mask the cell"],
                 message { t[0] = nil }
    assert_equal [TypeError, "fill: nil is not a value of a time cell; assign UNDEF to mask the cell"],
                 message { t.fill(nil) }
    assert_equal [TypeError, "scatter_replace!: nil is not a value of a time cell; assign UNDEF to mask the cell"],
                 message { t.scatter_replace!(CA_INT64([0]), nil) }
    d = t - t
    assert_equal [TypeError, "[]=: nil is not a value of a time difference cell; assign UNDEF to mask the cell"],
                 message { d[0] = nil }
  end

  # A CScalar is an array of one cell: a method that reads one value of a
  # cell refuses it, and says how to take the value.
  def test_a_cscalar_where_one_value_is_read
    hint = "; take the value of a CScalar with [0] (UNDEF when it is masked)"
    [CScalar.int32 { 5 }, CScalar.float64 { 5.0 }].each do |cs|
      a = CArray.new(cs.data_type, [3])
      { "fill" => -> { a.fill(cs) },
        "map!" => -> { a.map! { cs } },
        "elem_store" => -> { a.elem_store(0, cs) },
        "unmask" => -> { a.unmask(cs) },
        "sum" => -> { a.sum(fill_value: cs) } }.each do |name, call|
        cls, msg = message { call.() }
        assert_equal TypeError, cls
        assert(msg.start_with?("#{name}: "), msg)
        assert(msg.end_with?(hint), msg)
      end
    end
    m = CScalar.int32 { 5 }
    m[0] = UNDEF
    assert_equal [UNDEF, UNDEF], CArray.int32(2).fill(m[0]).to_a
    cls, msg = message { CArray.int32(2).fill(CA_INT32([5])) }
    assert_equal TypeError, cls
    assert(! msg.include?("CScalar with [0]"), msg)
  end
end
