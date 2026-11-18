# frozen_string_literal: true
#
# What #time / #timedelta take as a count of ticks, and CArray.time's
# refusal of one: a uint64 count that int64 cannot hold raises.

require "test/unit"
require "carray"

class TestTimeInputStorage < Test::Unit::TestCase

  def strs(t) = t.to_a.map(&:to_s)

  # CArray.time takes an instant, not an Integer: a count of ticks is read by
  # CArray#time, which says that it reads one.  The refusal holds beside
  # other values and under on_error: :mask, since an Integer is not a value
  # that failed to parse.
  def test_integer_is_refused
    [-> { CArray.time(1700000000) }, -> { CArray.time(5, unit: :m) },
     -> { CArray.time(CA_INT64([1])) }, -> { CArray.time(CA_INT32([1]), unit: :D) },
     -> { CArray.time([1700000000, "2024-01-01T00:00:00.5"]) },
     -> { CArray.time(CA_OBJECT([5, "1970-01-01"]), unit: :m) },
     -> { CArray.time([5, "x"], unit: :m, on_error: :mask) }].each do |f|
      e = assert_raise(TypeError) { f.call }
      assert_match(/CArray#time/, e.message)
    end
    assert_equal %w[1970-01-01T00:05:00Z], strs(CA_INT64([5]).time(unit: :m))
  end

  def test_uint64_that_does_not_fit_raises
    big = CA_UINT64([2**63 + 5])
    assert_raise(RangeError) { big.time(unit: :s) }
    assert_raise(RangeError) { big.timedelta(unit: :s) }
    assert_equal ["1970-01-01T00:00:03Z"], strs(CA_UINT64([3]).time(unit: :s))
  end


end
