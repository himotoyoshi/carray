require "test/unit"
require "carray"

# UNDEF is one object. The C side tells it by identity, so a second
# object of its class would print as UNDEF and act as a foreign value:
# refused by a store, kept as a value by an object array. Every way Ruby
# has of copying an object therefore gives UNDEF itself back.
class TestUndefIsOneObject < Test::Unit::TestCase

  def test_dup_and_clone_give_undef_itself
    assert_same UNDEF, UNDEF.dup
    assert_same UNDEF, UNDEF.clone
    assert_same UNDEF, UNDEF.clone(freeze: true)
  end

  def test_marshal_gives_undef_itself
    assert_same UNDEF, Marshal.load(Marshal.dump(UNDEF))
    inside = Marshal.load(Marshal.dump([1, UNDEF, { "k" => UNDEF }]))
    assert_same UNDEF, inside[1]
    assert_same UNDEF, inside[2]["k"]
  end

  def test_rows_carried_by_marshal_build_the_same_array
    a = CA_FLOAT64([1, 2, 3])
    a[1] = UNDEF
    rows = Marshal.load(Marshal.dump(a.to_a))
    b = CA_FLOAT64(rows)
    assert_equal [1.0, UNDEF, 3.0], b.to_a
    assert_equal 1, b.count_masked
    o = CA_OBJECT(rows)
    assert_equal 1, o.count_masked
  end

  def test_no_second_object_can_be_made
    klass = UNDEF.class
    assert_raise(NoMethodError) { klass.new }
    assert_raise(TypeError) { klass.allocate }
  end

  def test_yaml_refuses_to_write_undef
    require "yaml"
    assert_raise(TypeError) { YAML.dump(UNDEF) }
    assert_raise(TypeError) { YAML.dump([1, UNDEF]) }
  end

end
