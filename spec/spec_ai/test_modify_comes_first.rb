# frozen_string_literal: true
#
# A method that writes into its receiver refuses a frozen or read-only
# receiver before it reads its arguments, so the refusal is the same
# whatever the arguments are.

require "test/unit"
require "carray"

class TestModifyComesFirst < Test::Unit::TestCase

  CALLS = {
    "random!"  => ->(a) { a.random!(1, 2, 3) },
    "randomn!" => ->(a) { a.randomn!(bogus: 1) },
    "shuffle!" => ->(a) { a.shuffle!(bogus: 1) },
  }

  def test_a_frozen_receiver_is_refused_before_the_arguments
    CALLS.each do |name, call|
      assert_raise(FrozenError, name) { call.call(CArray.float64(3).seq!.freeze) }
    end
  end

  def test_a_read_only_receiver_is_refused_before_the_arguments
    CALLS.each do |name, call|
      a = CArray.float64(3).seq!
      a.set_read_only_flag
      e = assert_raise(RuntimeError, name) { call.call(a) }
      assert_match(/can not modify read-only array/, e.message, name)
    end
  end

end
