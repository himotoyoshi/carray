# Lint: the core takes the struct of a VALUE with a typed get.
#
# - A CArray * is taken with GetCArray (carray.h), not with its expansion
#   TypedData_Get_Struct(obj, CArray, &carray_data_type, ca).  The two are
#   the same call; one spelling keeps the core a model to copy.
#   TypedData_Get_Struct stays right for a struct of its own (CAStride,
#   CABlock, a guard), where the type tag checked is that struct's own.
# - A struct is not taken with DATA_PTR or RTYPEDDATA_DATA, which do not
#   check the type.  A place that must not raise (a release hook run by the
#   GC) checks with rb_typeddata_is_kind_of first and says so with a
#   `/* get: reason */` comment on the line or the line before.
#
# Reads ext/ (the generators, not the generated carray_kernels_*.c) and the
# C fixtures under spec/.
#
# Run via `rake get_carray_check`, or `ruby utils/check_get_carray.rb`.

ROOT = File.expand_path("..", __dir__)
EXPANSION = /\bTypedData_Get_Struct\s*\(\s*[^;]*?,\s*CArray\s*,\s*&\s*carray_data_type\b/m
UNTYPED   = /\b(?:DATA_PTR|RTYPEDDATA_DATA)\s*\(/
NOTE      = %r{/\*\s*get:}

files  = Dir[File.join(ROOT, "ext", "*.{c,h}")].reject { |f| File.basename(f).start_with?("carray_kernels_") }
files += Dir[File.join(ROOT, "ext", "mk*.rb")]
files += Dir[File.join(ROOT, "spec", "**", "*.{c,h}")]
carray_h = File.join(ROOT, "ext", "carray.h")   # the definition of GetCArray

expansion = []
untyped   = []
files.each do |path|
  text = File.binread(path)
  rel  = path.sub(ROOT + '/', '')
  unless path == carray_h
    text.scan(EXPANSION) do
      expansion << "#{rel}:#{text[0, Regexp.last_match.begin(0)].count("\n") + 1}"
    end
  end
  lines = text.lines
  in_comment = false
  lines.each_with_index do |line, i|
    code = line.dup
    if in_comment
      code = (k = code.index("*/")) ? code[(k + 2)..] : ""
      in_comment = k.nil?
    end
    code = code.gsub(%r{/\*.*?\*/}, "").sub(%r{//.*}, "")
    if (k = code.index("/*"))
      code = code[0, k]
      in_comment = true
    end
    next unless code =~ UNTYPED
    next if line =~ NOTE || (i > 0 && lines[i - 1] =~ NOTE)
    untyped << "#{rel}:#{i + 1}"
  end
end

if expansion.empty? && untyped.empty?
  puts "get_carray_check: ok"
else
  unless expansion.empty?
    warn "get_carray_check: write GetCArray(obj, ca) for a CArray *:"
    expansion.each { |l| warn "  #{l}" }
  end
  unless untyped.empty?
    warn "get_carray_check: take the struct with GetCArray or TypedData_Get_Struct, not DATA_PTR / RTYPEDDATA_DATA"
    warn "  (a place that must not raise says why in a /* get: ... */ comment):"
    untyped.each { |l| warn "  #{l}" }
  end
  exit 1
end
