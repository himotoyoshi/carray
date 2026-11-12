# An iterator's reduce takes no argument (a block per piece) or one, the
# initial accumulator.  A second argument is refused.
require "test/unit"
require "carray"

class TestIteratorReduceArity < Test::Unit::TestCase
  A = CArray.int32(2, 3).seq
  V = CA_INT32([1, 2, 3])

  ITERATORS = {
    "slab"     => -> { A[nil, :>] },
    "blocks"   => -> { A.blocks(1, 3) },
    "windows"  => -> { V.windows(-1..1) },
    "category" => -> { V.group_by_category(CA_INT32([0, 1, 0]).categorize) },
    "key"      => -> { V.windows(on: CA_INT32([0, 1, 2]), before: 1) },
  }

  ITERATORS.each do |name, build|
    define_method("test_#{name}_reduce_refuses_a_second_argument") do
      assert_raise_message("reduce: wrong number of arguments (given 2, expected 0..1)") do
        build.().reduce(0, 9) { |s, x| s + x }
      end
    end

    define_method("test_#{name}_reduce_with_an_initial_value") do
      assert_nothing_raised { build.().reduce(0) { |s, x| s + x } }
    end
  end
end
