# frozen_string_literal: true
#
# swap_bytes converts between byte orders, and a byte order belongs to a
# number: the width of its type says which bytes make one value.  A fixlen
# cell without a data_class has no such unit (carray does not know whether
# its 4 bytes are one int32, two int16 or four characters), so it has no
# byte order and swap_bytes leaves it as it is, as it leaves a uint8.  A
# record swaps each member by its own type, so its fixlen members stay as
# they are too.  A Face can define swap_bytes for itself; endian goes
# through that definition.

require "test/unit"
require "tmpdir"
require_relative "../../lib/carray"

class TestSwapBytesFixlen < Test::Unit::TestCase

  def test_a_plain_fixlen_array_is_left_as_it_is
    a = CArray.fixlen(2, bytes: 4) { "abcd" }
    assert_equal %w[abcd abcd], a.swap_bytes.to_a
    assert_equal %w[abcd abcd], a.endian(:big).to_a
    assert_equal %w[abcd abcd], a.endian(:little).to_a
  end

  def test_string_faces_are_left_as_they_are
    fs = CArray.fixlen_string(%w[ab cd])
    assert_equal %w[ab cd], fs.swap_bytes.to_a
    assert_kind_of CAFixlenString, fs.swap_bytes

    cs = CArray.const_string(%w[ab cd])
    assert_equal %w[ab cd], cs.swap_bytes.to_a
    assert_kind_of CAConstString, cs.swap_bytes
    assert_equal %w[ab cd], cs.endian(:big).to_a
  end

  def test_a_record_swaps_its_numbers_and_leaves_its_fixlen_members
    s = CArray.struct(pack: 1) { int16 :x; fixlen :name, bytes: 2 }
    r = CARecord.new(s, 2)
    r["x"] = 1
    r["name"] = "ab"
    b = r.swap_bytes
    assert_equal [256, 256], b["x"].to_a
    assert_equal %w[ab ab], b["name"].to_a
    rt = r.swap_bytes.swap_bytes
    assert_equal [1, 1], rt["x"].to_a
  end

  def test_a_fixlen_array_saved_in_the_other_byte_order_keeps_its_bytes
    a = CArray.fixlen(2, bytes: 2) { "qz" }
    other = (CArray.endian == :little) ? :big : :little
    Dir.mktmpdir do |dir|
      path = File.join(dir, "a.ca")
      CArray.save(a, path, endian: other)
      bytes = File.binread(path)
      assert bytes.include?("qzqz"), "the cells are written as they are"
      assert_equal %w[qz qz], CArray.load(path).to_a
    end
  end

  class Swapped < CAObject
    def initialize(codes)
      super(CA_FIXLEN, codes.shape, bytes: 2, parent: codes, face: true)
    end

    def swap_bytes
      :defined_by_the_face
    end
  end

  def test_a_face_can_define_swap_bytes_and_endian_uses_it
    f = Swapped.new(CArray.fixlen(2, bytes: 2) { "ab" })
    assert_equal :defined_by_the_face, f.swap_bytes
    other = (CArray.endian == :little) ? :big : :little
    assert_equal :defined_by_the_face, f.endian(other)
  end
end
