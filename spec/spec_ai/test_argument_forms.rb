# frozen_string_literal: true
#
# A method that takes no keywords refuses one as an unknown keyword.  It
# does not read the keyword as a positional argument (an index, a
# dimension, a repeat count, an IO).  `[]=` with no arguments is refused
# for its number of arguments.  `convert` passes its keywords on to
# `template`, so `bytes:` works there.

require "test/unit"
require "carray"

class TestArgumentForms < Test::Unit::TestCase

  S = CArray.struct { int32 :a; float64 :b }

  def assert_unknown_keyword (label, &block)
    e = assert_raise(ArgumentError, label, &block)
    assert_match(/unknown keyword: :bogus/, e.message, label)
  end

  def test_a_keyword_is_refused_as_unknown
    a = CArray.int32(3, 4).seq!
    f = CArray.float64(3).seq!
    {
      "[]"           => -> { a[1, 2, bogus: 1] },
      "[]="          => -> { a.send(:[]=, 1, 2, 5, bogus: 1) },
      "grid"         => -> { a.grid(nil, nil, bogus: 1) },
      "reshape"      => -> { a.reshape(4, 3, bogus: 1) },
      "tile"         => -> { a.tile(2, 1, bogus: 1) },
      "dump_binary"  => -> { a.dump_binary(bogus: 1) },
      "mask_where"   => -> { f.mask_where(f > 0, bogus: 1) },
      "convert"      => -> { a.convert(:float64, bogus: 1) { |x| x } },
      "idx2addr0"    => -> { a[0..1, nil].idx2addr0(0, 0, bogus: 1) },
      "index2addr0"  => -> { a.window(0..1, 0..1).index2addr0(0, 0, bogus: 1) },
      "each_index"   => -> { CArray.each_index(2, bogus: 1) { } },
      "CARecord.new" => -> { CARecord.new(S, 2, bogus: 1) },
      "as_type(data class)" => -> { CArray.fixlen(2, bytes: S::DATA_SIZE).as_type(S, bogus: 1) },
    }.each do |label, call|
      assert_unknown_keyword(label, &call)
    end
  end

  def test_store_with_no_arguments_is_refused_for_its_number
    a = CArray.int32(3).seq!
    e = assert_raise(ArgumentError) { a.send(:[]=) }
    assert_match(/wrong number of arguments \(given 0, expected 1\+\)/, e.message)
    assert_equal [0, 1, 2], a.to_a
  end

  def test_dump_binary_takes_at_most_one_argument
    a = CArray.int32(3).seq!
    e = assert_raise(ArgumentError) { a.dump_binary("", "") }
    assert_match(/given 2, expected 0\.\.1/, e.message)
    assert_equal 12, a.dump_binary.bytesize
  end

  def test_convert_passes_bytes_on_to_template
    a = CArray.int32(3).seq!
    c = a.convert(:fixlen, bytes: 4) { |x| x.to_s }
    assert_equal 4, c.bytes
    assert_equal ["0", "1", "2"], c.to_a.map { |s| s.delete("\0") }
  end

  def test_as_type_to_a_data_class_takes_one_argument
    fx = CArray.fixlen(2, bytes: S::DATA_SIZE)
    assert_raise(ArgumentError) { fx.as_type(S, 1) }
    assert_equal CARecord, fx.as_type(S).class
  end

end
