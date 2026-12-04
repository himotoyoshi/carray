# Lint: a VALUE whose memory is in use is held by a volatile variable.
#
# GetCArray, RSTRING_PTR and their kin give a pointer into an object the GC
# owns.  When the VALUE is not read again, the compiler need not keep it,
# and a collection run by a later allocation, Ruby call or raise can free
# the object while the pointer is still used.  carray keeps such a VALUE in
# a `volatile` variable.  This check reports:
#
#   1. a pointer taken from a VALUE that is not a variable declared
#      `volatile VALUE` in the function (a local, a parameter or self);
#   2. a `volatile` variable passed by address to rb_scan_args,
#      rb_scan_options or rb_get_kwargs, and a `(VALUE *)` cast of an
#      address: those functions write through a plain VALUE *, and a
#      volatile object must not be written through one;
#   3. RB_GC_GUARD, which carray and its companion gems do not use (an
#      extension outside that family may: --allow-rb-gc-guard).
#
# A pointer taken from a VALUE that something else holds (a field of a
# struct that its owner marks, an element of an Array held by a volatile
# variable) carries a note, in a comment on the line or the line above:
#
#   /* gc: <what holds the object> */
#
# A pointer taken from the result of a call (RSTRING_PTR(rb_...(...))) is
# the business of name_pointer_check and is not read here.
#
# A macro is not read as a function: the functions that a macro defines,
# or that expand one taking a pointer, are checked by hand.  The sources
# are the files git tracks; the generated ones (the kernels and the casts)
# are read as ext/mkkernel.rb and ext/carray_cast_func.rb write them now
# (into a temporary directory), not as the last build left them.
#
# Run via `rake gc_hold_check`, or `ruby utils/check_gc_holds.rb`.  Given
# paths (files, or directories searched for *.c and *.h), it checks those
# instead -- a C extension built on carray can run it on its own sources.

ROOT = File.expand_path("..", __dir__)

TAKE = %w[GetCArray TypedData_Get_Struct Data_Get_Struct RSTRING_PTR RSTRING_END
          RARRAY_CONST_PTR RARRAY_PTR DATA_PTR RTYPEDDATA_DATA
          StringValuePtr StringValueCStr]
