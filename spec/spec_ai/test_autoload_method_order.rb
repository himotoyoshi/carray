require "test/unit"
require "rbconfig"
require "open3"

# A method that autoload_method loads on first use is replaced by its real
# definition the moment its file defines it, while the rest of the file may
# still be loading.  On Ruby 4.0 another Ractor can call it then, so the file
# defines everything else first: after the first stubbed method of a file
# come only stubbed methods.  A stubbed method calling another one that is
# still a stub is safe: that stub waits for the file.
#
# The order is read from the source, so the check runs in a child that
# records the stubs as carray registers them.

class TestAutoloadMethodOrder < Test::Unit::TestCase

  CHECK = <<~'RUBY'
    require "prism"
    require "carray/autoload_method_extension"
    stubs = []
    CArray.const_get(:AutoloadMethodExtension).prepend(Module.new {
      define_method(:autoload_method) { |method, library|
        stubs << [name, method.to_s, library.to_s]
        super(method, library)
      }
    })
    require "carray"

    # [class, name, :self / :inst, line] of each def and constant the file
    # defines.  The class is the innermost class or module the def is
    # written in, nil where the source does not say (klass.class_eval).  A
    # def inside singleton_class.class_eval is a class method.
    defined = lambda do |node, owner, on_self, acc|
      case node
      when Prism::DefNode
        acc << [owner, node.name.to_s, (node.receiver || on_self) ? :self : :inst, node.location.start_line]
        next acc
      when Prism::ConstantWriteNode, Prism::ConstantPathWriteNode
        acc << [owner, :const, :const, node.location.start_line]
      when Prism::ClassNode, Prism::ModuleNode
        node.compact_child_nodes.each { |c| defined.(c, node.constant_path.slice, false, acc) }
        next acc
      when Prism::CallNode
        if node.name == :class_eval
          on_self = node.receiver.is_a?(Prism::CallNode) && node.receiver.name == :singleton_class
          node.compact_child_nodes.each { |c| defined.(c, nil, on_self, acc) }
          next acc
        end
      end
      node.compact_child_nodes.each { |c| defined.(c, owner, on_self, acc) }
      acc
    end

    bad = []
    stubbed = lambda do |wanted, owner, n, k|
      wanted.any? { |c, wn, wk| wn == n && wk == k && (owner.nil? || c == owner) }
    end
    stubs.group_by(&:last).each do |library, list|
      path = $LOAD_PATH.map { |d| File.join(d, library + ".rb") }.find { |f| File.exist?(f) }
      next bad << "#{library}: no file" unless path
      wanted = list.map { |c, spec, _| [c, spec.sub(/\Aself\./, ""), spec.start_with?("self.") ? :self : :inst] }
      defs = defined.(Prism.parse_file(path).value, nil, false, [])
      first = defs.select { |c, n, k, _| stubbed.(wanted, c, n, k) }.map(&:last).min
      next unless first
      defs.each do |c, n, k, line|
        next if line < first || stubbed.(wanted, c, n, k)
        what = n == :const ? "a constant" : "#{c}#{k == :self ? "." : "#"}#{n}"
        bad << "#{library}:#{line} defines #{what} after a stubbed method (line #{first})"
      end
    end
    puts bad
    exit(bad.empty? ? 0 : 1)
  RUBY

  def test_a_file_defines_its_stubbed_methods_last
    root = File.expand_path("../..", __dir__)
    out, status = Open3.capture2e(RbConfig.ruby, "-I", File.join(root, "ext"),
                                  "-I", File.join(root, "lib"), "-e", CHECK)
    assert status.success?, out
  end

end
