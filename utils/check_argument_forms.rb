# Lint: a method bound with arity -1 reads its arguments through one of the
# forms of the core: rb_scan_args, rb_check_arity, rb_pop_options (then
# rb_scan_options or rb_reject_options), rb_ca_parse_reduce_axes(_kw) or
# rb_get_kwargs.  Without one of them, a keyword arrives as a Hash among the
# positional arguments and is reported as a wrong positional argument.
#
# A method that only passes argc and argv on to another function (or packs
# them into a struct for a body run under rb_protect) is left alone; that
# function reads them.  A method that reads argc for another
# reason (a fast path before passing everything on, keywords that are the
# data) says so in a `/* args: reason */` comment in its body.
#
# Reads ext/*.c (the generated carray_kernels_*.c come from mkkernel.rb,
# whose dispatchers use rb_pop_options).
#
# Run via `rake argument_form_check`, or `ruby utils/check_argument_forms.rb`.

ROOT  = File.expand_path("..", __dir__)
FORMS = /\b(?:rb_scan_args|rb_check_arity|rb_pop_options|rb_ca_parse_reduce_axes(?:_kw)?|rb_get_kwargs)\s*\(/
NOTE  = %r{/\*\s*args:}
BIND  = /rb_define_(?:singleton_|private_|protected_)?method\s*\(\s*\w+\s*,\s*"[^"]+"\s*,\s*(?:RUBY_METHOD_FUNC\()?\s*(\w+)\s*\)?\s*,\s*-1\s*\)/m

files = Dir[File.join(ROOT, "ext", "*.c")].reject { |f| File.basename(f).start_with?("carray_kernels_") }
texts = files.to_h { |f| [f, File.read(f, encoding: "UTF-8")] }

bound = texts.values.flat_map { |t| t.scan(BIND).flatten }.uniq

def strip_comments (t)
  t.gsub(%r{/\*.*?\*/}m) { |m| m.gsub(/[^\n]/, " ") }.gsub(%r{//[^\n]*}) { |m| " " * m.size }
end

found = []
texts.each do |path, text|
  code = strip_comments(text)
  code.scan(/^(\w+)\s*\(\s*int\s+(\w+)\s*,\s*(?:const\s+)?VALUE\s*\*\s*(\w+)[^)]*\)\s*\{/m) do
    md = Regexp.last_match
    name, ac, av = md[1], md[2], md[3]
    next unless bound.include?(name)
    i = md.end(0); depth = 1
    while depth > 0 && i < code.size
      depth += 1 if code[i] == "{"; depth -= 1 if code[i] == "}"; i += 1
    end
    body = code[md.end(0)...i]
    next if body =~ FORMS
    next if text[md.end(0)...i] =~ NOTE
    refs   = body.scan(/\b#{ac}\b/).size
    passed = body.scan(/[({,]\s*&?#{ac}\s*,\s*&?#{av}\b/).size
    next if refs <= passed
    found << "#{path.sub(ROOT + '/', '')}:#{code[0, md.begin(1)].count("\n") + 1}: #{name}"
  end
end

if found.empty?
  puts "argument_form_check: ok"
else
  warn "argument_form_check: read argc through rb_scan_args, rb_check_arity or rb_pop_options"
  warn "  (a method that reads argc for another reason says why in a /* args: ... */ comment):"
  found.each { |l| warn "  #{l}" }
  exit 1
end
