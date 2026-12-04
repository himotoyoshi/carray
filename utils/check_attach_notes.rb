# Lint: every ca_attach / ca_allocate called by hand says why its detach
# cannot be skipped.
#
# A raise between ca_attach (or ca_allocate) and ca_detach skips the detach
# and leaves the array attached, with any buffer it materialised.  Code that
# runs Ruby while the array is attached -- a block, a conversion of the
# caller's value, an object cell's method -- goes through a helper that
# detaches on a raise: ca_attach_window, ca_iter_ensure, or an rb_ensure of
# its own.  This check finds the direct calls
#
#   ca_attach(  ca_allocate(  ca_attach_n(  ca_allocate_n(
#
# and requires each one outside the attach machinery itself to carry a
# note, in a comment on the same line or the line above, of the form
#
#   /* attach: <why the detach is not skipped> */
#
# e.g. "attach: nothing raises before the detach" or "attach: detached by
# the rb_ensure in foo_run".  Running out of memory or of machine stack is
# not counted: "nothing raises" means nothing but a failed allocation, or
# the SystemStackError of ca_check_stack_room.  The machinery is exempt:
# carray_core.c, which implements attach and detach; the kernel iterator and
# sweep engines, which detach what they attached on the way out; and the
# operation-table slots of the views (*_func_attach, *_func_sync, ...), whose
# attach is released by the matching detach slot.  A slot that raises before
# publishing ca->ptr has no detach slot called for it;
# utils/check_attach_then_alloc.rb checks that an attach / allocate slot does
# not allocate after attaching its parent.
#
# The generated carray_kernels_*.c are not read; their templates in
# ext/mkkernel.rb are, with the same note (a C comment in the template or a
# Ruby comment next to it).
#
# Run via `rake attach_note_check`, or `ruby utils/check_attach_notes.rb`.
# Given paths (files, or directories searched for *.c), it checks those
# instead -- a C extension built on carray can run it on its own sources:
#
#   ruby path/to/carray/utils/check_attach_notes.rb ext/

ROOT = File.expand_path("..", __dir__)

CALL = /\bca_(?:attach|allocate)(?:_n)?\s*\(/
NOTE = /\battach:\s*\S/

EXEMPT_FILES = %w[
  ext/carray_core.c
  ext/ca_kernel_iterator.c
  ext/ca_sweep_engine.c
]

SLOT = /_func_(?:attach|allocate|sync|detach|fill_data|fill_addrs|fill_stride|
                 create_mask|xfer_\w+|copy_data|sync_data)\z/x

# The code of a line with comments and string / character literals taken
# out, and whether a block comment is still open at its end.
def strip_line (line, in_comment)
  out = +""
  i = 0
  while i < line.length
    if in_comment
      close = line.index("*/", i)
      return [out, true] unless close
      in_comment = false
      i = close + 2
    elsif line[i, 2] == "/*"
      in_comment = true
      i += 2
    elsif line[i, 2] == "//"
      break
    elsif line[i] == '"' || line[i] == "'"
      q = line[i]
      i += 1
      i += (line[i] == "\\" ? 2 : 1) while i < line.length && line[i] != q
      i += 1
      out << " "
    else
      out << line[i]
      i += 1
    end
  end
  [out, in_comment]
end

def c_sites (path)
  sites = []
  function = nil
  macro    = nil
  depth    = 0
  in_comment = false
  lines = File.readlines(path, encoding: "UTF-8")
  lines.each_with_index do |line, i|
    code, in_comment = strip_line(line, in_comment)
    macro = Regexp.last_match(1) if code =~ /^#\s*define\s+(\w+)/
    in_macro = macro
    macro = nil unless line.rstrip.end_with?("\\")
    function = Regexp.last_match(1) if depth == 0 && code =~ /^([A-Za-z_]\w*)\s*\(/
    if code =~ CALL
      owner = in_macro ? "macro #{in_macro}" : function
      noted = line =~ NOTE || (i > 0 && lines[i - 1] =~ NOTE)
      sites << [i + 1, owner, line.strip] unless noted || owner.to_s =~ SLOT
    end
    depth += code.count("{") - code.count("}") unless in_macro
  end
  sites
end

def template_sites (path)
  lines = File.readlines(path, encoding: "UTF-8")
  lines.each_with_index.filter_map do |line, i|
    next unless line =~ CALL
    next if line =~ /^\s*#/
    noted = line =~ NOTE || (i > 0 && lines[i - 1] =~ NOTE)
    [i + 1, "template", line.strip] unless noted
  end
end

offenders = []
if ARGV.empty?
  Dir.chdir(ROOT) do
    Dir["ext/*.c"].sort.each do |path|
      next if path =~ %r{/carray_kernels_}
      next if EXEMPT_FILES.include?(path)
      c_sites(path).each { |site| offenders << [path, *site] }
    end
    template_sites("ext/mkkernel.rb").each { |site| offenders << ["ext/mkkernel.rb", *site] }
  end
else
  ARGV.flat_map { |arg| File.directory?(arg) ? Dir[File.join(arg, "**", "*.c")].sort : [arg] }
      .each { |path| c_sites(path).each { |site| offenders << [path, *site] } }
end

if offenders.empty?
  puts "attach_note_check: every ca_attach / ca_allocate called by hand carries a note"
  exit 0
end

offenders.each do |path, line, owner, text|
  puts "#{path}:#{line}: [#{owner}] #{text}"
end
puts
puts "attach_note_check: #{offenders.size} call(s) without a note."
puts "Run what can raise under rb_ensure, detaching there (inside carray,"
puts "ca_attach_window; a kernel iterator walk, ca_iter_ensure), or, when"
puts "nothing before the detach can raise, say so next to the call:"
puts "  /* attach: nothing raises before the detach */"
exit 1
