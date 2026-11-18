# spec_ai/test_data_class_entries.rb
#
# An entry that takes a data_type and is given a data class (a struct class
# from CArray.struct) answers with a record array or refuses.  The class
# names a layout, and an answer of plain fixlen cells would drop it.
#
# - A view or a cast of fixlen cells of the class's size reads them as
#   records: to_type, as_type, fake, refer, wrap_readonly, wrap_writable.
#   An object array of the class's instances becomes records by to_type.
# - Another array is refused when the call is made, not when a cell is read.
# - An entry that makes a new array from nothing refuses and names
#   CARecord.new: CArray.new, template, CAObject.new, the data_type: of
#   map_slab.  convert names to_type.
# - CScalar.new takes the class: a struct element keeps its bytes in one.

require "test/unit"
require "carray"

class TestDataClassEntries < Test::Unit::TestCase

  S = CArray.struct { int32 :a; int32 :b }

  def fixlen = CA_INT32([1, 2, 3, 4]).refer(:fixlen, [2], bytes: 8)

  def assert_records (r)
    assert_equal CARecord, r.class
    assert_equal S, r.data_class
    assert_equal [1, 3], [r[0].a, r[1].a]
  end

  def test_fixlen_cells_of_the_size_are_read_as_records
    assert_records fixlen.to_type(S)
    assert_records fixlen.as_type(S)
    assert_records fixlen.fake(S)
    assert_records fixlen.refer(S, [2])
    assert_records CArray.wrap_readonly(fixlen, S)
    assert_records CArray.wrap_writable(fixlen, S)
  end

  def test_a_view_writes_through
    base = fixlen
    CArray.wrap_writable(base, S)[0] = S.new(7, 8)
    assert_equal 7, base.refer(S, [2])[0].a
  end

  def test_a_record_array_of_the_class_is_itself
    r = fixlen.refer(S, [2])
    assert_same r, r.as_type(S)
    assert_same r, CArray.wrap_readonly(r, S)
  end

  # A Face whose storage is not its values (a const string keeps the
  # positions of its strings) is not read as records, though the storage
  # cells are fixlen of the class's size; its #parent is the way down.
  def test_a_face_whose_storage_is_not_its_values_is_refused
    s16 = CArray.struct(pack: 1) { int64 :a; int64 :b }
    cs = CArray.const_string(["abcd", "efgh"])
    %i[as_type fake].each do |m|
      e = assert_raise(TypeError) { cs.public_send(m, s16) }
      assert_match(/#{m}: CAConstString has no view of its values/, e.message)
    end
    assert_raise(TypeError) { CArray.wrap_readonly(cs, s16) }
    assert_raise(TypeError) { CArray.wrap_writable(cs, s16) }
    assert_equal CARecord, cs.parent.as_type(s16).class
  end

  def test_a_face_whose_storage_is_its_values_is_read_as_records
    fs = CArray.fixlen_string(["abcdefgh", "ijklmnop"])
    assert_equal CARecord, fs.as_type(S).class
    r = fixlen.refer(S, [2])
    t = CArray.struct { int32 :x; int32 :y }
    assert_equal [1, 3], r.as_type(t).to_a.map(&:x)
  end

  def test_an_object_array_of_instances_becomes_records_by_to_type
    o = CA_OBJECT([S.new(1, 2), S.new(3, 4)])
    assert_records o.to_type(S)
    assert_raise(CArray::DataTypeError) { o.as_type(S) }
  end

  def test_other_arrays_are_refused_at_the_call
    u = CA_INT32([1, 2])
    %i[as_type fake].each do |m|
      e = assert_raise(CArray::DataTypeError) { u.public_send(m, S) }
      assert_match(/#{m}: .*int32 cells of 4 bytes/, e.message)
    end
    assert_raise(CArray::DataTypeError) { CArray.wrap_readonly(u, S) }
    assert_raise(TypeError) { CArray.wrap_readonly([1], S) }
  end

  def test_entries_that_make_a_new_array_refuse_and_name_carecord_new
    u = CA_INT32([1, 2])
    a = CArray.int32(2, 2)
    [
      ["template",     -> { u.template(S) }],
      ["CAObject.new", -> { CAObject.new(S, [2]) }],
      ["map_slab",     -> { a.map_slab(axis: 1, data_type: S) { |r| r } }],
      ["reduce_slab",  -> { a.reduce_slab(axis: 1, data_type: S) { |r| r } }],
      ["reduce_slab",  -> { a.reduce_slab(axis: 1, init: 0, data_type: S) { |acc, r| acc } }],
    ].each do |name, call|
      e = assert_raise(ArgumentError, name) { call.call }
      assert_match(/#{Regexp.escape(name)}: .*CARecord\.new/, e.message)
    end
    assert_raise(ArgumentError) { CArray.new(S, [2]) }
    e = assert_raise(ArgumentError) { u.convert(S) { 1 } }
    assert_match(/convert\(:object\) and then to_type/, e.message)
  end

  def test_a_scalar_takes_the_class_for_a_struct_element
    assert_equal 1, S.new(1, 2).a
    assert_equal S::DATA_SIZE, CScalar.new(S).bytes
  end
end
