# A data_type given from Ruby is named; the number behind it is the C enum,
# which C code passes (rb_ca_wrap_readonly(v, INT2NUM(CA_FLOAT64))) and a
# Ruby method refuses.
require "test/unit"
require "carray"

class TestDataTypeNumberRefused < Test::Unit::TestCase
  A = CA_INT32([1, 2])
  CODE = CArray.data_type_code(:int64)

  {
    "to_type"       => -> { A.to_type(CODE) },
    "as_type"       => -> { A.as_type(CODE) },
    "new"           => -> { CArray.new(CODE, [2]) },
    "zeros"         => -> { CArray.zeros(2, data_type: CODE) },
    "wrap_readonly" => -> { CArray.wrap_readonly(1, CODE) },
    "wrap_writable" => -> { CArray.wrap_writable(CA_INT64([1]), CODE) },
    "template"      => -> { A.template(CODE) },
    "fake"          => -> { A.fake(CODE) },
    "refer"         => -> { CA_INT64([1, 2]).refer(CODE, [2]) },
  }.each do |name, call|
    define_method("test_#{name}_refuses_a_type_number") do
      assert_raise_message(/data_type #{CODE} is a type number; name the type \(:int64\)/) { call.() }
    end
  end

  def test_a_number_that_names_no_type
    assert_raise_message(/to_type: data_type 999 is a number; name the type/) { A.to_type(999) }
  end

  def test_names_are_taken
    assert_equal :int64, A.to_type(:int64).data_type
    assert_equal :int64, A.to_type("int64").data_type
    assert_equal :int64, CArray.new(:int64, [2]).data_type
  end

  def test_the_introspection_methods_still_map_the_number
    assert_equal "int64", CArray.data_type_name(CODE)
    assert_equal CODE, CArray.data_type_code(:int64)
  end
end
