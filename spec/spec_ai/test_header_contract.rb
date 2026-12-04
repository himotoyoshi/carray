# ----------------------------------------------------------------------------
#
#  spec_ai/test_header_contract.rb
#
#  The public C surface of carray.h called as a companion gem calls it:
#  from an extension built outside carray (spec_ai/ext_header_contract).
#
# ----------------------------------------------------------------------------

$LOAD_PATH.unshift File.expand_path("../../../ext", __FILE__)
$LOAD_PATH.unshift File.expand_path("../../../lib", __FILE__)
require "test/unit"
require "rbconfig"
require "open3"
require "tmpdir"
require_relative "ext_header_contract/load"

class TestHeaderContract < Test::Unit::TestCase

  H = HeaderContract

  # ca_mask_overlay_safe reads each array operand cell by cell over the
  # output's cells; an operand of another size is refused before the
  # output's mask is touched.
  def test_overlay_safe_refuses_an_operand_of_another_size
    out = CArray.int32(4)
    big = CArray.int32(100)
    big[50] = UNDEF
    assert_raise(ArgumentError) { H.overlay_safe(out, big) }
    small = CArray.int32(2)
    small[1] = UNDEF
    assert_raise(ArgumentError) { H.overlay_safe(CArray.int32(100), small) }
    assert_equal false, out.has_mask?
  end

  def test_overlay_safe_takes_an_operand_of_the_same_size_or_a_scalar
    out = CArray.int32(4)
    src = CArray.int32(4)
    src[1] = UNDEF
    H.overlay_safe(out, src)
    assert_equal [false, true, false, false], out.is_masked.to_a
    s = CScalar.new(CA_INT32)
    s[0] = UNDEF
    out2 = CArray.int32(3)
    H.overlay_safe(out2, s)
    assert_equal [true, true, true], out2.is_masked.to_a
  end

  # ca_setup_mask takes a boolean mask with a cell for each of the array's.
  def test_setup_mask_takes_a_boolean_mask_of_the_same_size
    a = CArray.float64(8)
    assert_raise(ArgumentError) { H.setup_mask(a, CArray.boolean(4)) }
    assert_raise(CArray::DataTypeError) { H.setup_mask(a, CArray.uint8(8)) }
    assert_equal false, a.has_mask?
    H.setup_mask(a, CArray.boolean(8) { |i| i.even? })
    assert_equal 4, a.count_masked
    assert_equal 4, a.count_not_masked
    assert_equal [true, false] * 4, a.is_masked.to_a
  end

  # A lazy expression with no masked operand has no mask to create.
  def test_create_mask_on_an_unmasked_lazy_expression
    [CArray.float64(3).lazy + 1,
     CArray.float64(3).lazy * CArray.float64(3).lazy,
     CArray.float64(3).lazy > 0].each do |x|
      H.create_mask(x)
      assert_equal 0, x.count_masked
    end
  end

  def test_unmask_copy_is_declared
    a = CArray.int32(3).seq!
    a[1] = UNDEF
    c = H.unmask_copy(a)
    assert_equal false, c.has_mask?
  end

  # A raise while a view's second attach makes its mask leaves the view at
  # the level it had.
  class MaskRaises < CAObject
    attr_accessor :masked, :boom
    def initialize
      @masked = false
      @boom = false
      super(:int32, [4])
    end
    private
    def fetch_addr (a); a; end
    def store_addr (a, v); end
    def copy_data (d); d[] = CArray.int32(4).seq!; end
    def sync_data (d); end
    def fill_data (v); end
    def mask_created?; @masked; end
    def create_mask; raise "create_mask" if @boom; end
  end

  def test_a_raise_in_a_repeat_attach_leaves_the_level
    o = MaskRaises.new
    H.attach(o)
    assert_equal 1, H.attach_level(o)
    o.masked = true
    o.boom = true
    assert_raise(RuntimeError) { H.attach(o) }
    assert_equal 1, H.attach_level(o)
    H.detach(o)
    assert_equal 0, H.attach_level(o)
  end

  # A refused registration takes no obj_type number: the registrations
  # around it take consecutive numbers.
  def test_a_refused_install_takes_no_number
    n = H.install(H::FUNC_SIZE)
    assert_raise(RuntimeError) { H.install(H::FUNC_SIZE + 64) }
    assert_equal n + 1, H.install(H::FUNC_SIZE)
  end

  # obj_types are numbered up to CA_OBJ_TYPE_MAX - 1, past the range of a
  # byte, and the install after the last number raises.  Run in a child
  # process: the installs fill the table for the rest of the process.
  def test_installs_are_numbered_up_to_the_last_obj_type
    load_rb = File.expand_path("ext_header_contract/load.rb", __dir__)
    script = <<~RUBY
      require #{load_rb.dump}
      last = nil
      begin
        loop { last = HeaderContract.install(HeaderContract::FUNC_SIZE) }
      rescue RuntimeError => e
        puts last
        puts e.message
      end
    RUBY
    inc = [File.expand_path("../../ext", __dir__), File.expand_path("../../lib", __dir__)].flat_map { |d| ["-I", d] }
    out, status = Open3.capture2e(RbConfig.ruby, *inc, "-e", script)
    assert status.success?, out
    last, message = out.lines.map(&:chomp)
    assert_equal H::OBJ_TYPE_MAX - 1, Integer(last)
    assert_match(/too many CArray object types/, message)
  end

  # The slots without a default (xfer_index, xfer_addrs, xfer_all) are
  # required: a table that stops before the end of xfer_all is refused.
  def test_a_table_short_of_xfer_all_is_refused
    n = H.install(H::XFER_ALL_END)
    assert_raise(RuntimeError) { H.install(H::XFER_INDEX_OFFSET) }
    assert_raise(RuntimeError) { H.install(H::XFER_ALL_END - 1) }
    assert_equal n + 1, H.install(H::XFER_ALL_END)
  end

  # Two fixlen arrays have the same data type only at the same width.
  def test_check_same_data_type_compares_the_fixlen_width
    a = CArray.fixlen(2, bytes: 8)
    assert_equal true, H.check_same_data_type(a, CArray.fixlen(3, bytes: 8))
    assert_raise(CArray::DataTypeError) { H.check_same_data_type(a, CArray.fixlen(2, bytes: 4)) }
    assert_raise(CArray::DataTypeError) { H.check_same_data_type(CArray.int32(1), CArray.int64(1)) }
  end

  def test_promote_type_refuses_a_code_outside_the_data_types
    assert_raise(ArgumentError) { H.promote_type(40, 40) }
    assert_raise(ArgumentError) { H.promote_type(-1, 3) }
  end

  # Clearing the mask is a write: a read-only array refuses it, with or
  # without a fill value.
  def test_unmask_without_a_fill_value_refuses_a_read_only_array
    a = CArray.int32(3)
    a[1] = UNDEF
    a.set_read_only_flag
    assert_raise(RuntimeError) { H.unmask_without_fill(a) }
    assert_equal 1, a.count_masked
  end

  def test_check_data_type_takes_an_expression
    assert_equal true, H.check_data_type(true, :float64)
    assert_equal true, H.check_data_type(false, 0)
    assert_raise(ArgumentError) { H.check_data_type(true, 999) }
  end

  # The base tags and classes stay visible to an extension: any array
  # derives from carray_data_type, and the view bases from theirs.
  def test_the_base_tags_are_visible
    a = CArray.int32(6).seq!
    assert_equal [:carray], H.base_tags(a)
    v = a.reshape(2, 3)
    assert_equal [:carray, :caview, :castride], H.base_tags(v)
    assert_equal [:carray, :caview, :castride], H.base_tags(a[1..3])
    assert_includes H.base_tags(CArray.int32(2).lazy + 1), :caview
    assert_equal [CArray, CAView, CAStride, CAFace, CASource, CArray::Mask],
                 H.base_classes
  end

  def test_a_scalar_is_made_with_rb_cscalar_new_and_read_as_a_carray
    s = H.scalar
    assert_kind_of CScalar, s
    assert_equal 7, s[0]
  end

  def test_the_stride_struct_is_visible
    a = CArray.int32(6).seq!
    assert_equal 4, H.stride_base_offset(a[1..3])
    assert_operator H::REFER_SIZE, :>, 0
  end

  # The C forms of is_masked, reshape, flatten, [] and []= called from an
  # extension answer as the methods do.
  def test_the_method_forms_answer_as_the_methods
    a = CArray.int32(2, 3).seq!
    a[1, 1] = UNDEF
    assert_equal a.is_masked.to_a, H.is_masked(a).to_a
    assert_equal a.reshape(3, 2).to_a, H.reshape(a, 3, 2).to_a
    assert_equal a.flatten.to_a, H.flatten(a).to_a
    assert_equal a[0, 2], H.fetch2(a, [0, 2])
    assert_equal a[1, 0..1].to_a, H.fetch2(a, [1, 0..1]).to_a
    assert_equal a[nil, 1].to_a, H.fetch2(a, [nil, 1]).to_a
    b = a.copy
    H.store2(b, [0, nil], 9)
    a[0, nil] = 9
    assert_equal a.to_a, b.to_a
    H.store2(b, [], 4)
    assert_equal [[4] * 3] * 2, b.to_a
    assert_raise(IndexError) { H.fetch2(a, [5, 0]) }
  end

  # rb_ca_store2 with no index stores into every cell as self[] = val
  # does, a Face's surface values included.
  def test_store2_with_no_index_stores_into_every_cell
    a = CArray.int32(2, 3)
    b = CArray.int32(2, 3)
    a[] = [1, 2, 3, 4, 5, 6]
    H.store2(b, [], [1, 2, 3, 4, 5, 6])
    assert_equal a.to_a, b.to_a
    times = [Time.utc(2024, 3, 1), Time.utc(2024, 3, 2)]
    t = CArray.time(["2024-01-01", "2024-01-02"])
    u = CArray.time(["2024-01-01", "2024-01-02"])
    t[] = times
    H.store2(u, [], times)
    assert_equal ["2024-03-01", "2024-03-02"], t.to_a.map(&:to_s)
    assert_equal t.to_a.map(&:to_s), u.to_a.map(&:to_s)
  end

  # The structs, TypedData tags, classes and constructors of the views
  # carray itself defines are not declared to an extension.  Each line of
  # the probe below names one of them; compiled without CARRAY_BUILD,
  # every line must be an error.  A probe of the kept names, compiled the
  # same way, must have none.
  HIDDEN_TYPES = %w[CScalar CABlock CAWindow CAShift CATile CARoll CAStack
                    CAMeld CAMultiParent CAObject CAObjectMask CARepeat
                    CAReduce]
  HIDDEN_TAGS = %w[cawrap cscalar cabitarray cabitfield cablock cafake
                   cabyteswap cagrid caobject careduce carefer caselect
                   cashift cawindow].map { |n| "#{n}_data_type" } +
                %w[cablock cagrid careduce carefer caselect cashift
                   cawindow].map { |n| "#{n}_mask_data_type" }
  HIDDEN_CLASSES = %w[CScalar CAWrap CARefer CABlock CAField CAByteSwap
                      CAStrideMask CASelect CAObject CARepeat CAIterator
                      CAReferMask CABlockMask CAFieldMask CASelectMask
                      CAObjectMask CARepeatMask].map { |n| "rb_c#{n}" }
  HIDDEN_FUNCTIONS = %w[cscalar_new cscalar_new2]

  # The bodies of Ruby methods and the helpers behind them.  An extension
  # reads attributes from the struct, converts with rb_ca_to_type and calls
  # the other methods with rb_funcall.
  HIDDEN_METHOD_BODIES = %w[
    rb_ca_new_reduced_bytes rb_cscalar_new_with_value rb_ca_refer_new
    rb_ca_farray rb_ca_grid rb_ca_select_axis_eligible_p rb_ca_select_axis
    rb_ca_mapping rb_ca_field rb_ca_fake_type rb_ca_repeat
    rb_ca_parse_reduce_axes_kw_ctx rb_ca_guess_type_and_bytes rb_ca_is_type
    rb_ca_test_castable rb_ca_binop_pass_to_other rb_ca_cast_other
    rb_ca_freeze rb_ca_set_read_only_flag rb_ca_obj_type rb_ca_data_type
    rb_ca_ndim rb_ca_bytes rb_ca_flags rb_ca_elements rb_ca_dim rb_ca_dim0
    rb_ca_dim1 rb_ca_dim2 rb_ca_dim3 rb_ca_data_type_name
    rb_ca_is_fixlen_type rb_ca_is_boolean_type rb_ca_is_integer_type
    rb_ca_is_float_type rb_ca_is_complex_type rb_ca_is_object_type
    rb_ca_is_entity rb_ca_is_virtual rb_ca_is_attached rb_ca_is_empty
    rb_ca_is_read_only rb_ca_is_mask_array rb_ca_is_value_array
    rb_ca_is_scalar rb_ca_has_data_class rb_ca_data_class
    rb_ca_data_class_decode rb_ca_data_class_encode rb_ca_members
    rb_ca_face_field rb_ca_fields_at rb_ca_fields rb_ca_has_mask
    rb_ca_is_any_masked rb_ca_is_all_masked rb_ca_inherit_mask_replace_n
    rb_ca_inherit_mask_replace rb_ca_inherit_mask_n rb_ca_inherit_mask
    rb_ca_to_ca rb_ca_addr2index rb_ca_elem_swap rb_ca_elem_copy
    rb_ca_elem_store rb_ca_elem_fetch rb_ca_elem_incr rb_ca_elem_decr
    rb_ca_elem_test_masked rb_ca_ptr2ptr rb_ca_cast_block rb_ca_to_boolean
    rb_ca_to_int8 rb_ca_to_uint8 rb_ca_to_int16 rb_ca_to_uint16
    rb_ca_to_int32 rb_ca_to_uint32 rb_ca_to_int64 rb_ca_to_uint64
    rb_ca_to_float32 rb_ca_to_float64 rb_ca_to_cmplx64 rb_ca_to_cmplx128
    rb_ca_to_VALUE rb_ca_to_a rb_ca_seq_bang rb_ca_seq_bang2 rb_ca_seq
    rb_ca_seq2 rb_ca_where rb_ca_swap_bytes_bang rb_ca_swap_bytes
    rb_ca_index_walk rb_ca_store_all
  ]
  # The macros over them, each probed by a call: without a declaration
  # the call is an error (see compile_probe).
  HIDDEN_MACROS = {
    "rb_ca_fetch_ptr" => "VALUE probe_macro_rb_ca_fetch_ptr (VALUE s, void *p) { return rb_ca_fetch_ptr(s, p); }",
    "rb_ca_store_ptr" => "VALUE probe_macro_rb_ca_store_ptr (VALUE s, void *p, VALUE v) { return rb_ca_store_ptr(s, p, v); }",
    "rb_ca_to_object" => "VALUE probe_macro_rb_ca_to_object (VALUE s) { return rb_ca_to_object(s); }",
  }

  KEPT_TYPES = %w[CArray CAWrap CAView CARefer CAStride]
  KEPT_TAGS = %w[carray caview castride caface casource carray_mask
                 castride_mask].map { |n| "#{n}_data_type" }
  KEPT_CLASSES = %w[CArray CAView CAStride CAFace CASource
                    CArrayMask].map { |n| "rb_c#{n}" }
  KEPT_FUNCTIONS = %w[rb_cscalar_new]
  # The C forms of often-used Ruby methods, which an extension may call.
  KEPT_METHOD_FORMS = %w[rb_ca_is_masked rb_ca_is_not_masked rb_ca_mask_array
                         rb_ca_value_array rb_ca_set_mask rb_ca_reshape
                         rb_ca_flatten rb_ca_fill rb_ca_fill_copy rb_ca_fetch
                         rb_ca_fetch2 rb_ca_store rb_ca_store2]

  def probe_lines (types, tags, classes, functions)
    types.map     { |t| "void probe_type_#{t} (void) { #{t} *p = 0; (void) p; }" } +
    tags.map      { |t| "const void *probe_tag_#{t} = &#{t};" } +
    classes.map   { |c| "VALUE probe_class_#{c} (void) { return #{c}; }" } +
    functions.map { |f| "const void *probe_func_#{f} = (const void *) &#{f};" }
  end

  # Compiles '#include "carray.h"' followed by the lines, as an extension
  # does; returns the indices of the lines that had an error.
  def compile_probe (lines)
    cc = RbConfig::CONFIG["CC"].to_s.split.first
    omit "no C compiler" if cc.nil? || cc.empty?
    begin
      version, = Open3.capture2e(cc, "--version")
    rescue SystemCallError
      omit "no C compiler"
    end
    limit = version.include?("clang") ? "-ferror-limit=0" : "-fmax-errors=0"
    ext = File.expand_path("../../ext", __dir__)
    incs = [RbConfig::CONFIG["rubyhdrdir"], RbConfig::CONFIG["rubyarchhdrdir"], ext]
    Dir.mktmpdir do |dir|
      src = File.join(dir, "probe.c")
      File.write(src, ["#include \"ruby.h\"", "#include \"carray.h\"", *lines].join("\n") + "\n")
      out, = Open3.capture2e(cc, "-fsyntax-only", limit,
                             "-Werror=implicit-function-declaration",
                             *incs.map { |i| "-I#{i}" }, src)
      errors = out.lines.grep(/\berror\b/)
      outside = errors.reject { |e| e.start_with?(src + ":") }
      assert_equal [], outside, "the headers themselves failed:\n#{out}"
      errors.map { |e| e[/\A#{Regexp.escape(src)}:(\d+):/, 1].to_i - 3 }.uniq
    end
  end

  def test_the_view_internals_are_not_declared_to_an_extension
    lines = probe_lines(HIDDEN_TYPES, HIDDEN_TAGS, HIDDEN_CLASSES, HIDDEN_FUNCTIONS)
    bad = compile_probe(lines)
    assert_equal [], lines.each_index.reject { |i| bad.include?(i) }.map { |i| lines[i] }
  end

  def test_the_kept_names_are_declared_to_an_extension
    lines = probe_lines(KEPT_TYPES, KEPT_TAGS, KEPT_CLASSES, KEPT_FUNCTIONS)
    assert_equal [], compile_probe(lines)
  end

  # The parts that the core's own idioms name are declared to an extension,
  # so an extension can write the same shapes as carray's own sources.
  IDIOM_FUNCTIONS = %w[ca_calling_method_name ca_check_rank_fits
                       ca_attach_window rb_ca_normalize_axis_arg
                       rb_ca_obj2integer_fitting ca_index_out_of_range_at]
  IDIOM_LINES = [
    "ca_size_t probe_in_range (ca_size_t i) { return ca_index_in_range(i, 3, \"index\") + ca_index_in_range_at(i, 3, 0); }",
    "int probe_empty (const ca_size_t *c) { return ca_region_is_empty(1, c); }",
    "void probe_checks (int8_t t, int8_t n, ca_size_t *d, ca_size_t b) { CA_CHECK_DATA_TYPE(t); CA_CHECK_DATA_TYPE_NUMERIC(t); CA_CHECK_RANK(n); CA_CHECK_DIM(n, d); CA_CHECK_BYTES(t, b); }",
  ]

  def test_the_idiom_parts_are_declared_to_an_extension
    lines = probe_lines([], [], [], IDIOM_FUNCTIONS) + IDIOM_LINES
    assert_equal [], compile_probe(lines).map { |i| lines[i] }
  end

  # The bodies of Ruby methods are not declared to an extension; the C
  # forms of the often-used ones are.
  def test_the_method_bodies_are_not_declared_to_an_extension
    lines = probe_lines([], [], [], HIDDEN_METHOD_BODIES) + HIDDEN_MACROS.values
    bad = compile_probe(lines)
    assert_equal [], lines.each_index.reject { |i| bad.include?(i) }.map { |i| lines[i] }
  end

  def test_the_kept_method_forms_are_declared_to_an_extension
    lines = probe_lines([], [], [], KEPT_METHOD_FORMS)
    assert_equal [], compile_probe(lines)
  end


  # The kernel iterator's internals are not declared to an extension: the
  # macros only the kernel generator emits, the routing values, the
  # engine's own functions, the state's internal fields, and the
  # descriptor and substrate headers behind them.  Each line below is an
  # error exactly when the name is not declared; a function-like macro is
  # called with arguments it accepts.
  ITER_PREAMBLE = [
    "#define PROBE_EXPR(x) ((double) (x))",
    "#define PROBE_BODY(s) do { (void) (s); } while (0)",
  ]
  def self.iter_call (name, args)
    "void probe_macro_#{name.downcase} (ca_iter_state st, char *p, boolean8_t *m) " \
      "{ double acc = 0; double acc2 = 0; ca_size_t mc = 0; char *q = p; boolean8_t *mo = m; " \
      "(void) acc; (void) acc2; (void) mc; (void) q; (void) mo; #{name}(#{args}); }"
  end
  HIDDEN_ITER_VALUES = %w[
    CA_KERNEL_CHUNK_HINT
    CA_ITER_ALIAS_NONE CA_ITER_ALIAS_CONTIG CA_ITER_ALIAS_STRIDED
    CA_ITER_ALIAS_ATTACH CA_ITER_ALIAS_PER_SLAB CA_ITER_ALIAS_PER_SLAB_HOIST
    CA_ITER_ALIAS_PER_FIBER_FUSED CA_ITER_ALIAS_STACK CA_ITER_ALIAS_STACK_OUTER_K
    CA_ITER_SRC_NONE CA_ITER_SRC_CASTRIDE CA_ITER_SRC_DESCRIPTOR
    CA_ITER_SRC_DESCRIPTOR_L2_ALIASABLE
    CA_SLAB_SETTLE_BLOCK CA_ITER_STATE_RESERVED
    CA_AXIS_KIND_STRIDE CA_AXIS_KIND_INDEX CA_AXIS_KIND_SHIFT
    CA_OP_AXIS_STRIDE CA_OP_AXIS_INDEX CA_OP_AXIS_SHIFT
  ]
  R = "double, st, p, m, acc, 0.0, acc += v"
  R8 = "double, double, st, p, m, acc, 0.0, PROBE_EXPR, mc"
  HIDDEN_ITER_MACROS = {
    "CA_SLAB_REDUCE_T_SETTLE"       => "#{R}, acc > 0",
    "CA_SLAB_REDUCE_SUM8_EX"        => R8,
    "CA_SLAB_REDUCE_SUM8_NARROW_EX" => "int8_t, int32_t, st, p, m, acc, 0, PROBE_EXPR, mc",
    "CA_SLAB_REDUCE_M2_NARROW_EX"   => "int8_t, int64_t, st, p, m, acc, 0, 0, PROBE_EXPR, mc",
    "CA_SLAB_REDUCE_MIN8_EX"        => R8,
    "CA_SLAB_REDUCE_MAX8_EX"        => R8,
    "CA_SLAB_REDUCE_STAR8_EX"       => R8,
    "CA_SLAB_REDUCE_T_MIN_EX"       => "#{R}, mc",
    "CA_SLAB_REDUCE_T_MAX_EX"       => "#{R}, mc",
    "CA_SLAB_REDUCE_T_STAR_EX"      => "#{R}, mc",
    "CA_SLAB_SCAN_T_GATED"          => "double, double, st, p, m, st, q, mo, 0.0, acc += v; r = acc",
  }.map { |name, args| iter_call(name, args) } + [
    "void probe_macro_simd_min (double *a) { double v = 0; _CA_SIMD_MIN(v) for ( int i = 0; i < 4; i++ ) v = a[i] < v ? a[i] : v; a[0] = v; }",
    "void probe_macro_simd_max (double *a) { double v = 0; _CA_SIMD_MAX(v) for ( int i = 0; i < 4; i++ ) v = a[i] > v ? a[i] : v; a[0] = v; }",
    "void probe_macro_simd_star (double *a) { double v = 1; _CA_SIMD_STAR(v) for ( int i = 0; i < 4; i++ ) v *= a[i]; a[0] = v; }",
  ]
  HIDDEN_ITER_TYPES = %w[ca_axis_desc_t ca_axis_kind_t ca_op_prefix_axis_t
                         ca_op_axis_kind_t ca_slab_cb_t ca_transform_row_fn]
  HIDDEN_ITER_FUNCTIONS = %w[
    ca_iter_can_alias Init_ca_kernel_iterator
    ca_grid_describe_axes ca_select_axis_describe_axes ca_axis_dispatch_gather
    ca_axis_dispatch_scatter ca_axis_dispatch_merge ca_axis_dispatch_prepare
    ca_axis_dispatch_prefix_offset ca_stride_xfer_with_layout
    ca_xfer_strided_walk ca_stride_merge_axes ca_stride_gather_run
    ca_xfer_stride_transform_fused
  ]
  HIDDEN_ITER_FIELDS = %w[src src_kind alias_mode bytes root descs prefix
                          fiber_data_scratch last_data_off _reserved]

  def hidden_iter_lines
    HIDDEN_ITER_VALUES.map { |v| "int probe_value_#{v.downcase}[] = { #{v} };" } +
    HIDDEN_ITER_MACROS +
    probe_lines(HIDDEN_ITER_TYPES, [], [], HIDDEN_ITER_FUNCTIONS) +
    HIDDEN_ITER_FIELDS.map { |f| "void probe_field_#{f} (ca_iter_state *s) { (void) s->#{f}; }" }
  end

  # The author surface stays: the tokens, the raw entry points, the frozen
  # fields, and the block and body macros used in a kernel.
  KEPT_ITER_VALUES = %w[CA_SLAB_AXES CA_SLAB_WHOLE CA_SLAB_FREE CA_KERNEL_READ
                        CA_KERNEL_WRITE CA_KERNEL_NO_MASK CA_KERNEL_FIBER_CONTIG
                        CA_ITER_SRC_ATTACH CA_ITER_OK CA_ITER_ERR_NOT_CHEAP
                        CA_ITER_ERR_POLICY CA_ITER_ERR_FLAGS CA_ITER_ERR_READONLY
                        CA_ITER_ERR_MASK CA_ITER_ERR_MASK_NOT_ALLOWED
                        CA_ITER_STATE_SIZE CA_ITER_STATE_FROZEN_SIZE]
  KEPT_ITER_FUNCTIONS = %w[
    ca_iter_state_init_l1 ca_iter_state_next_slab ca_iter_state_init_l2
    ca_iter_state_init_l2_paired ca_iter_state_next_slab_axes
    ca_iter_state_sync_slab ca_iter_state_finish ca_iter_state_close
    ca_iter_check_init ca_iter_check_same_shape ca_iter_ensure
    ca_iter_register_source_kind ca_slab_strides_are_flat ca_slab_is_flat
  ]
  KEPT_ITER_FIELDS = %w[slab_ndim outer_ndim outer_axes slab_elements slab_dims
                        slab_strides slab_mask_strides outer_dims]
  KEPT_ITER_KERNELS = [
    "double probe_kernel_reduce (CArray *ca) { ca_iter_state st; char *p; boolean8_t *m; int8_t ax = 0; double t = 0, acc; ca_size_t mc = 0; " \
      "CA_FOR_EACH_SLAB(st, ca, &ax, 1, 0, p, m) { CA_SLAB_REDUCE_T(double, st, p, m, acc, 0.0, acc += v); t += acc; " \
      "CA_SLAB_REDUCE_T_EX(double, st, p, m, acc, 0.0, acc += v, mc); t += acc; " \
      "CA_SLAB_REDUCE_T_PLUS_EX(double, st, p, m, acc, 0.0, acc += v, mc); t += acc; } return t; }",
    "double probe_kernel_weighted (CArray *a, CArray *w) { ca_iter_state st, sw; char *p, *pw; boolean8_t *m; int8_t ax = 0; double t = 0, acc; ca_size_t mc = 0; " \
      "ca_iter_check_init(ca_iter_state_init_l2(&st, a, CA_SLAB_AXES, &ax, 1, 0)); ca_iter_check_init(ca_iter_state_init_l2_paired(&sw, &st, w, CA_SLAB_AXES, &ax, 1, 0)); " \
      "while ( ca_iter_state_next_slab_axes(&st, &p, &m) && ca_iter_state_next_slab_axes(&sw, &pw, NULL) ) { " \
      "CA_SLAB_REDUCE_ARRAY_T_EX(double, double, st, p, m, sw, pw, acc, 0.0, acc += v * w, mc); t += acc; " \
      "CA_SLAB_REDUCE_ARRAY_T_PLUS_EX(double, double, st, p, m, sw, pw, acc, 0.0, acc += v * w, mc); t += acc; } " \
      "ca_iter_state_finish(&sw); ca_iter_state_finish(&st); return t; }",
    "void probe_kernel_map_scan (CArray *a, CArray *o) { ca_iter_state si, so; char *pi, *po; boolean8_t *mi, *mo; int8_t ax = 0; " \
      "CA_FOR_EACH_SLAB_INOUT(si, so, a, o, &ax, 1, pi, po, mi, mo) { " \
      "CA_SLAB_MAP_T(double, double, si, pi, so, po, v * 2); " \
      "CA_SLAB_SCAN_T(double, double, si, pi, mi, so, po, 0.0, acc += v; r = acc); " \
      "CA_SLAB_SCAN_TA(double, boolean8_t, double, si, pi, mi, so, po, 0.0, r = first; acc = v); } }",
    "double probe_kernel_fibers (CArray *a, CArray *b) { ca_iter_state s1, s2; char *p, *q; boolean8_t *m, *n2; ca_size_t n; double t = 0; " \
      "CA_FOR_EACH_FIBER(s1, a, 0, 0, p, n) { CA_L2_FOR_EACH(double, p, n, sizeof(double), x, t += *x;); } " \
      "CA_FOR_EACH_FIBER_MASKED(s1, a, 0, 0, p, n, m) { CA_FOR_EACH_UNMASKED(p, m, n, t += 1;); } " \
      "CA_FOR_EACH_FIBER_PAIR(s1, s2, a, b, 0, 0, p, q, n) { t += n; } " \
      "CA_FOR_EACH_FIBER_PAIR_MASKED(s1, s2, a, b, 0, 0, p, q, n, m, n2) { t += n; } " \
      "CA_FOR_EACH_FIBER_INOUT(s1, s2, a, b, 0, 0, p, q, n) { t += n; } " \
      "CA_FOR_EACH_FIBER_INOUT_MASKED(s1, s2, a, b, 0, 0, p, q, n, m) { t += n; } " \
      "CA_FOR_EACH_WHOLE(s1, a, 0, p, n) { t += n; } " \
      "CA_FOR_EACH_WHOLE_MASKED(s1, a, 0, p, n, m) { t += n; } return t; }",
  ]

  def kept_iter_lines
    KEPT_ITER_VALUES.map { |v| "int probe_value_#{v.downcase}[] = { (int) #{v} };" } +
    probe_lines(%w[ca_iter_state ca_slab_policy_t], [], [], KEPT_ITER_FUNCTIONS) +
    KEPT_ITER_FIELDS.map { |f| "void probe_field_#{f} (ca_iter_state *s) { (void) s->#{f}; }" } +
    KEPT_ITER_KERNELS
  end

  def test_the_kernel_iterator_internals_are_not_declared_to_an_extension
    lines = ITER_PREAMBLE + hidden_iter_lines
    bad = compile_probe(lines)
    missed = lines.each_index.reject { |i| bad.include?(i) }.map { |i| lines[i] }
    assert_equal ITER_PREAMBLE, missed
  end

  def test_the_kernel_iterator_author_surface_is_declared_to_an_extension
    assert_equal [], compile_probe(kept_iter_lines)
  end

  # carray's own helpers and tables are not declared to an extension: the
  # entity's operation slots, the setup and free slots, the promotion and
  # cast tables, the object parsers of the cast loop, the parts of carray's
  # own slots, the unaligned cell types and the lazy marker.  Each line
  # below is an error exactly when the name is not declared.
  FACE_PREAMBLE = ['#include "ca_obj_face.h"']
  HIDDEN_HELPER_FUNCTIONS = %w[
    ca_array_func_clone ca_array_func_allocate ca_array_func_attach
    ca_array_func_sync ca_array_func_detach ca_array_func_xfer_index
    ca_array_func_xfer_addrs ca_array_func_xfer_all ca_array_func_fill_data
    ca_array_func_create_mask
    ca_obj2dbl_ok ca_obj2cmplx_ok rb_obj2long_ok rb_obj2ulong_ok
    rb_obj2ll_ok rb_obj2ull_ok
    carray_setup carray_safe_setup free_carray free_ca_wrap
    ca_stride_compose_through ca_broadcast_view ca_broadcast_pair
    ca_check_uninitialized ca_check_data_class ca_clone ca_fill
    ca_xfer_addrs_is_sequential_run ca_resolve_attached_root_via_identity
    ca_fill_stride_default ca_fill_addrs_default ca_fill_stride_via_addrs
    ca_fill_stride_is_whole ca_fill_stride_whole
    ca_ptr2obj ca_obj2ptr ca_get_loop_count ca_set_iterator ca_swap_bytes
    ca_parse_range_without_check ca_equal ca_eql_storage
    ca_bounds_normalize_index rb_obj_is_data_class ca_debug ca_wrapper_lift
  ]
  HIDDEN_HELPER_VARIABLES = %w[ca_endian ca_cast_table ca_cast_table2
                               ca_data_type_sym ca_obj_num rb_mCAMath]
  HIDDEN_HELPER_TYPES = %w[boolean8_t int8_t uint8_t int16_t uint16_t int32_t
                           uint32_t int64_t uint64_t float32_t float64_t
                           cmplx64_t cmplx128_t VALUE].map { |t| "ca_u_#{t}" } +
                        %w[ca_u_float ca_u_double ca_cast_func_t]
  HIDDEN_HELPER_VALUES = %w[CA_LITTLE_ENDIAN CA_BIG_ENDIAN CA_BOUNDS_RUBY
                            CA_BOUNDS_STRICT CA_BOUNDS_NEAREST
                            CA_BOUNDS_PERIODIC CA_BOUNDS_REFLECT
                            CA_BOUNDS_FILL CA_BOUNDS_MASK CA_ATTACH_MAX
                            CA_FLAG_IS_LAZY_MARKER CA_LOOP_WITH_VALUE
                            CA_LOOP_STORE]
  HIDDEN_HELPER_MACROS = [
    "unsigned long probe_macro_ca_u = sizeof(CA_U(double));",
    "void probe_macro_ca_assume (int x) { CA_ASSUME(x > 0); }",
    "int probe_macro_ca_is_lazy_marker (CArray *c) { return ca_is_lazy_marker(c); }",
    "void probe_macro_ca_wrapper_lift (VALUE o, VALUE s, CArray *c) { CA_WRAPPER_LIFT(o, s, c); }",
  ]

  def hidden_helper_lines
    probe_lines(HIDDEN_HELPER_TYPES, HIDDEN_HELPER_VARIABLES, [],
                HIDDEN_HELPER_FUNCTIONS) +
    HIDDEN_HELPER_VALUES.map { |v| "long probe_value_#{v.downcase}[] = { #{v} };" } +
    HIDDEN_HELPER_MACROS
  end

  # What an extension uses in their place stays declared.
  KEPT_HELPER_FUNCTIONS = %w[
    ca_operation_table_copy ca_install_obj_type ca_promote_type
    rb_ca_data_type_to_sym rb_ca_to_type carray_new rb_carray_new
    ca_wrap_setup_null ca_free ca_stride_compose_to_root ca_xfer_addrs
    ca_fill_data ca_fill_stride ca_fill_addrs ca_cast_block rb_ca_ptr2obj
    rb_ca_obj2ptr ca_parse_range ca_xfer_stride_request_is_axis_box
  ]
  KEPT_HELPER_LINES = [
    "long probe_value_obj_types[] = { CA_OBJ_ARRAY, CA_OBJ_REFER, CA_OBJ_BLOCK, CA_OBJ_SELECT, CA_OBJ_REPEAT };",
    "typedef double probe_unaligned_t CA_UNALIGNED;",
    "void probe_macro_face_lift (VALUE o, VALUE s, CArray *c) { CA_FACE_LIFT_IF_FACE(o, s, c); }",
  ]

  def test_the_internal_helpers_are_not_declared_to_an_extension
    lines = FACE_PREAMBLE + hidden_helper_lines
    bad = compile_probe(lines)
    missed = lines.each_index.reject { |i| bad.include?(i) }.map { |i| lines[i] }
    assert_equal FACE_PREAMBLE, missed
  end

  def test_what_an_extension_uses_in_their_place_is_declared
    lines = FACE_PREAMBLE + probe_lines([], [], ["rb_mCA"], KEPT_HELPER_FUNCTIONS) +
            KEPT_HELPER_LINES
    assert_equal [], compile_probe(lines)
  end

  # The drivers that run a kernel table over arrays, the lookup and
  # promotion helpers of the dispatch headers, the sweep engine under
  # call_cfunc / cslab / rb_ca_call_with_buffer, and carray's own Face
  # parts are not declared to an extension.  Each line below is an error
  # exactly when the name is not declared.
  SURFACE_PREAMBLE = ['#include "ca_obj_face.h"', '#include "ca_for_buffer.h"']
  HIDDEN_DISPATCH_HELPERS = %w[
    ca_monop_kernel_lookup ca_monop_op_id_of_table ca_monop_is_cast
    ca_monop_is_widening ca_monop_is_writable_view
    ca_monop_view_is_single_cast ca_lazy_promote_monop
    ca_monop_kernel_input_data_type
    ca_binop_kernel_lookup_vv ca_lazy_promote_binop
    ca_binop_kernel_input_data_types ca_binop_op_id_of_table
    ca_binop_picks_by_order ca_binop_is_ring ca_binop_scalar_operand_mode
    ca_triop_kernel_lookup_vvv ca_lazy_promote_triop
    ca_triop_kernel_input_data_types
    ca_bincmp_kernel_lookup ca_lazy_bincmp_promote
    ca_bincmp_kernel_input_data_types
    ca_moncmp_kernel_lookup
  ]
  HIDDEN_DRIVERS = %w[
    rb_ca_call_monop rb_ca_call_monop_bang rb_ca_call_monop_typed
    rb_ca_call_binop rb_ca_call_binop_bang rb_ca_call_triop
    rb_ca_call_triop_bang rb_ca_call_moncmp rb_ca_call_bincmp
    ca_kleene_bool_fixup ca_math_call
  ]
  HIDDEN_SWEEP_FUNCTIONS = %w[
    ca_sweep_acquire ca_sweep_release ca_sweep_run ca_sweep_run_chunked
    ca_sweep_same_shape ca_sweep_refuse_shapes ca_sweep_acquire_chunked
    ca_sweep_next_chunk ca_sweep_release_chunked ca_chunk_inner_size
    ca_chunk_compute_n ca_chunked_gather ca_lazy_arena_acquire
    ca_lazy_arena_release
  ]
  HIDDEN_FACE_FUNCTIONS = %w[
    rb_ca_face_template ca_face_relift_entity ca_face_reconcile_comparison
    Init_ca_face rb_ca_record_get_data_class ca_face_element_to_storage
    ca_face_state_compatible ca_face_state_portable ca_face_list_class
    ca_face_strip_one rb_ca_parent_method ca_face_conversion_hint
    ca_face_storage_method ca_face_refuse_numeric ca_face_operand_descend
    ca_face_equal
  ]
  HIDDEN_FACE_VARIABLES = %w[
    CA_OBJ_RECORD CA_OBJ_STRING ca_face_element_to_storage_table
    ca_face_state_compatible_table ca_face_state_portable_table
  ]
  HIDDEN_SWEEP_LINES = [
    "void probe_type_ca_sweep_state_t (void) { ca_sweep_state_t *p = 0; (void) p; }",
    "unsigned long probe_struct_ca_sweep_state = sizeof(struct ca_sweep_state);",
  ]

  def hidden_surface_lines
    probe_lines([], HIDDEN_FACE_VARIABLES, [],
                HIDDEN_DISPATCH_HELPERS + HIDDEN_DRIVERS +
                HIDDEN_SWEEP_FUNCTIONS + HIDDEN_FACE_FUNCTIONS) +
    HIDDEN_SWEEP_LINES
  end

  def test_the_drivers_engine_and_face_internals_are_not_declared_to_an_extension
    lines = SURFACE_PREAMBLE + hidden_surface_lines
    bad = compile_probe(lines)
    missed = lines.each_index.reject { |i| bad.include?(i) }.map { |i| lines[i] }
    assert_equal SURFACE_PREAMBLE, missed
  end

  # What an extension uses stays declared: the kernel types and the
  # *_not_implement functions, the kernel tables and op ids (and a slot
  # can be assigned), the Face authoring surface, rb_ca_call_with_buffer
  # and the call_cfunc / cslab families.
  KEPT_SURFACE_TYPES = %w[
    ca_monop_func_t ca_binop_func_t ca_triop_func_t ca_moncmp_func_t
    ca_bincmp_func_t ca_face_storage_to_element_fn
    ca_face_element_to_storage_fn ca_face_state_compatible_fn
    ca_with_buffer_body_fn ca_cslab_t ca_cslab_r_t
  ]
  KEPT_SURFACE_TABLES = %w[
    ca_monop_sin ca_monop_byte_swap ca_binop_add ca_binop_ipower
    ca_triop_fma ca_bincmp_lt ca_moncmp_is_nan
    ca_face_storage_to_element_table
  ]
  KEPT_SURFACE_FUNCTIONS = %w[
    ca_monop_not_implement ca_binop_not_implement ca_triop_not_implement
    ca_moncmp_not_implement ca_bincmp_not_implement
    ca_face_attach ca_face_sync ca_face_detach ca_face_fill_data
    ca_face_fill_addrs ca_face_fill_stride ca_face_xfer_index
    ca_face_xfer_addrs ca_face_xfer_stride ca_face_xfer_all
    ca_face_lift ca_strip_face rb_ca_strip_face_value
    ca_face_register_storage_to_element ca_face_register_element_to_storage
    ca_face_register_state_compatible ca_face_register_state_portable
    ca_face_storage_value
    ca_face_require_orderable ca_face_orders_by_itself ca_face_refuse_order
    ca_face_reconcile_operand
    rb_ca_call_with_buffer
    ca_call_cfunc_1 ca_call_cfunc_7 ca_call_cfunc_2_1 ca_call_cfunc_3_r
    ca_call_cfunc_1_1_r ca_call_cslab_2 ca_call_cslab_1_1 ca_call_cslab_3_r
    ca_call_cslab_2_2_r
  ]
  KEPT_SURFACE_LINES = [
    "long probe_value_op_ids[] = { CA_MONOP_SIN, CA_MONOP_CAST_BASE, CA_BINOP_ADD, CA_BINOP_COUNT, CA_TRIOP_FMA, CA_TRIOP_COUNT, CA_BINCMP_LT, CA_BINCMP_COUNT, CA_MONCMP_IS_NAN, CA_MONCMP_COUNT };",
    "void probe_slot_assign (void) { ca_monop_sin[CA_FLOAT64] = ca_monop_not_implement; ca_binop_add[CA_INT32] = ca_binop_not_implement; }",
    "void probe_macro_storage_to_element (VALUE o, VALUE s, CArray *c) { CA_FACE_STORAGE_TO_ELEMENT_IF_FACE(o, s, c); }",
  ]

  def test_the_kernel_tables_face_and_call_surface_are_declared_to_an_extension
    lines = SURFACE_PREAMBLE +
            probe_lines(KEPT_SURFACE_TYPES, KEPT_SURFACE_TABLES, [],
                        KEPT_SURFACE_FUNCTIONS) +
            KEPT_SURFACE_LINES
    assert_equal [], compile_probe(lines)
  end

  # An extension that assigns its own kernel to a slot of a table changes
  # what the operation computes for that data type; the original kernel
  # is put back before the test returns.
  def test_a_kernel_assigned_to_a_slot_is_what_the_operation_runs
    a = CArray.float64(4).seq!
    expected = a.to_a.map { |x| Math.sin(x) }
    begin
      H.replace_sin
      assert_equal [1.0, 3.0, 5.0, 7.0], a.sin.to_a
      m = a.copy
      m[1] = UNDEF
      assert_equal [1.0, nil, 5.0, 7.0], m.sin.to_a.map { |v| v == UNDEF ? nil : v }
    ensure
      H.restore_sin
    end
    a.sin.to_a.zip(expected).each { |x, y| assert_in_delta y, x, 1e-15 }
  end

  # sin has no int32 kernel (an int32 array is widened first).
  def test_a_slot_with_no_kernel_holds_not_implement
    assert_equal [true, false], H.sin_slots_not_implement
  end

  # The state has its fixed size, and its frozen fields the offsets carray
  # checks when it is built (ext/ca_kernel_iterator.c), as an extension
  # sees it; the bytes after them are one opaque array.
  def test_the_iter_state_layout_an_extension_sees
    l = H.iter_state_layout
    w = l[:size_t_bytes]
    assert_equal CArray.new(CA_SIZE, [1]).bytes, w
    r = CArray::RANK_MAX
    head = ((2 + r + w - 1) / w) * w
    want = { slab_ndim: 0, outer_ndim: 1, outer_axes: 2, slab_elements: head,
             slab_dims: head + w, slab_strides: head + w * (1 + r),
             slab_mask_strides: head + w * (1 + 2 * r),
             outer_dims: head + w * (1 + 3 * r),
             _carray_private: head + w * (1 + 4 * r) }
    want.each { |f, off| assert_equal off, l[f], f.to_s }
    assert_equal l[:_carray_private], l[:frozen_size]
    assert_equal 6144, l[:state_size]
    assert_equal l[:state_size], l[:size]
    assert_equal 544, l[:frozen_size] if w == 8
  end

end
