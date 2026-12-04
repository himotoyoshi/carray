require "test/unit"
require "rbconfig"
require "tempfile"
require "carray"

# State that every Ractor reaches: what C keeps for the life of the process
# is either per Ractor, behind a lock, or immutable.  Each script runs eight
# Ractors whose right answers differ, and exits non-zero on a wrong one.

class TestRactorSharedState < Test::Unit::TestCase

  # The script is a file, so that fuse can read a block's source.  The child
  # is given carray's own directories only: this process's whole load path
  # holds Ruby's library directory, whose bundled prism would be found before
  # the prism gem fuse needs when this process has not loaded prism yet.
  def run_child (src, env = {}, limit = 90)
    root = File.expand_path("../..", __dir__)
    inc = ["-I", File.join(root, "ext"), "-I", File.join(root, "lib")]
    script = Tempfile.new(["ractor_child", ".rb"])
    script.write(src)
    script.close
    pid = Process.spawn(env, RbConfig.ruby, *inc, script.path,
                        out: File::NULL, err: File::NULL)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + limit
    loop do
      done, status = Process.waitpid2(pid, Process::WNOHANG)
      return status if done
      if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        Process.kill(:KILL, pid)
        Process.wait(pid)
        return :timeout
      end
      sleep 0.05
    end
  end

  def assert_ractors_agree (body, env = {})
    omit "Ractor not available" unless defined?(Ractor)
    src = <<~RUBY
      require "carray"
      Warning[:experimental] = false
      require "carray/struct"    # loaded on first use, which only the main Ractor can do
      require "carray/serialize"
      # autoloaded on first use: a Ractor that triggers one can deadlock (Ruby 3.4)
      [CAFrame, CArray::Fusion, CArray.const_get(:FuseSource), CAStruct::Builder]
      CArray.expression_evaluator = ->(plan, out) { false } if ENV["CARRAY_TEST_EVALUATOR"]
      rs = 8.times.map { |id| Ractor.new(id) { |id| #{body} } }
      vals = rs.map { |r| r.respond_to?(:value) ? r.value : r.take }
      exit(vals.all?(0) ? 0 : 3)
    RUBY
    st = run_child(src, env)
    assert_not_equal :timeout, st, "child did not finish"
    assert_equal 0, st.exitstatus, "child ended with #{st.inspect}"
  end

  # A view and a mask load back from Marshal in any Ractor.
  def test_marshal_load_of_a_view_and_a_mask
    assert_ractors_agree <<~'BODY'
      a = CArray.float64(4 + id).seq!(id)
      a[1] = UNDEF
      v = Marshal.load(Marshal.dump(a[0..2]))
      m = Marshal.load(Marshal.dump(a.mask[0..2]))
      (v.to_a == [id.to_f, UNDEF, id + 2.0] && m.to_a == [false, true, false]) ? 0 : 1
    BODY
  end

  # The sort's comparator gets its strings through its own argument.
  def test_const_string_sort_index
    assert_ractors_agree <<~'BODY'
      words = (0...(50 + id * 37)).map { |i| "w#{(i * 7919 + id) % 1000}x#{id}" }
      cs = CArray.const_string(words)
      want = words.each_with_index.sort_by { |w, i| [w, i] }.map(&:last)
      (0...1000).count { cs.sort_index.to_a != want }
    BODY
  end

  # The "Ns" formats are kept in one table, filled by whichever Ractor asks.
  def test_fixlen_memory_view_formats
    assert_ractors_agree <<~'BODY'
      arrays = (1..512).map { |b| CArray.fixlen(4, bytes: b + id * 512) }
      (0...3000).count do |k|
        a = arrays[k % 512]
        CArray.wrap_memory_view(a).bytes != a.bytes
      end
    BODY
  end

  # The method an error names belongs to the Ruby thread that raised it,
  # also when Ractors share native threads.
  def test_an_error_names_its_own_method
    assert_ractors_agree(<<~'BODY', { "RUBY_MN_THREADS" => "1" })
      a = CArray.float64(3).seq
      (0...300).count do
        msg = CArray.send(:__name_errors_after_method__, :"meth#{id}") do
          sleep 0.0002
          begin; a.sum(axis: 7); ""; rescue => e; e.message; end
        end
        ! msg.start_with?("meth#{id}:")
      end
    BODY
  end

  # CATime's methods do not require a library while they run: Ractors
  # requiring at the same time deadlock.
  def test_time_methods_in_parallel_ractors
    assert_ractors_agree <<~'BODY'
      t = CArray.int64(100) { |i| i }.time(unit: :D)
      (0...300).count { t[0].to_s != "1970-01-01" }
    BODY
  end

  def test_undef_is_shareable
    assert_true UNDEF.frozen?
    assert_true Ractor.shareable?(UNDEF) if defined?(Ractor)
    assert_ractors_agree <<~'BODY'
      c = CArray.int32(3).seq!
      c[1] = UNDEF
      c[1].equal?(UNDEF) ? 0 : 1
    BODY
  end

  # Two fuse blocks on a line are told apart by dumping their instruction
  # sequences, which every Ractor shares.  Dumping one for the first time from
  # two Ractors at once crashes Ruby before 4.1; the race is narrow, so this
  # catches it in about one run in a hundred rather than every time.
  def test_ractors_read_the_same_fuse_blocks
    sites = (1..40).map { |k|
      "bad += 1 unless CArray.fuse { a * b + #{k} }.copy[3] + " \
      "CArray.fuse { a + #{k} }.copy[3] == #{9 + 2 * k}.0"
    }.join("\n")
    assert_ractors_agree <<~BODY
      a = CArray.float64(30).seq!
      b = CArray.float64(30) { 2.0 }
      bad = 0
      #{sites}
      bad
    BODY
  end

  # What the main Ractor computes, a Ractor computes: operators, the lazy
  # builders, comparisons, reductions, a frame, a struct and fuse.
  def test_the_surface_answers_in_a_ractor
    assert_ractors_agree <<~'BODY'
      a = CArray.float64(30).seq!
      b = CArray.float64(30) { 2.0 }
      want = (0...30).map { |i| i * 2.0 + 1 }
      bad = 0
      bad += 1 unless (a * b + 1).to_a == want
      bad += 1 unless (a.lazy * b + 1).copy.to_a == want
      bad += 1 unless CArray.fuse { a * b + 1 }.copy.to_a == want
      bad += 1 unless a.add(1).pow(2)[2] == 9.0 && (a > 28.0).count(true) == 1
      bad += 1 unless (-a).sum == -435.0 && a.mean == 14.5
      df = CAFrame.new({ "x" => CA_INT32([1, 2, 3]), "y" => CA_FLOAT64([4, 5, 6]) })
      bad += 1 unless df["y"].sum == 15.0
      st = CArray.struct { int32 :i ; float64 :f }
      rec = CARecord.new(st, 2)
      rec["i"][] = 7
      bad += 1 unless rec["i"].to_a == [7, 7] && st.new(i: 1, f: 2.5).f == 2.5
      bad
    BODY
  end

  # A frozen array is shared, not copied: each Ractor makes its own views
  # of the same object.
  def test_a_frozen_array_is_shared
    omit "Ractor not available" unless defined?(Ractor)
    src = <<~'RUBY'
      require "carray"
      Warning[:experimental] = false
      a = CArray.float64(200, 100) { |i, j| i * 100.0 + j }
      a[3, 4] = UNDEF
      Ractor.make_shareable(a.freeze)
      want = [a.sum, a[10..150, 5..90].sum, a.transpose[3..50, nil].mean, a.object_id]
      rs = 8.times.map do
        Ractor.new(a, Ractor.make_shareable(want)) do |x, w|
          (0...50).count { [x.sum, x[10..150, 5..90].sum, x.transpose[3..50, nil].mean, x.object_id] != w }
        end
      end
      vals = rs.map { |r| r.respond_to?(:value) ? r.value : r.take }
      exit(vals.all?(0) ? 0 : 3)
    RUBY
    st = run_child(src)
    assert_equal 0, st.exitstatus, "child ended with #{st.inspect}"
    assert_false Ractor.shareable?(CArray.float64(3).seq![0..1])
  end

  # An evaluator registered in the main Ractor is asked there only.
  def test_a_ractor_walks_without_the_evaluator
    assert_ractors_agree(<<~'BODY', { "CARRAY_TEST_EVALUATOR" => "1" })
      a = CArray.float64(20_000).seq!
      c = CArray.float64(20_000)
      c[] = a.lazy + 1
      (c[5] == 6.0 && CArray.expression_evaluator.nil?) ? 0 : 1
    BODY
  end

  # Ruby 3.x: a method its library has not been loaded for says where to
  # load it.
  def test_an_autoload_stub_names_its_library
    omit "Ractor not available" unless defined?(Ractor)
    omit "Ruby 4.0 and later load from any Ractor" unless CArray.const_get(:AutoloadMethodExtension)::LOAD_IN_MAIN_RACTOR_ONLY
    src = <<~'RUBY'
      require "carray"
      Warning[:experimental] = false
      r = Ractor.new { begin; CArray.float64(3).seq!.histogram1d(3); rescue => e; e.message; end }
      msg = r.respond_to?(:value) ? r.value : r.take
      exit(msg.include?("carray/histogram") && msg.include?("main Ractor") ? 0 : 3)
    RUBY
    st = run_child(src)
    assert_equal 0, st.exitstatus, "child ended with #{st.inspect}"
  end

  # Ruby 4.0 and later: Ractors that call the same not-yet-loaded methods at
  # once load them and get the main Ractor's answers.
  def test_ractors_load_autoloaded_methods_at_once
    omit "Ractor not available" unless defined?(Ractor)
    omit "Ruby 3.x loads only in the main Ractor" if CArray.const_get(:AutoloadMethodExtension)::LOAD_IN_MAIN_RACTOR_ONLY
    src = <<~'RUBY'
      require "carray"
      Warning[:experimental] = false
      rs = 16.times.map do
        Ractor.new do
          a = CArray.float64(8).seq!
          [a.segments(offsets: [0, 4, 8]).sum.to_a, a.blocks(2).sum.to_a,
           CArray.stack([a, a]).sum, CArray.struct { int32 :x }.size]
        end
      end
      vals = rs.map { |r| r.respond_to?(:value) ? r.value : r.take }.uniq
      exit(vals == [[[6.0, 22.0], [1.0, 5.0, 9.0, 13.0], 56.0, 4]] ? 0 : 3)
    RUBY
    st = run_child(src)
    assert_not_equal :timeout, st, "child did not finish"
    assert_equal 0, st.exitstatus, "child ended with #{st.inspect}"
  end

  # Methods that yield to a block while an array is attached (map!,
  # convert, the slab iterators) run in Ractors at once.  Ruby 3.4 corrupts
  # its finalizer table when Ractors define and undefine finalizers
  # together.
  def test_block_methods_in_parallel_ractors
    assert_ractors_agree <<~'BODY'
      bad = 0
      1000.times do
        a = CArray.int32(4).seq
        a.map! { |x| x + 1 }
        bad += 1 unless a.to_a == [1, 2, 3, 4]
        bad += 1 unless a.convert(:int32) { |x| x * 2 }.to_a == [2, 4, 6, 8]
        bad += 1 unless CArray.int32(2, 2).seq.map_slab(axis: 1) { |s| s * 2 }.to_a == [[0, 2], [4, 6]]
      end
      bad
    BODY
  end

  # A CAObject (a categorical array among them) is refused when it would be
  # copied into another Ractor, as a view is.
  def test_a_caobject_is_not_copied_into_a_ractor
    omit "Ractor not available" unless defined?(Ractor)
    src = <<~'RUBY'
      require "carray"
      Warning[:experimental] = false
      cat = CArray.int32(4).seq.categorize
      msgs = [-> { Ractor.new(cat) { |c| c } }, -> { Ractor.new(cat.freeze) { |c| c } }].map do |f|
        begin
          f.call
          nil
        rescue Ractor::Error => e
          e.message
        end
      end
      exit(msgs.all? { |m| m&.include?("can not copy") } ? 0 : 3)
    RUBY
    st = run_child(src)
    assert_not_equal :timeout, st, "child did not finish"
    assert_equal 0, st.exitstatus, "child ended with #{st.inspect}"
  end

  # A struct's fields are read in any Ractor, for a struct defined in the
  # main Ractor and never used there, and for one defined in the Ractor.
  def test_struct_fields_in_a_ractor
    omit "Ractor not available" unless defined?(Ractor)
    src = <<~'RUBY'
      require "carray"
      Warning[:experimental] = false
      require "carray/struct"
      require "carray/serialize"
      S = CArray.struct { int32 :a; float64 :b }
      r = Ractor.new do
        t = CArray.struct { int16 :x }
        [S.fields.map(&:name), CArray.dump(CARecord.new(S, 2)).bytesize > 0,
         t.fields.map(&:name), CArray.dump(CARecord.new(t, 1)).bytesize > 0]
      end
      v = r.respond_to?(:value) ? r.value : r.take
      exit(v == [["a", "b"], true, ["x"], true] ? 0 : 3)
    RUBY
    st = run_child(src)
    assert_not_equal :timeout, st, "child did not finish"
    assert_equal 0, st.exitstatus, "child ended with #{st.inspect}"
  end

  # A store that CATime refuses says why in a Ractor too.
  def test_a_refused_time_store_in_a_ractor
    assert_ractors_agree <<~'BODY'
      t = CArray.time(["2024-01-01"])
      begin
        t[0] = 5
        1
      rescue TypeError, ArgumentError
        0
      rescue Exception
        2
      end
    BODY
  end
end
