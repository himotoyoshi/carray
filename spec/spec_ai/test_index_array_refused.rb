require "test/unit"
require "carray"

# A Ruby Array is not an index.  A run of cells is a Range, with % for a
# step ((start..) % step), and a list of positions is a CArray of integers.
# The refusal is the same at every door that reads an index, and a refused
# store writes nothing.
class TestIndexArrayRefused < Test::Unit::TestCase

  KEYS = [[0], [nil], [0..1], [nil, 2], [0..2, 2], [1, 2], [1, 2, 2], [], [1, 2, 3, 4]]

  def a1 = CArray.int32(6).seq
  def a2 = CArray.int32(3, 4).seq

  DOORS = {
    "a[k]"               => ->(t, k) { t.a1[k] },
    "a[k] = v"           => ->(t, k) { t.a1[k] = 0 },
    "a2[k] (address)"    => ->(t, k) { t.a2[k] },
    "a2[k] = v"          => ->(t, k) { t.a2[k] = 0 },
    "a2[k, nil]"         => ->(t, k) { t.a2[k, nil] },
    "a2[nil, k]"         => ->(t, k) { t.a2[nil, k] },
    "a2[nil, k] = v"     => ->(t, k) { t.a2[nil, k] = 0 },
    "a2[CArray, k]"      => ->(t, k) { t.a2[CA_INT64([2, 0]), k] },
    "a2[boolean, k]"     => ->(t, k) { t.a2[CA_BOOLEAN([1, 0, 1]), k] },
    "a2[k, :_]"          => ->(t, k) { t.a2[k, 0, :_] },
    "scan_index"         => ->(t, k) { CArray.scan_index([3, 4], [k, nil]) },
    "lazy[k]"            => ->(t, k) { (t.a1.lazy + 1)[k] },
    "Face[k]"            => ->(t, k) { CArray.time(%w[2024-01-01 2024-01-02 2024-01-03], unit: :D)[k] },
  }

  def test_an_array_key_raises_type_error_at_every_door
    DOORS.each do |name, door|
      KEYS.each do |k|
        e = assert_raise(TypeError, "#{name} #{k.inspect}") { door.(self, k) }
        assert_match(/a Ruby Array is not an index/, e.message, "#{name} #{k.inspect}")
      end
    end
  end

  def test_the_message_names_the_forms_to_use
    e = assert_raise(TypeError) { a1[[1, 2]] }
    assert_equal "[]: a Ruby Array is not an index; give a run of cells as a " \
                 "Range, e.g. start...start + count or (start..) % step, and a " \
                 "list of positions as a CArray, e.g. CA_INT64(ary)", e.message
  end

  def test_a_refused_store_writes_nothing
    x = a2
    assert_raise(TypeError) { x[nil, [0, 2]] = 99 }
    assert_raise(TypeError) { x[[0, 4]] = 99 }
    assert_equal CArray.int32(3, 4).seq.to_a, x.to_a
  end

  # The forms the message names read what the Array forms used to.
  def test_the_replacements
    assert_equal [1, 2],       a1[1...3].to_a
    assert_equal [1, 3],       a1[(1..3) % 2].to_a
    assert_equal [0, 2, 4],    a1[(0..) % 2].to_a
    assert_equal [5, 4, 3],    a1[(5..3) % -1].to_a
    assert_equal [[2, 0], [6, 4], [10, 8]], a2[nil, (2..0) % -2].to_a
    assert_equal [4, 0],       a1[CA_INT64([4, 0])].to_a
  end

  # A Ruby Array is still a value: it is read as the cells to store.
  def test_an_array_value_is_still_stored
    x = a1
    x[1...3] = [10, 20]
    assert_equal [0, 10, 20, 3, 4, 5], x.to_a
  end
end
