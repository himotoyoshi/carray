$:.unshift File.expand_path("../../ext", __dir__)
$:.unshift File.expand_path("../../lib", __dir__)
require "test/unit"
require "carray"
require "open3"
require "rbconfig"

# An operator hands an operand it can not cast to the operand's own coerce,
# and CArray#coerce converts an operand with to_ca.  What those Ruby methods
# return is checked before it is used.  A crash or an endless loop would stop
# the test run, so those cases run in a process of their own.
class TestOperatorProtocolGuards < Test::Unit::TestCase

  LIBS = %w[ext lib].map { |d| File.expand_path("../../#{d}", __dir__) }

  def run_case (body, limit: 30)
    cmd = [RbConfig.ruby, *LIBS.flat_map { |d| ["-I", d] }, "-e", "require 'carray'\n" + body]
    Open3.popen2e(*cmd) do |stdin, out, waiter|
      stdin.close
      reader = Thread.new { out.read }
      reader.report_on_exception = false
      unless waiter.join(limit)
        Process.kill("KILL", waiter.pid)
        reader.join
        flunk "did not end in #{limit} seconds"
      end
      assert_predicate waiter.value, :success?, reader.value
      return reader.value
    end
  end

  def test_coerce_that_does_not_return_a_pair_is_refused
    out = run_case(<<~'RUBY')
      class NoPair
        def castable_to_carray? = false
        def coerce (x) = nil
      end
      [:+, :eq, :<].each do |op|
        begin
          CA_FLOAT64([1, 2]).send(op, NoPair.new)
          puts "#{op} no error"
        rescue TypeError => e
          puts "#{op} #{e.message}"
        end
      end
    RUBY
    assert_equal ["+ +: coerce must return [x, y]",
                  "eq eq: coerce must return [x, y]",
                  "< <: coerce must return [x, y]"], out.lines.map(&:chomp)
  end

  def test_coerce_that_returns_a_pair_is_used
    out = run_case(<<~'RUBY')
      class Pair
        def castable_to_carray? = false
        def coerce (x) = [x, CA_FLOAT64([10, 20])]
      end
      p (CA_FLOAT64([1, 2]) + Pair.new).to_a
    RUBY
    assert_equal "[11.0, 22.0]\n", out
  end

  def test_to_ca_that_does_not_return_a_carray_is_refused
    out = run_case(<<~'RUBY')
      class SelfToCa
        def to_ca = self
      end
      begin
        CA_FLOAT64([1]).coerce(SelfToCa.new)
        puts "no error"
      rescue TypeError => e
        puts e.message
      end
    RUBY
    assert_equal "coerce: SelfToCa#to_ca returned SelfToCa, not a CArray\n", out
  end

  def test_pow_bang_with_an_integer_refuses_a_frozen_array
    [CA_FLOAT32([1, 2, 3]), CA_FLOAT64([1, 2, 3]), CA_CMPLX128([1, 2, 3])].each do |a|
      a.freeze
      assert_raise(FrozenError) { a.pow!(2) }
      assert_equal [1, 2, 3], a.to_a, a.data_type_name
    end
  end

  def test_pow_bang_with_an_integer_refuses_a_read_only_array
    a = CA_FLOAT64([1, 2, 3])
    omit "no set_read_only_flag" unless a.respond_to?(:set_read_only_flag)
    a.set_read_only_flag
    assert_raise(RuntimeError) { a.pow!(2) }
    assert_equal [1.0, 2.0, 3.0], a.to_a
  end
end
