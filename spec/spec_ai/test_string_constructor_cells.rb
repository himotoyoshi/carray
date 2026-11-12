# The String arrays' constructors take Strings; nil and UNDEF are masked
# cells, and another value is refused as CArray.string refuses it.
require "test/unit"
require "carray"

class TestStringConstructorCells < Test::Unit::TestCase
  BUILD = {
    "fixlen_string" => ["CAFixlenString", ->(v) { CArray.fixlen_string(v) }],
    "const_string"  => ["CAConstString",  ->(v) { CArray.const_string(v) }],
  }

  BUILD.each do |name, (holder, build)|
    define_method("test_#{name}_refuses_a_value_that_is_not_a_string") do
      [1, :a, 1.5].each do |v|
        assert_raise_message("cell 1 is of class #{v.class}, not a String (a #{holder} holds Strings; UNDEF masks a cell)") do
          build.(["x", v])
        end
      end
    end

    define_method("test_#{name}_masks_nil_and_undef") do
      assert_equal [UNDEF, "a", UNDEF], build.([UNDEF, "a", nil]).to_a
    end
  end

  def test_string_refuses_the_same
    assert_raise(TypeError) { CArray.string(["x", 1]) }
  end
end
