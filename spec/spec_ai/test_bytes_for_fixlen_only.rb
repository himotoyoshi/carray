# bytes: chooses the width of a :fixlen cell; another type has its own and
# refuses a different one.
require "test/unit"
require "carray"

class TestBytesForFixlenOnly < Test::Unit::TestCase
  MSG = /bytes: is for :fixlen, not :int32/

  def test_another_width_is_refused
    assert_raise_message(MSG) { CArray.new(:int32, [3], bytes: 8) }
    assert_raise_message(MSG) { CArray.int32(3, bytes: 8) }
    assert_raise_message(MSG) { CA_INT16([1]).to_type(:int32, bytes: 99) }
    assert_raise_message(MSG) { CA_INT16([1]).as_type(:int32, bytes: 99) }
    assert_raise_message(MSG) { CA_INT64([1]).refer(:int32, [2], bytes: 8) }
  end

  def test_the_own_width_and_fixlen_are_taken
    assert_equal 4, CArray.new(:int32, [3], bytes: 4).bytes
    assert_equal 8, CArray.new(:fixlen, [3], bytes: 8).bytes
  end
end
