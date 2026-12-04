# A chain of views is walked by C recursion, one level per view, and so is
# a lazy expression and a nested Ruby Array given for cells. Past the room
# on the machine stack the walk raises SystemStackError, on a Fiber's stack
# and a Thread's as on the main thread's, and the process lives on. Below
# that, a Fiber gives the main thread's answer.
#
# Each case runs in a child process: a walk that overflows the stack kills
# the process, which is what the test looks for. A dead process can also
# hang while it writes its report, so the child is killed after a deadline.

require "test/unit"
require "rbconfig"
require "carray"

class TestDeepChainInFiber < Test::Unit::TestCase
  ROOT     = File.expand_path("../..", __dir__)
  DEADLINE = 60

  PRELUDE = <<~'RUBY'
    require "carray"
    def chain (kind, depth)
      x = CArray.float64(4, 6) { |i, j| i * 6 + j + 0.5 }
      depth.times do
        x = case kind
            when :roll then x.roll(1, 0)
            when :grid then x[CA_INT64([3, 2, 1, 0]), nil]
            when :lazy then x.lazy + 1.0
            end
      end
      x
    end
    def in_fiber
      Fiber.new do
        begin
          yield
        rescue SystemStackError
          :SystemStackError
        end
      end.resume
    end
  RUBY

  # The child's last line of output, or a description of how it died.
  def run_case (body)
    r, w = IO.pipe
    pid = Process.spawn(RbConfig.ruby, "-I", File.join(ROOT, "ext"),
                        "-I", File.join(ROOT, "lib"), "-e", PRELUDE + body,
                        out: w, err: w)
    w.close
    deadline = Time.now + DEADLINE
    status = nil
    until (status = Process.wait2(pid, Process::WNOHANG)&.last)
      if Time.now > deadline
        Process.kill(:KILL, pid)
        Process.wait(pid)
        return "killed after #{DEADLINE}s"
      end
      sleep 0.05
    end
    out = r.read
    r.close
    return "died: #{out.lines.grep(/BUG|Error/).first}" unless status.success?
    out.lines.last.to_s.chomp
  end

  def test_a_deep_chain_in_a_fiber_raises_system_stack_error
    %w[roll grid].each do |kind|
      assert_equal ":SystemStackError",
                   run_case("p in_fiber { chain(:#{kind}, 20000).sum }"), kind
    end
    assert_equal ":SystemStackError",
                 run_case("p in_fiber { chain(:lazy, 20000).copy.sum }")
  end

  def test_a_deep_write_in_a_fiber_raises_system_stack_error
    assert_equal ":SystemStackError",
                 run_case("x = chain(:roll, 20000); p in_fiber { x[0, 0] = 1.0 }")
  end

  def test_a_self_containing_array_in_a_fiber_raises_system_stack_error
    assert_equal ":SystemStackError",
                 run_case("a = [1.0]; a << a; p in_fiber { CA_FLOAT64(a) }")
  end

  def test_a_thread_raises_as_the_fiber_does
    assert_equal ":SystemStackError", run_case(<<~'RUBY')
      p Thread.new {
        begin
          chain(:roll, 20000).sum
        rescue SystemStackError
          :SystemStackError
        end
      }.value
    RUBY
  end

  def test_a_chain_within_the_room_gives_the_main_threads_answer
    %w[roll grid lazy].each do |kind|
      assert_equal "true",
                   run_case("x = chain(:#{kind}, 200); p in_fiber { x.sum } == x.sum"), kind
    end
  end
end
