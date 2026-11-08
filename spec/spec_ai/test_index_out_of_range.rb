require "test/unit"
require "carray"

# An index, address or coordinate counts from the end when negative, and
# one outside the length after that raises IndexError, at every door.  A
# door is listed here with how to reach index i on a length-4 axis.

class TestIndexOutOfRange < Test::Unit::TestCase

  N = 4

  def a  = CA_INT32([10, 11, 12, 13])
  def a2 = CArray.int32(2, N).seq!

  DOORS = {
    "a[i]"            => ->(t, i) { t.a[i] },
    "a[i] = v"        => ->(t, i) { x = t.a; x[i] = 0; x.to_a },
    "a2[0, i]"        => ->(t, i) { t.a2[0, i] },
    "a[CArray]"       => ->(t, i) { t.a[CA_INT64([i])].to_a },
    "a[CArray] = v"   => ->(t, i) { x = t.a; x[CA_INT64([i])] = 0; x.to_a },
    "a[i..i]"         => ->(t, i) { t.a[i..i].to_a },
    "a[i..i] = v"     => ->(t, i) { x = t.a; x[i..i] = 0; x.to_a },
    "a[(i..i) % 1]"   => ->(t, i) { t.a[(i..i) % 1].to_a },
    "a[(i..i) % 1] = v" => ->(t, i) { x = t.a; x[(i..i) % 1] = 0; x.to_a },
    "a2[nil, i..i]"   => ->(t, i) { t.a2[nil, i..i].to_a },
    "elem_fetch"      => ->(t, i) { t.a.elem_fetch(i) },
    "elem_store"      => ->(t, i) { x = t.a; x.elem_store(i, 0); x.to_a },
    "index2addr"      => ->(t, i) { t.a2.index2addr(0, i) },
    "addr2index"      => ->(t, i) { t.a.addr2index(i) },
    "take_along_axis" => ->(t, i) { t.a2.take_along_axis(CArray.int64(2, 1) { i }, axis: 1).to_a },
    "axis2addr"       => ->(t, i) { t.a2.axis2addr(CArray.int64(2, 1) { i }, axis: 1).to_a },
    "gather_nd"       => ->(t, i) { t.a2.gather_nd(CA_INT64([[0, i]])).to_a },
    "put_nd"          => ->(t, i) { x = t.a2; x.put_nd(CA_INT64([[0, i]]), CA_INT32([9])); x.to_a },
    "scatter_add!"    => ->(t, i) { x = t.a; x.scatter_add!(CA_INT64([i]), CA_INT32([1])); x.to_a },
    "CAFrame row"     => ->(t, i) { CAFrame.new({ "x" => t.a })[i] },
  }

  def test_a_negative_index_counts_from_the_end
    DOORS.each do |name, door|
      (1..N).each do |k|
        assert_equal door.(self, N - k), door.(self, -k), "#{name} #{-k}"
      end
    end
  end

  def test_an_index_outside_raises_index_error
    DOORS.each do |name, door|
      [N, N + 1, -N - 1, 100, -100, 2**40].each do |i|
        assert_raise(IndexError, "#{name} #{i}") { door.(self, i) }
      end
    end
  end
  # An empty array has no cell to name: every door raises, elem_fetch too.
  def test_an_empty_array_has_no_cell
    e = CArray.int32(0)
    [0, -1, 1].each do |i|
      assert_raise(IndexError, "a[#{i}]") { e[i] }
      assert_raise(IndexError, "elem_fetch #{i}") { e.elem_fetch(i) }
      assert_raise(IndexError, "elem_store #{i}") { e.elem_store(i, 0) }
      assert_equal false, e.valid_addr?(i), "valid_addr? #{i}"
    end
  end

  # valid_addr? and valid_index? say whether an index names a cell, so they
  # answer what the doors do.
  def test_valid_predicates_agree_with_the_doors
    ((-N - 2)..(N + 1)).each do |i|
      raises = begin; a[i]; false; rescue IndexError; true; end
      assert_equal !raises, a.valid_addr?(i), "valid_addr? #{i}"
      assert_equal !raises, a2.valid_index?(0, i), "valid_index? 0, #{i}"
    end
  end
end
