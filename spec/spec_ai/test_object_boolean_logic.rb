require "test/unit"
require "carray"

# A logical operator between a boolean array and an object array reads the
# object cells by the rule a scalar operand follows: true / false, and 1 / 0
# as true / false, in either order.  Any other cell is refused.

class TestObjectBooleanLogic < Test::Unit::TestCase

  def test_logical_operators_match_ruby
    ov = [true, true, false, false]
    bv = [true, false, true, false]
    o = CA_OBJECT(ov)
    b = CA_BOOLEAN(bv)
    { :& => :&, :| => :|, :^ => :^ }.each do |op, rop|
      exp = ov.zip(bv).map { |x, y| x.send(rop, y) }
      assert_equal exp, o.send(op, b).to_a, "object #{op} boolean"
      assert_equal bv.zip(ov).map { |x, y| x.send(rop, y) }, b.send(op, o).to_a, "boolean #{op} object"
    end
    assert_equal ov.zip(bv).map { |x, y| x && y }, o.and(b).to_a
    assert_equal ov.zip(bv).map { |x, y| x || y }, o.or(b).to_a
  end

  def test_masked_boolean_cell_stays_masked
    m = CA_BOOLEAN([true, false])
    m[0] = UNDEF
    assert_equal [UNDEF, false], (CA_OBJECT([true, true]) & m).to_a
  end

  def test_object_cells_read_as_a_scalar_is
    b = CA_BOOLEAN([true, false, true])
    assert_equal (b | 0).to_a, (b | CA_OBJECT([0, 0, 0])).to_a
    assert_equal [true, true, true], (b | CA_OBJECT([0, 1, 0])).to_a
    assert_equal [false, false, true], (b & CA_OBJECT([0, 1, 1])).to_a
    assert_equal [true, false, true], (CA_OBJECT([0, 0, 0]) | b).to_a
    assert_equal "boolean", (b ^ CA_OBJECT([1, 0, true])).data_type_name
    assert_equal [true, false, true], (b.lazy | CA_OBJECT([0, 0, 0])).copy.to_a
  end

  def test_object_cells_without_a_truth_value_are_refused
    b = CA_BOOLEAN([true, false, true])
    [nil, "x", 2, 0.0].each do |v|
      o = CA_OBJECT([true, v, false])
      [-> { b | o }, -> { o & b }, -> { (b.lazy ^ o).copy }].each do |call|
        e = assert_raise(CArray::DataTypeError) { call.() }
        assert_match(/takes true \/ false \/ 1 \/ 0 as the other operand, got #{Regexp.escape(v.inspect)} in an object array/, e.message)
      end
    end
  end

  def test_masked_object_cell_stays_masked
    o = CA_OBJECT([nil, 0, 1])
    o[0] = UNDEF
    assert_equal [UNDEF, false, true], (CA_BOOLEAN([false, false, false]) | o).to_a
  end

  def test_arithmetic_still_reads_a_boolean_as_zero_or_one
    assert_equal [2, 1], (CA_OBJECT([1, 1]) + CA_BOOLEAN([true, false])).to_a
  end

end
