# Lint: every C function that can recurse along a chain of views checks
# the machine stack first.
#
# A view reaches its parent through C calls, so walking a chain of views is
# C recursion, one level per view, and a chain can be as deep as the user
# builds it.  Ruby turns a machine stack overflow into SystemStackError only
# on the main thread's stack; on a Fiber's stack the process dies.  So each
# function that recurses calls ca_check_stack_room() (carray_internal.h),
# which raises SystemStackError while there is still room to raise.
#
# This check finds the functions that can recurse in either of two ways:
#
#   - it calls itself (ca_is_readonly asks its parent, ...), or
#   - it calls an operation slot of a view directly, ca_func[...].slot(...),
#     instead of through the dispatcher (ca_attach, ca_xfer_stride, ...),
#     which checks the stack itself.
#
# and requires each one to call ca_check_stack_room(), or to carry a note,
# in a comment inside the function or on the two lines above its name
# (the line above the return type, or the return type's line), of the form
#
#   /* recursion: <why its depth does not follow a chain of views> */
#
# e.g. "recursion: one level per axis, at most CA_RANK_MAX".  The generated
# carray_kernels_*.c are not read.
#
# Run via `rake recursion_stack_check`, or `ruby utils/check_recursion_stack.rb`.
# Given paths (files, or directories searched for *.c and *.h), it checks
# those instead.

ROOT = File.expand_path("..", __dir__)

CHECK     = /\bca_check_stack_room\s*\(/
NOTE      = /recursion:\s*\S/
SLOT_CALL = /\bca_func\s*\[[^\]]*\]\s*\.\s*\w+\s*\(/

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

# [name, first line, code of the body, raw text of the body + the line above]
# for each function defined at the top level of the file.  A function is a
# name at column 0 followed by "(", whose body opens at depth 0.
def functions (path)
  lines = File.readlines(path, encoding: "UTF-8").map(&:scrub)
  out = []
  depth = 0
  in_comment = false
  macro = false
  candidate = nil
  current = nil
  lines.each_with_index do |line, i|
    code, in_comment = strip_line(line, in_comment)
    if macro || code =~ /^\s*#/
      macro = line.rstrip.end_with?("\\")
      next
    end
    if depth == 0 && code =~ /^([A-Za-z_]\w*)\s*\(/
      candidate = [Regexp.last_match(1), i]
    end
    opens  = code.count("{")
    closes = code.count("}")
    if depth == 0 && opens > 0 && candidate
      above = lines[[candidate[1] - 2, 0].max...candidate[1]].join
      current = { name: candidate[0], line: candidate[1] + 1,
                  code: +"", raw: above + lines[candidate[1]...i].join }
      candidate = nil
    end
    if current
      current[:code] << code << "\n"
      current[:raw]  << line
    end
    depth += opens - closes
    if depth == 0 && current
      out << current
      current = nil
    end
    candidate = nil if depth == 0 && code =~ /;\s*\z/ && opens == 0
  end
  out
end

def offenders_in (path)
  functions(path).filter_map do |f|
    body = f[:code].sub(/\A[^{]*\{/m, "")
    reasons = []
    reasons << "calls itself" if body =~ /\b#{Regexp.escape(f[:name])}\s*\(/
    reasons << "calls a slot directly" if body =~ SLOT_CALL
    next if reasons.empty?
    next if f[:code] =~ CHECK || f[:raw] =~ NOTE
    [path, f[:line], f[:name], reasons.join(", ")]
  end
end

def sources (args)
  args.flat_map do |arg|
    File.directory?(arg) ? Dir[File.join(arg, "**", "*.{c,h}")].sort : [arg]
  end
end

offenders = []
if ARGV.empty?
  Dir.chdir(ROOT) do
    sources(["ext"]).each do |path|
      next if path =~ %r{/carray_kernels_}
      offenders.concat(offenders_in(path))
    end
  end
else
  sources(ARGV).each { |path| offenders.concat(offenders_in(path)) }
end

if offenders.empty?
  puts "recursion_stack_check: every recursing function checks the stack or says why"
  exit 0
end

offenders.each do |path, line, name, why|
  puts "#{path}:#{line}: [#{name}] #{why}"
end
puts
puts "recursion_stack_check: #{offenders.size} function(s) recurse without a check."
puts "Call ca_check_stack_room() on entry, before taking anything, or say in a"
puts "/* recursion: ... */ note why the depth does not follow a chain of views."
exit 1
