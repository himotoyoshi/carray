require "test/unit"
require "carray"

# dump_tree is defined on every lazy operation and expands every operand
# that is itself a lazy operation, whatever its type.  inspect names the
# operation and its operands on every lazy operation, without evaluating.
class TestLazyDumpTree < Test::Unit::TestCase
  LAZY_OPS = [CAMonOp, CABinOp, CATriOp, CAMonCmp, CABinCmp].freeze

  def setup
    @b = CArray.float64(3).seq.lazy
  end

  def test_every_lazy_operation_has_dump_tree
    (LAZY_OPS + [CALazyMarker]).each do |klass|
      assert klass.public_method_defined?(:dump_tree), klass.name
    end
  end

  def test_comparison
    assert_equal ">\n  CArray(float64, [3])\n  CScalar(float64, [1])\n",
                 (@b > 1).dump_tree
  end

  def test_unary_comparison
    assert_equal "is_nan\n  CArray(float64, [3])\n", @b.is_nan.dump_tree
  end

  def test_tolerance_comparison_is_named
    assert_match(/\Ais_close\n/, @b.is_close(@b + 1, 1e-3).dump_tree)
  end

  def test_three_operand_operations_are_named
    assert_match(/\Afma\n/, @b.fma(@b, 2.0).dump_tree)
    assert_match(/\Aclip\n/, @b.clip(0, 1).dump_tree)
    assert_match(/\Aselect\n/, (@b > 1).then_else(@b, @b * 2).dump_tree)
  end

  def test_children_of_every_type_are_expanded
    tree = ((@b + 1) * 2 > @b.sqrt).dump_tree
    assert_equal <<~TREE, tree
      >
        *
          +
            CArray(float64, [3])
            CScalar(float64, [1])
          CScalar(float64, [1])
        sqrt
          CArray(float64, [3])
    TREE
    assert_match(/\Anot\n  >\n/, (@b > 1).not.dump_tree)
    select = (@b > 1).then_else(@b, @b * 2).dump_tree
    assert_match(/^    >$/, select)
    assert_match(/^  \*$/, select)
  end

  def test_does_not_materialise
    omit "requires CARRAY_DEV_BUILD" unless CABinCmp.respond_to?(:__materialise_count__)
    LAZY_OPS.each(&:__reset_materialise_counter__)
    (@b > 1).then_else(@b.is_nan.not.then_else(@b, @b), @b * 2).dump_tree
    @b.is_close(@b + 1, 1e-3).not.dump_tree
    @b.fma(@b, 2.0).dump_tree
    assert_equal [0] * LAZY_OPS.size, LAZY_OPS.map(&:__materialise_count__)
  end

  def test_inspect_names_the_operation_and_operands
    assert_equal "#<CABinCmp >(CArray(float64, [3]), CScalar(float64, [1]))>",
                 (@b > 1).inspect
    assert_match(/\A#<CAMonCmp is_nan\(/, @b.is_nan.inspect)
    assert_match(/\A#<CATriOp fma\(/, @b.fma(@b, 2.0).inspect)
    assert_match(/\A#<CATriOp select\(#<CAMonOp cast_float64\(#<CABinCmp >/,
                 (@b > 1).then_else(@b, @b * 2).inspect)
    x = @b.is_close(@b + 1, 1e-3)
    assert_equal x.inspect, x.to_s
  end

  def test_inspect_shows_operands_by_class_data_type_and_shape
    assert_equal "#<CAMonOp sqrt(CArray(float64, [3]))>", @b.sqrt.inspect
    assert_equal "#<CALazyMarker over CArray(float64, [3])>", @b.inspect
  end

  # An object array holding an expression over itself in a cell is shown;
  # the expression does not show the array again.
  def test_inspect_of_an_object_array_holding_its_own_expression
    o = CA_OBJECT([1, 2, 3])
    o[0..0] = [o.lazy + 1]
    assert_match(/#<CABinOp \+\(CArray\(object, \[3\]\)/, o.inspect)
  end

  def test_inspect_does_not_materialise
    omit "requires CARRAY_DEV_BUILD" unless CABinCmp.respond_to?(:__materialise_count__)
    LAZY_OPS.each(&:__reset_materialise_counter__)
    (@b > 1).inspect
    @b.is_nan.inspect
    (@b > 1).then_else(@b, @b * 2).inspect
    @b.is_close(@b + 1, 1e-3).not.to_s
    assert_equal [0] * LAZY_OPS.size, LAZY_OPS.map(&:__materialise_count__)
  end
end
