# Lint: attached arrays are detached and scratch buffers are taken in the
# forms of the core.
#
# 1. An array that was written while attached is detached with
#    ca_sync_detach, which detaches even when the sync raises.  This check
#    finds
#
#      ca_sync(x);  ...  ca_detach(x);      (within the next few lines)
#
#    where a raise in the sync leaves x attached.
#
# 2. A buffer that lives only inside the call is taken with ALLOCV_N and
#    given back with ALLOCV_END: the memory is held by a Ruby object, so a
#    raise before ALLOCV_END does not leak it.  This check finds a buffer
#    taken into a local variable with ALLOC_N, ALLOC, xmalloc, xmalloc2 or
#    xcalloc and given back with xfree in the same function (or the same
#    macro), and requires a note, in a comment on the line of the allocation
#    or the line above, of the form
#
#      /* buffer: <why it is not scratch memory> */
#
#    e.g. "buffer: kept by the cache; freed here only when another thread
#    stored the same entry first".
#
# Reads ext/*.c and ext/*.h (the generated carray_kernels_*.c come from
# mkkernel.rb, whose kernels take their buffers with ALLOCV_N).
#
# Run via `rake cleanup_form_check`, or `ruby utils/check_cleanup_forms.rb`.
# Given paths (files, or directories searched for *.c and *.h), it checks
# those instead -- a C extension built on carray can run it on its own
# sources.

ROOT  = File.expand_path("..", __dir__)
NOTE  = %r{/\*\s*buffer:}
ALLOC = /\b(\w+)\s*=\s*(?:\([^()]*\)\s*)?(?:ALLOC_N|ALLOC|xmalloc2?|xcalloc)\s*\(/

def sources (args)
  if args.empty?
    Dir[File.join(ROOT, "ext", "*.{c,h}")].reject { |f| File.basename(f).start_with?("carray_kernels_") }
  else
    args.flat_map { |a| File.directory?(a) ? Dir[File.join(a, "**", "*.{c,h}")] : [a] }
  end
end

# Blanks out comments, keeping the backslashes that continue a #define.
def strip_comments (t)
  t.gsub(%r{/\*.*?\*/}m) { |m| m.gsub(/[^\n\\]/, " ") }.gsub(%r{//[^\n]*}) { |m| " " * m.size }
end

# The units a buffer can live in: the body of a function (from a "{" in the
# first column to the next "}" in the first column) and a #define continued
# over several lines.
def units (lines)
  out = []
  i = 0
  while i < lines.size
    if lines[i] =~ /^\{/
      j = i + 1
      j += 1 while j < lines.size && lines[j] !~ /^\}/
      out << (i..j)
      i = j
    elsif lines[i] =~ /^\s*#\s*define\b.*\\\s*$/
      j = i
      j += 1 while j + 1 < lines.size && lines[j] =~ /\\\s*$/
      out << (i..j)
      i = j
    end
    i += 1
  end
  out
end

found = []
sources(ARGV).each do |path|
  text  = File.read(path, encoding: "UTF-8")
  lines = text.lines
  code  = strip_comments(text).lines
  rel   = path.sub(ROOT + "/", "")

  code.each_with_index do |l, i|
    next if l =~ /^\s*(?:extern\s+)?void\b/        # a declaration
    next unless l =~ /\bca_sync\s*\(\s*([^;]+?)\s*\)\s*;/
    x = Regexp.escape($1)
    if code[i + 1, 3].to_a.join =~ /\bca_detach\s*\(\s*#{x}\s*\)/
      found << "#{rel}:#{i + 1}: ca_sync then ca_detach (close with ca_sync_detach)"
    end
  end

  units(code).each do |r|
    r.each do |i|
      cur = code[i]
      # An allocation written on the line after its "=".
      cur = cur.sub(/\\?\s*\n\z/, " ") + code[i + 1].to_s if cur =~ /=\s*\\?\s*\n\z/
      cur.scan(ALLOC) do
        var = Regexp.last_match(1)
        rest = code[(i + 1)..r.last].join
        next unless rest =~ /\bxfree\s*\(\s*(?:\([^()]*\)\s*)?#{Regexp.escape(var)}\s*\)/
        next if lines[i] =~ NOTE || (i > 0 && lines[i - 1] =~ NOTE)
        found << "#{rel}:#{i + 1}: #{var} is taken and freed in one call (ALLOCV_N, or a /* buffer: */ note)"
      end
    end
  end
end

if found.empty?
  puts "cleanup_form_check: ok"
else
  warn "cleanup_form_check: detach a written array with ca_sync_detach; take scratch memory with ALLOCV_N"
  found.each { |l| warn "  #{l}" }
  exit 1
end