TAKE_RE  = /\b(#{TAKE.join('|')})\s*\(/
ALLOCV_RE = /\bALLOCV_N\s*\(\s*[^,]+,\s*|\bALLOCV\s*\(\s*/
SCAN_RE  = /\b(?:rb_scan_args|rb_scan_options|rb_get_kwargs)\s*\(/
GUARD_RE = /\bRB_GC_GUARD\s*\(/
CAST_RE  = /\(\s*VALUE\s*\*\s*\)\s*&/
NOTE     = /gc:\s*\S/

allow_guard = ARGV.delete("--allow-rb-gc-guard")

def blank (text)
  text.gsub(/[^\n]/, " ")
end

# Comments and string contents blanked out, offsets kept.
def code_of (src)
  src.gsub(%r{/\*.*?\*/}m) { |c| blank(c) }
     .gsub(%r{//[^\n]*}) { |c| blank(c) }
     .gsub(/"(?:\\.|[^"\\])*"/) { |c| '"' + " " * (c.size - 2) + '"' }
end

# [name, params, start, finish] of each top-level brace block that follows a
# parameter list.
def functions (code)
  out = []
  depth = 0
  start = nil
  code.each_char.with_index do |ch, i|
    if ch == "{"
      start = i if depth == 0
      depth += 1
    elsif ch == "}"
      depth -= 1
      if depth == 0 && start
        head = code[[0, start - 400].max...start]
        if (m = head.match(/(\w+)\s*\(([^;{}]*)\)\s*\z/m)) && !%w[if while for switch do].include?(m[1])
          out << [m[1], m[2], start, i]
        end
        start = nil
      end
    end
  end
  out
end

# The argument that starts at `at` in `code` (up to the comma or the closing
# parenthesis at depth 0).
def argument_at (code, at)
  depth = 0
  i = at
  while i < code.size
    ch = code[i]
    depth += 1 if ch == "(" || ch == "["
    if ch == ")" || ch == "]"
      break if depth == 0
      depth -= 1
    end
    break if ch == "," && depth == 0
    i += 1
  end
  code[at...i].strip
end

# The names declared `volatile VALUE` in the statements of text, alone or in
# a list such as `volatile VALUE a, v = x, b;`.
def volatile_names (text)
  names = []
  text.scan(/\bvolatile\s+VALUE\s+([^;{}]*)/m) do |(list)|
    depth = 0
    parts = [+""]
    list.each_char do |ch|
      depth += 1 if ch == "(" || ch == "["
      depth -= 1 if ch == ")" || ch == "]"
      break if depth < 0
      if ch == "," && depth == 0 then parts << +"" else parts[-1] << ch end
    end
    parts.each { |d| n = d[/\A\s*\**(\w+)\s*(?:=|\[|\z)/, 1]; names << n if n }
  end
  names.compact
end

# A note on the line, in the lines just above it up to a blank line (one
# note for a run of statements that take pointers from the same holder), or
# anywhere in the statement that holds the site (a call spread over several
# lines).
def noted? (src, code, off, lines, line)
  i = line - 1
  while i >= 0 && i >= line - 9
    return true if lines[i] =~ NOTE
    break if i < line - 1 && lines[i] =~ /\A\s*\z/
    i -= 1
  end
  from = code.rindex(/[;{}]/, off - 1) || 0
  src[from...off] =~ NOTE
end

def sites (path, allow_guard)
  src   = File.read(path, encoding: "UTF-8").scrub
  code  = code_of(src)
  lines = src.lines
  found = []
  line_of = ->(off) { src[0, off].count("\n") + 1 }

  functions(code).each do |name, params, s, e|
    body = code[s..e]
    vol  = params.split(",").filter_map { |d| d[/\bvolatile\s+VALUE\s+\**(\w+)/, 1] } +
           volatile_names(body)

    body.scan(TAKE_RE) do
      macro = $1
      at = $~.end(0)
      off = s + $~.begin(0)
      arg = argument_at(body, at)
      line = line_of.(s + $~.begin(0))
      next if arg =~ /\A\w+\s*\(/ || arg =~ /\A\(\s*\w+\s*\(/   # a call: name_pointer_check
      next if arg =~ /\A\**\w+\z/ && vol.include?(arg.delete("*"))
      next if arg =~ /\A(\w+)\s*\[[^\]]*\]\z/ && vol.include?($1)   # an element of a volatile array
      next if noted?(src, code, off, lines, line)
      found << [line, "#{name}: #{macro}(#{arg}) -- the VALUE is not a volatile variable"]
    end

    body.scan(ALLOCV_RE) do
      at = $~.end(0)
      off = s + $~.begin(0)
      arg = argument_at(body, at)
      line = line_of.(s + $~.begin(0))
      next if arg =~ /\A\w+(?:\[[^\]]*\])?\z/ && vol.include?(arg[/\A\w+/])
      next if noted?(src, code, off, lines, line)
      found << [line, "#{name}: the holder #{arg} of ALLOCV is not a volatile variable"]
    end

    body.scan(SCAN_RE) do
      at = $~.end(0)
      args = body[at..][/\A[^;]*/]
      line = line_of.(s + $~.begin(0))
      args.scan(/&\s*(\w+)/) do |(v)|
        found << [line, "#{name}: #{v} is volatile but is filled through a plain VALUE *"] if vol.include?(v)
      end
    end

    body.scan(CAST_RE) do
      found << [line_of.(s + $~.begin(0)), "#{name}: (VALUE *) cast of an address"]
    end

  end

  # Also in a macro, which is not read as a function.
  unless allow_guard
    code.scan(GUARD_RE) do
      off = $~.begin(0)
      next if code[code.rindex("\n", off).to_i...off] =~ /#\s*define\s+\w+\s*\z/
      found << [line_of.(off), "RB_GC_GUARD: declare the variable volatile"]
    end
  end
  found.uniq
end

require "tmpdir"

offenders = []
if ARGV.empty?
  paths = IO.popen(["git", "-C", ROOT, "ls-files", "ext/*.c", "ext/*.h"], &:read).split
             .map { |p| File.join(ROOT, p) }
  offenders += paths.flat_map { |path| sites(path, allow_guard).map { |site| [path.sub("#{ROOT}/", ""), *site] } }
  Dir.mktmpdir("gc_hold_check") do |dir|
    system(RbConfig.ruby, File.join(ROOT, "ext", "mkkernel.rb"), dir) or abort "gc_hold_check: ext/mkkernel.rb failed"
    cast = File.join(dir, "carray_cast_func.c")
    system(RbConfig.ruby, "carray_cast_func.rb", out: cast, chdir: File.join(ROOT, "ext")) or abort "gc_hold_check: ext/carray_cast_func.rb failed"
    generated = Dir[File.join(dir, "carray_kernels_*.c")].sort.map { |p| [p, "ext/mkkernel.rb"] } +
                [[cast, "ext/carray_cast_func.rb"]]
    generated.each do |path, generator|
      offenders += sites(path, allow_guard).map { |site| ["#{generator} -> #{File.basename(path)}", *site] }
    end
  end
else
  paths = ARGV.flat_map { |arg| File.directory?(arg) ? Dir[File.join(arg, "**", "*.{c,h}")].sort : [arg] }
  offenders += paths.flat_map { |path| sites(path, allow_guard).map { |site| [path.sub("#{ROOT}/", ""), *site] } }
end

if offenders.empty?
  puts "gc_hold_check: every VALUE whose memory is in use is held by a volatile variable"
  exit 0
end

offenders.each { |path, line, text| puts "#{path}:#{line}: #{text}" }
puts
puts "gc_hold_check: #{offenders.size} site(s)."
puts "Declare the VALUE volatile (a local, a parameter or self), pass plain VALUEs"
puts "to rb_scan_args / rb_scan_options / rb_get_kwargs, or say what holds the object:"
puts "  /* gc: held by the cols Array */"
exit 1
