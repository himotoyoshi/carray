require 'test/unit'
require 'carray'

class TestReplaceWhereThenElse < Test::Unit::TestCase

  # --- replace_where ---

  def test_replace_where_scalar
    a = CArray.int32(6) {|i| i }
    cond = a.gt(2)
    r = a.replace_where(cond, -1)
    assert_equal([0, 1, 2, -1, -1, -1], r.to_a)
    # non-destructive
    assert_equal([0, 1, 2, 3, 4, 5], a.to_a)
  end

  def test_replace_where_carray_full_shape
    a = CArray.int32(6) {|i| i }
    b = CArray.int32(6) {|i| i * 10 }
    cond = a.gt(2)
    r = a.replace_where(cond, b)
    assert_equal([0, 1, 2, 30, 40, 50], r.to_a)
  end

  def test_replace_where_no_true
    a = CArray.int32(4) {|i| i }
    cond = a.lt(0)
    r = a.replace_where(cond, 99)
    assert_equal([0, 1, 2, 3], r.to_a)
  end

  def test_replace_where_all_true
    a = CArray.int32(4) {|i| i }
    cond = a.ge(0)
    r = a.replace_where(cond, 99)
    assert_equal([99, 99, 99, 99], r.to_a)
  end

  def test_replace_where_undef
    a = CArray.int32(5) {|i| i }
    cond = a.gt(1)
    r = a.replace_where(cond, UNDEF)
    assert(r.has_mask?)
    # idx 0-1 unmasked, 2-4 masked
    assert_equal([false, false, true, true, true], r.mask.to_a)
    assert_equal([0, 1], [r[0], r[1]])
  end

  def test_replace_where_2d
    a = CArray.int32(3, 3) {|i, j| i * 10 + j }
    cond = a.ge(20)
    r = a.replace_where(cond, 0)
    assert_equal([[0, 1, 2], [10, 11, 12], [0, 0, 0]], r.to_a)
  end

  # --- then_else ---

  def test_then_else_both_scalars
    cond = CArray.boolean(4) {|i| i.odd? }
    r = cond.then_else(10, 20)
    assert_equal([20, 10, 20, 10], r.to_a)
  end

  def test_then_else_both_carrays
    a = CArray.int32(5) {|i| i }
    cond = a.gt(2)
    r = cond.then_else(a, -a)
    assert_equal([0, -1, -2, 3, 4], r.to_a)
  end

  def test_then_else_scalar_x_carray_y
    a = CArray.int32(5) {|i| i }
    cond = a.gt(2)
    r = cond.then_else(100, a)
    assert_equal([0, 1, 2, 100, 100], r.to_a)
  end

  def test_then_else_carray_x_scalar_y
    a = CArray.int32(5) {|i| i }
    cond = a.gt(2)
    r = cond.then_else(a, 99)
    assert_equal([99, 99, 99, 3, 4], r.to_a)
  end

  def test_then_else_undef_in_cond_propagates
    a = CArray.int32(5) {|i| i }
    cond = a.gt(1).copy
    cond[2] = UNDEF
    r = cond.then_else(1, 0)
    expected = [0, 0, nil, 1, 1]  # nil = UNDEF position
    actual = r.to_a.each_with_index.map {|v, i| r.mask[i] ? nil : v }
    assert_equal(expected, actual)
    assert(r.has_mask?)
  end

  def test_then_else_2d
    a = CArray.int32(2, 3) {|i, j| i * 10 + j }
    cond = a.ge(10)
    r = cond.then_else(-1, a)
    assert_equal([[0, 1, 2], [-1, -1, -1]], r.to_a)
  end

  def test_then_else_float_promotion_both_scalars
    cond = CArray.boolean(3) {|i| i.even? }
    r = cond.then_else(1.5, 0)
    assert_equal(CA_FLOAT64, r.data_type)
    assert_equal([1.5, 0.0, 1.5], r.to_a)
  end

  def test_then_else_promotion_int_carray_x_float_scalar_y
    # Pre-result_type bug: int32 x + float scalar y landed on int32 and
    # silently truncated y to floor.  result_type promotes to float64.
    a = CArray.int32(4) {|i| i }
    cond = a.gt(1)
    r = cond.then_else(a, 1.5)
    assert_equal(CA_FLOAT64, r.data_type)
    assert_equal([1.5, 1.5, 2.0, 3.0], r.to_a)
  end

  def test_then_else_promotion_int_scalar_x_float_carray_y
    b = CArray.float64(4) {|i| i + 0.5 }
    cond = CArray.boolean(4) {|i| i < 2 }
    r = cond.then_else(7, b)
    assert_equal(CA_FLOAT64, r.data_type)
    assert_equal([7.0, 7.0, 2.5, 3.5], r.to_a)
  end

  # --- equivalence ---

  def test_replace_where_then_else_equivalence
    a = CArray.int32(8) {|i| i }
    b = CArray.int32(8) {|i| -i }
    cond = a.gt(3)
    # a.replace_where(cond, b) == cond.then_else(b, a)
    r1 = a.replace_where(cond, b)
    r2 = cond.then_else(b, a)
    assert_equal(r1.to_a, r2.to_a)
  end

  # --- data_type guards ---

  def test_replace_where_rejects_non_boolean_cond
    a = CArray.int32(5) {|i| i }
    int_cond = CArray.int32(5) {|i| i }  # not boolean
    assert_raise(ArgumentError) do
      a.replace_where(int_cond, -1)
    end
  end

  def test_replace_where_rejects_non_carray_cond
    a = CArray.int32(5) {|i| i }
    assert_raise(ArgumentError) do
      a.replace_where([true, false, true, false, true], -1)
    end
  end

  def test_then_else_cscalar_keeps_type
    cond = CA_INT32([1, 2, 3, 4]).gt(2)
    i32  = CA_INT32([1, 2, 3, 4])
    # CScalar branch is treated as a scalar (broadcast), keeping its type
    # (CA_INT32(0) -> int32) unlike a bare Ruby Integer (-> int64).
    r = cond.then_else(CA_INT32(0), i32)
    assert_equal :int32, r.data_type
    assert_equal [1, 2, 0, 0], r.to_a
    # A bare Integer takes the array's type, as it does beside an operator.
    assert_equal :int32, cond.then_else(0, i32).data_type
  end

  def test_then_else_rejects_non_boolean_receiver
    int_self = CArray.int32(5) {|i| i }
    assert_raise(ArgumentError) do
      int_self.then_else(1, 0)
    end
  end

  def test_then_else_branch_shape_follows_the_operator_rule
    a = CArray.int32(3, 2).seq
    cond = a.gt(1)
    # The same element count in another shape is refused, as by the lazy form.
    [CArray.int32(2, 3), CArray.int32(6), CArray.int32(5)].each do |b|
      assert_raise(ArgumentError) { cond.then_else(a, b) }
      assert_raise(ArgumentError) { cond.then_else(b, a) }
      assert_raise(ArgumentError) { cond.lazy.then_else(a, b) }
    end
    # A size-1 axis with the same ndim broadcasts.
    r = cond.then_else(a, CArray.int32(1, 2) { 9 })
    assert_equal [[9, 9], [2, 3], [4, 5]], r.to_a
    assert_equal r.to_a, cond.lazy.then_else(a, CArray.int32(1, 2) { 9 }).copy.to_a
    # Types the lazy select cannot carry need the condition's shape.
    assert_raise(ArgumentError) do
      cond.then_else(CArray.object(3, 2) { 1 }, CArray.object(2, 3) { 2 })
    end
  end

  def test_indexer_setter_pair
    # a.replace_where(cond, b) is the functional sibling of `a[cond] = b`.
    a = CArray.int32(6) {|i| i }
    cond = a.gt(2)
    r = a.replace_where(cond, -1)

    a2 = a.copy
    a2[cond] = -1
    assert_equal(a2.to_a, r.to_a)
  end

  # A String branch is a value, not the name of a data type.
  def test_string_and_symbol_branches_are_values
    cond = CA_BOOLEAN([true, false, true])
    cond[2] = UNDEF
    r = cond.then_else("green", "red")
    assert_equal CA_OBJECT, r.data_type
    assert_equal ["green", "red", UNDEF], r.to_a
    assert_kind_of CAString, r
    assert_equal ["int32", "x", UNDEF], cond.then_else("int32", "x").to_a
    assert_equal [:a, :b, UNDEF], cond.then_else(:a, :b).to_a
    assert_equal [1, "z", UNDEF], cond.then_else(CA_INT32([1, 2, 3]), "z").to_a
  end

  # select and conditional read a String value as a value too, as
  # then_else does, rather than as the name of a data type.
  def test_select_and_conditional_take_string_values
    cond = CA_BOOLEAN([true, false])
    assert_equal ["x", "y"], CArray.select([cond], ["x"], default: "y").to_a
    assert_equal ["int32", "z"], CArray.select([cond], ["int32"], default: "z").to_a
    assert_equal ["x", "y"],
                 CA_INT32([1, 2]).conditional(cond, ->(_) { "x" }, ->(_) { "y" }).to_a
    assert_equal "int32", CArray.select([cond], [CA_INT32([1, 2])], default: 0).data_type_name
  end

  # A selection among Strings is text: a CAString, which has the String
  # operations.  A Symbol, a String beside a value of another kind, or a
  # data_type named by the caller keeps an object array.
  def test_string_selections_are_castring
    cond = CA_BOOLEAN([true, false])
    text = CArray.string(["p", "q"])
    assert_kind_of CAString, cond.then_else("x", UNDEF)
    assert_kind_of CAString, cond.lazy.then_else("x", "y")
    assert_equal ["X", "Y"], cond.then_else("x", "y").upcase.to_a
    assert_kind_of CAString, CArray.select([cond], ["x"], default: "y")
    assert_kind_of CAString, CArray.select([cond], [text], default: "z")
    assert_kind_of CAString,
                   CA_INT32([1, 2]).conditional(cond, ->(_) { "x" }, ->(_) { "y" })
    assert_kind_of CAString, CA_INT32([0, 1]).choose(["x", text])
    [cond.then_else(:x, :y), cond.then_else("x", 1), cond.then_else(UNDEF, UNDEF),
     CArray.select([cond], ["x"], default: "y", data_type: :object),
     CA_INT32([0, 1]).choose(["x", "y"], data_type: :object)].each do |r|
      assert_equal CArray, r.class
      assert_equal CA_OBJECT, r.data_type
    end
  end

  # Beside a Face branch, an array branch must be of the same Face class,
  # in either position: a plain array would be read as the Face's storage
  # (an integer as a time's ticks), and the result took the class of
  # whichever branch came second.  A scalar branch still goes through the
  # Face's store.
  def test_face_branch_beside_other_array_is_refused
    cond = CA_BOOLEAN([true, false])
    text = CArray.string(["a", "b"])
    time = CArray.time(["2024-01-01", "2024-01-02"], unit: :D)
    [[text, CA_OBJECT(["c", "d"])], [time, CA_INT64([5, 6])],
     [text, CArray.const_string(["p", "q"])]].each do |face, other|
      [[face, other], [other, face]].each do |x, y|
        assert_raise_message(/cannot mix Face and non-Face/) { cond.then_else(x, y) }
      end
    end
    assert_equal ["a", "y"], cond.then_else(text, CArray.string(["x", "y"])).to_a
    assert_kind_of CAString, cond.then_else(text, "y")
    assert_kind_of CATime, cond.then_else(time, Time.utc(2025, 1, 1))
  end

  # A masked label gives a masked cell, whatever the choices are.
  def test_choose_masks_the_cell_of_a_masked_label
    l = CA_INT32([0, 1, 0, 1])
    l[0] = UNDEF
    assert_equal [UNDEF, 20, 10, 20], l.choose([10, 20]).to_a
    assert_equal [UNDEF, 2, 1, 2], l.choose([CA_INT32([1] * 4), CA_INT32([2] * 4)]).to_a
    t = l.choose(%w[a b])
    assert_kind_of CAString, t
    assert_equal [UNDEF, "b", "a", "b"], t.to_a
  end

  # A label with no choice is refused, naming it; a masked one is not.
  def test_choose_refuses_a_label_out_of_range
    [CA_INT32([0, 1, 2]), CA_INT32([0, -1])].each do |l|
      assert_raise(IndexError) { l.choose([10, 20]) }
      assert_raise(IndexError) { l.choose(%w[a b]) }
    end
    e = assert_raise(IndexError) { CA_INT32([0, 5]).choose([10, 20]) }
    assert_match(/label 5/, e.message)
    m = CA_INT32([0, 9])
    m[1] = UNDEF
    assert_equal [7, UNDEF], m.choose([7, 8]).to_a
  end

end
