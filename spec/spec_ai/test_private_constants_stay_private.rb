# frozen_string_literal: true
#
# A constant made private stays private however the library is loaded.
# An autoloaded file that defines its constant again drops the
# private_constant set beside the autoload, and a constant of a private
# module shows through the class that includes it, so each of these is
# looked at after every file of the library has been read.

require "test/unit"
require "rbconfig"

class TestPrivateConstantsStayPrivate < Test::Unit::TestCase
  ROOT = File.expand_path("../..", __dir__)

  SCRIPT = <<~'RUBY'
    require "carray"
    Dir.glob(File.join(ARGV[0], "lib/carray/**/*.rb")).sort.each { |f| require f }
    shown = %i[Serializer FuseSource AutoloadMethodExtension UNSIGNED]
              .select { |c| CArray.constants.include?(c) }
              .map { |c| "CArray::#{c}" }
    puts shown
  RUBY

  def test_no_private_constant_is_public_after_loading_every_file
    out = IO.popen([RbConfig.ruby, "-I#{ROOT}/ext", "-I#{ROOT}/lib",
                    "-e", SCRIPT, ROOT], err: [:child, :out], &:read)
    assert $?.success?, out
    assert_equal "", out
  end
end
