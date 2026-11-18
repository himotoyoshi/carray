require "test/unit"
require "rbconfig"
require "open3"
require "tmpdir"

# have_carray (carray/mkmf) configures an extension with the carray.h that
# sits next to the carray_ext that was loaded, even when another carray.h
# comes first on the load path, and says why carray could not be loaded.
# Each case runs an extconf.rb in a child, in a directory of its own.

class TestMkmfHaveCarray < Test::Unit::TestCase

  ROOT = File.expand_path("../..", __dir__)

  EXTCONF = <<~'RUBY'
    require "mkmf"
    require "carray/mkmf"
    abort "have_carray failed" unless have_carray
    create_makefile("probe")
  RUBY

  def run_extconf (dir, *inc)
    File.write(File.join(dir, "extconf.rb"), EXTCONF)
    args = inc.flat_map { |d| ["-I", d] }
    Open3.capture2e(RbConfig.ruby, *args, "extconf.rb", chdir: dir)
  end

  def test_the_header_next_to_the_loaded_extension
    Dir.mktmpdir do |dir|
      stale = File.join(dir, "stale")
      Dir.mkdir(stale)
      File.write(File.join(stale, "carray.h"), "#error \"another carray.h\"\n")
      out, status = run_extconf(dir, stale, File.join(ROOT, "ext"), File.join(ROOT, "lib"))
      assert status.success?, out
      assert_include File.read(File.join(dir, "Makefile")), "-I#{File.join(ROOT, "ext")}"
    end
  end

  def test_a_load_failure_keeps_its_reason
    Dir.mktmpdir do |dir|
      broken = File.join(dir, "broken")
      Dir.mkdir(broken)
      File.write(File.join(broken, "carray.rb"),
                 "raise LoadError, \"cannot load such file -- carray_ext\"\n")
      File.write(File.join(dir, "extconf.rb"), EXTCONF)
      out, status = Open3.capture2e(RbConfig.ruby, "-I", broken, "-r", File.join(ROOT, "lib/carray/mkmf"),
                                    "-e", "have_carray", chdir: dir)
      assert_false status.success?
      assert_match(/Ruby\/CArray could not be loaded: cannot load such file -- carray_ext/, out)
    end
  end

end
