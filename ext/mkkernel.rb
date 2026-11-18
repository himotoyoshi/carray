# ----------------------------------------------------------------------------
#
#  mkkernel.rb -- code generator for kernel_iterator-based reduction kernels
#
#  Sibling generator to mkmath.rb, but targeting the Phase D kernel_iterator
#  surface instead of the legacy eager-materialise operators.  Clean slate:
#  no dependency on carray_config.h, no complex/long-double remnants, no
#  per-cell fetch/store template.
#
#  The DSL describes a kernel once -- per-cell init + reduce expression --
#  and the generator emits:
#    1. one native helper per source data_type using CA_SLAB_REDUCE_T(T_LOAD, ...)
#    2. a dispatcher that switches on ca->data_type
#    3. an optional fallback path for non-standard source data_types
#    4. an Init_carray_kernels() that registers each kernel as a method
#       on rb_cCArray
#
#  Output is on stdout (mkmath.rb convention).  extconf.rb regenerates the
#  .c when this file is touched.
#
#  Usage:
#
#    cd ext && ruby mkkernel.rb > carray_kernels.c
#
#  Adding a new reduction kernel:
#
#    MkKernel.reduce :prod,
#      init:        "1",
#      reduce:      "acc *= v",
#      source:      MkKernel::ALL_NUMERIC,
#      output:      :f64,                # or :preserve (= source data_type)
#      ruby_scalar: :rb_float_new,       # or :auto (derive from output)
#      fallback:    :wrap_to_f64         # or :raise (default)
#
#  ----------------------------------------------------------------------------

require "stringio"

module MkKernel
  # Per-source-data_type attributes used during code emission.  Covers the
  # full numeric span of CArray (CA_BOOLEAN is reduction-special and
  # CA_CMPLX* / CA_OBJECT / CA_FIXLEN are deferred to future dialects).
  # `num2c` is the Ruby VALUE -> C type conversion macro used by
  # value_arg: dispatchers (CF.1) to cast a positional Ruby argument to
  # the kernel's T_IN type.  Signed integers use NUM2LL, unsigned
  # NUM2ULL, floats NUM2DBL, with the dispatcher adding the per-type cast.
  # `c` of a multi-byte type is its unaligned typedef from carray.h
  # (ca_u_float64_t): a view's cells may sit at any byte, and a kernel
  # reads them through `c *`.
  DTYPES = {
    i8:  { c: "int8_t",   ca: "CA_INT8",    ruby: "LL2NUM",  num2c: "NUM2LL",
           limit_hi: "INT8_MAX",   limit_lo: "INT8_MIN" },
    u8:  { c: "uint8_t",  ca: "CA_UINT8",   ruby: "ULL2NUM", num2c: "NUM2ULL",
           limit_hi: "UINT8_MAX",  limit_lo: "0" },
    i16: { c: "ca_u_int16_t",  ca: "CA_INT16",   ruby: "LL2NUM",  num2c: "NUM2LL",
           limit_hi: "INT16_MAX",  limit_lo: "INT16_MIN" },
    u16: { c: "ca_u_uint16_t", ca: "CA_UINT16",  ruby: "ULL2NUM", num2c: "NUM2ULL",
           limit_hi: "UINT16_MAX", limit_lo: "0" },
    i32: { c: "ca_u_int32_t",  ca: "CA_INT32",   ruby: "LL2NUM",  num2c: "NUM2LL",
           limit_hi: "INT32_MAX",  limit_lo: "INT32_MIN" },
    u32: { c: "ca_u_uint32_t", ca: "CA_UINT32",  ruby: "ULL2NUM", num2c: "NUM2ULL",
           limit_hi: "UINT32_MAX", limit_lo: "0" },
    i64: { c: "ca_u_int64_t",  ca: "CA_INT64",   ruby: "LL2NUM",  num2c: "NUM2LL",
           limit_hi: "INT64_MAX",  limit_lo: "INT64_MIN" },
    u64: { c: "ca_u_uint64_t", ca: "CA_UINT64",  ruby: "ULL2NUM", num2c: "NUM2ULL",
           limit_hi: "UINT64_MAX", limit_lo: "0" },
    f32: { c: "ca_u_float32_t",    ca: "CA_FLOAT32", ruby: "rb_float_new", num2c: "NUM2DBL",
           limit_hi: "INFINITY",   limit_lo: "-INFINITY" },
    f64: { c: "ca_u_float64_t",   ca: "CA_FLOAT64", ruby: "rb_float_new", num2c: "NUM2DBL",
           limit_hi: "INFINITY",   limit_lo: "-INFINITY" },
    # E.6a (2026-06-03): boolean as a first-class source DTYPE.
    # Intentionally NOT included in ALL_NUMERIC -- kernels opt boolean in
    # explicitly via `source: [..., :bool]` (with a `bool:` body entry
    # since the :numeric family alias does not match :bool).  Boolean
    # participates in arithmetic / reduction / scan / sort / argmin as its
    # 0/1 numeric storage, always returning a numeric result (never bool);
    # the boolean-returning reductions are the logical family all / any /
    # none.  The value-reductions (sum / prod / min / max / minmax / cum*)
    # emit u64 output, the ratio ones (mean / variance / stddev) f64.
    # limit_hi/lo (1 / 0) are the correct extrema for the bounded 0/1
    # domain, so min/max init reuse them directly.
    bool: { c: "boolean8_t", ca: "CA_BOOLEAN", ruby: "INT2NUM",
            limit_hi: "1",   limit_lo: "0" },
    # SO.1 (2026-06-04): ca_size_t output data_type for sort_index_ki etc.
    # CA_SIZE = CA_INT64 on 64-bit, CA_INT32 on 32-bit (platform-dependent).
    # Used as the output data_type of position-returning kernels (= :sort kind).
    # Intentionally NOT in ALL_NUMERIC -- only sort family uses it as output.
    ca_size: { c: "ca_size_t", ca: "CA_SIZE", ruby: "SIZE2NUM",
               limit_hi: "0", limit_lo: "0" },   # limits unused for sort
    # ----- P.5b.1 (mkmath retarget B1): math family DTYPE extensions ------
    # `MkKernel.monop` / `.binop` / `.moncmp` / `.bincmp` emit eager-style
    # kernels matching the existing mkmath calling convention.  For full
    # CA_NTYPE coverage parity with mkmath, mkkernel needs to know the
    # complex and object data_types too.  These entries are NOT included in
    # ALL_NUMERIC; pick up via MATH_TYPES / MATH_NUMERIC aliases.
    cmplx64:  { c: "ca_u_cmplx64_t",  ca: "CA_CMPLX64",  ruby: "CC2NUM",
                num2c: "NUM2CC",  limit_hi: "0", limit_lo: "0" },
    cmplx128: { c: "ca_u_cmplx128_t", ca: "CA_CMPLX128", ruby: "CC2NUM",
                num2c: "NUM2CC",  limit_hi: "0", limit_lo: "0" },
    object:   { c: "VALUE",           ca: "CA_OBJECT",   ruby: "(VALUE)",
                num2c: "(VALUE)", limit_hi: "0", limit_lo: "0" },
    # P.5b.4: fixlen for bincmp (= match, eq/ne/gt/lt/ge/le against
    # fixed-byte strings).  The c: type is `char` because fixlen kernels
    # operate on raw byte pointers with explicit `b1` byte-width.  Opt-in
    # via explicit `source: [..., :fixlen]` in bincmp declarations.
    fixlen:   { c: "char",       ca: "CA_FIXLEN",   ruby: "(VALUE)",
                num2c: "(VALUE)", limit_hi: "0", limit_lo: "0" },
  }.freeze

  # Convenience aliases for kernel source: lists.
  ALL_NUMERIC    = %i[i8 u8 i16 u16 i32 u32 i64 u64 f32 f64].freeze
  FLOAT_DTYPES   = %i[f32 f64].freeze
  INT_DTYPES     = %i[i8 u8 i16 u16 i32 u32 i64 u64].freeze

  CMPLX_DTYPES   = %i[cmplx64 cmplx128].freeze
  # MATH_TYPES = bool + numeric + complex + object (= union of mkmath
  # ALL/BOOL/CMPLX/OBJ_TYPES), the default coverage of the math family.
  MATH_TYPES     = (ALL_NUMERIC + CMPLX_DTYPES + [:bool, :object]).freeze
  MATH_NUMERIC   = (ALL_NUMERIC + CMPLX_DTYPES).freeze

  # Fine-grained data_type subsets used by some monop/monfunc declarations.
  SINT_DTYPES        = %i[i8 i16 i32 i64].freeze       # signed integers
  UINT_DTYPES        = %i[u8 u16 u32 u64].freeze       # unsigned integers
  SINT_SMALL_DTYPES  = %i[i8 i16 i32].freeze           # signed <= 32 bit
  SINT64_DTYPES      = [:i64].freeze                   # signed 64 bit only
  BOOL_DTYPES        = [:bool].freeze
  OBJECT_DTYPES      = [:object].freeze

  # OBJ_FLOAT_MATH helper (port of mkmath's OBJ_FLOAT_MATH).  Generates
  # a CA_OBJECT-branch expression that special-cases Float / Integer /
  # Rational by computing in C, and falls back to `rb_funcall(elem,
  # fallback_method)` for other element types.  Used by monfunc
  # declarations (sqrt/exp/log/sin/...) for the :object data_type variant.
  # `<v>` in `double_expr` is replaced with `NUM2DBL(_obj_arg)`.
  def self.obj_float_math(double_expr, fallback_method)
    body = double_expr.gsub('<v>', 'NUM2DBL(_obj_arg)')
    fb = fallback_method.inspect
    <<~SNIPPET
      {
        VALUE _obj_arg = (#1);
        if (RB_FLOAT_TYPE_P(_obj_arg) || RB_INTEGER_TYPE_P(_obj_arg) || RB_TYPE_P(_obj_arg, T_RATIONAL)) {
          (#2) = DBL2NUM(#{body});
        } else {
          (#2) = rb_funcall(_obj_arg, rb_intern(#{fb}), 0);
        }
      }
    SNIPPET
  end

  # Complex libm comes in two widths: `csqrt` takes a `double _Complex`,
  # `csqrtf` a `float _Complex`.  A body written with only the double-
  # taking name still compiles for a cmplx64 cell, because the cell
  # widens on the way in and rounds on the way out -- so the kernel
  # computes at cmplx128 whatever the array said it was, and the `+ - *`
  # kernels beside it stay narrow.  This builds the two expr entries that
  # hold each complex data_type at its own width.
  #
  # In `body`, `<f>` marks each spot the `f` suffix belongs and `<t>` a
  # real scalar of the matching width:
  #
  #   cmplx_widths("(#2) = csqrt<f>(#1);")
  #   cmplx_widths("{ <t> _r = creal<f>(#1); ... }")
  #
  # Returns array-keyed entries, so merge it into an expr Hash that
  # carries the other families:
  #
  #   expr: { float: "...", object: "..." }.merge(cmplx_widths("..."))
  def self.cmplx_widths(body)
    {
      [:cmplx64]  => at_width(body, "f", "float"),
      [:cmplx128] => at_width(body, "", "double"),
    }
  end

  # The same split for the real families, and for the same reason: `sin`
  # takes a double, so an f32 cell widens on the way in and rounds on the
  # way out.  Use it in place of a `float:` entry whenever the body calls
  # a libm function that has an `f` variant.
  #
  #   expr: { object: "..." }.merge(float_widths("(#2) = sin<f>(#1);"))
  #
  # Not every double-taking call wants this.  `fabs`, `fmin` / `fmax`,
  # `ceil` / `floor` / `trunc` / `round` and the `isnan` family are exact
  # on a float either way.
  def self.float_widths(body)
    {
      [:f32] => at_width(body, "f", "float"),
      [:f64] => at_width(body, "", "double"),
    }
  end

  # A power body: the exponents -2 .. 4 take at most two roundings
  # (x * x, x * x * x, (x * x) * (x * x), 1 / x, 1 / (x * x)), the rest go
  # to `general`.  The Integer exponent kernel (ext/ca_op_ipower.c) takes
  # the same ones, so an exponent answers alike as a scalar and as an array.
  def self.pow_short(general)
    "(#3) = (#2) == 2 ? (#1) * (#1) : (#2) == 3 ? (#1) * (#1) * (#1) : " \
    "(#2) == 4 ? ((#1) * (#1)) * ((#1) * (#1)) : (#2) == 1 ? (#1) : " \
    "(#2) == 0 ? 1 : (#2) == -1 ? 1 / (#1) : (#2) == -2 ? 1 / ((#1) * (#1)) : " \
    "#{general};"
  end

  # Substitute the width markers in a kernel body.
  def self.at_width(body, suffix, real_type)
    body.gsub("<f>", suffix).gsub("<t>", real_type)
  end

  # CA_NTYPE order from ext/carray.h.  Drives the per-data_type table layout
  # for eager-style monop/binop tables `ca_<form>_<name>[CA_NTYPE]`.
  # `:reserved` slots emit `ca_<form>_not_implement` (= retired holes
  # CA_FLOAT128 / CA_CMPLX256).
  # `:fixlen_slot` is the CA_FIXLEN = 0 slot (placeholder).  When a
  # kernel declares `:fixlen` in `source:`, the table emits its symbol
  # in this slot.  Otherwise the slot is `*_not_implement`.
  CA_NTYPE_ORDER = [
    :fixlen_slot,    # CA_FIXLEN = 0
    :bool,           # CA_BOOLEAN = 1
    :i8, :u8, :i16, :u16, :i32, :u32, :i64, :u64,   # 2..9
    :f32, :f64,      # 10, 11
    :reserved,       # CA_FLOAT128 = 12 (retired)
    :cmplx64, :cmplx128,                            # 13, 14
    :reserved,       # CA_CMPLX256 = 15 (retired)
    :object,         # CA_OBJECT = 16
  ].freeze

  # Returns the C expression for the per-data_type default epsilon, used by
  # search-family kernels for fuzzy float comparison.  Integer data_types get
  # "0" so eps is effectively ignored (exact equality semantics).  Float
  # data_types get FLT_EPSILON / DBL_EPSILON from <float.h> (legacy convention
  # `defeps * fabs(val)`, S.3 PROPOSAL_SEARCH_AXIS).
  def self.eps_default_for(src)
    case src
    when :f32, :cmplx64  then "FLT_EPSILON"
    when :f64, :cmplx128 then "DBL_EPSILON"
    else            "0"
    end
  end

  def self.float_data_type?(src)
    FLOAT_DTYPES.include?(src)
  end
  SIGNED_NUMERIC = %i[i8 i16 i32 i64 f32 f64].freeze

  KERNELS = []

  # P.5b.5: Arbitrary C code injected at the top of the generated
  # carray_kernels.c, after the standard `#include` block but before
  # the first kernel.  Used for shared macros that multiple kernels
  # reference (e.g. op_powi for the `power` binop).
  HEADER_BLOCKS = []
  def self.header_block(code)
    HEADER_BLOCKS << code
  end

  # ---- DSL ----------------------------------------------------------------

  # Register a reduction kernel.
  #
  # Two forms accepted (the second is a backward-compatibility sugar over
  # the first):
  #
  #   ----- Multi-state form (canonical) -----
  #     state:       { acc: :acc_type, cnt: :int64_t },   # state vars + types
  #     init:        { acc: "0",       cnt: "0" },         # init expressions
  #     reduce:      "acc += v; cnt++",                    # per-cell statement
  #     finish:      "cnt ? acc / (T_OUT) cnt : 0.0",      # post-fold expression
  #
  #   ----- Single-acc form (sugar) -----
  #     init:   "0",            # treated as state: { acc: :acc_type }, init: { acc: "0" }
  #     reduce: "acc += v",     # statement, runs against the implicit `acc`
  #                             # finish defaults to "acc"
  #
  # State variable types: `:acc_type` resolves to T_OUT (the output data_type's
  # C type), `:load_type` resolves to T_LOAD (the source data_type's C type).
  # Any other symbol (`:int64_t`, `:double`, ...) is emitted literally.
  #
  # The first state variable (by insertion order) is the one passed to
  # the CA_SLAB_REDUCE_T macro as its accumulator argument; remaining
  # state vars are declared and initialised by the caller before the
  # macro call.  Convention is to name the first var `acc`, but any
  # name works -- e.g., argmin uses `best_v` as the first var and
  # `best_i` as the secondary (= it's `best_v` that the macro initialises).
  #
  # Inside the REDUCE expression, an implicit `idx` (ca_size_t) variable
  # holds the flat slab-row-major index of the current cell.  Useful for
  # position-sensitive reductions (argmin/argmax).
  # mask_policy: controls how the kernel propagates the input mask to
  # the output cell.  Possible values:
  #   nil          - default: never mask the output (= current behavior).
  #                  All-masked slabs return the accumulator's INIT value
  #                  (= 0 for sum, INFINITY for min, etc.).
  #   :strict      - any masked input cell -> output cell UNDEF
  #                  (NaN-propagation semantics).
  #   :all_masked  - output cell UNDEF only if every input cell is masked.
  #                  Matches stat_proc's `min_count = elements - 1` mode
  #                  (= "produce a value as long as one valid cell exists").
  #   :min_count   - runtime-parameterised: kernel accepts :min_count (Integer)
  #                  and :fill_value options.  Default (no opt or
  #                  min_count: 0) behaves like :all_masked (= legacy
  #                  default).  With min_count: K (K > 0), output cell
  #                  is UNDEF when valid_cnt < K (= "need K valid cells").
  #                  :fill_value substitutes for UNDEF in the result.
  #                  This is the mode required by Phase E migration of
  #                  legacy rb_ca_sum / mean / variance etc.
  #
  # When mask_policy is set, the generator:
  #   - uses CA_SLAB_REDUCE_T_EX so the kernel sees masked_cnt
  #   - lazily allocates an output mask buffer on the first UNDEF cell
  #   - writes the mask bit for the offending output cell
  #   - returns Object::UNDEF for the full-reduction case when the
  #     single output cell is masked, instead of the Ruby scalar.
  # value_arg: (CF.1, count family) -- accept one positional Ruby argument
  # at runtime and bind it to the kernel as a C variable named `value_arg`
  # of type T_IN (the source data_type's C type, per Q5 sparring confirmed).
  #
  # DSL:
  #   value_arg: { target: :T_IN }    # current only supported form
  #
  # Generator effects:
  #   - Native helper signature gains `, T_IN value_arg` at the tail
  #     (after min_count if mask_policy is :min_count).
  #   - Dispatcher pops argv[0] as `rval` BEFORE option parsing, then
  #     casts via DTYPES[src][:num2c] inside each per-src switch case.
  #   - The reduce: body can reference `value_arg` as a plain C identifier.
  #
  # array_arg: (W.1, weighted reduction family) -- accept one positional
  # Ruby CArray argument at runtime as a same-shape second operand
  # (= "weights" for wsum/wmean, future wvariance/wstddev).  Walked in
  # lockstep with the source slab via the CA_SLAB_REDUCE_ARRAY_T_EX
  # macro, exposing the cell value as `w` in the REDUCE expression
  # (alongside `v` for the source cell).
  #
  # DSL:
  #   array_arg: {
  #     name:  :weights,            # informative name (= error msg / docs)
  #     data_type: :promote,        # weights materialized at the f64 computation
  #                                 # type and read as `double` (so a float weight
  #                                 # against an int source is not truncated).
  #                                 # :match_source (legacy) reads the weight at
  #                                 # the source type -- wrong for fractional
  #                                 # weights, kept only for DSL forward-compat.
  #     shape: :rev5_strict,        # W-A1 scalar / W-A4 shape of the reduced axes /
  #                                 # W-A3 self.shape (:match_source = W-A3 only)
  #     mask:  :overlay,            # weights.mask OR'd into self.mask before
  #                                 # kernel call (= legacy parity, Q3 (A))
  #   }
  #
  # Generator effects:
  #   - Native helper signature gains `, CArray *cw` BEFORE the per-src
  #     value_arg / min_count parameters.
  #   - Dispatcher pops argv[0] as weights CArray (rb_ca_wrap_readonly to the
  #     weight storage type = f64 for :promote, ca_check_same_shape, optional
  #     mask overlay, ca_attach), then calls the native helper.
  #   - The reduce: body binds BOTH `v` (source cell, type T_IN) AND `w`
  #     (weights cell, weight storage type = double for :promote) — e.g.
  #     `acc += (double) v * (double) w` for wsum.  The weight cell C type is
  #     the CA_SLAB_REDUCE_ARRAY_T_EX second type param (T_W), decoupled from T.
  #
  # Incompatibilities:
  #   - array_arg + value_arg in the same kernel is rejected (no
  #     customer demand; sparring round 1 confirms wsum/wmean only).
  def self.reduce(name, source:, output:, init: nil,
                  reduce: nil, state: nil, finish: nil,
                  ruby_scalar: :auto, fallback: :raise,
                  mask_policy: nil, value_arg: nil, array_arg: nil,
                  semantics: :fiber_local,
                  public_method: nil, bind_ruby: false,
                  smoke: false,
                  reduction_kind: :none,
                  no_simd_src: nil,
                  fixlen: nil,
                  face_gate: nil,
                  object_escape: nil,
                  integer_total: nil,
                  bool_as: nil,
                  identity_on_empty: false,
                  all_nan_result: nil,
                  undefined_if: nil,
                  # settled: a C expression over `acc` that is true once no
                  # further cell can change the result (any: "acc", all:
                  # "!acc").  The slab walk then stops at the first block
                  # where it holds (CA_SLAB_REDUCE_T_SETTLE).  Only for a
                  # single-accumulator reduction without mask_policy.
                  settled: nil,
                  outputs: 1,
                  # Two-pass centred algorithm (variance / stddev family).
                  # When algorithm: :two_pass_centred is set, `state / init /
                  # reduce / finish` are ignored -- a dedicated emitter
                  # walks each slab twice (Pass 1: Σx -> mean, Pass 2:
                  # Σ(x-mean)² -> M2) and produces variance = M2/divisor,
                  # optionally sqrt-clamped for stddev.  Both passes reuse
                  # the existing SL.1.1 CA_SLAB_REDUCE_T_PLUS_EX macro so
                  # SIMD :plus reduction license carries over.  Cancellation-
                  # free even at absolute values >= 1e6 (= the one-pass
                  # Σx² - (Σx)²/n form loses relative precision there and
                  # drops the sign for >= 1e8; two-pass centred stays at
                  # ε-close over the entire f64 range).  Reference:
                  # devel/PROPOSAL_VARIANCE_STABLE_KERNEL.md.
                  # state_from_slab_size: [:cnt, ...]
                  #   Names of state vars whose per-cell increment in REDUCE
                  #   is equivalent to `st.slab_elements - masked_cnt` at
                  #   the end of a slab walk.  Opting in lets the 8-way
                  #   emit path skip the per-cell increment (which can't
                  #   ride the 8-way fixed op) and derive the final value
                  #   outside the loop.  Currently used only by :mean
                  #   ({acc, cnt} where cnt++ per non-masked cell).
                  state_from_slab_size: nil,
                  algorithm: nil,
                  # Two-pass options:
                  #   divisor: :n          -> population (variancep/stddevp)
                  #   divisor: :n_minus_1  -> sample     (variance/stddev)
                  divisor: nil,
                  # Output transform after variance computation.
                  #   nil          -> variance (identity)
                  #   :sqrt_clamp  -> sqrt(fmax(variance, 0.0))  (stddev)
                  # fmax defends against tiny negative values from Pass 2's
                  # SIMD lane reassociation on constant / near-constant slabs.
                  output_transform: nil)
    raise "reduce: unknown semantics #{semantics} (expected :fiber_local or :view_flat)" \
      unless %i[fiber_local view_flat].include?(semantics)
    # face_gate: :strip descends an ORDERABLE Face to its storage at dispatch
    # entry (shared with the sort family gate), so order-structure reductions
    # (min/max/min_index/max_index) run the numeric comparison path instead of
    # the surface-fixlen memcmp branch.  Only order-structure kernels opt in;
    # arithmetic reductions (sum/mean/variance) keep the fixlen gate closed.
    # :strip  -- position-returning kernels (min_index/max_index): descend
    #            only, output (an axis-local index) needs no re-lift.
    # :relift -- value-returning kernels (min/max): descend, then re-lift the
    #            output back into the Face -- a full-reduction scalar via the
    #            registered storage_to_element hook, a per-axis CArray via
    #            ca_face_relift_entity (carries the subclass tail, e.g. unit).
    raise "reduce: unknown face_gate #{face_gate} (expected nil, :strip, or :relift)" \
      unless [nil, :strip, :relift].include?(face_gate)
    # object_escape: a Symbol naming a Ruby instance method that handles the
    # CA_OBJECT case.  The generated dispatcher intercepts CA_OBJECT source at
    # entry and forwards argc/argv verbatim to that method (= runtime.rb
    # composition), so :object need NOT appear in source:.  Used where a
    # dedicated :object kernel branch is not worth it (weighted reductions:
    # weight-coerce vs CA_OBJECT integration is cleaner as (w*self).sum in Ruby).
    if object_escape
      raise "#{name}: object_escape must be a Symbol" unless object_escape.is_a?(Symbol)
      raise "#{name}: object_escape and source: :object are mutually exclusive" \
        if source.include?(:object)
    end
    # integer_total: the name of a kernel that folds an integer array in
    # int64 / uint64, wrapping.  The generated dispatcher sends an integer
    # array to ca_integer_total (carray_integer_total.c), which answers with
    # that exact integer total where it is in range and with this kernel's
    # float64 total where it is not.
    if integer_total
      raise "#{name}: integer_total must be a Symbol" unless integer_total.is_a?(Symbol)
    end
    # bool_as: the data type a boolean array is read as at the dispatcher
    # entry (its 0/1 cells, mask kept), for a kernel whose source list has
    # no :bool body.  The answer is then the one that data type gives.
    if bool_as
      raise "#{name}: bool_as must be a source data_type" unless source.include?(bool_as)
      raise "#{name}: bool_as and source: :bool are mutually exclusive" if source.include?(:bool)
    end
    raise "duplicate kernel #{name}" if KERNELS.any? { |k| k[:name] == name }
    source.each do |s|
      raise "unknown source data_type #{s}" unless DTYPES.key?(s)
    end
    raise "unknown output #{output}" unless output == :preserve || DTYPES.key?(output) || output.is_a?(Hash)
    raise "unknown fallback #{fallback}" unless %i[raise wrap_to_f64].include?(fallback)
    raise "unknown mask_policy #{mask_policy}" unless [nil, :strict, :all_masked, :min_count].include?(mask_policy)
    # ERI.0: identity_on_empty makes empty / all-masked slabs emit the
    # reduction identity (= acc_init via finish: "acc") instead of UNDEF,
    # for the default min_count (< 0).  Only meaningful for :min_count
    # kernels whose finish returns the accumulator unchanged (sum/prod/
    # count/accumulate/wsum) -- NOT ratio kernels (mean/variance) whose
    # finish divides (0/0 must stay UNDEF).
    if identity_on_empty
      raise "#{name}: identity_on_empty requires mask_policy: :min_count" \
        unless mask_policy == :min_count
      # Structural guard: finish must return the accumulator unchanged, so
      # empty / all-masked (acc == acc_init) yields the identity.  Single-
      # accumulator kernels (state omitted = sugar, or a 1-entry state Hash)
      # satisfy this; multi-state ratio kernels (mean {acc,cnt} / variance
      # {acc,sumsq,cnt} / wmean {sum,den}) and multi-output (minmax) divide
      # or combine in finish and MUST stay UNDEF on empty (0/0 undefined).
      # An outputs: 2 kernel whose finish hands each state back as it is
      # (sum_parts) also qualifies; its author says so by giving
      # identity_on_empty, which minmax does not.
      single_acc = state.nil? || (state.is_a?(Hash) && state.size == 1)
      raise "#{name}: identity_on_empty requires a single-accumulator reduction (sum/prod/count/accumulate/wsum) or an outputs: 2 one whose finish hands its states back; mean/variance/wmean/minmax are excluded" \
        unless (single_acc && outputs == 1) || outputs == 2
    end
    if settled
      raise "#{name}: settled requires a single-accumulator reduction without mask_policy, value_arg or array_arg" \
        unless state.nil? && mask_policy.nil? && value_arg.nil? && array_arg.nil? && outputs == 1
    end
    # SL.1.0: reduction_kind: licenses a SIMD-friendly contig-branch macro
    # variant (CA_SLAB_REDUCE_T_{PLUS,MIN,MAX,STAR,VAR}_EX).  default
    # :none keeps the existing CA_SLAB_REDUCE_T_EX path (= unchanged
    # behavior for argmin/argmax/any/all/etc).  Multi-acc variants pass
    # a Hash (= variance: { sum: :plus, sumsq: :plus, cnt: :induction }).
    # See PROPOSAL_REDUCTION_SIMD_LICENSE §2.3.
    unless reduction_kind == :none ||
           %i[plus min max star induction].include?(reduction_kind) ||
           reduction_kind.is_a?(Hash)
      raise "#{name}: unknown reduction_kind #{reduction_kind.inspect} " \
            "(expected :none, :plus, :min, :max, :star, :induction, or Hash)"
    end
    if reduction_kind.is_a?(Hash)
      reduction_kind.each do |k, v|
        unless %i[plus min max star induction none].include?(v)
          raise "#{name}: reduction_kind[#{k.inspect}] = #{v.inspect} invalid"
        end
      end
    end
    # all_nan_result: what an extreme-value reduction answers when every
    # contributing cell was NaN.  The `(v < acc) ? v : acc` reduce body is
    # false for NaN, so acc is never updated and the init (+/-INFINITY)
    # leaks out as the answer -- a value that is neither the minimum of
    # anything nor a missing marker, and indistinguishable from data that
    # genuinely held only +INFINITY.
    #
    #   :nan   -- answer NaN (C99 fmin folded: a lone non-NaN wins, two
    #             NaNs give NaN).  For kernels whose output can hold it.
    #   :undef -- answer UNDEF, by folding into the mask_policy trigger.
    #             For kernels whose output is a position (argmin family):
    #             an integer output cannot hold NaN, and index 0 would be
    #             a lie about where the minimum is.
    #
    # Only the float srcs act on it; integers and boolean have no NaN and
    # their init is a legitimate value.
    unless all_nan_result.nil? || %i[nan undef].include?(all_nan_result)
      raise "#{name}: all_nan_result #{all_nan_result.inspect} invalid " \
            "(expected :nan, :undef, or nil)"
    end
    if all_nan_result == :undef && mask_policy.nil?
      raise "#{name}: all_nan_result: :undef needs a mask_policy " \
            "(UNDEF is written through the mask_policy trigger)"
    end
    # undefined_if: a C expression over the state that, when true for a
    # slab, leaves the answer undefined though cells contributed -- wmean's
    # weights summing to 0, whose quotient has no value.  It is folded into
    # the mask_policy trigger, so the cell is UNDEF (or fill_value).
    if undefined_if && mask_policy.nil?
      raise "#{name}: undefined_if needs a mask_policy " \
            "(UNDEF is written through the mask_policy trigger)"
    end
    if value_arg
      raise "#{name}: value_arg must be a Hash" unless value_arg.is_a?(Hash)
      raise "#{name}: value_arg: target must be :T_IN" unless value_arg[:target] == :T_IN
    end

    # CA_FIXLEN reduce path.  A fixlen cell is a runtime-width byte blob
    # with no scalar C type, so it can't ride CA_SLAB_REDUCE_T (typed on
    # `sizeof(T)`).  `fixlen:` opts a reduce kernel into a bespoke slab walk
    # (emit_reduce_native_fixlen) that orders cells by memcmp -- the same
    # lexicographic total order the sort family gives CA_FIXLEN.  The value
    # selects direction (:min / :max) and output kind:
    #   :min / :max       -> extremum blob, output data_type = CA_FIXLEN
    #   :argmin / :argmax -> position of the extremum, output i64
    #   :count_equal      -> how many cells memcmp-equal value_arg, output i64
    # Author must also list :fixlen in source: (parallel to how :object
    # opts in via source: + an :object body).
    #
    # :count_equal is the one mode that takes a value_arg, and takes it as a
    # byte blob rather than a scalar: the dispatcher packs the query with
    # rb_ca_obj2ptr into a ca->bytes buffer, the same way the search family
    # already does for a fixlen query (which is what makes a short query
    # NUL-pad to the cell width instead of never matching).
    if fixlen
      unless %i[min max argmin argmax count_equal].include?(fixlen)
        raise "#{name}: fixlen: must be :min / :max / :argmin / :argmax / :count_equal (got #{fixlen.inspect})"
      end
      raise "#{name}: fixlen: requires :fixlen in source:" unless source.include?(:fixlen)
      raise "#{name}: fixlen: requires mask_policy: :min_count" unless mask_policy == :min_count
      raise "#{name}: fixlen: requires outputs: 1" unless outputs == 1
      raise "#{name}: fixlen: does not support array_arg" if array_arg
      if value_arg && fixlen != :count_equal
        raise "#{name}: fixlen: only :count_equal takes a value_arg"
      end
      if fixlen == :count_equal && !value_arg
        raise "#{name}: fixlen: :count_equal requires value_arg"
      end
    elsif source.include?(:fixlen)
      raise "#{name}: source includes :fixlen but no fixlen: spec given"
    end

    # FM.1 (PROPOSAL_FUSED_MINMAX): multi-output reduce (= fused minmax etc).
    # outputs: 2 is the only non-default form supported.  Compatibility gates:
    #   - finish must be Hash with exactly 2 entries (e.g. {min: "lo", max: "hi"})
    #     — the Hash keys are informational only (= used as Ruby return-shape
    #     placeholders); the values are the per-output finish expressions.
    #   - mask_policy: nil for FM.1.0; mask propagation to multi-output added
    #     in FM.1.5.
    #   - value_arg / array_arg / view_flat: rejected in FM.1.0 (= no demand,
    #     scope creep avoidance per PROPOSAL §2.2).
    #   - reduction_kind: must be :none (= multi-output uses
    #     CA_SLAB_REDUCE_T_EX baseline, SIMD license per reduction is future
    #     work — proposal §8.3).
    raise "#{name}: outputs must be Integer 1 or 2 (got #{outputs.inspect})" \
      unless outputs.is_a?(Integer) && (1..2).include?(outputs)
    if outputs == 2
      raise "#{name}: outputs: 2 requires finish: Hash with exactly 2 entries" \
        unless finish.is_a?(Hash) && finish.size == 2
      raise "#{name}: outputs: 2 with mask_policy supports only nil or :min_count (FM.1.5)" \
        unless [nil, :min_count].include?(mask_policy)
      raise "#{name}: outputs: 2 currently does not support value_arg / array_arg (FM.1.0)" \
        if value_arg || array_arg
      raise "#{name}: outputs: 2 requires semantics: :fiber_local (FM.1.0)" \
        unless semantics == :fiber_local
      # A Hash of :plus states licenses the loop interchange along a
      # non-innermost axis (emit_reduce_native_multi).
      raise "#{name}: outputs: 2 requires reduction_kind: :none, or a Hash of :plus states" \
        unless reduction_kind == :none ||
               (reduction_kind.is_a?(Hash) && reduction_kind.values.all?(:plus))
    end
    if array_arg
      raise "#{name}: array_arg must be a Hash" unless array_arg.is_a?(Hash)
      raise "#{name}: array_arg: name is required" unless array_arg[:name]
      # data_type: :promote (= weights materialized at the kernel's f64
      # computation type, read as `double` in the body) decouples the weight
      # cell C type from the source cell C type.  This is the correct form:
      # the reduce body computes `(double) v * (double) w`, so a float weight
      # against an int source must not be truncated to the source type.
      # :match_source (legacy) reads the weight at the source type -- kept only
      # for forward-compat in the DSL grammar (no production kernel uses it).
      # :int64 reads the weight as an int64 (the integer fold behind wsum).
      raise "#{name}: array_arg: data_type must be :promote, :int64 or :match_source" \
        unless [:promote, :int64, :match_source].include?(array_arg[:data_type])
      # PROPOSAL_REDUCTION_PER_FIBER_AUX_OPERAND rev1: shape acceptance expanded
      # to W-A1 (scalar) / W-A4 (shape of the reduced axes) / W-A3 (self.shape).
      # :match_source = legacy W-A3 only (kept for forward-compat in DSL).
      # :rev5_strict = W-A1 + W-A4 + W-A3 acceptance (= new default for wsum/wmean).
      raise "#{name}: array_arg: shape must be :match_source or :rev5_strict" \
        unless [:match_source, :rev5_strict].include?(array_arg[:shape])
      raise "#{name}: array_arg: mask must be :overlay (W.1 MVP)" \
        unless array_arg[:mask] == :overlay
      raise "#{name}: array_arg + value_arg in same kernel is not supported (W.1 MVP)" \
        if value_arg
      raise "#{name}: array_arg + :wrap_to_f64 fallback is not supported (W.1 MVP); use :raise" \
        if fallback == :wrap_to_f64
    end

    # algorithm: :two_pass_centred is a self-contained emit path.  state /
    # init / reduce / finish / reduction_kind are supplied internally; any
    # user-supplied values are ignored.  Validate the algorithm-specific
    # kwargs instead.
    if algorithm
      raise "#{name}: algorithm must be :two_pass_centred (got #{algorithm.inspect})" \
        unless algorithm == :two_pass_centred
      raise "#{name}: two_pass_centred requires divisor: :n or :n_minus_1 (got #{divisor.inspect})" \
        unless [:n, :n_minus_1].include?(divisor)
      raise "#{name}: two_pass_centred output_transform must be nil or :sqrt_clamp (got #{output_transform.inspect})" \
        unless [nil, :sqrt_clamp].include?(output_transform)
      raise "#{name}: two_pass_centred is incompatible with array_arg / value_arg / outputs>1 / view_flat / fixlen" \
        if array_arg || value_arg || outputs != 1 || semantics != :fiber_local || fixlen
      # Neutralize downstream pipeline fields.
      state           = { acc: :acc_type }
      init            = { acc: "0" }
      finish          = "acc"
      reduce        ||= "acc += v"
      reduction_kind  = :none
    end

    # Normalise to multi-state form.
    if state.nil?
      # Single-acc sugar: init is a String (or Hash for per-family),
      # no finish.
      raise "#{name}: when state: is omitted, init: must be a String or Hash" \
        unless init.is_a?(String) || init.is_a?(Hash)
      raise "#{name}: finish: not allowed in single-acc form" if finish
      state  = { acc: :acc_type }
      init   = { acc: init }
      finish = "acc"
    else
      raise "#{name}: state must be a Hash"                if !state.is_a?(Hash)
      raise "#{name}: state must be non-empty"             if state.empty?
      raise "#{name}: init must be a Hash"                 if !init.is_a?(Hash)
      raise "#{name}: init keys must match state keys"     if state.keys.sort != init.keys.sort
      if outputs == 1
        finish ||= state.keys.first.to_s   # default: return the first state var
      end
      # outputs == 2: finish is already validated as Hash above
      # No re-ordering: state.keys.first becomes the macro's accumulator
      # argument.  Author controls which var that is by listing order.
    end

    KERNELS << {
      kind:            :reduce,
      name:            name,
      state:           state,
      init:            init,
      reduce:          reduce,
      finish:          finish,
      source:          source,
      output:          output,
      ruby_scalar:     ruby_scalar,
      fallback:        fallback,
      mask_policy:     mask_policy,
      value_arg:       value_arg,
      array_arg:       array_arg,
      semantics:       semantics,
      public_method: public_method,
      bind_ruby:       bind_ruby,
      smoke:           smoke,
      reduction_kind:  reduction_kind,
      no_simd_src:     no_simd_src,
      fixlen:          fixlen,
      face_gate:       face_gate,
      object_escape:   object_escape,
      integer_total:   integer_total,
      bool_as:         bool_as,
      identity_on_empty: identity_on_empty,
      all_nan_result:  all_nan_result,
      undefined_if:    undefined_if,
      settled:         settled,
      outputs:         outputs,
      algorithm:       algorithm,
      divisor:         divisor,
      output_transform: output_transform,
      state_from_slab_size: state_from_slab_size,
    }
  end

  # Register a scan kernel (cumulative / prefix-scan: input shape ==
  # output shape, running accumulator along one axis).  The generated
  # method takes exactly one axis argument (e.g., `a.cumsum_ki(0)`).
  #
  # DSL:
  #   MkKernel.scan :name,
  #     source:   MkKernel::ALL_NUMERIC,
  #     output:   :f64 | :preserve,
  #     init:     "0",                   # initial acc value (per fiber)
  #     step:     "acc += v; r = acc",   # binds v (T_LOAD), r (T_OUT), acc
  #     fallback: :wrap_to_f64 | :raise | :mask_count
  #
  # :mask_count is for a scan that reads only the mask (cumcount): a data
  # type outside source: is answered as is_not_masked.cumsum(axis:) in
  # int64, so the values are never converted.
  #
  # Init supports the same special tokens as reduce: T_LIMIT_HI /
  # T_LIMIT_LO / T_ACC / T_OUT.  Each scan slab (= fiber along the
  # scan axis) starts with acc = INIT independently of other slabs.
  # acc_type:
  #   nil           -> T_OUT (= existing behavior, cumsum/cumprod/...)
  #   :load_type    -> T_LOAD (= source data_type, for adjacent-compare scans
  #                    like uniq_scan where the acc holds the last seen
  #                    INPUT value).  Emits CA_SLAB_SCAN_TA and exposes
  #                    `first` (int, 1 on first unmasked cell) to STEP.
  # axis_default:
  #   nil           -> axis: kwarg is required; nil/omitted raises
  #                    (= scan family default, preserves "multi-axis scan
  #                    is semantically ambiguous" stance for new kernels).
  #   :flatten      -> axis: nil (or omitted) flattens the source and
  #                    scans the resulting 1-D array.  Used by legacy
  #                    cumsum/cumprod/cummax/cummin/cumcount whose pre-3.0
  #                    no-arg form returned a flat cumulative.
  # empty:
  #   nil           -> masked input cells write the running accumulator to
  #                    the output, unmasked (= cumsum / cumprod / cumcount:
  #                    the empty prefix is the identity 0 / 1 / 0, a defined
  #                    value).  Emits CA_SLAB_SCAN_T.
  #   :undef        -> "seen-gated" extremum scan (cummax / cummin): the
  #                    accumulator has no identity, so a fiber's output is
  #                    UNDEF (masked) until its first present cell.  Emits
  #                    CA_SLAB_SCAN_T_GATED and allocates an output mask when
  #                    the input carries one (leading-masked cells are the
  #                    only cells that can go UNDEF, and they exist only when
  #                    the input is masked).  Aligns core cummax / cummin with
  #                    the reduction contract (empty max / min = UNDEF, no
  #                    identity) and the axis-group scan family.
  # private:
  #   false (default) -> bound as the private `<name>_ki`, or not at all when
  #                      axis_default: :flatten binds the public `<name>`
  #   true            -> bound only as the private method `<name>`, a part
  #                      that lib reaches with `send` (not user surface)
  # integer_total:
  #   nil             -> an integer array scans in this kernel's output type
  #   :<kernel>       -> an integer array goes to ca_integer_scan, which runs
  #                      that kernel (the running value in int64 / uint64,
  #                      wrapping) and, where a running value may be out of
  #                      range, this kernel's own float64 scan, and answers
  #                      with the integer scan unless it wrapped -- the rule
  #                      sum and prod follow (carray_integer_total.c).
  #                      The kind (sum or prod) is read from the name.
  def self.scan(name, source:, output:, init:, step:, fallback: :raise,
                acc_type: nil, axis_default: nil, empty: nil, face_gate: nil,
                private: false, integer_total: nil)
    raise "duplicate kernel #{name}" if KERNELS.any? { |k| k[:name] == name }
    source.each do |s|
      raise "unknown source data_type #{s}" unless DTYPES.key?(s)
    end
    raise "unknown output #{output}" unless output == :preserve || DTYPES.key?(output) || output.is_a?(Hash)
    raise "unknown fallback #{fallback}" unless %i[raise wrap_to_f64 mask_count].include?(fallback)
    if output == :preserve && fallback == :wrap_to_f64
      raise "#{name}: :preserve + :wrap_to_f64 is a semantic conflict"
    end
    unless acc_type.nil? || acc_type == :load_type
      raise "#{name}: unknown acc_type #{acc_type.inspect} (nil | :load_type)"
    end
    unless axis_default.nil? || axis_default == :flatten
      raise "#{name}: unknown axis_default #{axis_default.inspect} (nil | :flatten)"
    end
    unless empty.nil? || empty == :undef
      raise "#{name}: unknown empty #{empty.inspect} (nil | :undef)"
    end
    if empty == :undef && acc_type == :load_type
      raise "#{name}: empty: :undef is not supported with acc_type: :load_type"
    end
    # face_gate: :relift descends an ORDERABLE Face to its storage, scans
    # the storage and puts the Face back on the result (the reduce family's
    # policy).  Only a scan whose output is the source's own values may take
    # it: a running sum of instants is not an instant.
    unless face_gate.nil? || face_gate == :relift
      raise "#{name}: unknown face_gate #{face_gate.inspect} (nil | :relift)"
    end

    KERNELS << {
      kind:         :scan,
      name:         name,
      source:       source,
      output:       output,
      init:         init,
      step:         step,
      fallback:     fallback,
      acc_type:     acc_type,
      axis_default: axis_default,
      empty:        empty,
      face_gate:    face_gate,
      private:      private,
      integer_total: integer_total,
    }
  end

  # Register a sort-family kernel (per-fiber sort returning positions:
  # input shape == output shape, one axis at a time).  Generated method
  # takes exactly one axis argument.
  #
  # Semantics (rev6):
  #   :fiber_local  -> output[cell] in 0..dim[axis]-1 (sort index
  #                    along axis).  Used by sort_index_ki, the user-
  #                    facing sort-index entry.
  #   :view_flat    -> output[cell] = view-flat address (0..elements-1)
  #                    of the original cell.  Suitable for direct feed
  #                    into ca_remap_new (= CARemap.idx contract).  Used
  #                    by sort_addr_ki (internal, bind_ruby: false), the
  #                    underlying kernel for `a.sort(axis: k)`.
  #
  # NaN policy:
  #   :end          -> NaN cells sort to the end (matches existing
  #                    qcmp_f_type in carray_sort.c)
  #
  # Stability is **always guaranteed** by pairing each fiber value with
  # its original fiber-local index and tie-breaking on that index inside
  # the cmp function (= sort_addr.c pattern).  The underlying sort routine
  # is mergesort(3) on macOS/BSD (HAVE_MERGESORT) and qsort() elsewhere
  # (= Linux glibc qsort is msort-based, so stable in practice).
  #
  # Sort kind selection (:quicksort / :mergesort / :stable / :heapsort) is
  # NOT exposed on the Ruby surface in 3.0 (rev5 design decision); add it
  # back via kind_options field if/when demand emerges.
  #
  # bind_ruby:
  #   true (default)  -> rb_define_method(rb_cCArray, "<name>_ki", ...).
  #   false           -> emit rb_ca_<name>_ki C entry but DO NOT bind
  #                      a Ruby method.  Used by sort_addr_ki which is
  #                      consumed only at the C level by the public
  #                      `sort(axis:)` method (= rev6 design, rev3
  #                      defers `sort_addr(axis:)` public form).
  #
  # DSL:
  #   MkKernel.sort :sort_index,
  #     source:     MkKernel::ALL_NUMERIC,
  #     output:     :ca_size,        # ca_size_t / CA_SIZE
  #     semantics:  :fiber_local,    # per-axis sort index
  #     nan_policy: :end,            # only mode in 3.0
  #     fallback:   :raise           # :wrap_to_f64 not meaningful for sort
  #
  #   MkKernel.sort :sort_addr,
  #     source:     MkKernel::ALL_NUMERIC,
  #     output:     :ca_size,
  #     semantics:  :view_flat,      # CARemap.idx direct feed
  #     nan_policy: :end,
  #     fallback:   :raise,
  #     bind_ruby:  false            # internal-only kernel
  #
  # algorithm: (SO.3+, rev8)
  #   :full       (default) -> full stable sort (qsort/mergesort).  Ruby
  #                method takes 1 positional arg (axis).
  #   :partition  -> quickselect: ensures arr[kth] is the kth-smallest;
  #                arr[0..kth-1] <= arr[kth]; arr[kth+1..n-1] >= arr[kth].
  #                Order WITHIN the < and > regions is unspecified.
  #                Ruby method takes 2
  #                positional args (axis, kth).  Used by
  #                partition_index_ki / partition_addr_ki.
  #
  # mask_self: (MASKED_POSITION rev1)
  #   :raise     -> ca_has_mask(self) raises ArgumentError before dispatch;
  #                 the kernel body never sees a masked source.
  #   :skip      -> masked cells are excluded from the sort entirely (used
  #                 by rank_index: a masked cell has no valid-value rank,
  #                 output cell is UNDEF).
  #   :sentinel  -> masked cells are treated as an incomparable sentinel,
  #                 the same role NaN plays for :end nan_policy but runtime-
  #                 selectable and type-agnostic.  Per fiber, unmasked
  #                 cells are compacted into a contiguous sub-range and only
  #                 that sub-range is sorted/quickselected; masked cells are
  #                 compacted into the complementary sub-range at the head
  #                 (masked_last: false) or tail (masked_last: true,
  #                 default) of the fiber, in unspecified relative order
  #                 (same "unspecified order within a region" contract as
  #                 :partition's < / > regions).  The generated native
  #                 kernel gains a runtime `int masked_last` parameter; the
  #                 2-arg / 3-arg convenience entries (`_ki`, `_ki_quick`,
  #                 `_ki_stable`) hardcode masked_last=1 (:last) so existing
  #                 C-level callers keep working unchanged on masked input
  #                 instead of raising.  The `masked_position:` kwarg is
  #                 exposed on the public_method: kwarg trampoline; kernels
  #                 with bind_ruby: false additionally get `_mp`-suffixed
  #                 C-callable twins (`_ki_quick_mp` / `_ki_stable_mp` /
  #                 `_ki_mp`) taking an explicit masked_last so cross-file
  #                 callers (carray_sort.c / carray_partition.c) can pass
  #                 the user's choice through.  Position-returning kernels
  #                 (sort_index / sort_addr / partition_index /
  #                 partition_addr) need no output mask handling: the
  #                 payload is a location, and a masked cell's location is
  #                 well-defined regardless of its value.
  def self.sort(name, source:, output:, semantics: :fiber_local,
                nan_policy: :end, fallback: :raise, bind_ruby: true,
                algorithm: :full, mask_self: :raise, public_method: nil,
                c_callable: false)
    raise "duplicate kernel #{name}" if KERNELS.any? { |k| k[:name] == name }
    source.each do |s|
      raise "unknown source data_type #{s}" unless DTYPES.key?(s)
    end
    raise "unknown output #{output}" unless DTYPES.key?(output)
    raise "sort: unknown semantics #{semantics} (expected :fiber_local or :view_flat)" \
      unless %i[fiber_local view_flat].include?(semantics)
    raise "sort: only :end nan_policy supported in 3.0 (got #{nan_policy})" \
      unless nan_policy == :end
    raise "sort: only :raise fallback supported (got #{fallback})" \
      unless fallback == :raise
    raise "sort: unknown algorithm #{algorithm} (expected :full | :partition | :rank)" \
      unless %i[full partition rank].include?(algorithm)
    raise "sort: unknown mask_self #{mask_self} (expected :raise | :skip | :sentinel)" \
      unless %i[raise skip sentinel].include?(mask_self)
    raise "sort: :rank algorithm requires :fiber_local semantics" \
      if algorithm == :rank && semantics != :fiber_local

    KERNELS << {
      kind:            :sort,
      name:            name,
      source:          source,
      output:          output,
      semantics:       semantics,
      nan_policy:      nan_policy,
      fallback:        fallback,
      bind_ruby:       bind_ruby,
      algorithm:       algorithm,
      mask_self:       mask_self,
      public_method: public_method,
      c_callable:      c_callable,
    }
  end

  # Register a search-family kernel (per-(base, query) scalar return:
  # one slab axis on `self`, query broadcast against base_shape with
  # tail-append rule for incompatible shapes).  Generated method takes
  # a `val` argument (scalar or CArray) and `axis:` keyword.
  #
  # Phase S.1 (PROPOSAL_SEARCH_AXIS_S1.md rev2): DSL form only — emit
  # is implemented in S.1.2.  Registering a :search kernel before S.1.2
  # lands will fail at `MkKernel.emit` time (unknown kind in dispatch),
  # which is the intended guard rail.
  #
  # Author surface (Q1=B sparring confirmed): the author writes the
  # inner per-slab kernel body in C, the generator emits the outer
  # (query × base) walk.  This is needed because:
  #   - bsearch family calls libc bsearch() directly
  #   - search family does per-cell eps comparison + early-exit
  #   - search_nearest does full slab scan + distance tracking
  # ... none of which fit a single `match:` expression.  Trading off
  # author convenience (~15 lines of C body) for production flexibility
  # across all 5 families.
  #
  # Broadcast rule (Q2=A sparring confirmed, PROPOSAL_SEARCH_AXIS §2.3):
  #   base_shape = self.shape with axis removed
  #   if val.shape broadcasts against base_shape:
  #     output.shape = broadcast(base_shape, val.shape)
  #   else:
  #     output.shape = (*base_shape, *val.shape)   # query axes appended
  #
  # DSL:
  #   MkKernel.search :find_value_index,
  #     source:   MkKernel::ALL_NUMERIC,
  #     output:   :ca_size,
  #     body:     <<~C,
  #       /* binds:
  #            slab_ptr     (char *)     -- per-slab base pointer
  #            slab_n       (ca_size_t)  -- slab length (= dim[axis])
  #            slab_stride  (ca_size_t)  -- byte stride along slab axis
  #            query_val    (T_LOAD)     -- query value for this output cell
  #            result       (ca_size_t * out, write here)
  #            mask_in      (boolean8_t *, NULL if no mask) -- per-slab mask
  #          author sets *result to no-match sentinel or matched index.
  #       */
  #       *result = -1;
  #       for (ca_size_t i = 0; i < slab_n; i++) {
  #         T_LOAD v = *(T_LOAD *)(slab_ptr + i * slab_stride);
  #         if (v == query_val) { *result = i; break; }
  #       }
  #     C
  #     mask_self: :raise,             # :raise | :skip | :ignore
  #     fallback:  :raise
  #
  # mask_self semantics (S.1 minimal):
  #   :raise   -> ca_is_any_masked(self) raises RuntimeError (bsearch family)
  #   :skip    -> per-slab mask is forwarded to author via mask_in binding
  #               (search / search_nearest family)
  #   :ignore  -> mask not passed (rare)
  #
  # Output data_type is typically :ca_size (= ca_size_t / CA_SIZE) for index-
  # returning kernels.  Other output data_types are accepted but their semantic
  # is up to the body (= value-returning search variants).
  def self.search(name, source:, output:, body:,
                  no_match: "-1", no_match_check: nil, undef_no_match: false,
                  mask_self: :raise, runtime_args: nil,
                  fallback: :raise, semantics: :fiber_local)
    raise "search: unknown semantics #{semantics} (expected :fiber_local or :view_flat)" \
      unless %i[fiber_local view_flat].include?(semantics)
    raise "duplicate kernel #{name}" if KERNELS.any? { |k| k[:name] == name }
    source.each do |s|
      raise "unknown source data_type #{s}" unless DTYPES.key?(s)
    end
    raise "unknown output #{output}" unless DTYPES.key?(output)
    raise "search: no_match must be a String" unless no_match.is_a?(String)
    raise "search: unknown mask_self #{mask_self} (expected :raise | :skip | :ignore)" \
      unless %i[raise skip ignore].include?(mask_self)
    # A masked query cell (or a scalar UNDEF query) has no answer: its output
    # cell is UNDEF, so an undetermined query cannot become a determined
    # result from the value that happens to sit under the mask.  There is no
    # option to read under the mask.
    raise "search: unknown fallback #{fallback} (expected :raise)" \
      unless fallback == :raise

    # body: either String (uniform across data_types) or Hash {int:, float:}
    # for per-data_type-kind branching (= S.3 search family uses Hash form to
    # emit exact-match for ints vs eps-fuzzy compare for floats).
    case body
    when String
      # uniform body
    when Hash
      allowed = %i[int float complex object fixlen]
      unless (body.keys - allowed).empty? && body.key?(:int) && body.key?(:float)
        raise "search: body Hash must have :int and :float keys (plus optional :complex / :object / :fixlen), got #{body.keys.inspect}"
      end
      unless body.values.all? { |v| v.is_a?(String) }
        raise "search: body Hash values must be String"
      end
      if (source & CMPLX_DTYPES).any? && !body.key?(:complex)
        raise "search: a complex source needs a :complex body"
      end
    else
      raise "search: body must be a String or Hash {int:, float:}, got #{body.class}"
    end

    # runtime_args: optional Array of symbols.  Currently supports :eps
    # for float-fuzzy comparison in the search family.  Each arg becomes
    # an optional positional in the generated Ruby method signature.
    if runtime_args
      raise "search: runtime_args must be an Array" unless runtime_args.is_a?(Array)
      runtime_args.each do |arg|
        raise "search: unknown runtime_arg #{arg.inspect} (expected :eps)" \
          unless arg == :eps
      end
    end

    if no_match_check && ! no_match_check.is_a?(String)
      raise "search: no_match_check must be a String C expression (or nil for default == compare)"
    end

    # undef_no_match: when true, a per-fiber / per-cell no-match (= result ==
    # no_match sentinel) marks the corresponding output cell UNDEF (masked)
    # instead of writing the raw -1 sentinel.  This unifies the "not found"
    # representation with the no-axis flat path, which already returns UNDEF
    # for array queries (PROPOSAL_SEARCH_SEMANTICS_UNIFY S1).  Only valid for
    # the default-sentinel family (no_match_check == nil); the NAN-sentinel
    # interpolation kernels (linear_section / linear_fetch) keep their in-band
    # float sentinel and must not set this flag.
    if undef_no_match && no_match_check
      raise "search: undef_no_match is incompatible with a custom no_match_check (NAN-sentinel kernels keep their in-band sentinel)"
    end

    # CA_FIXLEN cells are runtime-width byte blobs compared with memcmp, so a
    # fixlen source needs its own body branch (no scalar T_LOAD).
    if source.include?(:fixlen) && body.is_a?(Hash) && !body.key?(:fixlen)
      raise "search: source includes :fixlen but body Hash has no :fixlen branch"
    end

    KERNELS << {
      kind:            :search,
      name:            name,
      source:          source,
      output:          output,
      body:            body,
      no_match:        no_match,
      no_match_check:  no_match_check,
      undef_no_match:  undef_no_match,
      mask_self:       mask_self,
      runtime_args:    runtime_args || [],
      fallback:        fallback,
      semantics:       semantics,
    }
  end

  # ---- P.5b.1 (mkmath retarget B1): math family DSL ----------------------
  #
  # Eager monop: `<op>` is a per-element function `T -> T` (preserve) or
  # `T -> Twider` (widening; widening is handled in carray_math.rb's
  # legacy emit, but we keep the DSL parameter for symmetry).  The
  # emitted kernel signature matches mkmath's calling convention:
  #
  #   void ca_monop_<name>_<ctype>(ca_size_t n, boolean8_t *m,
  #                                char *ptr1, ca_size_t i1,
  #                                char *ptr2, ca_size_t i2);
  #
  # Per-family expressions use the mkmath placeholder convention where
  # `#1` = `*p1` (input cell) and `#2` = `*p2` (output cell).  An expr
  # may be given either as a single string (= same expression for all
  # source data_types in `source:`) or as a Hash keyed by data_type family aliases
  # `:numeric` / `:bool` / `:complex` / `:object` (= matches the mkmath
  # `BOOL_TYPES => ..., ALL_TYPES => ..., CMPLX_TYPES => ..., OBJ_TYPES
  # => ...` form).
  #
  # `bind:` defaults to true (= register CArray#<name> + CArray#<name>!).
  # `bang: false` leaves CArray#<name>! unregistered too, for a method whose
  # Ruby surface is defined by hand on top of the generated rb_ca_<name> and
  # rb_ca_<name>_bang.
  # `op:` defaults to name (= the public method name; some mkmath ops
  # use a different operator name from the kernel suffix, e.g. operator
  # methods).
  def self.monop(name, source:, expr:, op: nil, bind: true, bang: true,
                 cmath: true, widening: nil, output: :preserve)
    op ||= name
    # widening = true => emit wrapper that auto-casts integer input to
    # CA_FLOAT64 (= mkmath monfunc behavior).  Default: auto-detect based
    # on source — if no integer data_type is in source, the kernel can't
    # accept integer input directly, so the wrapper must auto-cast.
    widening = (source & ALL_NUMERIC.select { |d| d.to_s.start_with?("i", "u") }).empty? if widening.nil?
    # output: :preserve (default, = output data_type == input data_type) or a
    # Hash form { numeric: :preserve, complex: :f64 } (= data_type-family
    # conditional output for monops like abs where complex source
    # demotes to real f64).  Hash form requires the kernel author to
    # write expr that produces output data_type values for each source family
    # (e.g. cabs() for complex returning double).
    raise "#{name}: unknown output #{output}" \
      unless output == :preserve || output == :real_of_source ||
             DTYPES.key?(output) || output.is_a?(Hash)
    KERNELS << {
      kind:     :monop,
      name:     name,
      op:       op,
      source:   source,
      expr:     expr,
      bind:     bind,
      bang:     bang,
      cmath:    cmath,
      widening: widening,
      output:   output,
    }
  end

  # Convenience: `MkKernel.monfunc` is a declarative alias of `.monop`
  # (signalling "this is a math function" for readability).  Auto-cast
  # of integer input to f64 is decided by `monop`'s widening auto-detect
  # based on whether `source:` includes integer data_types — matching mkmath's
  # rule "if no INT_TYPES key, auto-cast; otherwise rely on integer kernel".
  def self.monfunc(name, source:, expr:, op: nil, bind: true, bang: true,
                   cmath: true)
    monop(name, source: source, expr: expr, op: op, bind: bind, bang: bang,
          cmath: cmath)
  end

  # Register an alias of an existing monop method under a different
  # Ruby method name.  Used for operator-style aliases like `-@ -> neg`
  # and `~ -> bit_neg`.  No kernel emission, only an `rb_define_alias`
  # entry in Init_carray_kernels.
  def self.alias_monop(op, name)
    KERNELS << { kind: :monop_alias, op: op.to_s, name: name.to_s }
  end

  # ---- P.5b.3: binop DSL ------------------------------------------------
  #
  # Eager binop: per-element function `(T, T) -> T` (preserve data_type).  The
  # emitted kernel signature matches mkmath's calling convention:
  #
  #   void ca_binop_<name>_<ctype>(ca_size_t n, boolean8_t *m,
  #                                 char *ptr1, ca_size_t i1,
  #                                 char *ptr2, ca_size_t i2,
  #                                 char *ptr3, ca_size_t i3);
  #
  # Per-family expressions use `#1` = `*p1` (left input), `#2` = `*p2`
  # (right input), `#3` = `*p3` (output).  Same expr Hash conventions as
  # monop (= family alias or array-of-data_types keys).
  #
  # `op:` is the Ruby operator method name to register (= "+", "*", etc.).
  # When op is nil, only `<name>!` is registered (= internal kernels like
  # `and_i` / `or_i` that get exposed via hand-written boolean-coercing
  # wrappers in ext/carray_math.rb).
  def self.binop(name, source:, expr:, op: :auto, bind: true, kleene: nil)
    # `op: :auto` (default) means "register Ruby method with the same
    # name as the kernel" (mkmath convention: `binop("pmax", "pmax", ...)`).
    # Pass `op: "+"` etc. to use a different operator method name; pass
    # `op: nil` to skip the Ruby method registration entirely (= internal
    # kernels like and_i / or_i / xor_i exposed via hand-written wrappers).
    # `bind: false` registers neither: the C functions are left for other C
    # code to call.
    # `kleene: :and | :or` makes the (non-bang) wrapper apply the boolean
    # three-valued mask fixup after the value kernel (see ca_kleene_bool_fixup).
    op = name.to_s if op == :auto
    KERNELS << {
      kind:   :binop,
      name:   name,
      op:     op,
      source: source,
      expr:   expr,
      bind:   bind,
      kleene: kleene,
    }
  end

  # ---- triop DSL --------------------------------------------------------
  #
  # 3-input / 1-output kernel — same per-data_type mkkernel form as binop but
  # with one more input.  Used for fused 3-operand math primitives like
  # fma (= self*op2 + op3), fms, clip (lo, hi), etc.
  #
  # Expr placeholders:
  #   #1, #2, #3 = inputs (self, op2, op3)
  #   #4         = output
  #
  # No lazy substrate yet: triop kernels run eagerly via the
  # `rb_ca_call_triop` C bridge.  Per-axis / view universality / mask
  # SIMD fast path are inherited from the kernel signature (= same
  # element-stride form as binop).
  def self.triop(name, source:, expr:, op: :auto, bind: true, bang: true)
    op = name.to_s if op == :auto
    KERNELS << {
      kind:   :triop,
      name:   name,
      op:     op,
      source: source,
      expr:   expr,
      bind:   bind,
      bang:   bang,
    }
  end

  # Register an alias of an existing binop method.  Used for operator
  # aliases like `"add" -> "+"`, `"bit_and" -> "&"` etc.
  def self.alias_binop(alias_name, target_name)
    KERNELS << {
      kind:        :binop_alias,
      alias_name:  alias_name.to_s,
      target_name: target_name.to_s,
    }
  end

  # ---- P.5b.4: moncmp DSL ------------------------------------------------
  #
  # Eager moncmp: per-element predicate `T -> bool`.  Kernel signature:
  #
  #   void ca_moncmp_<name>_<ctype>(ca_size_t n, boolean8_t *m,
  #                                  char *ptr1, ca_size_t i1,
  #                                  boolean8_t *ptr2, ca_size_t i2);
  #
  # Output ptr2 is `boolean8_t *` (= 1 byte 0/1).  Public Ruby method
  # registered is `<op>` (default = name; pass `op: nil` to skip).
  # No `<name>!` registration (moncmp is read-only/predicate).
  def self.moncmp(name, source:, expr:, op: :auto)
    op = name.to_s if op == :auto
    KERNELS << {
      kind:   :moncmp,
      name:   name,
      op:     op,
      source: source,
      expr:   expr,
    }
  end

  # ---- P.5b.4: bincmp DSL ------------------------------------------------
  #
  # Eager bincmp: per-element predicate `(T, T) -> bool`.  Kernel
  # signature includes byte-width parameters b1/b2/b3 for FIXLEN cmp:
  #
  #   void ca_bincmp_<name>_<ctype>(ca_size_t n, boolean8_t *m,
  #                                  char *ptr1, ca_size_t b1, ca_size_t i1,
  #                                  char *ptr2, ca_size_t b2, ca_size_t i2,
  #                                  char *ptr3, ca_size_t b3, ca_size_t i3);
  #
  # For non-fixlen kernels b1/b2/b3 are unused (signature kept for
  # uniform dispatch table).  Expr placeholders `<type>` and `<epsilon>`
  # are substituted from DTYPES / EPSILON_FOR.  `<type>` becomes the C
  # type (e.g. "float32_t"), `<epsilon>` becomes "FLT_EPSILON" etc.
  # IC.1: tolerance:true ops (is_close / is_equiv) get an arity-2 Ruby
  # wrapper `rb_ca_<name>(self, other, tol_val)` and reference `tol` in
  # their expr.  Non-tolerance ops are arity 1 `(self, other)` and call
  # rb_ca_call_bincmp with tol=0.0.  Kernel signature is uniform (= the
  # double tol slot exists on every kernel; non-tolerance ops ignore it).
  def self.bincmp(name, source:, expr:, op: :auto, tolerance: false)
    op = name.to_s if op == :auto
    KERNELS << {
      kind:      :bincmp,
      name:      name,
      op:        op,
      source:    source,
      expr:      expr,
      tolerance: tolerance,
    }
  end

  # Register an alias of an existing bincmp method (= rb_define_alias,
  # e.g. ">" alias of "gt").  Same as alias_binop semantically; kept as
  # a separate kind for declarative clarity.
  def self.alias_bincmp(alias_name, target_name)
    KERNELS << {
      kind:        :bincmp_alias,
      alias_name:  alias_name.to_s,
      target_name: target_name.to_s,
    }
  end

  # ---- output data_type resolution -------------------------------------------

  # Returns the data_type info for the accumulator/output of a kernel given a
  # source data_type.  Forms:
  #   :preserve              -> output data_type = source data_type
  #   Symbol (e.g. :f64)     -> fixed output data_type
  #   Hash with family keys  -> data_type-conditional output, e.g.
  #     output: { numeric: :f64, complex: :cmplx128 }
  #     The Hash is scanned in declaration order; the first family alias
  #     matching `src` wins.  An optional `default:` key provides a
  #     fallback when no family matches.  Uses the same family aliases
  #     as monop_expr_family_match? (:numeric / :int / :float / :complex
  #     / :bool / :object).
  #
  # A Hash value (or a bare output form) may also be :real_of_source,
  # meaning "the real component width of the source complex data_type"
  # (cmplx64 -> f32, cmplx128 -> f64).  This is what an op like abs
  # wants for its complex family: the magnitude of a cmplx64 is a
  # float32, the same width `.real` and `.imag` already return.  Naming
  # :f64 there would hand cmplx64 the real width of cmplx128.
  # SL.1.1: Resolve the reduce macro suffix for a given kernel entry,
  # driven by reduction_kind.  Returns "" for :none (= legacy
  # CA_SLAB_REDUCE_T_EX), or "_PLUS" / "_MIN" / "_MAX" / "_STAR" to
  # license a SIMD-friendly contig-branch variant.
  #
  # Hash reduction_kind picks the kind of state.keys.first (= the
  # accumulator that becomes the macro's formal `acc` arg).  Other
  # state vars (induction counters, secondary accumulators handled
  # inline by REDUCE) are auto-vectorised by the compiler when
  # appropriate.
  #
  # See PROPOSAL_REDUCTION_SIMD_LICENSE §2.3 + §5 Q2 closure.
  # Horizontal 8-way accumulator split (2026-07-19, extension of the
  # variance/stddev SUM8 fix): eligibility gate for the standard reducer
  # emit path.  Returns true when the caller should emit CA_SLAB_REDUCE_
  # {SUM,MIN,MAX,STAR}8_EX instead of the legacy single-accumulator
  # CA_SLAB_REDUCE_T_{PLUS,MIN,MAX,STAR}_EX.
  #
  # Ineligible:
  #   - suffix == ""  (:object src / no_simd_src override — reduce body
  #     is Ruby callback or type-specific, single-accumulator required)
  #   - array_arg (weighted reductions use the ARRAY_T_EX macro family,
  #     which has its own emit path)
  def self.reduce_8way_eligible?(k, src, suffix)
    return false if suffix == ""
    return false if src == :object
    return false if k[:array_arg]
    # Multi-state reducers (e.g. mean: {acc, cnt} with reduce body
    # `(acc += v, cnt++)`) embed the secondary update inside REDUCE.
    # The 8-way macros only replicate the fixed op on the primary
    # accumulator, so secondary state (cnt) would never be touched
    # inside the 8-way inner loop.  Two escape hatches:
    #   - single-state kernel (sum / min / max / prod / accumulate) OK
    #   - all non-primary states are declared in state_from_slab_size:
    #     the emitter derives them from (slab_elements - masked_cnt)
    #     after the 8-way call, so REDUCE's per-cell increment is
    #     safely skipped.  Currently the only user is :mean (cnt).
    if k[:state] && k[:state].size > 1
      derivable = Array(k[:state_from_slab_size])
      secondary = k[:state].keys[1..-1]
      return false unless (secondary - derivable).empty?
    end
    # Complex REDUCE body: 8-way assumes the fixed op (+/*/min/max)
    # applied to a value expression EXPR(v), and cannot honour a
    # predicated increment (count_equal: `if (v==value_arg) acc+=1`),
    # a boolean-only body (count_false: `acc += !v`), or anything
    # else that isn't a plain `acc OP v` shape.  Value-referencing
    # identifiers (value_arg) and conditionals block 8-way; derivable
    # state names (cnt for mean) are exempt from the block (they are
    # handled by the emitter's derivation after the 8-way call).
    reduce_body = pick_family_string(k[:reduce], src, "reduce").to_s
    disallow = /\b(value_arg|if|\?)\b|!\s*\bv\b/
    disallow = Regexp.union(disallow, /\bcnt\b/) \
      unless Array(k[:state_from_slab_size]).include?(:cnt)
    return false if reduce_body =~ disallow
    # Integer min/max: the compiler's SIMD auto-vectorization for
    # `if (v < acc) acc = v` on packed integer lanes (e.g. Apple clang
    # -> smin.4s / smin.16b on arm64, gcc -> vpminsd on AVX2) is
    # already excellent — a manual 8-way scalar split *prevents* that
    # specific packed-min lowering by fragmenting the conditional
    # across 8 independent lanes.  Observed 2026-07-19: M4 int32 min
    # regressed 2.5x (36 -> 90 us) under 8-way while f64 min improved
    # 3.7x (459 -> 123 us) because the compiler wasn't vectorizing FP
    # min in the first place.  Restrict 8-way min/max to floating-point
    # / complex srcs where the auto-vec doesn't fire; keep integer
    # min/max on the legacy _EX path (compiler already SIMD-perfect).
    # (int-guard removed in a3 experiment: ternary form in MIN8/MAX8 macros
    # aims to satisfy both Apple clang (smin.4s) and gcc (vpminsd) auto-vec.
    # If M4 int32 min regresses again, restore the guard.)
    true
  end

  # Emit the reduce slab macro call.  If 8-way eligible, wraps in
  # #define / #undef of a per-kernel/src-unique EXPR macro that casts
  # to the accumulator C type.  Otherwise emits the legacy _EX macro
  # verbatim.  Callers pass the masked_cnt symbol they want (either
  # "masked_cnt" for mask_policy paths or "__sr_throwaway_mc" for
  # unmasked paths — the 8-way macros always require the argument).
  def self.emit_reduce_slab_call(io, k, src, si, oi, suffix, acc_var,
                                 acc_init, reduce_stmt, masked_cnt_var,
                                 indent: "      ")
    unless reduce_8way_eligible?(k, src, suffix)
      io.puts "#{indent}CA_SLAB_REDUCE_T#{suffix}_EX(#{si[:c]}, st, p, m, #{acc_var}, #{acc_init}, #{reduce_stmt}, #{masked_cnt_var});"
      return
    end
    macro8 = case suffix
             when "_PLUS" then "CA_SLAB_REDUCE_SUM8_EX"
             when "_MIN"  then "CA_SLAB_REDUCE_MIN8_EX"
             when "_MAX"  then "CA_SLAB_REDUCE_MAX8_EX"
             when "_STAR" then "CA_SLAB_REDUCE_STAR8_EX"
             end
    acc_c = resolve_state_type(k[:state][acc_var], oi, si, src)
    # An 8- or 16-bit integer cell widened to an 8-byte accumulator does not
    # vectorize well, whether the accumulator is a double or an integer;
    # the narrow form sums blocks in int32 first.
    if macro8 == "CA_SLAB_REDUCE_SUM8_EX" && %i[i8 u8 i16 u16].include?(src) &&
       [DTYPES[:f64][:c], DTYPES[:i64][:c], DTYPES[:u64][:c]].include?(acc_c)
      macro8 = "CA_SLAB_REDUCE_SUM8_NARROW_EX"
    end
    expr_macro = "__#{k[:name]}_#{src}_EXPR"
    io.puts "#define #{expr_macro}(__x) ((#{acc_c})(__x))"
    io.puts "#{indent}#{macro8}(#{si[:c]}, #{acc_c}, st, p, m, #{acc_var}, #{acc_init}, #{expr_macro}, #{masked_cnt_var});"
    # Derive secondary state vars from the slab-size + mask count.
    # REDUCE's per-cell `cnt++` was skipped (8-way can't replicate it
    # per-lane), so recover cnt = valid element count here.  Works for
    # both mask paths (SUM8_EX zeros masked_cnt if m == NULL).
    Array(k[:state_from_slab_size]).each do |sv|
      io.puts "#{indent}#{sv} = (int64_t)(st.slab_elements - #{masked_cnt_var});"
    end
    io.puts "#undef #{expr_macro}"
  end

  # State vars that start at the type's limit (T_LIMIT_HI / T_LIMIT_LO)
  # and so can leak their init as an answer.  A position state (argmin's
  # best_i, init "0") is deliberately not one of them: index 0 is a value
  # a real minimum can legitimately produce.
  def self.limit_init_state_vars(k, si, oi, src)
    return [] unless k[:state]
    k[:state].keys.filter_map do |var|
      token = pick_family_string(k[:init][var], src, "init")
      next unless %w[T_LIMIT_HI T_LIMIT_LO].include?(token)
      [var, resolve_init_expr(k[:init][var], oi, si, src)]
    end
  end

  # Emit the all-NaN fix-up for an extreme-value reduction (see the
  # all_nan_result: validation in MkKernel.reduce for why it exists).
  #
  # The per-cell reduce body is left alone: it stays the SIMD-licensed
  # ternary, so the 8-way horizontal split (reduce_8way_eligible?) and
  # the `reduction(min:acc)` clause are untouched, and ordinary data pays
  # one comparison per slab.  Carrying a "saw a number" flag as a second
  # DSL state var was the alternative and costs more than it looks: it
  # takes the kernel over reduce_8way_eligible?'s single-state gate and
  # drops min / max back onto the legacy single-accumulator macro.
  #
  # acc still sitting at its init means either nothing updated it or the
  # data genuinely held only +/-INFINITY.  Those are told apart by
  # walking the slab once more for a non-NaN cell -- O(n), and only for
  # a slab whose answer came out equal to the init.
  #
  # Returns true when it emitted anything.
  def self.emit_all_nan_fixup(io, k, src, si, pairs, valid_guard,
                              indent: "      ", flag_var: nil)
    mode = k[:all_nan_result]
    return false unless mode
    return false unless FLOAT_DTYPES.include?(src)
    cond = pairs.map { |var, init| "#{var} == (#{init})" }.join(" && ")
    cond = "(#{cond}) && #{valid_guard}" if valid_guard
    io.puts "#{indent}/* all-NaN fix-up (all_nan_result: #{mode.inspect}). */"
    io.puts "#{indent}if ( #{cond} ) {"
    io.puts "#{indent}  int64_t   __anf_seen = 0;"
    io.puts "#{indent}  ca_size_t __anf_mc   = 0;"
    io.puts "#{indent}  CA_SLAB_REDUCE_T_EX(#{si[:c]}, st, p, m, __anf_seen, 0, " \
            "__anf_seen |= (v == v), __anf_mc);"
    io.puts "#{indent}  (void) __anf_mc;"
    io.puts "#{indent}  if ( ! __anf_seen ) {"
    if mode == :nan
      pairs.each { |var, _| io.puts "#{indent}    #{var} = (#{si[:c]}) NAN;" }
    else
      raise "#{k[:name]}: all_nan_result: :undef needs flag_var" unless flag_var
      io.puts "#{indent}    #{flag_var} = 1;"
    end
    io.puts "#{indent}  }"
    io.puts "#{indent}}"
    true
  end

  # The CArray names of the data types a kernel loads, for its refusal
  # message ("int8, uint8, ..."), not the generator's own short keys.
  def self.type_names(sources)
    sources.map { |s| s == :fixlen ? "fixlen" : DTYPES[s][:ca].sub(/\ACA_/, "").downcase }.join(", ")
  end

  def self.reduce_macro_suffix(k, src = nil)
    # CA_OBJECT cannot ride the SIMD-licensed macros (= _PLUS / _MIN / _MAX
    # / _STAR), which assume C operators (= acc is a VALUE, so
    # #pragma omp simd reduction(+:acc) etc. is malformed, and init turns
    # falsy raising a TypeError). Use the generic CA_SLAB_REDUCE_T_EX
    # (suffix "") to receive an rb_funcall body.
    return "" if src == :object
    # Per-src SIMD opt-out: a src whose reduce body diverges from its
    # reduction_kind (e.g. accumulate's boolean lane uses `acc ^= v` parity,
    # not the `+` its :plus kind implies) must use the generic CA_SLAB_REDUCE_T_EX
    # so its literal body runs instead of the SIMD-licensed operator macro.
    return "" if k[:no_simd_src]&.include?(src)
    rk = k[:reduction_kind] || :none
    primary =
      case rk
      when :none, :plus, :min, :max, :star
        rk
      when Hash
        primary_key = k[:state].keys.first
        rk[primary_key] || :none
      else
        :none
      end
    case primary
    when :plus then "_PLUS"
    when :min  then "_MIN"
    when :max  then "_MAX"
    when :star then "_STAR"
    else            ""
    end
  end

  # Real component width of a complex data_type: cmplx64 -> f32,
  # cmplx128 -> f64.  Raises for anything else, since :real_of_source
  # only has a meaning for a complex source.
  REAL_OF_CMPLX = { cmplx64: :f32, cmplx128: :f64 }.freeze

  def self.resolve_output_dtype(kernel, src, dt)
    case dt
    when :preserve then DTYPES[src]
    when :real_of_source
      real = REAL_OF_CMPLX[src]
      raise "#{kernel[:name]}: output :real_of_source needs a complex src (got #{src})" \
        unless real
      DTYPES[real]
    else
      DTYPES[dt]
    end
  end

  def self.output_info(kernel, src)
    out = kernel[:output]
    case out
    when :preserve then DTYPES[src]
    when Hash
      out.each do |family, dt|
        next if family == :default
        if monop_expr_family_match?(family, src)
          # Hash value may itself be :preserve (= "same as source for this
          # family"), :real_of_source, or a data_type symbol like :f64.
          return resolve_output_dtype(kernel, src, dt)
        end
      end
      raise "#{kernel[:name]}: output Hash has no match for src #{src} and no :default" \
        unless out.key?(:default)
      resolve_output_dtype(kernel, src, out[:default])
    else
      resolve_output_dtype(kernel, src, out)
    end
  end

  # Pick a String body from either a literal String (no dispatch) or a
  # Hash keyed by family alias (e.g. :numeric / :complex / :int / :float
  # / :bool / :object).  Used by reduce DSL's init / reduce / finish
  # fields when the kernel author wants per-data_type-family body dispatch.
  # Mirrors the monop / binop expr: Hash form and the output: Hash form
  # landed previously for output data_type dispatch.
  #
  # An optional :default key provides a fallback when no family matches.
  # If src is given as nil, only literal String input is accepted.
  def self.pick_family_string(body, src, label = "expr")
    return body if body.is_a?(String)
    return nil if body.nil?
    raise "#{label}: expected String or Hash, got #{body.class}" unless body.is_a?(Hash)
    raise "#{label}: src is required when body is a Hash" if src.nil?
    body.each do |family, val|
      next if family == :default
      return val if monop_expr_family_match?(family, src)
    end
    return body[:default] if body.key?(:default)
    raise "#{label}: Hash has no match for src #{src} and no :default"
  end

  # Resolve a single init expression per source data_type.  Special tokens:
  #   T_LIMIT_HI  - max value of T_LOAD (INT*_MAX / INFINITY)
  #   T_LIMIT_LO  - min value of T_LOAD (INT*_MIN / -INFINITY)
  #   T_ACC, T_OUT - replaced with the C type name of the accumulator
  # Accepts Hash form per-family body via pick_family_string.
  def self.resolve_init_expr(expr, oi, si, src = nil)
    expr_str = pick_family_string(expr, src, "init")
    case expr_str
    when "T_LIMIT_HI" then si[:limit_hi]
    when "T_LIMIT_LO" then si[:limit_lo]
    else
      expr_str.gsub("T_ACC", oi[:c]).gsub("T_OUT", oi[:c])
    end
  end

  # Resolve a state-variable C type.
  #   :acc_type  -> T_OUT's C type (= the output data_type)
  #   :load_type -> T_LOAD's C type (= the source data_type)
  #   Hash       -> per-family conditional, e.g.
  #                 { numeric: :f64, complex: :cmplx128 }
  #                 picks a data_type key based on the source data_type family
  #                 and returns DTYPES[data_type][:c].  Used by reduce kernels
  #                 where the accumulator's natural type differs from the
  #                 output type (e.g. variance: output=f64 but acc=cmplx128
  #                 for complex source to hold the partial sum).
  #   anything else -> emitted verbatim (e.g., :int64_t, :double)
  def self.resolve_state_type(type_token, oi, si, src = nil)
    case type_token
    when :acc_type  then oi[:c]
    when :load_type then si[:c]
    when Hash
      raise "state type Hash requires src" if src.nil?
      type_token.each do |family, dt|
        next if family == :default
        return DTYPES[dt][:c] if monop_expr_family_match?(family, src)
      end
      return DTYPES[type_token[:default]][:c] if type_token.key?(:default)
      raise "state type Hash has no match for src #{src} and no :default"
    else                 type_token.to_s
    end
  end

  # Resolve a finish or reduce expression: replace T_OUT / T_ACC with
  # the output data_type's C type.  Accepts Hash form per-family body via
  # pick_family_string.
  def self.resolve_expr(expr, oi, src = nil)
    expr_str = pick_family_string(expr, src, "expr")
    expr_str.gsub("T_OUT", oi[:c]).gsub("T_ACC", oi[:c])
  end

  # Ruby-side scalar wrapper for full reduction (= naxes == ndim).
  def self.ruby_scalar(kernel, oi)
    case kernel[:ruby_scalar]
    when :auto then oi[:ruby]
    else            kernel[:ruby_scalar].to_s
    end
  end

  # ---- emitters ----------------------------------------------------------

  # Given a directory, emit one file per kind; given an IO, emit the whole
  # thing as a single stream.
  def self.emit(outdir_or_io = $stdout)
    if outdir_or_io.is_a?(String)
      emit_split(outdir_or_io)
    else
      emit_stream(outdir_or_io)
    end
  end

  # Single-stream form: every kernel plus Init_carray_kernels() into one IO.
  def self.emit_stream(io)
    io.puts header
    KERNELS.each { |k| emit_kernel_dispatch(io, k) }
    emit_init(io)
  end

  # Split form: one file per (kind, subgroup) pair plus an aggregator init.c.
  # The order of KERNELS is preserved within each file, which is what keeps an
  # alias emitted after its target -- inside a kind and inside a reduce
  # sub-group alike.  Every file gets the same header.
  def self.emit_split(outdir)
    require "fileutils"
    FileUtils.mkdir_p(outdir)
    tags = file_tags
    written = ["carray_kernels_init.c"]
    tags.each do |kind, subgroup|
      suffix = file_suffix(kind, subgroup)
      path = File.join(outdir, "carray_kernels_#{suffix}.c")
      written << File.basename(path)
      File.open(path, "w") do |io|
        io.puts header
        KERNELS.each do |k|
          k_kind, k_sub = file_tag(k)
          next unless k_kind == kind && k_sub == subgroup
          emit_kernel_dispatch(io, k)
        end
        emit_init_for_tag(io, kind, subgroup)
      end
    end
    File.open(File.join(outdir, "carray_kernels_init.c"), "w") do |io|
      emit_aggregator_init(io, tags)
    end
    # extconf compiles every carray_kernels_*.c it finds, so a file left
    # by a kind or sub-group that no longer exists has to go.
    Dir.glob(File.join(outdir, "carray_kernels_*.c")).each do |f|
      File.delete(f) unless written.include?(File.basename(f))
    end
  end

  # Which file a kernel belongs to.  The three alias kinds live with the kind
  # they alias, so that rb_define_alias is emitted after the target's
  # rb_define_method: both end up in the same Init_<kind>, in order.
  def self.kind_of(k)
    case k[:kind]
    when :monop_alias  then :monop
    when :binop_alias  then :binop
    when :bincmp_alias then :bincmp
    else k[:kind]
    end
  end

  # The per-kernel dispatch shared by emit_stream and emit_split.
  def self.emit_kernel_dispatch(io, k)
    case k[:kind]
    when :reduce then emit_reduce(io, k)
    when :scan   then emit_scan(io, k)
    when :sort   then emit_sort(io, k)
    when :search then emit_search(io, k)
    when :monop  then emit_monop(io, k)
    when :monop_alias then nil   # no kernel emission, init-time only
    when :binop  then emit_binop(io, k)
    when :binop_alias then nil   # no kernel emission, init-time only
    when :triop  then emit_triop(io, k)
    when :moncmp then emit_moncmp(io, k)
    when :bincmp then emit_bincmp(io, k)
    when :bincmp_alias then nil  # init-time only
    else
      raise "unknown kernel kind #{k[:kind]}"
    end
  end

  KINDS = [:reduce, :scan, :sort, :search,
           :monop, :binop, :triop, :moncmp, :bincmp].freeze

  # Sub-split map for the reduce kind.  As one file, reduce accounted for 71%
  # of the total compile time across all kinds (23.18s of 32.62s, measured on
  # an M2 Max), which capped what splitting the other kinds could buy.  Five
  # sub-groups restore the parallelism.  The DSL is untouched -- this is
  # internal mapping only -- and the group boundaries follow the measurement
  # rather than the guess that monop and binop would dominate.  A kernel added
  # later needs an entry here; emit asserts, so a missing one is loud.
  REDUCE_SUB_GROUPS = {
    # aggregate: arithmetic folds (sum / prod / mean and their weighted
    # variants)
    sum: :aggregate, prod: :aggregate, mean: :aggregate,
    sum_wrapping: :aggregate, sum_parts: :aggregate, prod_wrapping: :aggregate,
    wsum: :aggregate, wsum_wrapping: :aggregate, wmean: :aggregate,
    # extreme: order-based (min / max, argmin / argmax, minmax)
    min: :extreme, max: :extreme, minmax: :extreme,
    argmin: :extreme, argmax: :extreme,
    argmin_addr: :extreme, argmax_addr: :extreme,
    # cumulative: counter accumulation (the count family and accumulate)
    accumulate: :cumulative,
    count_true: :cumulative, count_false: :cumulative,
    count_equal: :cumulative,
    # variance family: multi-state (Chan / Welford), and the one that
    # changes most often
    variancep: :variance, variance: :variance,
    stddevp: :variance, stddev: :variance,
    # boolean fold (all / any / none)
    all: :boolean, any: :boolean, none: :boolean,
  }.freeze

  # The (kind, subgroup) pair for a kernel.  A nil subgroup means the kind has
  # no sub-split and gets one file.  emit_split's inner loop routes on this.
  def self.file_tag(k)
    kind = kind_of(k)
    if kind == :reduce
      sub = REDUCE_SUB_GROUPS[k[:name].to_sym]
      # The three alias kinds can lack k[:name], but there is no alias kind in
      # the reduce family, so it cannot happen here.  An unmapped reduce
      # kernel is therefore one added later without an entry: raise.
      unless sub
        # only reachable from emit_split; emit_stream never asks for a tag
        raise "REDUCE_SUB_GROUPS: unmapped reduce kernel :#{k[:name]} (add to REDUCE_SUB_GROUPS)"
      end
      [kind, sub]
    else
      [kind, nil]
    end
  end

  # File-name suffix for a (kind, subgroup) pair.
  def self.file_suffix(kind, subgroup)
    subgroup ? "#{kind}_#{subgroup}" : kind.to_s
  end

  # Every (kind, subgroup) pair, for emit_split's outer loop and for the
  # aggregator init.c.  KINDS order is kept, with reduce expanded into its
  # sub-groups.
  def self.file_tags
    KINDS.flat_map do |kind|
      if kind == :reduce
        # take the distinct sub-groups in the order their kernels appear in
        # KERNELS, so the file order is stable
        seen = []
        KERNELS.each do |k|
          next unless k[:kind] == :reduce
          sub = REDUCE_SUB_GROUPS[k[:name].to_sym]
          seen << sub if sub && !seen.include?(sub)
        end
        seen.map { |sub| [kind, sub] }
      else
        [[kind, nil]]
      end
    end
  end

  def self.header
    base = <<~C
      /* ---------------------------------------------------------------------------

         carray_kernels.c -- GENERATED by ext/mkkernel.rb -- DO NOT EDIT

         Kernel definitions live in mkkernel.rb (search for `MkKernel.reduce`).
         Regenerate by running:

           cd ext && ruby mkkernel.rb > carray_kernels.c

         extconf.rb regenerates automatically when mkkernel.rb is touched.

         --------------------------------------------------------------------------- */

      #include "carray.h"
      #include "ca_kernel_iterator.h"
      #include "ca_sort_kernels.h"   /* sort kernels: internal, not via the carray.h umbrella */
      #include "ca_obj_face.h"       /* rb_ca_strip_face_value (Face ordering gate) */
      #include <math.h>
      #include <stdint.h>
      #include <stdlib.h>   /* qsort, mergesort (HAVE_MERGESORT) -- for :sort kind */

      /* MEMO_REDUCTION_FASTPATH_ENTITY_ONLY_GUARD Tier 2: CAStack identity is
         probed by operation-table function pointer (obj_type is runtime-
         assigned, so no CA_OBJ_STACK compile-time constant exists). */
      extern ca_operation_function_t ca_stack_func;
    C
    base + HEADER_BLOCKS.join("\n")
  end

  # Emits the native function of one source data type.  The object lane
  # calls Ruby for every cell, so any cell can raise in the middle of a walk;
  # its function is rebuilt around ca_iter_ensure (see guard_native).  So is
  # every lane of a family that passes guard: true, whose walks allocate
  # (an output mask made on the first empty slab, a scratch buffer), since a
  # failed allocation raises too.  Other lanes are emitted as written.
  def self.emit_native_for(io, k, src, guard: false)
    if src == :object || guard
      buf = StringIO.new
      yield buf
      io.print guard_native(buf.string, "#{k[:name]}_ki_native_#{src}")
    else
      yield io
    end
  end

  # Index of the brace that closes the one at text[open], skipping string
  # and character literals and comments.
  def self.matching_brace(text, open)
    depth = 0
    i = open
    while i < text.length
      c = text[i]
      case c
      when '"', "'"
        i += 1
        i += (text[i] == "\\") ? 2 : 1 while i < text.length && text[i] != c
      when "/"
        if text[i + 1] == "/"
          i = text.index("\n", i) || text.length
        elsif text[i + 1] == "*"
          i = (text.index("*/", i + 2) || text.length) + 1
        end
      when "{"
        depth += 1
      when "}"
        depth -= 1
        return i if depth == 0
      end
      i += 1
    end
    raise "mkkernel: unbalanced braces"
  end

  # Rebuilds the native function +fn+ found in +text+ so that its walks are
  # finished however it leaves.  The body moves into a function of its own
  # that ca_iter_ensure runs; each `ca_iter_state` it declared becomes a
  # slot of a frame kept by the caller, since a state in the body's own
  # frame is gone once the body raises.  The body text is kept as written:
  # the parameters are unpacked from the frame under their own names, and
  # each state name is defined to its slot for the length of the body.
  def self.guard_native(text, fn)
    header = /^static VALUE\n#{fn} \(([^)]*)\)\n\{\n/
    m = header.match(text) or raise "mkkernel: #{fn} not found"
    close = matching_brace(text, m.end(0) - 2)
    body  = text[m.end(0)...close]
    rest  = text[(close + 1)..]

    states = []
    body = body.gsub(/^[ \t]*ca_iter_state[ \t]+(\w+(?:[ \t]*,[ \t]*\w+)*)[ \t]*;[ \t]*\n/) do
      states.concat($1.split(/[ \t]*,[ \t]*/))
      ""
    end
    states.uniq!
    return text if states.empty?

    params = m[1].split(",").map do |p|
      pm = p.strip.match(/\A(.*?)(\w+)\z/) or raise "mkkernel: #{fn} parameter #{p}"
      [pm[1].strip, pm[2]]
    end
    frame = "#{fn}_frame"

    out = StringIO.new
    out.print m.pre_match
    out.puts "/* The walks can raise part way (a Ruby call per cell in the object"
    out.puts "   lane, an allocation in any lane).  Their states live in the caller's"
    out.puts "   frame, and ca_iter_ensure finishes them however the body leaves. */"
    out.puts "typedef struct {"
    out.puts "  ca_iter_state states[#{states.size}];"
    params.each { |type, name| out.puts "  #{type} #{name};".sub(/\* /, "*") }
    out.puts "} #{frame};"
    out.puts
    out.puts "static VALUE"
    out.puts "#{fn}_body (VALUE arg)"
    out.puts "{"
    out.puts "  #{frame} *fr = (#{frame} *) arg;"
    params.each do |type, name|
      out.puts "  #{type} #{name} = fr->#{name};".sub(/\* /, "*")
      out.puts "  (void) #{name};"
    end
    states.each_with_index { |s, i| out.puts "#define #{s} (fr->states[#{i}])" }
    out.print body.sub(/[ \t]*\z/, "")
    out.puts unless body.match?(/\n[ \t]*\z/)
    states.each { |s| out.puts "#undef #{s}" }
    out.puts "}"
    out.puts
    out.puts "static VALUE"
    out.puts "#{fn} (#{m[1]})"
    out.puts "{"
    out.puts "  #{frame} fr;"
    params.each { |_, name| out.puts "  fr.#{name} = #{name};" }
    if params.any? { |type, name| name == "ca" && type.include?("CArray") } && fn.end_with?("_object")
      out.puts "  return ca_iter_ensure_computing(ca, #{states.size}, fr.states, #{fn}_body, (VALUE) &fr);"
    else
      out.puts "  return ca_iter_ensure(#{states.size}, fr.states, #{fn}_body, (VALUE) &fr);"
    end
    out.puts "}"
    out.print rest
    out.string
  end

  def self.emit_reduce(io, k)
    io.puts
    io.puts "/* ===== #{k[:name]}_ki ============================================ */"
    k[:source].each do |src|
      emit_native_for(io, k, src, guard: true) { |o| emit_reduce_native(o, k, src) }
    end
    emit_reduce_dispatch(io, k)
  end

  def self.emit_reduce_native(io, k, src)
    # FM.1.0: multi-output reduce delegates to dedicated emitter.  outputs:2
    # path is simpler than the single-output path (= no streaming, view_flat,
    # array_arg, mask_policy support yet — gated by reduce DSL validation).
    return emit_reduce_native_multi(io, k, src) if k[:outputs] == 2
    # CA_FIXLEN: runtime-width byte blob, ordered by memcmp.  A bespoke slab
    # walk (no CA_SLAB_REDUCE_T, no scalar accumulator) — see the fixlen:
    # option in MkKernel.reduce.
    return emit_reduce_native_fixlen(io, k, src) if src == :fixlen
    # Two-pass centred algorithm (variance / stddev family): dedicated
    # emitter that walks each slab twice and skips streaming +
    # loop-interchange fast paths (they assume single-pass accumulation).
    return emit_reduce_native_two_pass_centred(io, k, src) \
      if k[:algorithm] == :two_pass_centred

    si        = DTYPES[src]
    oi        = output_info(k, src)
    ruby_wrap = ruby_scalar(k, oi)
    name      = k[:name]

    # Resolve state declarations + initialisations.  The FIRST state var
    # (state.keys.first) is the one passed to CA_SLAB_REDUCE_T and
    # initialised by the macro itself; remaining state vars are
    # caller-initialised before the macro call.
    acc_var = k[:state].keys.first
    state_decls = k[:state].map do |var, type_token|
      c_type = resolve_state_type(type_token, oi, si, src)
      init_e = resolve_init_expr(k[:init][var], oi, si, src)
      if var == acc_var
        ["#{c_type} #{var};", init_e]    # [decl, acc_init_expr_for_macro]
      else
        ["#{c_type} #{var} = #{init_e};", nil]
      end
    end
    acc_init  = state_decls.find { |_, ai| ai }[1]
    decls     = state_decls.map(&:first)

    reduce_stmt = resolve_expr(k[:reduce], oi, src)
    finish_expr = resolve_expr(k[:finish], oi, src)

    # Native helper signature additions:
    #   :min_count mode adds ", ca_size_t min_count"
    #   value_arg: { target: :T_IN } adds ", T_IN value_arg"
    #   array_arg: { ... } adds ", CArray *cw" BEFORE value_arg / min_count
    # Order: argv, cw, value_arg, min_count.  cw comes first among the
    # extras because it is data_type-uniform (CArray *) and matches the
    # dispatcher's attach-then-call flow; value_arg is per-src typed and
    # sits next-to-tail; min_count is universal sentinel at the tail.
    extra_args = ""
    extra_args += ", CArray *cw" if k[:array_arg]
    extra_args += ", #{si[:c]} value_arg" if k[:value_arg]
    extra_args += ", ca_size_t min_count" if k[:mask_policy] == :min_count

    # P.4.5.3b/c: streaming branch emitted before the SRC_ATTACH path.
    # Conditions for streaming:
    #   - flat reduction (naxes == ca->ndim)
    #   - any ndim >= 1 (P.4.5.3c: N-D via outer-axis chunking)
    #   - lazy view source (CAMonOp/CABinOp/CABinCmp/CAMonCmp)
    #   - no mask source — masked operands fall back to SRC_ATTACH
    #   - no array_arg (weighted reductions) — wsum/wmean fall back
    #   - reduce expression doesn't reference `idx` (= argmin/argmax
    #     would need chunk-base offset, deferred to future work)
    streamable = !k[:array_arg] &&
                 !k[:reduce].to_s.include?("idx")

    view_flat = (k[:semantics] == :view_flat)

    if streamable
      emit_reduce_streaming(io, k, si, oi, ruby_wrap, acc_var, acc_init,
                            decls, reduce_stmt, finish_expr, src)
    end

    io.puts
    io.puts <<~C
      static VALUE
      #{name}_ki_native_#{src} (VALUE self, CArray *ca, int8_t *slab_axes, int8_t naxes, int keep_axis#{extra_args})
      {
    C

    if streamable
      emit_reduce_streaming_call(io, k, src)
    end

    # L.1 / L.3 / L.4 (PROPOSAL_REDUCTION_LOOP_INTERCHANGE):
    # Non-innermost single-axis reduce on row-major entity gets a
    # loop-interchange fast path -- contig load, contig output accumulator,
    # SIMD-vectorised inner loop.  L.0 bench shows 4-7x slow vs torch on
    # this case; the interchange recovers parity by reordering iteration
    # so the inner loop walks the contig (innermost) axis instead of the
    # strided reduce axis.
    #
    # Eligible kernels:
    #   L.1: single :plus state (sum / accumulate / count / count_true /
    #        count_false / count_not_masked)
    #   L.3: :plus + :induction (mean) -- induction var (= cnt) is
    #        precomputed as __li_M outside the SIMD loop
    #   L.4: N :plus + 0 or 1 :induction (variance / stddev) -- multi-
    #        buffer path, one out_buf per :plus state
    # Wider coverage in L.5 (min / max), L.6 (prod).  wsum / wmean
    # (array_arg) deferred.
    # Buf-kinds = reduction kinds whose per-cell update is independent
    # across output positions and thus benefit from a per-cell out_buf
    # in the interchange path: :plus (sum), :star (prod), :min, :max.
    # :induction (= cnt) is precomputed as __li_M, not buffered.  Any
    # other kind (e.g. future :variance fused) is currently a guard.
    rk = k[:reduction_kind]
    buf_kinds = %i[plus star min max]
    if buf_kinds.include?(rk)
      buf_count = 1
      induction_count = 0
      other_count = 0
    elsif rk.is_a?(Hash)
      buf_count       = rk.values.count { |kind| buf_kinds.include?(kind) }
      induction_count = rk.values.count(:induction)
      other_count     = rk.values.length - buf_count - induction_count
    else
      buf_count = induction_count = other_count = 0
    end
    # L.5: limit multi-buffer support to single-kind groups (= all bufs
    # are :plus, or single :min, or single :max, or single :star).
    # Mixed :plus + :min (no real kernel today) would need careful
    # finish ordering; reject for now.
    if rk.is_a?(Hash) && buf_count > 1
      kinds_present = rk.values.select { |kind| buf_kinds.include?(kind) }.uniq
      mixed_buf = kinds_present.length > 1
    else
      mixed_buf = false
    end
    # The object lane is left out: its cell is a Ruby call, so the
    # interchange's contiguous SIMD loads buy nothing, and each output cell
    # accumulates in the same order on the generic walk.
    li_eligible = src != :object &&
                  !k[:array_arg] && !k[:value_arg] &&
                  buf_count >= 1 && induction_count <= 1 && other_count == 0 &&
                  !mixed_buf
    if li_eligible
      # The interchange folds every cell of an unmasked source, so it can
      # answer only when the reduced axis holds at least min_count cells;
      # otherwise the general walk writes the UNDEF (or fill_value) cells.
      li_gate = k[:mask_policy] == :min_count
      io.puts "  if ( naxes != 1 || ! ca_too_few_present(ca->dim[slab_axes[0]], min_count, 0) ) {" if li_gate
      emit_reduce_loop_interchange(io, k, si, oi, ruby_wrap, src,
                                   acc_var, acc_init, reduce_stmt, finish_expr)
      emit_reduce_short_fiber(io, k, si, oi, src, reduce_stmt, finish_expr)
      io.puts "  }" if li_gate
    end

    if view_flat
      # :view_flat semantics: kernel writes view-flat addresses
      # (= row-major position in ca's shape, 0..elements-1).  Only
      # naxes == 1 needs transformation; naxes == ca->ndim is identity
      # (slab walks the whole array in view-flat row-major); other
      # naxes are rejected at entry.
      io.puts "  if ( naxes != 1 && naxes != ca->ndim ) {"
      io.puts %Q[    rb_raise(rb_eArgError, "%s: view_flat semantics requires single-axis or full reduction (got naxes=%d for ndim=%d)", ca_calling_method_name(), (int)naxes, (int)ca->ndim);]
      io.puts "  }"
    end

    io.puts <<~C
        VALUE   vout  = rb_ca_new_reduced(self, slab_axes, naxes, #{oi[:ca]}, keep_axis);
        CArray *co;
        GetCArray(vout, co);
        #{oi[:c]} *op = (#{oi[:c]} *) co->ptr;
        ca_iter_state st;
        int rc = ca_iter_state_init_l2(&st, ca, CA_SLAB_AXES,
                                       slab_axes, naxes, 0);
        if ( rc != CA_ITER_OK ) {
          rb_raise(rb_eRuntimeError,
                   "%s: kernel_iterator init failed rc=%d", ca_calling_method_name(), rc);
        }
        char       *p;
        boolean8_t *m;
        ca_size_t   out_i = 0;
    C

    if view_flat
      # Build view-flat stride table + per-slab outer index counter
      # (= same pattern as sort form's :view_flat path, see
      # emit_sort_native).  For naxes == ca->ndim (= identity case),
      # the transform reduces to no-op so we set transform_active = 0
      # to skip the per-slab arithmetic.
      io.puts "      ca_size_t vstride[CA_RANK_MAX];"
      io.puts "      ca_size_t cur_outer_idx[CA_RANK_MAX];"
      io.puts "      ca_size_t axis_vstride = 1;"
      io.puts "      int       transform_active = (naxes == 1);"
      io.puts "      if ( transform_active ) {"
      io.puts "        ca_size_t s = 1;"
      io.puts "        for ( int8_t mm = (int8_t)(ca->ndim - 1); mm >= 0; mm-- ) {"
      io.puts "          vstride[mm] = s;"
      io.puts "          s *= ca->dim[mm];"
      io.puts "        }"
      io.puts "        axis_vstride = vstride[slab_axes[0]];"
      io.puts "        for ( int8_t mm = 0; mm < st.outer_ndim; mm++ ) cur_outer_idx[mm] = 0;"
      io.puts "      }"
    end

    # array_arg: initialize a parallel kernel_iterator on cw with the
    # same slab_axes so both src and weights are walked in lockstep.
    # Each iter handles its own view materialization (= correct even when
    # self is a transpose view and cw is a fresh entity, or vice versa).
    if k[:array_arg]
      io.puts "      ca_iter_state st_w;"
      io.puts "      int rcw = ca_iter_state_init_l2(&st_w, cw, CA_SLAB_AXES,"
      io.puts "                                      slab_axes, naxes, 0);"
      io.puts "      if ( rcw != CA_ITER_OK ) {"
      io.puts "        ca_iter_state_finish(&st);"
      io.puts %Q[        rb_raise(rb_eRuntimeError, "%s: weights kernel_iterator init failed rc=%d", ca_calling_method_name(), rcw);]
      io.puts "      }"
      io.puts "      char *p_w;"
    end

    # Mask policy: prepare output mask buffer lazily.
    if k[:mask_policy]
      io.puts "      boolean8_t *op_mask = NULL;   /* lazily allocated on first UNDEF */"
    end

    if k[:array_arg]
      io.puts "      while ( ca_iter_state_next_slab_axes(&st, &p, &m) ) {"
      io.puts "      if ( ! ca_iter_state_next_slab_axes(&st_w, &p_w, NULL) ) {"
      io.puts "        ca_iter_state_finish(&st);"
      io.puts "        ca_iter_state_finish(&st_w);"
      io.puts %Q[        rb_raise(rb_eRuntimeError, "%s: weights iter exhausted early (shape invariant violated)", ca_calling_method_name());]
      io.puts "      }"
    else
      io.puts "      while ( ca_iter_state_next_slab_axes(&st, &p, &m) ) {"
    end
    if view_flat
      io.puts "      ca_size_t outer_off = 0;"
      io.puts "      if ( transform_active ) {"
      io.puts "        for ( int8_t mm = 0; mm < st.outer_ndim; mm++ ) {"
      io.puts "          outer_off += cur_outer_idx[mm] * vstride[st.outer_axes[mm]];"
      io.puts "        }"
      io.puts "      }"
    end
    decls.each { |d| io.puts "      #{d}" }

    if k[:mask_policy]
      io.puts "      ca_size_t masked_cnt = 0;"
      if k[:array_arg]
        # SL.1.4b: array_arg path now dispatches via suffix.  Only :plus
        # variant is implemented at the array level (CA_SLAB_REDUCE_ARRAY_
        # T_PLUS_EX); other kinds fall back to legacy ARRAY_T_EX.
        suffix = MkKernel.reduce_macro_suffix(k, src)
        suffix = "" unless suffix == "_PLUS"   # only PLUS landed for array_arg
        wc = { promote: "double", int64: "int64_t" }.fetch(k[:array_arg][:data_type], si[:c])
        io.puts "      CA_SLAB_REDUCE_ARRAY_T#{suffix}_EX(#{si[:c]}, #{wc}, st, p, m, st_w, p_w, #{acc_var}, #{acc_init}, #{reduce_stmt}, masked_cnt);"
      else
        suffix = MkKernel.reduce_macro_suffix(k, src)
        emit_reduce_slab_call(io, k, src, si, oi, suffix, acc_var, acc_init,
                              reduce_stmt, "masked_cnt", indent: "      ")
      end
      all_nan_flag = nil
      if k[:all_nan_result]
        pairs = limit_init_state_vars(k, si, oi, src)
        if k[:all_nan_result] == :undef && FLOAT_DTYPES.include?(src)
          all_nan_flag = "__anf_all_nan"
          io.puts "      int #{all_nan_flag} = 0;"
        elsif k[:all_nan_result] == :undef && src == :object
          # The object body takes no NaN cell, so a slab of present NaN
          # cells leaves the position unset.
          all_nan_flag = "__anf_all_nan"
          io.puts "      int #{all_nan_flag} = ( masked_cnt < st.slab_elements && (#{finish_expr}) < 0 );"
        end
        emit_all_nan_fixup(io, k, src, si, pairs,
                           "masked_cnt < st.slab_elements",
                           indent: "      ", flag_var: all_nan_flag)
      end
      trigger = case k[:mask_policy]
                when :strict     then "masked_cnt > 0"
                when :all_masked then "ca_too_few_present(st.slab_elements - masked_cnt, -1, 1)"
                when :min_count
                  # An identity_on_empty kernel needs no cell (the else
                  # branch writes finish = acc = identity for an empty slab).
                  "ca_too_few_present(st.slab_elements - masked_cnt, min_count, " \
                    "#{k[:identity_on_empty] ? 0 : 1})"
                end
      trigger = "(#{trigger}) || #{all_nan_flag}" if all_nan_flag
      trigger = "(#{trigger}) || (#{k[:undefined_if]})" if k[:undefined_if]
      finish_emit = view_flat \
        ? "(transform_active ? (outer_off + ((ca_size_t)(#{finish_expr})) * axis_vstride) : ((ca_size_t)(#{finish_expr})))" \
        : "(#{finish_expr})"
      io.puts "      if ( #{trigger} ) {"
      io.puts "        if ( ! op_mask ) {"
      io.puts "          ca_create_mask(co);"
      io.puts "          op_mask = (boolean8_t *) co->mask->ptr;"
      io.puts "        }"
      io.puts "        op_mask[out_i] = 1;"
      io.puts "        op[out_i++] = (#{oi[:c]}) 0;   /* sentinel; mask bit is what counts */"
      io.puts "      } else {"
      io.puts "        op[out_i++] = (#{oi[:c]}) #{finish_emit};"
      io.puts "      }"
    else
      if k[:array_arg]
        wc = { promote: "double", int64: "int64_t" }.fetch(k[:array_arg][:data_type], si[:c])
        io.puts "      ca_size_t __sra_throwaway_mc = 0;"
        io.puts "      CA_SLAB_REDUCE_ARRAY_T_EX(#{si[:c]}, #{wc}, st, p, m, st_w, p_w, #{acc_var}, #{acc_init}, #{reduce_stmt}, __sra_throwaway_mc);"
        io.puts "      (void) __sra_throwaway_mc;"
      else
        suffix = MkKernel.reduce_macro_suffix(k, src)
        # Non-mask_policy path: the slab macros always take a masked_cnt,
        # so hand them a throwaway.  The generic form (suffix "", the
        # :object lane) has a wrapper that hides it.
        if k[:settled]
          io.puts "      CA_SLAB_REDUCE_T_SETTLE(#{si[:c]}, st, p, m, #{acc_var}, #{acc_init}, #{reduce_stmt}, #{k[:settled]});"
        elsif suffix == ""
          io.puts "      CA_SLAB_REDUCE_T(#{si[:c]}, st, p, m, #{acc_var}, #{acc_init}, #{reduce_stmt});"
        else
          io.puts "      ca_size_t __sr_throwaway_mc = 0;"
          emit_reduce_slab_call(io, k, src, si, oi, suffix, acc_var, acc_init,
                                reduce_stmt, "__sr_throwaway_mc",
                                indent: "      ")
          io.puts "      (void) __sr_throwaway_mc;"
        end
      end
      finish_emit = view_flat \
        ? "(transform_active ? (outer_off + ((ca_size_t)(#{finish_expr})) * axis_vstride) : ((ca_size_t)(#{finish_expr})))" \
        : "(#{finish_expr})"
      io.puts "      op[out_i++] = (#{oi[:c]}) #{finish_emit};"
    end
    if view_flat
      io.puts "      if ( transform_active ) {"
      io.puts "        for ( int8_t mm = (int8_t)(st.outer_ndim - 1); mm >= 0; mm-- ) {"
      io.puts "          if ( ++cur_outer_idx[mm] < st.outer_dims[mm] ) break;"
      io.puts "          cur_outer_idx[mm] = 0;"
      io.puts "        }"
      io.puts "      }"
    end

    io.puts "      }"
    io.puts "      ca_iter_state_finish(&st);"
    io.puts "      ca_iter_state_finish(&st_w);" if k[:array_arg]

    if k[:mask_policy]
      # Full reduction: if the sole output cell is masked, return CA_UNDEF.
      # keep_axis: skip the scalar shortcut and return vout (= [1,...,1]
      # entity, with mask bit set on co when masked).
      io.puts "      if ( naxes == ca->ndim && !keep_axis ) {"
      io.puts "        if ( op_mask && op_mask[0] ) return CA_UNDEF;"
      io.puts "        return #{ruby_wrap}(op[0]);"
      io.puts "      }"
    else
      io.puts "      if ( naxes == ca->ndim && !keep_axis ) return #{ruby_wrap}(op[0]);"
    end
    io.puts "      return vout;"
    io.puts "    }"
  end

  # CA_FIXLEN reduce helper.  A fixlen cell is a runtime-width byte blob
  # (K = ca->bytes, uniform across the array), which has no scalar C type
  # and so cannot ride CA_SLAB_REDUCE_T (that macro loads `v` as a typed T
  # and uses sizeof(T) for the contig check).  This is a bespoke slab walk
  # with an index-only accumulator: `best` points at the winning blob so
  # far, `best_i` is its flat slab-row-major position.  Cells are ordered
  # by memcmp over K bytes -- the same lexicographic total order the sort
  # family gives CA_FIXLEN (bit-identical to sort_index).  Strict compare
  # (memcmp < 0 / > 0) makes ties keep the first (lowest-index) cell, which
  # matches the numeric argmin / argmax first-wins convention.
  #
  # The walk mirrors CA_SLAB_REDUCE_T_EX's index semantics: `idx` runs
  # 0..slab_elements-1 in row-major order (innermost slab axis fastest) and
  # increments on every cell regardless of mask, so best_i is comparable to
  # the numeric argmin's best_i.  mask_policy is always :min_count here.
  def self.emit_reduce_native_fixlen(io, k, src)
    name      = k[:name]
    counting  = k[:fixlen] == :count_equal
    want_max  = %i[max argmax].include?(k[:fixlen])
    index_out = %i[argmin argmax].include?(k[:fixlen]) || counting
    cmp       = want_max ? ">" : "<"
    varg      = counting ? ", const char *value_arg" : ""

    io.puts
    io.puts "static VALUE"
    io.puts "#{name}_ki_native_fixlen (VALUE self, CArray *ca, int8_t *slab_axes, int8_t naxes, int keep_axis#{varg}, ca_size_t min_count)"
    io.puts "{"
    io.puts "  ca_size_t K = ca->bytes;   /* uniform fixlen byte width */"
    if index_out
      io.puts "  VALUE   vout = rb_ca_new_reduced(self, slab_axes, naxes, CA_INT64, keep_axis);"
    else
      io.puts "  VALUE   vout = rb_ca_new_reduced_bytes(self, slab_axes, naxes, CA_FIXLEN, K, keep_axis);"
    end
    io.puts "  CArray *co;"
    io.puts "  GetCArray(vout, co);"
    io.puts "  char       *op = (char *) co->ptr;"
    io.puts "  ca_iter_state st;"
    io.puts "  int rc = ca_iter_state_init_l2(&st, ca, CA_SLAB_AXES, slab_axes, naxes, 0);"
    io.puts "  if ( rc != CA_ITER_OK ) {"
    io.puts %Q[    rb_raise(rb_eRuntimeError, "%s: kernel_iterator init failed rc=%d", ca_calling_method_name(), rc);]
    io.puts "  }"
    io.puts "  char       *p;"
    io.puts "  boolean8_t *m;"
    io.puts "  ca_size_t   out_i   = 0;"
    io.puts "  boolean8_t *op_mask = NULL;   /* lazily allocated on first UNDEF */"
    io.puts "  while ( ca_iter_state_next_slab_axes(&st, &p, &m) ) {"
    if counting
      io.puts "    int64_t     cnt    = 0;"
    else
      io.puts "    const char *best   = NULL;"
      io.puts "    ca_size_t   best_i = 0;"
      io.puts "    (void) best_i;" unless index_out   # value output ignores the index
    end
    io.puts "    ca_size_t   masked_cnt = 0;"
    io.puts "    int8_t      sndim   = st.slab_ndim;"
    io.puts "    ca_size_t   sidx[CA_RANK_MAX] = { 0 };"
    io.puts "    ca_size_t   total   = st.slab_elements;"
    io.puts "    for ( ca_size_t idx = 0; idx < total; idx++ ) {"
    io.puts "      ca_size_t doff = 0, moff = 0;"
    io.puts "      for ( int8_t sk = 0; sk < sndim; sk++ ) {"
    io.puts "        doff += sidx[sk] * st.slab_strides[sk];"
    io.puts "        moff += sidx[sk] * st.slab_mask_strides[sk];"
    io.puts "      }"
    io.puts "      if ( m != NULL && m[moff] ) {"
    io.puts "        masked_cnt++;"
    io.puts "      }"
    io.puts "      else {"
    io.puts "        const char *q = (const char *) p + doff;"
    if counting
      io.puts "        if ( memcmp(q, value_arg, (size_t) K) == 0 ) {"
      io.puts "          cnt++;"
      io.puts "        }"
    else
      io.puts "        if ( best == NULL ) {"
      io.puts "          best = q; best_i = idx;"
      io.puts "        }"
      io.puts "        else if ( memcmp(q, best, (size_t) K) #{cmp} 0 ) {"
      io.puts "          best = q; best_i = idx;"
      io.puts "        }"
    end
    io.puts "      }"
    io.puts "      /* row-major odometer (innermost slab axis fastest) so idx"
    io.puts "         matches CA_SLAB_REDUCE_T's flat slab index. */"
    io.puts "      for ( int8_t sk = (int8_t)(sndim - 1); sk >= 0; sk-- ) {"
    io.puts "        if ( ++sidx[sk] < st.slab_dims[sk] ) break;"
    io.puts "        sidx[sk] = 0;"
    io.puts "      }"
    io.puts "    }"
    # A count over nothing is 0, not UNDEF: it needs no cell.
    io.puts "    if ( ca_too_few_present(st.slab_elements - masked_cnt, min_count, " \
            "#{counting ? 0 : 1}) ) {"
    io.puts "      if ( ! op_mask ) {"
    io.puts "        ca_create_mask(co);"
    io.puts "        op_mask = (boolean8_t *) co->mask->ptr;"
    io.puts "      }"
    io.puts "      op_mask[out_i] = 1;"
    if index_out
      io.puts "      ((int64_t *) op)[out_i] = 0;   /* sentinel; mask bit is what counts */"
    else
      io.puts "      memset(op + out_i * K, 0, (size_t) K);   /* sentinel; mask bit is what counts */"
    end
    io.puts "      out_i++;"
    io.puts "    }"
    io.puts "    else {"
    if counting
      io.puts "      ((int64_t *) op)[out_i] = cnt;"
    elsif index_out
      io.puts "      ((int64_t *) op)[out_i] = (int64_t) best_i;"
    else
      io.puts "      memcpy(op + out_i * K, best, (size_t) K);"
    end
    io.puts "      out_i++;"
    io.puts "    }"
    io.puts "  }"
    io.puts "  ca_iter_state_finish(&st);"
    io.puts "  if ( naxes == ca->ndim && !keep_axis ) {"
    io.puts "    if ( op_mask && op_mask[0] ) return CA_UNDEF;"
    if index_out
      io.puts "    return LL2NUM(((int64_t *) op)[0]);"
    else
      io.puts "    return rb_str_new(op, (long) K);"
    end
    io.puts "  }"
    io.puts "  return vout;"
    io.puts "}"
  end

  # L.1 (PROPOSAL_REDUCTION_LOOP_INTERCHANGE): emit the loop-interchange
  # fast-path body inside name_ki_native_<src>.  Runtime-eligible when the
  # source is a row-major entity (no mask, single reduce axis, axis is not
  # the innermost).  Output buffer holds T_OUT accumulators sized to the
  # product of inner contig axes (= dims after the reduce axis).  Outer
  # loop walks the reduce axis, inner SIMD loop accumulates contig into
  # the buffer -- the key inversion vs the default per-output-cell walk.
  #
  # Threshold gate (INNER >= 64 && INNER*M >= 1024) skips the path when
  # the size cannot amortise the alloc + 2-pass init/finish overhead.
  # The curve is L.7's job; initial values are seed estimates.
  # Two-pass centred variance / stddev emitter.
  #
  # Layout per slab:
  #   Pass 1: sum = Σ x_i   via CA_SLAB_REDUCE_T_PLUS_EX (SIMD :plus)
  #           masked_cnt is populated as a side effect.
  #   mask trigger: ca_too_few_present(n_valid, min_count, 1 or 2), 2 for
  #                 the :n_minus_1 divisor.
  #   Pass 2: M2 = Σ (x_i - mean)²  via the same macro with a centred
  #           REDUCE stmt.
  #   Finish: variance = M2 / DIVISOR (n or n-1); stddev variant applies
  #           sqrt(fmax(variance, 0.0)) — the clamp catches ε-level
  #           negatives introduced by SIMD lane reassociation on constant
  #           slabs (mathematically M2 >= 0).
  #
  # Per-src layout (numeric / complex / bool / object):
  #   numeric+bool: sum, mean: double; M2: double.
  #   complex:      sum, mean: double _Complex; M2: double (|d|²).
  #   object:       sum, mean: VALUE; M2: VALUE (Ruby numeric tower).
  #
  # This path bypasses the streaming (lazy-source) and loop-interchange
  # (per-cell out_buf) fast paths — both assume single-pass accumulation
  # and are not straightforward to adapt to two-pass.  PoC (M2 Max, 1M
  # f64) shows 1.75x slowdown vs the SIMD-vectorised one-pass form; the
  # accuracy gain (rel_err 8447x -> 4e-4 at mean=1e9) is the point.
  def self.emit_reduce_native_two_pass_centred(io, k, src)
    name = k[:name]
    si   = DTYPES[src]
    oi   = output_info(k, src)
    ruby_wrap = ruby_scalar(k, oi)

    # Per-src plumbing.
    #   sum_c    : C type of sum / mean
    #   sum_init : init literal for sum
    #   p1_body  : Pass 1 reduce statement (populates `sum`)
    #   mean_c   : declaration+assignment for `mean`
    #   p2_body  : Pass 2 reduce statement (populates `M2`, using `mean`)
    #   var_expr : variance expression (before optional sqrt_clamp)
    #   out_zero : zero value in output C type (for degenerate cnt cases)
    #   out_cast : cast-to-output syntax
    # p1_expr / p2_expr: function-like macro BODIES (parameter __x) for the
    # 8-way-split contig path (CA_SLAB_REDUCE_SUM8_EX).  nil for :object,
    # which keeps the scalar rb_funcall path (CA_SLAB_REDUCE_T_EX).
    p1_expr = p2_expr = nil
    if src == :object
      sum_c    = "VALUE"
      sum_init = "INT2FIX(0)"
      p1_body  = 'sum = rb_funcall(sum, rb_intern("+"), 1, v)'
      # mean = sum / n_valid, exact for Integer (ca_object_quo)
      mean_setup = 'VALUE mean = ca_object_quo(sum, LONG2NUM(n_valid));'
      # d = v - mean; M2 += d * d;  all VALUE arithmetic.
      p2_body = <<~C.chomp
        VALUE __d = rb_funcall(v, rb_intern("-"), 1, mean);
        M2 = rb_funcall(M2, rb_intern("+"), 1, rb_funcall(__d, rb_intern("*"), 1, __d))
      C
      m2_c    = "VALUE"
      m2_init = "INT2FIX(0)"
      # variance = M2 / divisor
      # divisor is int (n_valid or n_valid - 1)
      var_expr = ->(divisor_expr) {
        %Q[ca_object_quo(M2, LONG2NUM(#{divisor_expr}))]
      }
      out_zero = "INT2FIX(0)"
    elsif src == :bool
      sum_c    = "double"
      sum_init = "0.0"
      p1_body  = "sum += (double) v"
      p1_expr  = "((double)(__x))"
      mean_setup = "double mean = sum / (double) n_valid;"
      p2_body = "double __d = (double) v - mean; M2 += __d * __d"
      p2_expr = "(((double)(__x) - mean) * ((double)(__x) - mean))"
      m2_c    = "double"
      m2_init = "0.0"
      var_expr = ->(divisor_expr) { "M2 / (double)(#{divisor_expr})" }
      out_zero = "0.0"
    elsif CMPLX_DTYPES.include?(src)
      sum_c    = si[:c]   # cmplx128 / cmplx64
      sum_init = "0"
      p1_body  = "sum += v"
      p1_expr  = "(__x)"
      mean_setup = "#{si[:c]} mean = sum / (#{si[:c]})(double) n_valid;"
      p2_body = <<~C.chomp
        #{si[:c]} __d = v - mean;
        M2 += creal(__d) * creal(__d) + cimag(__d) * cimag(__d)
      C
      p2_expr = "(creal((__x) - mean) * creal((__x) - mean) + " \
                "cimag((__x) - mean) * cimag((__x) - mean))"
      m2_c    = "double"
      m2_init = "0.0"
      var_expr = ->(divisor_expr) { "M2 / (double)(#{divisor_expr})" }
      out_zero = "0.0"
    else
      # numeric integer / float
      sum_c    = "double"
      sum_init = "0.0"
      p1_body  = "sum += (double) v"
      p1_expr  = "((double)(__x))"
      mean_setup = "double mean = sum / (double) n_valid;"
      p2_body = "double __d = (double) v - mean; M2 += __d * __d"
      p2_expr = "(((double)(__x) - mean) * ((double)(__x) - mean))"
      m2_c    = "double"
      m2_init = "0.0"
      var_expr = ->(divisor_expr) { "M2 / (double)(#{divisor_expr})" }
      out_zero = "0.0"
    end

    divisor_expr = (k[:divisor] == :n_minus_1) ? "n_valid - 1" : "n_valid"
    required_min = (k[:divisor] == :n_minus_1) ? 2 : 1

    # Wrap variance expression in sqrt_clamp for stddev.
    inner_var = var_expr.call(divisor_expr)
    finish_expr = if k[:output_transform] == :sqrt_clamp
                    if src == :object
                      # Object stddev outputs f64 (BigMath.sqrt is user's job).
                      "ca_sqrt_clamp(NUM2DBL(#{inner_var}))"
                    else
                      "ca_sqrt_clamp(#{inner_var})"
                    end
                  else
                    inner_var
                  end

    # Output C type (:f64 for numeric/complex/bool variance/stddev,
    # :object for object variance, :f64 for object stddev).
    out_c = oi[:c]

    # Zero in the OUTPUT C type -- distinct from sum_init (which lives in
    # the intermediate accumulator type).  Used for degenerate returns
    # (all-masked masked write, n_valid < required_min).  For object
    # output this is INT2FIX(0); for numeric/f64 it's 0.0; for complex 0.
    # A common trap: object stddev has output f64 with source object, so
    # sum_init is INT2FIX(0) but out_zero must be 0.0 -- (double)INT2FIX(0)
    # equals 1.0, not 0.
    out_zero_typed = if out_c == "VALUE"
                       "INT2FIX(0)"
                     elsif out_c == "double" || out_c == "float"
                       "0.0"
                     else
                       "0"
                     end

    # min_count sentinel arg is always present (all four kernels use it).
    extra_args = ", ca_size_t min_count"

    # Fewer than required_min valid cells (2 for the n-1 divisor) leave the
    # statistic undefined, so the cell is UNDEF: the sample variance of one
    # value is 0/0.

    # Reduce-call plumbing.  :object keeps the scalar rb_funcall loop
    # (CA_SLAB_REDUCE_T_EX).  Every other src uses the 8-way accumulator
    # split (CA_SLAB_REDUCE_SUM8_EX) driven by function-like EXPR macros,
    # defined at file scope with a per-kernel/src-unique name so the P2
    # macro's `mean` reference resolves inside the emitted function and no
    # preprocessor directive lands inside the heredoc body.  This is the
    # variance/stddev AVX2-regression fix (2026-07-18): GCC won't split the
    # pragma-simd FMA reduction into multiple accumulators, so we write the
    # split in source (see the CA_SLAB_REDUCE_SUM8_EX header comment).
    if src == :object
      expr_macro_defs   = ""
      expr_macro_undefs = ""
      p1_reduce_call = "CA_SLAB_REDUCE_T_EX(#{si[:c]}, st, p, m, sum, #{sum_init}, #{p1_body}, masked_cnt);"
      p2_reduce_call = "CA_SLAB_REDUCE_T_EX(#{si[:c]}, st, p, m, M2, #{m2_init}, #{p2_body}, __unused_mc);"
    else
      p1_macro = "__#{name}_#{src}_P1EXPR"
      p2_macro = "__#{name}_#{src}_P2EXPR"
      expr_macro_defs   = "#define #{p1_macro}(__x) #{p1_expr}\n" \
                          "#define #{p2_macro}(__x) #{p2_expr}\n"
      expr_macro_undefs = "#undef #{p1_macro}\n#undef #{p2_macro}\n"
      if %i[i8 u8 i16 u16].include?(src)
        # Per-cell conversion to double does not vectorize for these widths
        # (see the CA_SLAB_REDUCE_*_NARROW_EX header comments).
        q_c = %i[i8 u8].include?(src) ? "int32_t" : "int64_t"
        p1_reduce_call = "CA_SLAB_REDUCE_SUM8_NARROW_EX(#{si[:c]}, #{sum_c}, st, p, m, sum, #{sum_init}, #{p1_macro}, masked_cnt);"
        p2_reduce_call = "CA_SLAB_REDUCE_M2_NARROW_EX(#{si[:c]}, #{q_c}, st, p, m, M2, #{m2_init}, mean, #{p2_macro}, __unused_mc);"
      else
        p1_reduce_call = "CA_SLAB_REDUCE_SUM8_EX(#{si[:c]}, #{sum_c}, st, p, m, sum, #{sum_init}, #{p1_macro}, masked_cnt);"
        p2_reduce_call = "CA_SLAB_REDUCE_SUM8_EX(#{si[:c]}, #{m2_c}, st, p, m, M2, #{m2_init}, #{p2_macro}, __unused_mc);"
      end
    end

    io.puts
    io.print expr_macro_defs
    io.puts <<~C
      static VALUE
      #{name}_ki_native_#{src} (VALUE self, CArray *ca, int8_t *slab_axes, int8_t naxes, int keep_axis#{extra_args})
      {
        VALUE   vout  = rb_ca_new_reduced(self, slab_axes, naxes, #{oi[:ca]}, keep_axis);
        CArray *co;
        GetCArray(vout, co);
        #{out_c} *op = (#{out_c} *) co->ptr;
        ca_iter_state st;
        int rc = ca_iter_state_init_l2(&st, ca, CA_SLAB_AXES,
                                       slab_axes, naxes, 0);
        if ( rc != CA_ITER_OK ) {
          rb_raise(rb_eRuntimeError,
                   "%s: kernel_iterator init failed rc=%d", ca_calling_method_name(), rc);
        }
        char       *p;
        boolean8_t *m;
        ca_size_t   out_i = 0;
        boolean8_t *op_mask = NULL;   /* lazily allocated on first UNDEF */
        while ( ca_iter_state_next_slab_axes(&st, &p, &m) ) {
          /* Pass 1: sum = Σx (+ masked_cnt) */
          #{sum_c} sum = #{sum_init};
          ca_size_t masked_cnt = 0;
          #{p1_reduce_call}
          ca_size_t n_valid = st.slab_elements - masked_cnt;
          int __trigger = ca_too_few_present(n_valid, min_count, #{required_min});
          if ( __trigger ) {
            if ( ! op_mask ) {
              ca_create_mask(co);
              op_mask = (boolean8_t *) co->mask->ptr;
            }
            op_mask[out_i] = 1;
            op[out_i++] = (#{out_c}) #{out_zero_typed};
          } else {
            #{mean_setup}
            /* Pass 2: M2 = Σ (x - mean)² */
            #{m2_c} M2 = #{m2_init};
            ca_size_t __unused_mc = 0;
            #{p2_reduce_call}
            op[out_i++] = (#{out_c})(#{finish_expr});
          }
        }
        ca_iter_state_finish(&st);
        /* Full-reduction scalar shortcut: naxes == ca->ndim and no
           keep_axis means the output is a 1-element CArray; unwrap it to
           the ruby scalar (matches the standard reduce emit path lines
           1811-1817).  Full reduction with all-masked returns CA_UNDEF. */
        if ( naxes == ca->ndim && !keep_axis ) {
          if ( op_mask && op_mask[0] ) return CA_UNDEF;
          return #{ruby_wrap}(op[0]);
        }
        return vout;
      }
    C
    io.print expr_macro_undefs
  end

  # Short-fiber fast path (shortcut short_fiber_reduce): a single-axis
  # reduction over the innermost axis of a row-major buffer whose fibers are
  # short.  The general walk asks the kernel iterator for each fiber, and for
  # fibers of a few cells that per-fiber step costs more than the cells
  # (1M fibers of 4 float64 cells: 12.6 ms against 1.0 ms for a plain loop,
  # M2 Max).  Here every fiber is folded in place from the buffer, in the
  # order the general walk folds it, into scalar accumulators.  Eligibility
  # is the loop interchange's (same reduction kinds, no mask, an alias
  # attach); a fiber longer than 32 cells (16 for min / max) goes to the
  # general walk, which is already faster than this loop there.
  def self.emit_reduce_short_fiber(io, k, si, oi, src, reduce_stmt, finish_expr,
                                   multi_finishes: nil)
    buf_kinds = %i[plus star min max]
    rk = k[:reduction_kind]
    if buf_kinds.include?(rk)
      acc_vars = [k[:state].keys.first]
      induction_var = nil
    else
      acc_vars = k[:state].keys.select { |v| buf_kinds.include?(rk[v]) }
      ind_pair = rk.find { |_, kind| kind == :induction }
      induction_var = ind_pair && ind_pair[0]
    end

    info = acc_vars.map do |v|
      { var: v,
        c_type: resolve_state_type(k[:state][v], oi, si, src),
        init: resolve_init_expr(k[:init][v], oi, si, src) }
    end

    reduce_sf  = reduce_stmt.dup
    finish_sfs = (multi_finishes || [finish_expr]).map(&:dup)
    if induction_var
      ind_pat = Regexp.escape(induction_var.to_s)
      reduce_sf = reduce_sf.gsub(/\b#{ind_pat}\+\+/, "0")
                           .gsub(/\+\+\b#{ind_pat}\b/, "0")
      finish_sfs = finish_sfs.map { |f| f.gsub(/\b#{ind_pat}\b/, "((int64_t)__sf_M)") }
    end
    # One output, or a pair of them (an outputs: 2 kernel).
    outs = multi_finishes ? %w[a b] : [nil]
    vout_decls = outs.map do |o|
      sfx = o ? "_#{o}" : ""
      "VALUE   vout#{sfx} = rb_ca_new_reduced(self, slab_axes, naxes, #{oi[:ca]}, keep_axis);\n" \
      "      CArray *co#{sfx};\n" \
      "      GetCArray(vout#{sfx}, co#{sfx});\n" \
      "      #{oi[:c]} *op#{sfx} = (#{oi[:c]} *) co#{sfx}->ptr;"
    end.join("\n      ")
    writes = outs.zip(finish_sfs).map do |o, f|
      "op#{o ? "_#{o}" : ""}[__sf_o] = (#{oi[:c]}) (#{f});"
    end.join("\n        ")
    ret = multi_finishes ? "rb_assoc_new(vout_a, vout_b)" : "vout"

    decls = info.map { |i| "#{i[:c_type]} #{i[:var]} = (#{i[:c_type]}) (#{i[:init]});" }
                .join("\n              ")

    # A float min / max whose accumulator is still at the init saw only NaN
    # or only +/-INFINITY; the fiber is re-read to tell which, as the
    # general walk's all-NaN rule answers NaN for the first.
    nan_fixup =
      if k[:all_nan_result] == :nan && FLOAT_DTYPES.include?(src) && info.size == 1
        i = info.first
        <<~C.rstrip
              if ( #{i[:var]} == (#{i[:c_type]}) (#{i[:init]}) ) {
                int __sf_seen = 0;
                for ( ca_size_t __j = 0; __j < __sf_M; __j++ ) __sf_seen |= (__sf_row[__j] == __sf_row[__j]);
                if ( ! __sf_seen ) #{i[:var]} = (#{i[:c_type]}) NAN;
              }
        C
      else
        ""
      end

    # A min / max fold is a compare per cell that the general walk splits
    # eight ways; past 16 cells that split is faster than this loop.
    max_m = info.any? { |i| %i[min max].include?(buf_kinds.include?(rk) ? rk : rk[i[:var]]) } ? 16 : 32

    io.puts <<~C
        if ( naxes == 1
             && ca->ndim >= 2
             && slab_axes[0] == (int8_t)(ca->ndim - 1)
             && ca->dim[ca->ndim - 1] >= 1
             && ca->dim[ca->ndim - 1] <= #{max_m}
             && ! ca_has_mask(ca)
             && ca_attach_is_alias(ca)
             && ca_fast_path(CA_SC_SHORT_FIBER_REDUCE) ) {
          ca_size_t __sf_M     = ca->dim[ca->ndim - 1];
          ca_size_t __sf_OUTER = ca->elements / __sf_M;
          #{vout_decls}
          ca_attach(ca);   /* window: numeric lanes only, nothing raises inside; O(1) alias attach */
          const #{si[:c]} *p_root = (const #{si[:c]} *) ca->ptr;
          for ( ca_size_t __sf_o = 0; __sf_o < __sf_OUTER; __sf_o++ ) {
            const #{si[:c]} *__sf_row = p_root + __sf_o * __sf_M;
            #{decls}
            for ( ca_size_t __j = 0; __j < __sf_M; __j++ ) {
              #{si[:c]} v = __sf_row[__j];
              #{reduce_sf};
              (void) v;
            }
    #{nan_fixup}
            #{writes}
          }
          ca_detach(ca);
          return #{ret};
        }
    C
  end

  def self.emit_reduce_loop_interchange(io, k, si, oi, ruby_wrap, src,
                                        acc_var, acc_init, reduce_stmt, finish_expr,
                                        multi_finishes: nil)
    # Classify state vars by reduction_kind:
    #   :plus / :star / :min / :max -> per-cell out_buf (one buffer per var)
    #   :induction                  -> precomputed scalar (__li_M), drop ++
    buf_kinds = %i[plus star min max]
    rk = k[:reduction_kind]
    if buf_kinds.include?(rk)
      buf_vars = [k[:state].keys.first]
      induction_var = nil
    else
      buf_vars = k[:state].keys.select { |v| buf_kinds.include?(rk[v]) }
      ind_pair = rk.find { |_, kind| kind == :induction }
      induction_var = ind_pair && ind_pair[0]
    end

    # For each buf var, resolve C type + init expression.
    plus_info = buf_vars.map do |v|
      c_type = resolve_state_type(k[:state][v], oi, si, src)
      init_e = resolve_init_expr(k[:init][v], oi, si, src)
      buf_name = "__li_buf_#{v}"
      { var: v, c_type: c_type, init: init_e, buf: buf_name }
    end

    # Substitute each plus var -> buf_<var>[__j] in reduce + finish.
    # An outputs: 2 kernel (multi_finishes) writes one output per finish.
    reduce_li  = reduce_stmt.dup
    finish_lis = (multi_finishes || [finish_expr]).map(&:dup)
    plus_info.each do |pi|
      pat = /\b#{Regexp.escape(pi[:var].to_s)}\b/
      reduce_li  = reduce_li.gsub(pat, "#{pi[:buf]}[__j]")
      finish_lis = finish_lis.map { |f| f.gsub(pat, "#{pi[:buf]}[__j]") }
    end

    if induction_var
      # Drop the induction increment from the inner-loop body -- cnt is
      # precomputed as __li_M outside.  Substitute cnt++ -> 0 to keep
      # comma-expression operands syntactically valid.
      ind_pat = Regexp.escape(induction_var.to_s)
      reduce_li = reduce_li.gsub(/\b#{ind_pat}\+\+/, "0")
                           .gsub(/\+\+\b#{ind_pat}\b/, "0")
      # In finish: cnt -> __li_M (cast to int64_t to match state type).
      finish_lis = finish_lis.map { |f| f.gsub(/\b#{ind_pat}\b/, "((int64_t)__li_M)") }
    end

    # L.7: tile INNER into L1d-friendly chunks (TILE = 512 f64 cells =
    # 4 KiB).  Output buffer fits in L1d regardless of INNER size; rows
    # read are streaming (= each iteration's row is a fresh contig read).
    # Buffer always stack-allocated (no heap path), one per :plus state.
    #
    # Why 512: Apple M2 L1d = 64 KiB but shared with code + row reads.
    # 512 cells × 8 B = 4 KiB per buf × (variance has 2 = 8 KiB) +
    # row read 4 KiB streaming = comfortable margin within L1d.
    buf_decls = plus_info.map do |pi|
      "          #{pi[:c_type]}  #{pi[:buf]}[512];\n"
    end.join

    # all-NaN fix-up for the tiled core (see emit_all_nan_fixup for the
    # reduction counterpart).  Each output cell of a tile has its own
    # accumulator, so the check is per column: a column whose accumulator
    # is still at the init either saw only NaN or only +/-INFINITY.
    #
    # The `_Pragma("omp simd")` j-loop is left alone -- carrying a
    # "saw a number" flag beside the accumulator would double its loads
    # and stores on every cell of every column.  Instead the tile is
    # tested once after the M loop (tile_len comparisons against M *
    # tile_len already done), and only a tile that holds a suspicious
    # column re-reads its rows.
    li_nan_fixup =
      if k[:all_nan_result] == :nan && FLOAT_DTYPES.include?(src) &&
         plus_info.size == 1
        pi = plus_info.first
        seen_buf = "__li_buf_seen"
        lambda do |m_step|
          <<~C.rstrip
                    {
                      int __li_susp = 0;
                      for ( ca_size_t __j = 0; __j < __li_tile_len; __j++ ) {
                        if ( #{pi[:buf]}[__j] == (#{pi[:c_type]}) (#{pi[:init]}) ) { __li_susp = 1; break; }
                      }
                      if ( __li_susp ) {
                        int8_t #{seen_buf}[512];
                        for ( ca_size_t __j = 0; __j < __li_tile_len; __j++ ) #{seen_buf}[__j] = 0;
                        for ( ca_size_t __li_i = 0; __li_i < __li_M; __li_i++ ) {
                          const #{si[:c]} *__li_row = __li_plane + __li_i * #{m_step} + __li_tile;
                          for ( ca_size_t __j = 0; __j < __li_tile_len; __j++ ) {
                            #{seen_buf}[__j] |= (__li_row[__j] == __li_row[__j]);
                          }
                        }
                        for ( ca_size_t __j = 0; __j < __li_tile_len; __j++ ) {
                          if ( ! #{seen_buf}[__j] ) #{pi[:buf]}[__j] = (#{pi[:c_type]}) NAN;
                        }
                      }
                    }
          C
        end
      else
        lambda { |_m_step| "" }
      end
    init_loops = plus_info.map do |pi|
      "              for ( ca_size_t __j = 0; __j < __li_tile_len; __j++ ) {\n" \
      "                #{pi[:buf]}[__j] = (#{pi[:c_type]}) (#{pi[:init]});\n" \
      "              }\n"
    end.join

    # The L.7 core (OUTER / INNER-tile / M nested loops): parametrized by
    # the source base pointer, output base pointer, and outer count so it
    # can be emitted once for the Tier 1 single-buffer path (entity / alias
    # view) and once per parent for the Tier 2 CAStack path.  __li_M,
    # __li_INNER, __li_TILE, __li_plane_elems and the buffers are shared
    # C scope, so only the three operands vary.
    # The M loop.  An outputs: 2 kernel keeps two buffers, so a cell costs
    # two buffer loads and stores; it folds four rows per pass over the
    # tile, which keeps the buffers in registers across them.
    one_row = <<~C.rstrip
                    for ( ; __li_i < __li_M; __li_i++ ) {
                      const #{si[:c]} *__li_row = __li_plane + __li_i * __li_INNER + __li_tile;
                      _Pragma("omp simd")
                      for ( ca_size_t __j = 0; __j < __li_tile_len; __j++ ) {
                        #{si[:c]} v = __li_row[__j];
                        #{reduce_li};
                        (void) v;
                      }
                    }
    C
    rows_loop =
      if multi_finishes
        four = (0..3).map { |r| "{ #{si[:c]} v = __li_row#{r}[__j]; #{reduce_li}; (void) v; }" }
                     .join("\n" + " " * 24)
        <<~C.rstrip
                    ca_size_t __li_i = 0;
                    for ( ; __li_i + 4 <= __li_M; __li_i += 4 ) {
                      const #{si[:c]} *__li_row0 = __li_plane + __li_i * __li_INNER + __li_tile;
                      const #{si[:c]} *__li_row1 = __li_row0 + __li_INNER;
                      const #{si[:c]} *__li_row2 = __li_row1 + __li_INNER;
                      const #{si[:c]} *__li_row3 = __li_row2 + __li_INNER;
                      _Pragma("omp simd")
                      for ( ca_size_t __j = 0; __j < __li_tile_len; __j++ ) {
                        #{four}
                      }
                    }
        #{one_row}
        C
      else
        "                ca_size_t __li_i = 0;\n" + one_row
      end

    core = lambda do |pr, opv, outer|
      writes = Array(opv).zip(finish_lis).map do |o, f|
        "#{o}[__li_o * __li_INNER + __li_tile + __j] = (#{oi[:c]}) (#{f});"
      end.join("\n" + " " * 22)
      <<~C.rstrip
                for ( ca_size_t __li_o = 0; __li_o < #{outer}; __li_o++ ) {
                  const #{si[:c]} *__li_plane = #{pr} + __li_o * __li_plane_elems;
                  for ( ca_size_t __li_tile = 0; __li_tile < __li_INNER; __li_tile += __li_TILE ) {
                    ca_size_t __li_tile_len = (__li_INNER - __li_tile < __li_TILE)
                                              ? (__li_INNER - __li_tile) : __li_TILE;
        #{init_loops.rstrip}
        #{rows_loop}
        #{li_nan_fixup.call("__li_INNER")}
                    for ( ca_size_t __j = 0; __j < __li_tile_len; __j++ ) {
                      #{writes}
                    }
                  }
                }
      C
    end

    if multi_finishes
      # outputs: 2: the Tier 1 path only (an entity or a contiguous alias
      # view), into a pair of reduced arrays.
      io.puts <<~C
          if ( naxes == 1
               && slab_axes[0] != (int8_t)(ca->ndim - 1)
               && ! ca_has_mask(ca)
               && ca_attach_is_alias(ca)
               && ca_fast_path(CA_SC_LOOP_INTERCHANGE) ) {
            int8_t    __li_ax    = slab_axes[0];
            ca_size_t __li_M     = ca->dim[__li_ax];
            ca_size_t __li_INNER = 1;
            for ( int8_t __k = (int8_t)(__li_ax + 1); __k < ca->ndim; __k++ ) __li_INNER *= ca->dim[__k];
            ca_size_t __li_OUTER = 1;
            for ( int8_t __k = 0; __k < __li_ax; __k++ ) __li_OUTER *= ca->dim[__k];
            if ( __li_INNER >= 64 && __li_M * __li_INNER >= 1024 ) {
              VALUE   vout_a = rb_ca_new_reduced(self, slab_axes, naxes, #{oi[:ca]}, keep_axis);
              VALUE   vout_b = rb_ca_new_reduced(self, slab_axes, naxes, #{oi[:ca]}, keep_axis);
              CArray *co_a, *co_b;
              GetCArray(vout_a, co_a);
              GetCArray(vout_b, co_b);
              #{oi[:c]} *op_a = (#{oi[:c]} *) co_a->ptr;
              #{oi[:c]} *op_b = (#{oi[:c]} *) co_b->ptr;
              ca_attach(ca);   /* window: numeric lanes only, nothing raises inside; O(1) alias attach */
              const #{si[:c]} *p_root = (const #{si[:c]} *) ca->ptr;
      #{buf_decls.rstrip}
              ca_size_t __li_plane_elems = __li_M * __li_INNER;
              const ca_size_t __li_TILE = 512;
      #{core.call("p_root", %w[op_a op_b], "__li_OUTER")}
              ca_detach(ca);
              return rb_assoc_new(vout_a, vout_b);
            }
          }
      C
      return
    end

    io.puts <<~C
        /* L.1 / L.7: loop-interchange fast path with inner-tiling
           (PROPOSAL_REDUCTION_LOOP_INTERCHANGE).
           MEMO_REDUCTION_FASTPATH_ENTITY_ONLY_GUARD Tier 1: extend from
           entity-only to any contig row-major buffer.  ca_attach_is_alias
           is true for CA_OBJ_ARRAY and for CAStride-family views whose
           composed strides are row-major contiguous (CARefer reshape,
           contig CABlock, CAFarray, alias CAStride, ...); ca_attach then
           exposes ca->ptr as that buffer at O(1) cost (no materialise). */
        if ( naxes == 1
             && slab_axes[0] != (int8_t)(ca->ndim - 1)
             && ! ca_has_mask(ca)
             && ca_attach_is_alias(ca)
             && ca_fast_path(CA_SC_LOOP_INTERCHANGE) ) {
          int8_t    __li_ax    = slab_axes[0];
          ca_size_t __li_M     = ca->dim[__li_ax];
          ca_size_t __li_INNER = 1;
          for ( int8_t __k = (int8_t)(__li_ax + 1); __k < ca->ndim; __k++ ) __li_INNER *= ca->dim[__k];
          ca_size_t __li_OUTER = 1;
          for ( int8_t __k = 0; __k < __li_ax; __k++ ) __li_OUTER *= ca->dim[__k];

          /* Threshold gate: skip when too small to amortise alloc + 2-pass overhead. */
          if ( __li_INNER >= 64 && __li_M * __li_INNER >= 1024 ) {
            VALUE   vout = rb_ca_new_reduced(self, slab_axes, naxes, #{oi[:ca]}, keep_axis);
            CArray *co;
            GetCArray(vout, co);
            #{oi[:c]} *op = (#{oi[:c]} *) co->ptr;
            ca_attach(ca);   /* window: numeric lanes only, nothing raises inside; O(1) alias attach */
            const #{si[:c]} *p_root = (const #{si[:c]} *) ca->ptr;

            /* Per-buffer stack accumulators (one per :plus state, sized
               to L7 TILE = 512 cells regardless of INNER). */
    #{buf_decls.rstrip}

            ca_size_t __li_plane_elems = __li_M * __li_INNER;
            const ca_size_t __li_TILE = 512;
    #{core.call("p_root", "op", "__li_OUTER")}
            ca_detach(ca);

            if ( naxes == ca->ndim && !keep_axis ) return #{ruby_wrap}(op[0]);   /* unreachable: ax != innermost && naxes == 1 < ndim */
            return vout;
          }
        }

        /* MEMO_REDUCTION_FASTPATH_ENTITY_ONLY_GUARD Tier 2: CAStack source.
           view.reduce(axis: ax>=1) is exactly K independent per-parent
           reduces over (ax - 1) of each contiguous parent; output row k
           = parent k's reduced plane.  Run the L.7 core per parent (each
           attach is O(1) for entity parents), no whole-view materialise.

           K.3 (PROPOSAL_CASTACK_K_AXIS, 2026-06-20): gated to k_axis == 0
           because the per-parent output layout in dst assumes K is the
           outermost output axis (= each parent contributes a contiguous
           block of parent_OUTER * parent_INNER cells).  For k_axis != 0
           the parents' outputs are interleaved in dst -- generalising
           the output stride is doable but out of K.3 scope.  The
           dispatch falls through to ca_iter_state_init_l2 SLAB_AXES
           which engages the K.3-generalised tile cache. */
        if ( naxes == 1
             && slab_axes[0] >= 1
             && slab_axes[0] != (int8_t)(ca->ndim - 1)
             && ! ca_has_mask(ca)
             && ca_func[ca->obj_type].attach == ca_stack_func.attach
             && ((CAStack *) ca)->k_axis == 0
             && ca_fast_path(CA_SC_STACK_LOOP_INTERCHANGE) ) {
          CAStack  *__li_st    = (CAStack *) ca;
          int8_t    __li_ax    = slab_axes[0];
          ca_size_t __li_M     = ca->dim[__li_ax];
          ca_size_t __li_INNER = 1;
          for ( int8_t __k = (int8_t)(__li_ax + 1); __k < ca->ndim; __k++ ) __li_INNER *= ca->dim[__k];
          ca_size_t __li_OUTER = 1;   /* parent outer = dims 1..ax-1 (excludes K = axis 0) */
          for ( int8_t __k = 1; __k < __li_ax; __k++ ) __li_OUTER *= ca->dim[__k];

          /* Bail to the generic path if any parent carries a mask (the
             core reads parent->ptr without mask awareness). */
          int __li_ok = 1;
          for ( int32_t __kk = 0; __kk < __li_st->n_parents; __kk++ ) {
            if ( ca_has_mask(__li_st->parents[__kk]) ) { __li_ok = 0; break; }
          }

          if ( __li_ok && __li_INNER >= 64 && __li_M * __li_INNER >= 1024 ) {
            VALUE   vout = rb_ca_new_reduced(self, slab_axes, naxes, #{oi[:ca]}, keep_axis);
            CArray *co;
            GetCArray(vout, co);
            #{oi[:c]} *op = (#{oi[:c]} *) co->ptr;

    #{buf_decls.rstrip}

            ca_size_t __li_plane_elems = __li_M * __li_INNER;
            ca_size_t __li_parent_out  = __li_OUTER * __li_INNER;
            const ca_size_t __li_TILE = 512;
            for ( int32_t __kk = 0; __kk < __li_st->n_parents; __kk++ ) {
              ca_attach(__li_st->parents[__kk]);   /* window: a parent may run Ruby to fill itself (a CAObject's copy_data); a raising attach holds nothing and the earlier parents are already detached, and the numeric loop after it does not raise */
              const #{si[:c]} *p_root = (const #{si[:c]} *) __li_st->parents[__kk]->ptr;
              #{oi[:c]} *__li_op_k = op + (ca_size_t) __kk * __li_parent_out;
    #{core.call("p_root", "__li_op_k", "__li_OUTER")}
              ca_detach(__li_st->parents[__kk]);
            }

            return vout;
          }
        }

        /* M.1.0 + M.2.0a (PROPOSAL_MKKERNEL_TIER2_K_AXIS_GEN, 2026-06-20):
           Tier 2 fast path for CAStack with k_axis > 0, covering two
           structurally-equivalent cases:

             M.1  ax > k_axis              parent INNER all post-K in output
             M.2a ax < k_axis = ax + 1     parent INNER all post-K in output
                                           (K directly after reduce axis)

           In both cases parent INNER axes remain contig at the output
           tail (j-stride 1 preserved -> SIMD tile write maintained),
           parent PRE axes form a scattered OUTER (per-OUTER output base
           computed via output stride table + carry-increment multi-index).
           The k_axis == 0 branch above stays as the tightest fast path
           (PRE contig in output, no scatter).

           Out of this branch: M.2b (ax < k_axis - 1) where parent INNER
           is split by K in output (= INNER tile write becomes scatter,
           SIMD-impacting).  Falls through to the generic init_l2
           SLAB_AXES path. */
        if ( naxes == 1
             && slab_axes[0] >= 1
             && slab_axes[0] != (int8_t)(ca->ndim - 1)
             && ! ca_has_mask(ca)
             && ca_func[ca->obj_type].attach == ca_stack_func.attach
             && ((CAStack *) ca)->k_axis > 0
             && ( slab_axes[0] > ((CAStack *) ca)->k_axis
                  || slab_axes[0] + 1 == ((CAStack *) ca)->k_axis )
             && ca_fast_path(CA_SC_STACK_LOOP_INTERCHANGE) ) {
          CAStack  *__li_st    = (CAStack *) ca;
          int8_t    __li_ax    = slab_axes[0];
          int8_t    __li_kax   = (int8_t) __li_st->k_axis;
          CArray   *__li_p0    = __li_st->parents[0];        /* shape representative */
          int8_t    __li_pa    = (__li_ax < __li_kax) ? __li_ax : (int8_t)(__li_ax - 1);
          int8_t    __li_kax_out = (__li_ax < __li_kax) ? (int8_t)(__li_kax - 1) : __li_kax;
          ca_size_t __li_M     = __li_p0->dim[__li_pa];      /* = ca->dim[__li_ax] for ax != kax */
          ca_size_t __li_INNER = 1;
          for ( int8_t __k = (int8_t)(__li_pa + 1); __k < __li_p0->ndim; __k++ ) __li_INNER *= __li_p0->dim[__k];
          ca_size_t __li_OUTER = 1;
          for ( int8_t __k = 0; __k < __li_pa; __k++ ) __li_OUTER *= __li_p0->dim[__k];

          /* Bail to the generic path if any parent carries a mask. */
          int __li_ok = 1;
          for ( int32_t __kk = 0; __kk < __li_st->n_parents; __kk++ ) {
            if ( ca_has_mask(__li_st->parents[__kk]) ) { __li_ok = 0; break; }
          }

          if ( __li_ok && __li_INNER >= 64 && __li_M * __li_INNER >= 1024 ) {
            VALUE   vout = rb_ca_new_reduced(self, slab_axes, naxes, #{oi[:ca]}, keep_axis);
            CArray *co;
            GetCArray(vout, co);
            #{oi[:c]} *op = (#{oi[:c]} *) co->ptr;

            /* Output row-major stride table (length = ca->ndim - 1).
               Output position vo maps to view position vv = (vo < ax) ? vo : vo + 1. */
            ca_size_t __li_out_stride[CA_RANK_MAX];
            {
              ca_size_t __li_s = 1;
              for ( int8_t __vo = (int8_t)(ca->ndim - 2); __vo >= 0; __vo-- ) {
                int8_t __vv = (__vo < __li_ax) ? __vo : (int8_t)(__vo + 1);
                __li_out_stride[__vo] = __li_s;
                __li_s *= ca->dim[__vv];
              }
            }
            ca_size_t __li_k_stride = __li_out_stride[__li_kax_out];

            /* Per-parent-PRE output strides + dims.  PRE view position
               vp = (pd < kax) ? pd : pd + 1.  PRE output position
               vo = (vp < ax) ? vp : vp - 1.  For M.1 (ax > kax) all PRE
               view pos < ax so vo = vp.  For M.2a (ax < kax = ax+1) all
               PRE pd < ax < kax so vp = pd and vo = pd. */
            ca_size_t __li_pre_out_stride[CA_RANK_MAX];
            ca_size_t __li_pre_dim[CA_RANK_MAX];
            for ( int8_t __pd = 0; __pd < __li_pa; __pd++ ) {
              int8_t __vp = (__pd < __li_kax) ? __pd : (int8_t)(__pd + 1);
              int8_t __vo = (__vp < __li_ax) ? __vp : (int8_t)(__vp - 1);
              __li_pre_out_stride[__pd] = __li_out_stride[__vo];
              __li_pre_dim[__pd] = __li_p0->dim[__pd];
            }

    #{buf_decls.rstrip}

            ca_size_t __li_plane_elems = __li_M * __li_INNER;
            const ca_size_t __li_TILE = 512;
            for ( int32_t __kk = 0; __kk < __li_st->n_parents; __kk++ ) {
              ca_attach(__li_st->parents[__kk]);   /* window: a parent may run Ruby to fill itself (a CAObject's copy_data); a raising attach holds nothing and the earlier parents are already detached, and the numeric loop after it does not raise */
              const #{si[:c]} *p_root = (const #{si[:c]} *) __li_st->parents[__kk]->ptr;
              ca_size_t __li_k_base = (ca_size_t) __kk * __li_k_stride;

              ca_size_t __li_idx[CA_RANK_MAX];
              for ( int8_t __pd = 0; __pd < __li_pa; __pd++ ) __li_idx[__pd] = 0;

              for ( ca_size_t __li_o = 0; __li_o < __li_OUTER; __li_o++ ) {
                ca_size_t __li_obase = __li_k_base;
                for ( int8_t __pd = 0; __pd < __li_pa; __pd++ ) {
                  __li_obase += __li_idx[__pd] * __li_pre_out_stride[__pd];
                }
                #{oi[:c]} *__li_op_k = op + __li_obase;
                const #{si[:c]} *__li_plane = p_root + __li_o * __li_plane_elems;
                /* Inline single-OUTER core: j-stride 1 in __li_op_k preserved. */
                for ( ca_size_t __li_tile = 0; __li_tile < __li_INNER; __li_tile += __li_TILE ) {
                  ca_size_t __li_tile_len = (__li_INNER - __li_tile < __li_TILE)
                                            ? (__li_INNER - __li_tile) : __li_TILE;
        #{init_loops.rstrip}
                  for ( ca_size_t __li_i = 0; __li_i < __li_M; __li_i++ ) {
                    const #{si[:c]} *__li_row = __li_plane + __li_i * __li_INNER + __li_tile;
                    _Pragma("omp simd")
                    for ( ca_size_t __j = 0; __j < __li_tile_len; __j++ ) {
                      #{si[:c]} v = __li_row[__j];
                      #{reduce_li};
                      (void) v;
                    }
                  }
        #{li_nan_fixup.call("__li_INNER")}
                  for ( ca_size_t __j = 0; __j < __li_tile_len; __j++ ) {
                    __li_op_k[__li_tile + __j] = (#{oi[:c]}) (#{finish_lis[0]});
                  }
                }
                /* Carry-increment OUTER multi-index (row-major over parent PRE dims). */
                for ( int8_t __pd = (int8_t)(__li_pa - 1); __pd >= 0; __pd-- ) {
                  if ( ++__li_idx[__pd] < __li_pre_dim[__pd] ) break;
                  __li_idx[__pd] = 0;
                }
              }
              ca_detach(__li_st->parents[__kk]);
            }

            return vout;
          }
        }

        /* M.2.0b (PROPOSAL_MKKERNEL_TIER2_K_AXIS_GEN, 2026-06-20):
           Case M.2b (ax < k_axis - 1): parent INNER axes are split by K
           in the output.  Strategy C (effective OUTER expansion): treat
           INNER_pre_K dims (parent dims [pa+1..k_axis-1]) as part of an
           extended effective OUTER, and use effective INNER = parent dims
           [k_axis..pndim-1] (= INNER_post_K, contig at output tail).

           L.7 core variant: M-step stride in parent = full parent INNER
           total (= Π pdim[pa+1..pndim-1]), separate from the tile loop
           bound (= eff_INNER).  Inner read stride 1 in parent + output
           write stride 1 (= contig output tail) both preserved -> SIMD
           tile reduce + write maintained.

           Performance characteristic (deliver-via-view -- the surface
           prioritises delivering the cells over avoiding a copy): bench (b2 pattern, M=200, K=5, eff_INNER
           =360, INNER_pre_K=16) yields 3674 us vs eager-entity 1545 us
           = 2.38x slow.  Root cause is the multi-parent data layout
           (= 5 separate 9 MB regions instead of one contig 46 MB),
           which costs DRAM/TLB/prefetcher efficiency irrespective of
           strategy.  Strategy A (temp buf + scatter, explored rev1
           sparring round 1) was implemented and benched at 3783 us
           = within noise of Strategy C, confirming the bottleneck is
           structural, NOT cache-stride from this branch.  Strategy C
           is shipped here (= simpler emit, no malloc) per round 2
           sparring decision; the 3.94x win vs generic fallback
           (.copy.sum at 14872 us) justifies landing despite missing
           eager-entity parity.  Strategy A retained in PROPOSAL as
           future-optimization substrate (= multi-level tile-M + tile-
           INNER could reclaim DRAM efficiency if revisited).

           Threshold eff_INNER >= 32 auto-bypasses at = -1 (k_axis =
           pndim -> eff_INNER = 1, fast path skipped, generic path
           handles correctness). */
        if ( naxes == 1
             && slab_axes[0] >= 1
             && slab_axes[0] != (int8_t)(ca->ndim - 1)
             && ! ca_has_mask(ca)
             && ca_func[ca->obj_type].attach == ca_stack_func.attach
             && ((CAStack *) ca)->k_axis > 0
             && slab_axes[0] + 1 < ((CAStack *) ca)->k_axis
             && ca_fast_path(CA_SC_STACK_LOOP_INTERCHANGE) ) {
          CAStack  *__li_st    = (CAStack *) ca;
          int8_t    __li_ax    = slab_axes[0];
          int8_t    __li_kax   = (int8_t) __li_st->k_axis;
          CArray   *__li_p0    = __li_st->parents[0];
          int8_t    __li_pndim = __li_p0->ndim;
          int8_t    __li_pa    = __li_ax;                          /* M.2b: ax < kax -> pa = ax */
          int8_t    __li_kax_out = (int8_t)(__li_kax - 1);

          ca_size_t __li_M = __li_p0->dim[__li_pa];
          ca_size_t __li_eff_INNER = 1;                            /* Π pdim[kax..pndim-1] = INNER_post_K */
          for ( int8_t __k = __li_kax; __k < __li_pndim; __k++ ) __li_eff_INNER *= __li_p0->dim[__k];
          ca_size_t __li_M_stride = 1;                             /* Π pdim[pa+1..pndim-1] = full parent INNER */
          for ( int8_t __k = (int8_t)(__li_pa + 1); __k < __li_pndim; __k++ ) __li_M_stride *= __li_p0->dim[__k];

          /* Bail to the generic path if any parent carries a mask. */
          int __li_ok = 1;
          for ( int32_t __kk = 0; __kk < __li_st->n_parents; __kk++ ) {
            if ( ca_has_mask(__li_st->parents[__kk]) ) { __li_ok = 0; break; }
          }

          if ( __li_ok && __li_eff_INNER >= 32 && __li_M * __li_eff_INNER >= 1024 ) {
            VALUE   vout = rb_ca_new_reduced(self, slab_axes, naxes, #{oi[:ca]}, keep_axis);
            CArray *co;
            GetCArray(vout, co);
            #{oi[:c]} *op = (#{oi[:c]} *) co->ptr;

            /* Output row-major stride table (length = ca->ndim - 1). */
            ca_size_t __li_out_stride[CA_RANK_MAX];
            {
              ca_size_t __li_s = 1;
              for ( int8_t __vo = (int8_t)(ca->ndim - 2); __vo >= 0; __vo-- ) {
                int8_t __vv = (__vo < __li_ax) ? __vo : (int8_t)(__vo + 1);
                __li_out_stride[__vo] = __li_s;
                __li_s *= ca->dim[__vv];
              }
            }
            ca_size_t __li_k_stride = __li_out_stride[__li_kax_out];

            /* Parent stride table (row-major). */
            ca_size_t __li_pstride[CA_RANK_MAX];
            {
              ca_size_t __li_pss = 1;
              for ( int8_t __k = (int8_t)(__li_pndim - 1); __k >= 0; __k-- ) {
                __li_pstride[__k] = __li_pss;
                __li_pss *= __li_p0->dim[__k];
              }
            }

            /* Effective OUTER dim list: parent dims [0..kax-1] excluding pa.
               PRE = [0..pa-1] + INNER_pre_K = [pa+1..kax-1].  For each, store
               parent dim, parent stride, output stride. */
            int8_t    __li_eo_n = 0;
            ca_size_t __li_eo_dim[CA_RANK_MAX];
            ca_size_t __li_eo_pstride[CA_RANK_MAX];
            ca_size_t __li_eo_ostride[CA_RANK_MAX];
            for ( int8_t __d = 0; __d < __li_kax; __d++ ) {
              if ( __d == __li_pa ) continue;
              int8_t __vp = __d;                       /* M.2b: all eff OUTER d < kax -> vp = d */
              int8_t __vo = (__vp < __li_ax) ? __vp : (int8_t)(__vp - 1);
              __li_eo_dim[__li_eo_n]     = __li_p0->dim[__d];
              __li_eo_pstride[__li_eo_n] = __li_pstride[__d];
              __li_eo_ostride[__li_eo_n] = __li_out_stride[__vo];
              __li_eo_n++;
            }
            ca_size_t __li_OUTER = 1;
            for ( int8_t __k = 0; __k < __li_eo_n; __k++ ) __li_OUTER *= __li_eo_dim[__k];

    #{buf_decls.rstrip}

            const ca_size_t __li_TILE = 512;
            for ( int32_t __kk = 0; __kk < __li_st->n_parents; __kk++ ) {
              ca_attach(__li_st->parents[__kk]);   /* window: a parent may run Ruby to fill itself (a CAObject's copy_data); a raising attach holds nothing and the earlier parents are already detached, and the numeric loop after it does not raise */
              const #{si[:c]} *p_root = (const #{si[:c]} *) __li_st->parents[__kk]->ptr;
              ca_size_t __li_k_base = (ca_size_t) __kk * __li_k_stride;

              ca_size_t __li_idx[CA_RANK_MAX];
              for ( int8_t __i = 0; __i < __li_eo_n; __i++ ) __li_idx[__i] = 0;

              for ( ca_size_t __li_o = 0; __li_o < __li_OUTER; __li_o++ ) {
                ca_size_t __li_pbase = 0;
                ca_size_t __li_obase = __li_k_base;
                for ( int8_t __i = 0; __i < __li_eo_n; __i++ ) {
                  __li_pbase += __li_idx[__i] * __li_eo_pstride[__i];
                  __li_obase += __li_idx[__i] * __li_eo_ostride[__i];
                }
                #{oi[:c]} *__li_op_k = op + __li_obase;
                const #{si[:c]} *__li_plane = p_root + __li_pbase;
                /* L.7 core variant: M-step uses __li_M_stride, tile loop uses __li_eff_INNER. */
                for ( ca_size_t __li_tile = 0; __li_tile < __li_eff_INNER; __li_tile += __li_TILE ) {
                  ca_size_t __li_tile_len = (__li_eff_INNER - __li_tile < __li_TILE)
                                            ? (__li_eff_INNER - __li_tile) : __li_TILE;
        #{init_loops.rstrip}
                  for ( ca_size_t __li_i = 0; __li_i < __li_M; __li_i++ ) {
                    const #{si[:c]} *__li_row = __li_plane + __li_i * __li_M_stride + __li_tile;
                    _Pragma("omp simd")
                    for ( ca_size_t __j = 0; __j < __li_tile_len; __j++ ) {
                      #{si[:c]} v = __li_row[__j];
                      #{reduce_li};
                      (void) v;
                    }
                  }
        #{li_nan_fixup.call("__li_M_stride")}
                  for ( ca_size_t __j = 0; __j < __li_tile_len; __j++ ) {
                    __li_op_k[__li_tile + __j] = (#{oi[:c]}) (#{finish_lis[0]});
                  }
                }
                /* Carry-increment effective OUTER multi-index. */
                for ( int8_t __i = (int8_t)(__li_eo_n - 1); __i >= 0; __i-- ) {
                  if ( ++__li_idx[__i] < __li_eo_dim[__i] ) break;
                  __li_idx[__i] = 0;
                }
              }
              ca_detach(__li_st->parents[__kk]);
            }

            return vout;
          }
        }
    C
  end

  # FM.1.0/FM.1.5 (PROPOSAL_FUSED_MINMAX): multi-output (outputs: 2) reduce
  # emitter.  Allocates 2 output CArrays, writes both inside the slab loop,
  # returns a Ruby Array [out1, out2] (= Q1 closure: `[min, max]` Array).
  # Scope per PROPOSAL_FUSED_MINMAX:
  #   - 2 outputs only (= asserted by reduce DSL validation)
  #   - mask_policy: nil or :min_count (FM.1.5; the latter propagates the
  #     input mask to both output cells with identical bits since both
  #     reductions consume the same slab)
  #   - no streaming / view_flat / array_arg / value_arg
  #   - reduction_kind: :none only
  # The if-form discipline for multi-reduction fused kernels (see
  # emit_min_max below) is enforced by author, not by the generator.
  def self.emit_reduce_native_multi(io, k, src)
    si        = DTYPES[src]
    oi        = output_info(k, src)
    ruby_wrap = ruby_scalar(k, oi)
    name      = k[:name]
    min_count = (k[:mask_policy] == :min_count)
    extra_args = min_count ? ", ca_size_t min_count" : ""

    # outputs: 2 — finish is Hash with exactly 2 entries (= validated).
    finish_pairs = k[:finish].to_a   # [[:min, "lo"], [:max, "hi"]]
    finish_exprs = finish_pairs.map { |(_, expr)| resolve_expr(expr, oi, src) }

    # State decls: same as single-output (= reuse the pattern from
    # emit_reduce_native).
    acc_var = k[:state].keys.first
    state_decls = k[:state].map do |var, type_token|
      c_type = resolve_state_type(type_token, oi, si, src)
      init_e = resolve_init_expr(k[:init][var], oi, si, src)
      if var == acc_var
        ["#{c_type} #{var};", init_e]
      else
        ["#{c_type} #{var} = #{init_e};", nil]
      end
    end
    acc_init  = state_decls.find { |_, ai| ai }[1]
    decls     = state_decls.map(&:first)
    reduce_stmt = resolve_expr(k[:reduce], oi, src)

    io.puts
    io.puts <<~C
      static VALUE
      #{name}_ki_native_#{src} (VALUE self, CArray *ca, int8_t *slab_axes, int8_t naxes, int keep_axis#{extra_args})
      {
    C
    # Loop interchange for a reduction along a non-innermost axis, where
    # every state is a :plus sum (sum_parts).
    rk = k[:reduction_kind]
    if rk.is_a?(Hash) && rk.keys.sort == k[:state].keys.sort && rk.values.all?(:plus) &&
       src != :object
      io.puts "  if ( naxes != 1 || ! ca_too_few_present(ca->dim[slab_axes[0]], min_count, 0) ) {" if min_count
      emit_reduce_loop_interchange(io, k, si, oi, ruby_wrap, src, acc_var, acc_init,
                                   reduce_stmt, nil, multi_finishes: finish_exprs)
      emit_reduce_short_fiber(io, k, si, oi, src, reduce_stmt, nil,
                              multi_finishes: finish_exprs)
      io.puts "  }" if min_count
    end
    io.puts <<~C
        VALUE vout_a = rb_ca_new_reduced(self, slab_axes, naxes, #{oi[:ca]}, keep_axis);
        VALUE vout_b = rb_ca_new_reduced(self, slab_axes, naxes, #{oi[:ca]}, keep_axis);
        CArray *co_a, *co_b;
        GetCArray(vout_a, co_a);
        GetCArray(vout_b, co_b);
        #{oi[:c]} *op_a = (#{oi[:c]} *) co_a->ptr;
        #{oi[:c]} *op_b = (#{oi[:c]} *) co_b->ptr;
        ca_iter_state st;
        int rc = ca_iter_state_init_l2(&st, ca, CA_SLAB_AXES,
                                       slab_axes, naxes, 0);
        if ( rc != CA_ITER_OK ) {
          rb_raise(rb_eRuntimeError,
                   "%s: kernel_iterator init failed rc=%d", ca_calling_method_name(), rc);
        }
        char       *p;
        boolean8_t *m;
        ca_size_t   out_i = 0;
    C
    if min_count
      io.puts "      boolean8_t *op_mask_a = NULL;   /* lazily allocated on first UNDEF */"
      io.puts "      boolean8_t *op_mask_b = NULL;"
    end
    io.puts "      while ( ca_iter_state_next_slab_axes(&st, &p, &m) ) {"
    decls.each { |d| io.puts "      #{d}" }
    if min_count
      io.puts "      ca_size_t masked_cnt = 0;"
      io.puts "      CA_SLAB_REDUCE_T_EX(#{si[:c]}, st, p, m, #{acc_var}, #{acc_init}, #{reduce_stmt}, masked_cnt);"
      if k[:all_nan_result]
        emit_all_nan_fixup(io, k, src, si, limit_init_state_vars(k, si, oi, src),
                           "masked_cnt < st.slab_elements", indent: "      ")
      end
      trigger = "ca_too_few_present(st.slab_elements - masked_cnt, min_count, #{k[:identity_on_empty] ? 0 : 1})"
      io.puts "      if ( #{trigger} ) {"
      io.puts "        if ( ! op_mask_a ) {"
      io.puts "          ca_create_mask(co_a);"
      io.puts "          op_mask_a = (boolean8_t *) co_a->mask->ptr;"
      io.puts "        }"
      io.puts "        if ( ! op_mask_b ) {"
      io.puts "          ca_create_mask(co_b);"
      io.puts "          op_mask_b = (boolean8_t *) co_b->mask->ptr;"
      io.puts "        }"
      io.puts "        op_mask_a[out_i] = 1;"
      io.puts "        op_mask_b[out_i] = 1;"
      # Sentinel value: both outputs share the same masked-out slab so we
      # write 0 to both (the mask bit is the source of truth).
      io.puts "        op_a[out_i] = (#{oi[:c]}) 0;"
      io.puts "        op_b[out_i] = (#{oi[:c]}) 0;"
      io.puts "        out_i++;"
      io.puts "      } else {"
      io.puts "        op_a[out_i] = (#{oi[:c]}) (#{finish_exprs[0]});"
      io.puts "        op_b[out_i] = (#{oi[:c]}) (#{finish_exprs[1]});"
      io.puts "        out_i++;"
      io.puts "      }"
    else
      io.puts "      CA_SLAB_REDUCE_T(#{si[:c]}, st, p, m, #{acc_var}, #{acc_init}, #{reduce_stmt});"
      io.puts "      op_a[out_i] = (#{oi[:c]}) (#{finish_exprs[0]});"
      io.puts "      op_b[out_i] = (#{oi[:c]}) (#{finish_exprs[1]});"
      io.puts "      out_i++;"
    end
    io.puts "      }"
    io.puts "      ca_iter_state_finish(&st);"
    # keep_axis: skip the scalar (assoc-of-scalars) shortcut and return the
    # pair of [1,...,1] entities instead.
    io.puts "      if ( naxes == ca->ndim && !keep_axis ) {"
    if min_count
      # Full reduction: if the sole output cell is masked, both answers are
      # UNDEF, still as a pair -- the shape of the answer does not depend on
      # the data.  (Both op_mask_a and op_mask_b share the same bit since
      # both reductions consume the same slab, so checking _a is sufficient.)
      io.puts "        if ( op_mask_a && op_mask_a[0] ) return rb_assoc_new(CA_UNDEF, CA_UNDEF);"
    end
    io.puts "        return rb_assoc_new(#{ruby_wrap}(op_a[0]), #{ruby_wrap}(op_b[0]));"
    io.puts "      }"
    io.puts "      return rb_assoc_new(vout_a, vout_b);"
    io.puts "    }"
  end

  # The walk of the streaming reduce (see emit_reduce_streaming_call).
  def self.emit_reduce_streaming(io, k, si, oi, ruby_wrap, acc_var,
                                  acc_init, decls, reduce_stmt,
                                  finish_expr, src)
    name      = k[:name]
    has_mp    = !k[:mask_policy].nil?
    fn        = "#{name}_ki_stream_#{src}"

    # The walk runs under ca_lazy_arena_protect: the transfer from the lazy
    # source and the object lane's fold can both raise, and the arena must
    # be left however the walk ends.  So it is a function of its own, with
    # the native's arguments carried in a context whose first member is
    # the chunk (released by ca_lazy_arena_release_held).
    io.puts
    io.puts "typedef struct {"
    io.puts "  void      *chunk;"
    io.puts "  CArray    *ca;"
    io.puts "  #{si[:c]} value_arg;" if k[:value_arg]
    io.puts "  ca_size_t  min_count;" if k[:mask_policy] == :min_count
    io.puts "} #{fn}_t;"
    io.puts
    io.puts "static VALUE"
    io.puts "#{fn} (VALUE arg)"
    io.puts "{"
    io.puts "      #{fn}_t *__ctx = (#{fn}_t *) arg;"
    io.puts "      CArray *ca = __ctx->ca;"
    if k[:value_arg]
      io.puts "      #{si[:c]} value_arg = __ctx->value_arg;"
      io.puts "      (void) value_arg;"
    end
    if k[:mask_policy] == :min_count
      io.puts "      ca_size_t min_count = __ctx->min_count;"
      io.puts "      (void) min_count;"
    end
    io.puts "      ca_size_t __inner = 1;"
    io.puts "      int       __k;"
    io.puts "      for ( __k = 1; __k < ca->ndim; __k++ ) __inner *= ca->dim[__k];"
    io.puts "      ca_size_t __target = 4096;   /* L1d-friendly element budget (32KB for f64) */"
    io.puts "      ca_size_t __rows   = (__inner > 0) ? (__target / __inner) : __target;"
    io.puts "      if ( __rows < 1 ) __rows = 1;       /* at least one row per chunk */"
    io.puts "      ca_size_t __chunk_elems = __rows * __inner;"
    io.puts "      ca_size_t __outer       = ca->dim[0];"
    io.puts "      ca_size_t __starts[CA_RANK_MAX]  = {0};"
    io.puts "      ca_size_t __counts[CA_RANK_MAX];"
    io.puts "      ca_size_t __strides[CA_RANK_MAX];"
    io.puts "      ca_size_t __s = sizeof(#{si[:c]});"
    io.puts "      for ( __k = ca->ndim - 1; __k >= 0; __k-- ) {"
    io.puts "        __strides[__k] = __s;"
    io.puts "        __s *= ca->dim[__k];"
    io.puts "      }"
    io.puts "      for ( __k = 1; __k < ca->ndim; __k++ ) __counts[__k] = ca->dim[__k];"
    io.puts "      ca_size_t __outer_off = 0;"
    decls.each { |d| io.puts "      #{d}" }
    # acc_var requires explicit init (= the macro normally does this).
    # Other state vars in decls already include `= init` per line.
    io.puts "      #{acc_var} = (#{acc_init});"
    # all-NaN fix-up, streaming variant.  The other two paths confirm a
    # suspicious answer by re-reading the data; here re-reading means
    # evaluating the lazy chain a second time, so the flag rides along in
    # the chunk loop instead.  The loop already pays for producing each
    # cell, which is what makes one more compare affordable here and not
    # in the tiled core.
    all_nan_stream = k[:all_nan_result] == :nan && FLOAT_DTYPES.include?(src)
    io.puts "      int64_t __anf_seen = 0;" if all_nan_stream
    if has_mp
      # Mask-policy reductions need masked_cnt to satisfy the macro/
      # finish_expr signature.  On streaming we have no mask, so it's
      # always 0.  Suppressed-unused via the explicit usage below.
      io.puts "      ca_size_t masked_cnt = 0;  /* unused on streaming (no mask) */"
      io.puts "      (void) masked_cnt;"
    end
    if si[:c] == "VALUE"
      # Object lane: the chunk holds VALUEs pulled from the source, and
      # the fold below calls rb_funcall per cell.  A collection there
      # would free cells a lazy source produced into the chunk, so the
      # slot has to stay marked for as long as it is held.
      io.puts "      VALUE *__chunk = (VALUE *) ca_lazy_arena_acquire_object(__chunk_elems);"
    else
      io.puts "      #{si[:c]} *__chunk = (#{si[:c]} *) ca_lazy_arena_acquire(__chunk_elems * sizeof(#{si[:c]}));"
    end
    io.puts "      __ctx->chunk = __chunk;"
    io.puts "      while ( __outer_off < __outer ) {"
    io.puts "        ca_size_t __r = (__outer - __outer_off < __rows) ? (__outer - __outer_off) : __rows;"
    io.puts "        ca_size_t __n = __r * __inner;"
    io.puts "        __starts[0] = __outer_off;"
    io.puts "        __counts[0] = __r;"
    io.puts "        ca_xfer_stride(ca, __starts, __counts, __strides, __chunk, CA_XFER_GET);"
    io.puts "        ca_size_t __i;"
    io.puts "        for ( __i = 0; __i < __n; __i++ ) {"
    io.puts "          #{si[:c]} v = __chunk[__i];"
    io.puts "          #{reduce_stmt};"
    io.puts "          __anf_seen |= (v == v);" if all_nan_stream
    io.puts "        }"
    io.puts "        __outer_off += __r;"
    io.puts "      }"
    if all_nan_stream
      io.puts "      if ( ! __anf_seen && ca->elements > 0 ) #{acc_var} = (#{si[:c]}) NAN;"
    end
    # Streaming has no mask source, so masked_cnt is 0 and none of the
    # mask-policy triggers fire: the answer is the finish expression.
    io.puts "      return #{ruby_wrap}((#{oi[:c]}) (#{finish_expr}));"
    io.puts "}"
  end

  # The streaming branch at the top of name_ki_native_<src>: a flat
  # reduction of an unmasked lazy view pulls the source in fixed-size
  # chunks via ca_xfer_stride instead of materialising it whole.  Falls
  # through to the existing path when the conditions are not met.
  #
  # Strategy: chunk along the outermost axis.  inner = prod(dim[1..]);
  # rows_per_chunk = max(1, target_elems / inner).  1-D is the natural
  # sub-case (inner == 1, rows = target_elems).
  #
  # Memory peak: O(max(target_elems, inner) * sizeof T) instead of O(N).
  # For N-D, this drops the outermost dim from the materialised buffer,
  # which is typically the dominant factor (e.g. 1000x10000 f64 reduction:
  # 80MB -> 80KB).  Wall-clock perf at large N matches or beats
  # SRC_ATTACH because each chunk fits in L1d (or L2 for wide last dims).
  #
  # Restrictions handled by short-circuit checks (= falls through to
  # SRC_ATTACH path):
  #   - axis kwarg (= partial reduction): naxes != ca->ndim
  #     (structural blocker: CABinOp/CABinCmp xfer_stride rebuilds
  #     right_strides from counts, so non-rectangular slab pulls
  #     produce wrong values for the right operand.)
  #   - non-lazy source: !ca_is_lazy_view(ca)
  #   - mask present: ca_has_mask(ca)
  #   - nothing to fold, or fewer cells than min_count asks for: the walk
  #     has no mask, so it answers the finish expression, which is right
  #     only when the mask policy cannot fire.  An empty source and a
  #     min_count above the cell count are the two ways it can without a
  #     mask, and the full path answers them.
  def self.emit_reduce_streaming_call(io, k, src)
    fn = "#{k[:name]}_ki_stream_#{src}"
    io.puts "    if ( naxes == ca->ndim && ca->ndim >= 1 && !keep_axis &&"
    io.puts "         ca->elements > 0 &&"
    io.puts "         ! ca_too_few_present(ca->elements, min_count, 0) &&" if k[:mask_policy] == :min_count
    io.puts "         ca_is_lazy_view(ca) && ! ca_has_mask(ca) &&"
    io.puts "         ca_fast_path(CA_SC_LAZY_STREAMING_REDUCE) ) {"
    io.puts "      #{fn}_t __ctx;"
    io.puts "      __ctx.chunk = NULL;"
    io.puts "      __ctx.ca    = ca;"
    io.puts "      __ctx.value_arg = value_arg;" if k[:value_arg]
    io.puts "      __ctx.min_count = min_count;" if k[:mask_policy] == :min_count
    io.puts "      return ca_lazy_arena_protect(#{fn}, ca_lazy_arena_release_held,"
    io.puts "                                   (VALUE) &__ctx);"
    io.puts "    }"
  end

  # Where the source is a lazy expression the kernel is about to compute
  # whole, a registered expression evaluator may compute it instead; the
  # dispatcher then goes on with that array.  `unless_streaming` is the C
  # condition under which the reduction streams the expression in chunks
  # rather than making it whole -- there it is left to stream, since asking
  # would make it whole and take that much more memory.
  def self.emit_lazy_evaluated(io, unless_streaming: nil)
    cond = "ca_is_lazy_view(src)"
    cond += " && ! ( #{unless_streaming} )" if unless_streaming
    io.puts "  if ( #{cond} ) {"
    io.puts "    volatile VALUE evaluated = ca_lazy_evaluated(self);"
    io.puts "    if ( ! NIL_P(evaluated) ) {"
    io.puts "      self = evaluated;"
    io.puts "      GetCArray(self, src);"
    io.puts "    }"
    io.puts "  }"
  end

  # Whether a reduction's native walk has the streaming branch
  # (emit_reduce_streaming_call): the conditions emit_reduce_native checks
  # before it emits one.
  def self.reduce_streams?(k)
    k[:outputs] != 2 && k[:algorithm] != :two_pass_centred &&
      !k[:array_arg] && !k[:reduce].to_s.include?("idx")
  end

  def self.emit_reduce_dispatch(io, k)
    name       = k[:name]
    min_count  = (k[:mask_policy] == :min_count)
    has_varg   = !k[:value_arg].nil?
    has_aarg   = !k[:array_arg].nil?
    # Native call extra args go after argv in this order:
    #   cw (array_arg), value_arg, min_count.
    # (See emit_reduce_native for matching prototype order.)
    extra_call = ""
    extra_call += ", cw" if has_aarg
    extra_call += ", value_arg" if has_varg
    extra_call += ", min_count" if min_count

    io.puts
    # Public-linkage dispatcher (no `static`) so other TUs (carray_count.c
    # rb_ca_count, future cross-file callers) can forward-declare and
    # call directly via C entry instead of going through Ruby method
    # dispatch.  Native helpers above remain static (per-src specialised).
    if k[:integer_total]
      # An integer array goes to ca_integer_total, which runs the wrapping
      # integer fold and, where the total may be out of range, this
      # kernel's own float64 fold (the _general function below).
      general = "rb_ca_#{name}_ki_general"
      io.puts "VALUE rb_ca_#{k[:integer_total]}_ki (int argc, VALUE *argv, VALUE self);"
      io.puts "static VALUE #{general} (int argc, VALUE *argv, VALUE self);"
      io.puts
      io.puts "VALUE"
      io.puts "rb_ca_#{name}_ki (int argc, VALUE *argv, VALUE self)"
      io.puts "{"
      io.puts "  CArray *src;"
      io.puts "  GetCArray(self, src);"
      emit_reduce_bool_as(io, k[:bool_as]) if k[:bool_as]
      io.puts "  if ( ca_is_integer_type(src) && ! ca_is_face(src) ) {"
      io.puts "    return ca_integer_total(argc, argv, self, #{general},"
      io.puts "                            rb_ca_#{k[:integer_total]}_ki, CA_INTEGER_TOTAL_#{name.to_s.upcase});"
      io.puts "  }"
      io.puts "  return #{general}(argc, argv, self);"
      io.puts "}"
      io.puts
      io.puts "static VALUE"
      io.puts "#{general} (int argc, VALUE *argv, VALUE self)"
    else
      io.puts "VALUE"
      io.puts "rb_ca_#{name}_ki (int argc, VALUE *argv, VALUE self)"
    end
    io.puts "{"
    io.puts "  CArray *src;"
    io.puts "  GetCArray(self, src);"
    emit_reduce_bool_as(io, k[:bool_as]) if k[:bool_as] && ! k[:integer_total]

    if k[:object_escape]
      # CA_OBJECT escape: the Ruby composition helper gets the original
      # argc/argv (weights + trailing options hash, untouched).  The escape
      # itself comes after the options and axes are checked below, so a
      # wrong keyword or axis is reported here, in this method's name, as
      # on the numeric path.
      io.puts "  int    escape_argc = argc;"
      io.puts "  VALUE *escape_argv = argv;"
    end

    if k[:face_gate]
      # Order-structure reduction (min/max/min_index/max_index family):
      # descend an ORDERABLE Face to storage so the numeric path runs.
      # Without this, a Face (surface data_type CA_FIXLEN) dispatches to the
      # fixlen memcmp branch, which orders int64 storage by little-endian
      # byte order -- wrong for values >= 256 or negative.  ca_is_face gates
      # this so a genuine fixlen array still takes the memcmp branch.  Same
      # ORDERABLE policy as the sort family (emit_sort_face_gate).
      emit_reduce_face_gate(io, name, k[:face_gate] == :relift)
    end

    # API harmonisation A.2 (PROPOSAL_AXIS_KWARG_UNIFICATION.md rev2):
    # pop trailing kwargs hash exactly once.  axis: lives in this hash
    # along with min_count: / fill_value:.  Positional args carry weights
    # (array_arg) and value (value_arg) only.  Variadic axis form is
    # gone (= clean break per sparring D-1).
    io.puts "  volatile VALUE ropt = rb_pop_options(&argc, &argv);"
    # PoC scan-merge: scan every accepted option key in a single
    # rb_scan_options call up front, instead of a second scan in the
    # min_count section below.  Variables for the later sections are
    # declared here and consumed where they are needed.
    if min_count
      io.puts "  volatile VALUE raxis = Qnil, rkeep_axis = Qnil, rmin_count = Qnil, rfval = Qnil;"
      io.puts "  rb_scan_options(ropt, \"axis,keep_axis,min_count,fill_value\", &raxis, &rkeep_axis, &rmin_count, &rfval);"
    else
      io.puts "  volatile VALUE raxis = Qnil, rkeep_axis = Qnil;"
      io.puts "  rb_scan_options(ropt, \"axis,keep_axis\", &raxis, &rkeep_axis);"
    end
    io.puts "  int keep_axis = ca_bool_arg(rkeep_axis, \"keep_axis\");"
    io.puts "  int8_t slab_axes[CA_RANK_MAX];"
    io.puts "  int8_t naxes = rb_ca_parse_reduce_axes_kw(raxis, src, slab_axes);"
    if has_aarg
      # UNDEF is no weight: it marks a missing cell where a value is
      # written, and a weight is not written.  A masked weight is a masked
      # array (a one-element array included).
      io.puts "  if ( argc >= 1 && argv[0] == CA_UNDEF ) {"
      io.puts %Q[    rb_raise(rb_eTypeError, "%s: UNDEF can't be coerced into Float", ca_calling_method_name());]
      io.puts "  }"
    end
    if k[:object_escape]
      io.puts "  if ( src->data_type == CA_OBJECT ) {"
      if min_count
        io.puts "    ca_min_count_arg(rmin_count, NULL);"
      end
      io.puts "    return rb_funcallv(self, rb_intern(\"#{k[:object_escape]}\"), escape_argc, escape_argv);"
      io.puts "  }"
    end
    emit_lazy_evaluated(io, unless_streaming:
      reduce_streams?(k) ? "naxes == src->ndim && src->ndim >= 1 && ! keep_axis && ! ca_has_mask(src)" : nil)

    weights_io = nil
    if has_aarg
      # Weight storage type: :promote materializes weights at the f64
      # computation type (so a float weight against an int source is not
      # truncated -- the body reads it as `double`); :match_source keeps the
      # legacy source-type storage.  waca is the CA_* constant the three
      # materialization sites (W-A1 / W-A4 / W-A3) allocate/wrap against, and
      # must agree with the T_W the reduce macro reads (double for :promote).
      waca = { promote: "CA_FLOAT64", int64: "CA_INT64" }.fetch(k[:array_arg][:data_type], "src->data_type")
      # PROPOSAL_REDUCTION_PER_FIBER_AUX_OPERAND rev1: weights acceptance
      # expanded to 3 forms (W-A1 scalar / W-A4 shape of the reduced axes / W-A3
      # full per-element).  W-A1 / W-A4 are materialized to W-A3 form
      # at dispatch (= simple, uniform kernel path).  rev5 strict acceptance
      # mirrors PROPOSAL_LINEAR_INTERP_PER_FIBER_MATCHED rev5 in spirit.
      io.puts "  if ( argc < 1 ) {"
      io.puts %Q[    rb_raise(rb_eArgError, "%s: missing weights argument (1+ required, got 0)", ca_calling_method_name());]
      io.puts "  }"
      io.puts "  volatile VALUE rweights = argv[0];"
      io.puts "  argc--; argv++;"
      # A CScalar is a scalar weight.  Any other array, one with a single
      # element included, is held to the shape rules below.
      io.puts "  if ( rb_obj_is_carray(rweights) ) {"
      io.puts "    CArray *cv_pre_;"
      io.puts "    GetCArray(rweights, cv_pre_);"
      io.puts "    if ( ca_is_scalar(cv_pre_) ) {"
      io.puts "      int8_t wtype_ = cv_pre_->data_type;"
      io.puts "      rweights = rb_funcall(rweights, rb_intern(\"[]\"), 1, INT2NUM(0));"
      # A boolean cell reads as true / false; as a weight it is 1 / 0.
      io.puts "      if ( wtype_ == CA_BOOLEAN && rweights != CA_UNDEF ) {"
      io.puts "        rweights = INT2FIX(RTEST(rweights) ? 1 : 0);"
      io.puts "      }"
      io.puts "    }"
      io.puts "  }"
      # The weights are attached from here to the end of the call, so they
      # are made only once every check that can raise has passed; see the
      # data type check below.
      wio = StringIO.new
      wio.puts "  volatile VALUE vcw;"
      wio.puts "  CArray *cw;"
      wio.puts "  if ( ! rb_obj_is_carray(rweights) ) {"
      wio.puts "    /* W-A1: Ruby Numeric scalar -> full-shape constant weight CArray */"
      wio.puts "    vcw = rb_carray_new(#{waca}, src->ndim, src->dim, 0, NULL);"
      wio.puts "    GetCArray(vcw, cw);   /* a new entity: its ptr needs no attach */"
      wio.puts "    if ( rweights == CA_UNDEF ) {"
      wio.puts "      /* A masked weight (UNDEF, or a one-element array masked): every"
      wio.puts "         cell's weight is masked, so no cell contributes. */"
      wio.puts "      memset(cw->ptr, 0, (size_t) cw->elements * cw->bytes);"
      wio.puts "      ca_create_mask(cw);"
      wio.puts "      memset(cw->mask->ptr, 1, (size_t) cw->elements);"
      wio.puts "    }"
      wio.puts "    else {"
      wio.puts "      rb_ca_obj2ptr(vcw, rweights, cw->ptr);  /* fill first cell */"
      wio.puts "    }"
      wio.puts "    /* broadcast first cell to all elements (= constant fill) */"
      wio.puts "    {"
      wio.puts "      char *p0 = cw->ptr;"
      wio.puts "      for ( ca_size_t i = 1; i < cw->elements; i++ ) {"
      wio.puts "        memcpy(cw->ptr + i * cw->bytes, p0, cw->bytes);"
      wio.puts "      }"
      wio.puts "    }"
      wio.puts "  }"
      wio.puts "  else {"
      wio.puts "    /* CArray val: coerce to the weight storage type (f64 for :promote, so a"
      wio.puts "       float weight against an int source is not truncated) */"
      wio.puts "    /* vcv holds the view while cv is read: W-A4 below moves vcw on to"
      wio.puts "       the materialised copy before it is done with cv. */"
      wio.puts "    volatile VALUE vcv = rb_ca_wrap_readonly(rweights, INT2NUM(#{waca}));"
      wio.puts "    CArray *cv;"
      wio.puts "    GetCArray(vcv, cv);"
      wio.puts "    vcw = vcv;"
      wio.puts ""
      wio.puts "    /* form detection: W-A3 (self.shape) -> W-A4 (shape of the reduced axes,"
      wio.puts "       taken in ascending axis order whatever order axis: lists them) -> raise */"
      wio.puts "    int8_t wax[CA_RANK_MAX];"
      wio.puts "    for ( int8_t i = 0; i < naxes; i++ ) {"
      wio.puts "      int8_t a = slab_axes[i], j = i;"
      wio.puts "      while ( j > 0 && wax[j-1] > a ) { wax[j] = wax[j-1]; j--; }"
      wio.puts "      wax[j] = a;"
      wio.puts "    }"
      wio.puts "    int is_full_shape = ( cv->ndim == src->ndim );"
      wio.puts "    for ( int8_t i = 0; is_full_shape && i < src->ndim; i++ ) {"
      wio.puts "      if ( cv->dim[i] != src->dim[i] ) is_full_shape = 0;"
      wio.puts "    }"
      wio.puts "    int is_reduced_shape = ( ! is_full_shape && naxes >= 1 && cv->ndim == naxes );"
      wio.puts "    for ( int8_t i = 0; is_reduced_shape && i < naxes; i++ ) {"
      wio.puts "      if ( cv->dim[i] != src->dim[wax[i]] ) is_reduced_shape = 0;"
      wio.puts "    }"
      wio.puts "    if ( is_full_shape ) {"
      wio.puts "      /* W-A3: per-element weights, used as they are */"
      wio.puts "      cw = cv;"
      wio.puts "    }"
      wio.puts "    else if ( is_reduced_shape ) {"
      wio.puts "      /* W-A4: one weight per cell of the reduced axes, repeated along the"
      wio.puts "         kept axes; materialized to self.shape.  cw and its mask are made"
      wio.puts "         before cv is attached: making them allocates. */"
      wio.puts "      vcw = rb_carray_new(#{waca}, src->ndim, src->dim, 0, NULL);"
      wio.puts "      GetCArray(vcw, cw);"
      wio.puts "      if ( ca_has_mask(cv) ) {"
      wio.puts "        ca_create_mask(cw);"
      wio.puts "      }"
      wio.puts "      ca_attach(cv);   /* window: nothing raises inside */"
      wio.puts "      {"
      wio.puts "        ca_size_t idx[CA_RANK_MAX], wstep[CA_RANK_MAX];"
      wio.puts "        ca_size_t step = 1;"
      wio.puts "        boolean8_t *cw_m = ca_has_mask(cv) ? (boolean8_t *) cw->mask->ptr : NULL;"
      wio.puts "        boolean8_t *cv_m = ca_has_mask(cv) ? (boolean8_t *) cv->mask->ptr : NULL;"
      wio.puts "        for ( int8_t i = 0; i < src->ndim; i++ ) {"
      wio.puts "          idx[i]   = 0;"
      wio.puts "          wstep[i] = 0;   /* kept axes: the weight repeats */"
      wio.puts "        }"
      wio.puts "        for ( int8_t i = naxes - 1; i >= 0; i-- ) {"
      wio.puts "          wstep[wax[i]] = step;"
      wio.puts "          step *= cv->dim[i];"
      wio.puts "        }"
      wio.puts "        for ( ca_size_t flat = 0; flat < src->elements; flat++ ) {"
      wio.puts "          ca_size_t w = 0;"
      wio.puts "          for ( int8_t i = 0; i < src->ndim; i++ ) w += idx[i] * wstep[i];"
      wio.puts "          memcpy(cw->ptr + flat * cw->bytes, cv->ptr + w * cv->bytes, cw->bytes);"
      wio.puts "          if ( cw_m ) cw_m[flat] = cv_m[w];"
      wio.puts "          for ( int8_t i = src->ndim - 1; i >= 0; i-- ) {"
      wio.puts "            if ( ++idx[i] < src->dim[i] ) break;"
      wio.puts "            idx[i] = 0;"
      wio.puts "          }"
      wio.puts "        }"
      wio.puts "      }"
      wio.puts "      ca_detach(cv);"
      wio.puts "    }"
      wio.puts "    else {"
      wio.puts "      volatile VALUE rexpect = rb_ary_new();"
      wio.puts "      for ( int8_t i = 0; i < naxes; i++ ) {"
      wio.puts "        rb_ary_push(rexpect, SIZE2NUM(src->dim[wax[i]]));"
      wio.puts "      }"
      wio.puts %Q[      rb_raise(rb_eArgError, "%s: weights of shape %"PRIsVALUE" not accepted (expected a scalar, the shape of the reduced axes %"PRIsVALUE", or self.shape %"PRIsVALUE")", ca_calling_method_name(), rb_funcall(vcv, rb_intern("shape"), 0), rexpect, rb_funcall(self, rb_intern("shape"), 0));]
      wio.puts "    }"
      wio.puts "  }"
      # Mask overlay (= legacy W-A3 path; if the materialized cw carries a mask, overlay it)
      wio.puts "  volatile VALUE __vsrc_keep = self;   /* GC guard */ (void) __vsrc_keep;"
      wio.puts "  if ( ca_has_mask(cw) ) {"
      wio.puts "    CArray *src_copy = ca_copy(src);"
      wio.puts "    VALUE vsrc_copy = ca_wrap_struct(src_copy);"
      wio.puts "    ca_copy_mask_overlay(src_copy, src_copy->elements, 1, cw);"
      wio.puts "    src = src_copy;"
      wio.puts "    self = vsrc_copy;"
      wio.puts "  }"
      # Attached last, after the overlay's copy of the source (which can
      # raise), and detached right after the switch.
      wio.puts "  ca_attach(cw);   /* window: nothing raises inside; the kernels are numeric */"
      weights_io = wio
    end

    if has_varg
      # CF.1 (count family): pop the first positional argument as the
      # runtime value_arg (e.g. `a.count_equal(5, 0)` -- 5 is value_arg,
      # 0 is axis).  Per-src cast happens inside the switch case below.
      io.puts "  if ( argc < 1 ) {"
      io.puts %Q[    rb_raise(rb_eArgError, "%s: missing value argument (1+ required, got 0)", ca_calling_method_name());]
      io.puts "  }"
      io.puts "  volatile VALUE rval = argv[0];"
      io.puts "  argc--; argv++;"
    end

    if min_count
      # rmin_count / rfval were scanned up front (PoC scan-merge); here we
      # only interpret them; min_count is -1 when not given.
      io.puts "  ca_size_t min_count = ca_min_count_arg(rmin_count, NULL);"
      # fill_value: UNDEF leaves the result undefined, as no fill_value does.
      # A full reduction with a fill keeps its axes so the fill goes into a
      # typed cell, as it does per axis; ca_reduce_fill takes the cell out.
      io.puts "  if ( rfval == CA_UNDEF ) rfval = Qnil;"
      io.puts "  int fill_whole = 0;"
      io.puts "  if ( ! NIL_P(rfval) && naxes == src->ndim && ! keep_axis ) {"
      io.puts "    keep_axis  = 1;"
      io.puts "    fill_whole = 1;"
      io.puts "  }"
      io.puts "  VALUE result;"
    elsif has_aarg
      # array_arg without min_count: still need a single exit so we can
      # detach cw before returning.  Use the same `VALUE result; ...; break;`
      # pattern as min_count, then return result after the switch.
      io.puts "  VALUE result;"
    end

    use_result_var = min_count || has_aarg

    # After the weights / value, no positional argument is taken: the axis
    # is a keyword.  `a.sum(0, 1)` raises here, naming the keyword form.
    io.puts "  if ( argc > 0 ) {"
    io.puts %Q[    rb_raise(rb_eArgError, "%s: takes no positional arguments (given %d); give the axis as a keyword, e.g. a.%s(axis: 0) or a.%s(axis: [0, 1])", ca_calling_method_name(), argc, ca_calling_method_name(), ca_calling_method_name());]
    io.puts "  }"

    if weights_io
      # Refuse an unsupported source before the weights are attached: the
      # switch below would raise with them held.
      if k[:fallback] == :raise
        io.puts "  switch ( src->data_type ) {"
        io.puts "  " + k[:source].map { |s| "case #{DTYPES[s][:ca]}:" }.join(" ") + " break;"
        io.puts "  default:"
        io.puts %Q[    ca_face_refuse_numeric(self, ca_calling_method_name(), rb_eCADataTypeError);]
        io.puts %Q[    rb_raise(rb_eCADataTypeError, "%s: source data_type :%s not supported (expected one of: #{MkKernel.type_names(k[:source])})", ca_calling_method_name(), ca_type_name[src->data_type]);]
        io.puts "  }"
      end
      io.print weights_io.string
    end

    io.puts "  switch ( src->data_type ) {"
    k[:source].each do |s|
      si = DTYPES[s]
      # Per-src value_arg cast: NUM2LL / NUM2ULL / NUM2DBL -> (T_IN).
      varg_decl = if !has_varg
                    ""
                  elsif s == :fixlen
                    # A fixlen query is a runtime-width byte blob with no
                    # scalar cast; pack it the way the search family does,
                    # which NUL-pads a short String to the cell width.
                    # ALLOCV, not the stack: a cell can be wide.  The holder
                    # keeps the buffer until the GC takes it.
                    "      volatile VALUE value_arg_holder = 0;\n" \
                    "      char *value_arg = ALLOCV_N(char, value_arg_holder, src->bytes);\n" \
                    "      rb_ca_obj2ptr(self, rval, value_arg);\n"
                  elsif INT_DTYPES.include?(s)
                    "      ca_check_integer_fits(rval, #{si[:ca]});\n" \
                    "      #{si[:c]} value_arg = (#{si[:c]}) #{si[:num2c]}(rval);\n"
                  else
                    "      #{si[:c]} value_arg = (#{si[:c]}) #{si[:num2c]}(rval);\n"
                  end
      if use_result_var || has_varg
        io.puts "    case #{si[:ca]}: {"
        io.print varg_decl unless varg_decl.empty?
        if use_result_var
          io.puts "      result = #{name}_ki_native_#{s}(self, src, slab_axes, naxes, keep_axis#{extra_call});"
          io.puts "      RB_GC_GUARD(self);"
          io.puts "      break;"
        else
          io.puts "      CA_RETURN_KEEPING(self, #{name}_ki_native_#{s}(self, src, slab_axes, naxes, keep_axis#{extra_call}));"
        end
        io.puts "    }"
      else
        io.puts "    case #{si[:ca]}: CA_RETURN_KEEPING(self, #{name}_ki_native_#{s}(self, src, slab_axes, naxes, keep_axis));"
      end
    end
    case k[:fallback]
    when :wrap_to_f64
      io.puts "    default: {"
      io.puts "      /* Phase E: only wrap data_types that have a meaningful float64"
      io.puts "         representation.  Complex / fixlen / object would lose"
      io.puts "         structure (e.g. complex -> float strips imaginary part)"
      io.puts "         so reject explicitly, matching legacy DataTypeError. */"
      io.puts "      switch ( src->data_type ) {"
      io.puts "        case CA_BOOLEAN: break;   /* wrap: count-of-trues semantic */"
      io.puts "        default:"
      io.puts %Q[          ca_face_refuse_numeric(self, ca_calling_method_name(), rb_eCADataTypeError);]
      io.puts %Q[          rb_raise(rb_eCADataTypeError, "%s: source data_type :%s not supported (expected one of: #{MkKernel.type_names(k[:source])}, or boolean)", ca_calling_method_name(), ca_type_name[src->data_type]);]
      io.puts "      }"
      io.puts "      VALUE   vsrc = rb_ca_wrap_readonly(self, INT2NUM(CA_FLOAT64));"
      io.puts "      CArray *casted;"
      io.puts "      GetCArray(vsrc, casted);"
      if has_varg
        # f64 fallback cast: source has been wrapped to float64, so value
        # should also be promoted.
        io.puts "      double value_arg = (double) NUM2DBL(rval);"
      end
      if use_result_var
        io.puts "      result = #{name}_ki_native_f64(vsrc, casted, slab_axes, naxes, keep_axis#{extra_call});"
        io.puts "      RB_GC_GUARD(vsrc);"
        io.puts "      break;"
      else
        io.puts "      CA_RETURN_KEEPING(vsrc, #{name}_ki_native_f64(vsrc, casted, slab_axes, naxes, keep_axis#{extra_call}));"
      end
      io.puts "    }"
    when :raise
      io.puts "    default:"
      io.puts %Q[      ca_face_refuse_numeric(self, ca_calling_method_name(), rb_eCADataTypeError);]
      io.puts %Q[      rb_raise(rb_eCADataTypeError, "%s: source data_type :%s not supported (expected one of: #{MkKernel.type_names(k[:source])})", ca_calling_method_name(), ca_type_name[src->data_type]);]
    end
    io.puts "  }"

    # array_arg cleanup: detach weights (paired with ca_attach above),
    # ahead of the fill_value substitution, which can raise.
    if has_aarg
      io.puts "  ca_detach(cw);"
    end

    relift = (k[:face_gate] == :relift)
    if min_count
      # Apply fill_value through the one rule the per-axis result uses.  A
      # Face's fill is a value of the Face, so it goes in after the re-lift
      # below, as an assignment to the Face would put it.
      io.puts relift ? "  if ( ! NIL_P(rfval) && _reduce_face == Qnil ) {" : "  if ( ! NIL_P(rfval) ) {"
      io.puts "    result = ca_reduce_fill(result, rfval, fill_whole);"
      io.puts "  }"
    end

    if relift
      # Descended through emit_reduce_face_gate: re-lift the storage result
      # back into the Face before returning.
      emit_reduce_face_relift(io)
      if min_count
        io.puts "  if ( ! NIL_P(rfval) && _reduce_face != Qnil ) {"
        io.puts "    result = ca_reduce_fill(result, rfval, fill_whole);"
        io.puts "  }"
      end
    end

    if use_result_var
      io.puts "  return result;"
    else
      io.puts "  return Qnil;  /* unreachable */"
    end
    io.puts "}"
  end

  # ---- scan emitter -----------------------------------------------------

  def self.emit_scan(io, k)
    io.puts
    io.puts "/* ===== #{k[:name]}_ki ============================================ */"
    k[:source].each do |src|
      emit_native_for(io, k, src) { |o| emit_scan_native(o, k, src) }
    end
    emit_scan_dispatch(io, k)
  end

  def self.emit_scan_native(io, k, src)
    si        = DTYPES[src]
    oi        = output_info(k, src)
    name      = k[:name]
    # acc_type :load_type -> T_ACC = T_LOAD = si[:c]; INIT / STEP need
    # T_ACC tokens to resolve against the source type.  Default (nil) ->
    # T_ACC = T_OUT, resolve against oi (= existing scan behavior).
    acc_ci    = (k[:acc_type] == :load_type) ? si : oi
    init_expr = resolve_init_expr(k[:init], acc_ci, si, src)
    step_stmt = resolve_expr(k[:step], acc_ci, src)
    gated     = (k[:empty] == :undef)

    # empty: :undef -> allocate the output mask up front when the input
    # carries one (a fiber can only go UNDEF on its leading masked cells,
    # which exist only when the input is masked).  The output is a fresh
    # row-major entity, and the walk cuts its slabs from a buffer laid out
    # the same way (the output's memory, or the walk's scratch when it
    # delivers by transfer), so a slab's offset from st_out.alias_ptr is
    # its offset in the output, and op_mask + that offset / cell size is the
    # fiber's mask base.
    mask_setup =
      if gated
        # Before the walks open: creating the mask allocates, and a raise
        # inside them would jump past their finish.
        "\n" \
        "    boolean8_t *op_mask = NULL;\n" \
        "    if ( ca_has_mask(ca) ) {\n" \
        "      ca_create_mask(co);\n" \
        "      op_mask = (boolean8_t *) co->mask->ptr;\n" \
        "    }\n"
      else
        ""
      end

    scan_call =
      if k[:acc_type] == :load_type
        "CA_SLAB_SCAN_TA(#{si[:c]}, #{oi[:c]}, #{si[:c]}, st_in, pi, mi,\n" \
        "                         st_out, po, #{init_expr}, #{step_stmt});"
      elsif gated
        "boolean8_t *mo_fiber = op_mask\n" \
        "            ? op_mask + (ca_size_t)(po - st_out.alias_ptr) / (ca_size_t) co->bytes\n" \
        "            : NULL;\n" \
        "          CA_SLAB_SCAN_T_GATED(#{si[:c]}, #{oi[:c]}, st_in, pi, mi,\n" \
        "                         st_out, po, mo_fiber, #{init_expr}, #{step_stmt});"
      else
        "CA_SLAB_SCAN_T(#{si[:c]}, #{oi[:c]}, st_in, pi, mi,\n" \
        "                         st_out, po, #{init_expr}, #{step_stmt});"
      end

    io.puts
    io.puts <<~C
      static VALUE
      #{name}_ki_native_#{src} (VALUE self, CArray *ca, int axis)
      {
        VALUE   vout = rb_ca_template_with_type(self, INT2NUM(#{oi[:ca]}),
                                                INT2NUM(sizeof(#{oi[:c]})));
        CArray *co;
        GetCArray(vout, co);

        /* 1-axis scan: slab = the scan axis only.  Each next_slab_axes
           iteration is one "fiber" along that axis with acc reset to
           INIT inside the macro. */
        int8_t slab_axes[CA_RANK_MAX];
        slab_axes[0] = (int8_t) axis;
      #{mask_setup}
        ca_iter_state st_in, st_out;
        int rc;
        rc = ca_iter_state_init_l2(&st_in,  ca, CA_SLAB_AXES,
                                   slab_axes, 1, 0);
        if ( rc != CA_ITER_OK ) {
          rb_raise(rb_eRuntimeError,
                   "%s: input init failed rc=%d", ca_calling_method_name(), rc);
        }
        rc = ca_iter_state_init_l2_paired(&st_out, &st_in, co, CA_SLAB_AXES,
                                   slab_axes, 1, CA_KERNEL_WRITE);
        if ( rc != CA_ITER_OK ) {
          ca_iter_state_finish(&st_in);
          rb_raise(rb_eRuntimeError,
                   "%s: output init failed rc=%d", ca_calling_method_name(), rc);
        }
        char       *pi, *po;
        boolean8_t *mi, *mo;
        while ( ca_iter_state_next_slab_axes(&st_in,  &pi, &mi) &&
                ca_iter_state_next_slab_axes(&st_out, &po, &mo) ) {
          #{scan_call}
          ca_iter_state_sync_slab(&st_out);
        }
        ca_iter_state_finish(&st_in);
        ca_iter_state_finish(&st_out);
        return vout;
      }
    C
  end

  def self.emit_scan_dispatch(io, k)
    name = k[:name]
    io.puts
    # API harmonisation A.2: scan kernels accept `axis:` kwarg only.
    # Array form is rejected at the caller side (= sparring D-4) because
    # multi-axis scan is semantically ambiguous (flatten-and-cumsum vs
    # 2D prefix sum); users must chain explicitly.  Arity flips from 1
    # (positional Integer axis) to -1 (kwarg dispatcher).
    if k[:face_gate]
      # The scan proper runs on the storage; the bound entry below gates the
      # Face and re-lifts the result.
      io.puts "static VALUE rb_ca_#{name}_ki_storage (int argc, VALUE *argv, VALUE self);"
      io.puts
      io.puts "static VALUE"
      io.puts "rb_ca_#{name}_ki (int argc, VALUE *argv, VALUE self)"
      io.puts "{"
      io.puts "  CArray *src;"
      io.puts "  VALUE result;"
      io.puts "  GetCArray(self, src);"
      emit_reduce_face_gate(io, name, true)
      io.puts "  result = rb_ca_#{name}_ki_storage(argc, argv, self);"
      emit_reduce_face_relift(io)
      io.puts "  return result;"
      io.puts "}"
      io.puts
      io.puts "static VALUE"
      io.puts "rb_ca_#{name}_ki_storage (int argc, VALUE *argv, VALUE self)"
    elsif k[:integer_total]
      # An integer array scans in int64 / uint64 by ca_integer_scan, which
      # falls back to the float64 scan below (_general) where it wrapped.
      general = "rb_ca_#{name}_ki_general"
      kind = name.to_s.include?("prod") ? "CA_INTEGER_TOTAL_PROD" : "CA_INTEGER_TOTAL_SUM"
      io.puts "static VALUE rb_ca_#{k[:integer_total]}_ki (int argc, VALUE *argv, VALUE self);"
      io.puts "static VALUE #{general} (int argc, VALUE *argv, VALUE self);"
      io.puts
      io.puts "static VALUE"
      io.puts "rb_ca_#{name}_ki (int argc, VALUE *argv, VALUE self)"
      io.puts "{"
      io.puts "  CArray *src;"
      io.puts "  GetCArray(self, src);"
      io.puts "  if ( ca_is_integer_type(src) && ! ca_is_face(src) ) {"
      io.puts "    return ca_integer_scan(argc, argv, self, #{general},"
      io.puts "                           rb_ca_#{k[:integer_total]}_ki, #{kind});"
      io.puts "  }"
      io.puts "  return #{general}(argc, argv, self);"
      io.puts "}"
      io.puts
      io.puts "static VALUE"
      io.puts "#{general} (int argc, VALUE *argv, VALUE self)"
    else
      io.puts "static VALUE"
      io.puts "rb_ca_#{name}_ki (int argc, VALUE *argv, VALUE self)"
    end
    io.puts "{"
    io.puts "  CArray *src;"
    io.puts "  GetCArray(self, src);"
    emit_lazy_evaluated(io)
    io.puts "  volatile VALUE ropt = rb_pop_options(&argc, &argv);"
    io.puts "  volatile VALUE raxis = Qnil;"
    io.puts "  rb_scan_options(ropt, \"axis\", &raxis);"
    io.puts "  if ( argc > 0 ) {"
    io.puts %Q[    rb_raise(rb_eArgError, "%s: takes no positional arguments (given %d); give the axis as a keyword, e.g. a.#{name}(axis: 0)", ca_calling_method_name(), argc);]
    io.puts "  }"
    if k[:axis_default] == :flatten
      # Legacy compat: nil/omitted axis: flatten source and scan axis 0.
      # Matches pre-3.0 no-arg cumsum/cumprod/cummax/cummin/cumcount.
      io.puts "  if ( NIL_P(raxis) ) {"
      io.puts %Q[    volatile VALUE vflat = rb_funcall(self, rb_intern("flatten"), 0);]
      io.puts "    CArray *fsrc;"
      io.puts "    GetCArray(vflat, fsrc);"
      io.puts "    switch ( fsrc->data_type ) {"
      k[:source].each do |s|
        si = DTYPES[s]
        io.puts "      case #{si[:ca]}: CA_RETURN_KEEPING(vflat, #{name}_ki_native_#{s}(vflat, fsrc, 0));"
      end
      case k[:fallback]
      when :wrap_to_f64
        io.puts "      default: {"
        io.puts "        VALUE   vsrc = rb_ca_wrap_readonly(vflat, INT2NUM(CA_FLOAT64));"
        io.puts "        CArray *casted;"
        io.puts "        GetCArray(vsrc, casted);"
        io.puts "        CA_RETURN_KEEPING(vsrc, #{name}_ki_native_f64(vsrc, casted, 0));"
        io.puts "      }"
      when :raise
        io.puts "      default:"
        io.puts %Q[        ca_face_refuse_numeric(self, ca_calling_method_name(), rb_eCADataTypeError);]
        io.puts %Q[        rb_raise(rb_eCADataTypeError, "%s: source data_type :%s not supported (expected one of: #{MkKernel.type_names(k[:source])})", ca_calling_method_name(), ca_type_name[fsrc->data_type]);]
      when :mask_count
        io.puts "      default:"
        io.puts "        return rb_ca_scan_mask_count(self, Qnil);"
      end
      io.puts "    }"
      io.puts "  }"
    else
      io.puts "  if ( NIL_P(raxis) ) {"
      io.puts %Q[    rb_raise(rb_eArgError, "%s: axis: is required (a single Integer; a scan over several axes is ambiguous)", ca_calling_method_name());]
      io.puts "  }"
    end
    io.puts "  if ( TYPE(raxis) == T_ARRAY ) {"
    io.puts %Q[    rb_raise(rb_eArgError, "%s: axis must be a single Integer (got Array); a scan over several axes is ambiguous, chain explicitly: a.#{name}(axis: 0).#{name}(axis: 1)", ca_calling_method_name());]
    io.puts "  }"
    io.puts "  int axis = ca_normalize_axis_arg(raxis, src->ndim, NULL);"
    io.puts "  switch ( src->data_type ) {"
    k[:source].each do |s|
      si = DTYPES[s]
      io.puts "    case #{si[:ca]}: CA_RETURN_KEEPING(self, #{name}_ki_native_#{s}(self, src, axis));"
    end
    case k[:fallback]
    when :wrap_to_f64
      io.puts "    default: {"
      io.puts "      VALUE   vsrc = rb_ca_wrap_readonly(self, INT2NUM(CA_FLOAT64));"
      io.puts "      CArray *casted;"
      io.puts "      GetCArray(vsrc, casted);"
      io.puts "      CA_RETURN_KEEPING(vsrc, #{name}_ki_native_f64(vsrc, casted, axis));"
      io.puts "    }"
    when :raise
      io.puts "    default:"
      io.puts %Q[      ca_face_refuse_numeric(self, ca_calling_method_name(), rb_eCADataTypeError);]
      io.puts %Q[      rb_raise(rb_eCADataTypeError, "%s: source data_type :%s not supported (expected one of: #{MkKernel.type_names(k[:source])})", ca_calling_method_name(), ca_type_name[src->data_type]);]
    when :mask_count
      io.puts "    default:"
      io.puts "      return rb_ca_scan_mask_count(self, INT2NUM(axis));"
    end
    io.puts "  }"
    io.puts "  return Qnil;  /* unreachable */"
    io.puts "}"
  end

  # ---- sort emitter -----------------------------------------------------

  def self.emit_sort(io, k)
    io.puts
    io.puts "/* ===== #{k[:name]}_ki ============================================ */"
    k[:source].each do |src|
      emit_sort_cmp(io, k, src)
      emit_sort_quickselect(io, k, src) if k[:algorithm] == :partition
      emit_native_for(io, k, src) { |o| emit_sort_native(o, k, src) }
    end
    emit_sort_dispatch(io, k)
  end

  # SO.3+ (rev8): per-(kernel, data_type) quickselect on the (value, idx) pair
  # array.  After return: arr[kth] is the kth-smallest by cmp; arr[lo..kth-1]
  # all compare <= arr[kth]; arr[kth+1..hi] all compare >= arr[kth].
  # Median-of-three pivot; small-range insertion sort (n < 8); Hoare
  # partition; recursive only into the side containing kth.
  # Average O(n); worst-case O(n^2) (rare with median-of-three).
  # Stability WITHIN the < and > regions is NOT preserved -- only the
  # kth position is exact.
  def self.emit_sort_quickselect(io, k, src)
    name = k[:name]
    io.puts
    io.puts "/* Quickselect on (value, idx) pair array.  See emit_sort_quickselect"
    io.puts "   in mkkernel.rb for the contract. */"
    io.puts "static void"
    io.puts "#{name}_quickselect_#{src} (#{name}_pair_#{src} *arr,"
    io.puts "                                       ca_size_t lo, ca_size_t hi,"
    io.puts "                                       ca_size_t kth)"
    io.puts "{"
    io.puts "  while ( lo < hi ) {"
    io.puts "    /* Small-range base case: insertion sort. */"
    io.puts "    if ( hi - lo < 8 ) {"
    io.puts "      for ( ca_size_t i = lo + 1; i <= hi; i++ ) {"
    io.puts "        #{name}_pair_#{src} v = arr[i];"
    io.puts "        ca_size_t j = i;"
    io.puts "        while ( j > lo && #{name}_cmp_#{src}(&v, &arr[j-1]) < 0 ) {"
    io.puts "          arr[j] = arr[j-1]; j--;"
    io.puts "        }"
    io.puts "        arr[j] = v;"
    io.puts "      }"
    io.puts "      return;"
    io.puts "    }"
    io.puts "    /* Median-of-three pivot: order arr[lo], arr[mid], arr[hi]. */"
    io.puts "    ca_size_t mid = lo + (hi - lo) / 2;"
    io.puts "    if ( #{name}_cmp_#{src}(&arr[mid], &arr[lo]) < 0 ) {"
    io.puts "      #{name}_pair_#{src} t = arr[mid]; arr[mid] = arr[lo]; arr[lo] = t;"
    io.puts "    }"
    io.puts "    if ( #{name}_cmp_#{src}(&arr[hi],  &arr[lo]) < 0 ) {"
    io.puts "      #{name}_pair_#{src} t = arr[hi];  arr[hi]  = arr[lo]; arr[lo] = t;"
    io.puts "    }"
    io.puts "    if ( #{name}_cmp_#{src}(&arr[hi],  &arr[mid]) < 0 ) {"
    io.puts "      #{name}_pair_#{src} t = arr[hi];  arr[hi]  = arr[mid]; arr[mid] = t;"
    io.puts "    }"
    io.puts "    /* Stash pivot at hi-1 (Hoare partition variant). */"
    io.puts "    {"
    io.puts "      #{name}_pair_#{src} t = arr[mid]; arr[mid] = arr[hi-1]; arr[hi-1] = t;"
    io.puts "    }"
    io.puts "    #{name}_pair_#{src} pivot = arr[hi-1];"
    io.puts "    /* Hoare partition (pivot at hi-1; scan lo..hi-2). */"
    io.puts "    ca_size_t i = lo, j = hi - 1;"
    io.puts "    for (;;) {"
    io.puts "      while ( #{name}_cmp_#{src}(&arr[++i], &pivot) < 0 );"
    io.puts "      while ( #{name}_cmp_#{src}(&arr[--j], &pivot) > 0 );"
    io.puts "      if ( i >= j ) break;"
    io.puts "      #{name}_pair_#{src} t = arr[i]; arr[i] = arr[j]; arr[j] = t;"
    io.puts "    }"
    io.puts "    /* Restore pivot to its final position. */"
    io.puts "    {"
    io.puts "      #{name}_pair_#{src} t = arr[i]; arr[i] = arr[hi-1]; arr[hi-1] = t;"
    io.puts "    }"
    io.puts "    /* Now arr[lo..i-1] <= pivot, arr[i] == pivot, arr[i+1..hi] >= pivot. */"
    io.puts "    if ( kth == i ) return;"
    io.puts "    else if ( kth < i ) hi = i - 1;"
    io.puts "    else lo = i + 1;"
    io.puts "  }"
    io.puts "}"
  end

  # Emit per-(kernel, data_type) cmp helper + (value, idx) struct at file scope.
  # Used by qsort()/mergesort() which require file-scope cmp function pointers.
  # Stability is guaranteed by tie-breaking on the original fiber-local idx.
  def self.emit_sort_cmp(io, k, src)
    si        = DTYPES[src]
    is_fp     = %i[f32 f64].include?(src)
    is_object = (src == :object)
    is_fixlen = (src == :fixlen)
    name      = k[:name]
    if is_fixlen
      # CA_FIXLEN: the cell is a runtime-width byte blob, so the pair holds
      # a pointer to the cell plus its byte width (no scalar `v` slot).
      # Ordering is memcmp lexicographic -- the same total order the fixlen
      # bincmp operators (`<` / `>`) already use.  qsort-routed (like the
      # :object path); stability comes from the index tie-break below.
      io.puts
      io.puts "typedef struct {"
      io.puts "  char     *vp;   /* pointer to the fiber cell (nb bytes wide) */"
      io.puts "  ca_size_t nb;   /* element byte width (= ca->bytes) */"
      io.puts "  ca_size_t i;    /* original fiber-local index (tie-break) */"
      io.puts "} #{name}_pair_#{src};"
      io.puts
      io.puts "static int"
      io.puts "#{name}_cmp_#{src} (const void *a, const void *b)"
      io.puts "{"
      io.puts "  const #{name}_pair_#{src} *pa = (const #{name}_pair_#{src} *) a;"
      io.puts "  const #{name}_pair_#{src} *pb = (const #{name}_pair_#{src} *) b;"
      io.puts "  int c = memcmp(pa->vp, pb->vp, (size_t) pa->nb);"
      io.puts "  if ( c != 0 ) return c;"
      io.puts "  /* Stable tie-break by original fiber-local index. */"
      io.puts "  if ( pa->i < pb->i ) return -1;"
      io.puts "  if ( pa->i > pb->i ) return 1;"
      io.puts "  return 0;"
      io.puts "}"
      return
    end
    io.puts
    io.puts "typedef struct {"
    io.puts "  #{si[:c]} v;"
    io.puts "  ca_size_t i;"
    io.puts "} #{name}_pair_#{src};"
    # The cmp function is referenced only by (a) the :partition quickselect
    # (every src) and (b) the object full-sort qsort route.  Numeric full-sort
    # uses the typed ca_sort_quick_pair / ca_sort_merge_pair helpers, not this
    # comparator, so emitting it for a non-partition numeric kernel is dead
    # code (-Wunused-function).  The pair struct above is still needed (numeric
    # buffer allocation), so skip only the function.
    return if !is_object && k[:algorithm] != :partition
    io.puts
    io.puts "static int"
    io.puts "#{name}_cmp_#{src} (const void *a, const void *b)"
    io.puts "{"
    io.puts "  const #{name}_pair_#{src} *pa = (const #{name}_pair_#{src} *) a;"
    io.puts "  const #{name}_pair_#{src} *pb = (const #{name}_pair_#{src} *) b;"
    if is_object
      # The object order: `<=>`, a Float NaN after every other value
      # (ca_obj_order_cmp); two NaNs fall to the index tie-break.
      io.puts "  int c = ca_obj_order_cmp(pa->v, pb->v);"
      io.puts "  if ( c != 0 ) return c;"
    elsif is_fp
      # The float order: NaN after every number (CA_FLOAT_ORDER_CMP).
      io.puts "  int c = CA_FLOAT_ORDER_CMP(pa->v, pb->v);"
      io.puts "  if ( c != 0 ) return c;"
    else
      io.puts "  if ( pa->v > pb->v ) return 1;"
      io.puts "  if ( pa->v < pb->v ) return -1;"
    end
    io.puts "  /* Stable tie-break by original fiber-local index. */"
    io.puts "  if ( pa->i < pb->i ) return -1;"
    io.puts "  if ( pa->i > pb->i ) return 1;"
    io.puts "  return 0;"
    io.puts "}"
  end

  # Emit one pair-load statement: buf[dst].v (or .vp/.nb for CA_FIXLEN) =
  # the fiber cell read at source position `kexpr` (does NOT set .i --
  # callers set the index/addr payload separately, since it differs
  # between :fiber_local and :view_flat semantics).  Shared by the plain
  # load loop and the mask_self: :sentinel split-load loops in
  # emit_sort_native.
  def self.emit_sort_pair_load(io, is_fixlen, si, dst, kexpr)
    if is_fixlen
      io.puts "          buf[#{dst}].vp = pi + #{kexpr} * istride; buf[#{dst}].nb = (ca_size_t) ca->bytes;"
    else
      io.puts "          memcpy(&buf[#{dst}].v, pi + #{kexpr} * istride, sizeof(buf[#{dst}].v));"
    end
  end

  # Emit the mask_self: :sentinel split-load: for the current fiber,
  # compact unmasked cells into one contiguous sub-range of `buf` and
  # masked cells into the complementary sub-range, at the head
  # (masked_last false) or tail (masked_last true) per the runtime
  # `masked_last` parameter.  Sets `sort_lo` / `sort_n` to the unmasked
  # sub-range so the downstream sort/quickselect call only ever compares
  # unmasked pairs -- masked cells are an incomparable sentinel, the same
  # role NaN plays for nan_policy: :end, but type-agnostic and runtime-
  # selectable.  `payload_expr(k)` computes the `.i` payload (fiber-local
  # index for :fiber_local semantics, view-flat address for :view_flat)
  # given the Ruby string `k` naming the C loop variable.
  def self.emit_sort_mask_split_load(io, is_fixlen, si, payload_expr)
    io.puts "    ca_size_t sort_lo, sort_n;"
    io.puts "    if ( mi ) {"
    io.puts "      ca_size_t mstride = st_in.slab_mask_strides[0];"
    io.puts "      ca_size_t n_valid = 0, n_masked = 0;"
    io.puts "      if ( masked_last ) {"
    io.puts "        for ( ca_size_t k = 0; k < fiber_n; k++ ) {"
    io.puts "          if ( mi[k * mstride] ) continue;"
    emit_sort_pair_load(io, is_fixlen, si, "n_valid", "k")
    io.puts "          buf[n_valid].i = #{payload_expr.call("k")};"
    io.puts "          n_valid++;"
    io.puts "        }"
    io.puts "        for ( ca_size_t k = 0; k < fiber_n; k++ ) {"
    io.puts "          if ( ! mi[k * mstride] ) continue;"
    emit_sort_pair_load(io, is_fixlen, si, "n_valid + n_masked", "k")
    io.puts "          buf[n_valid + n_masked].i = #{payload_expr.call("k")};"
    io.puts "          n_masked++;"
    io.puts "        }"
    io.puts "        sort_lo = 0; sort_n = n_valid;"
    io.puts "      } else {"
    io.puts "        for ( ca_size_t k = 0; k < fiber_n; k++ ) {"
    io.puts "          if ( ! mi[k * mstride] ) continue;"
    emit_sort_pair_load(io, is_fixlen, si, "n_masked", "k")
    io.puts "          buf[n_masked].i = #{payload_expr.call("k")};"
    io.puts "          n_masked++;"
    io.puts "        }"
    io.puts "        for ( ca_size_t k = 0; k < fiber_n; k++ ) {"
    io.puts "          if ( mi[k * mstride] ) continue;"
    emit_sort_pair_load(io, is_fixlen, si, "n_masked + n_valid", "k")
    io.puts "          buf[n_masked + n_valid].i = #{payload_expr.call("k")};"
    io.puts "          n_valid++;"
    io.puts "        }"
    io.puts "        sort_lo = n_masked; sort_n = n_valid;"
    io.puts "      }"
    io.puts "    } else {"
    io.puts "      for ( ca_size_t k = 0; k < fiber_n; k++ ) {"
    emit_sort_pair_load(io, is_fixlen, si, "k", "k")
    io.puts "        buf[k].i = #{payload_expr.call("k")};"
    io.puts "      }"
    io.puts "      sort_lo = 0; sort_n = fiber_n;"
    io.puts "    }"
  end

  def self.emit_sort_native(io, k, src)
    si        = DTYPES[src]
    oi        = output_info(k, src)
    name      = k[:name]
    is_fixlen = (src == :fixlen)
    view_flat = (k[:semantics] == :view_flat)
    partition = (k[:algorithm] == :partition)
    rank      = (k[:algorithm] == :rank)
    mask_skip = (k[:mask_self] == :skip)
    mask_sentinel = (k[:mask_self] == :sentinel)
    # PROPOSAL_PORTABLE_TEXTBOOK_SORT §9.5.2 Option γ: :full and :rank
    # algorithms accept `do_stable` parameter (= 0 for quicksort, 1 for
    # bottom-up mergesort).  :partition has no kind concept (partial sort).
    has_kind  = (k[:algorithm] != :partition)
    extra     = partition ? ", ca_size_t kth" : (has_kind ? ", int do_stable" : "")
    extra    += ", int masked_last" if mask_sentinel
    extra    += ", int dense" if rank
    io.puts
    io.puts "static VALUE"
    io.puts "#{name}_ki_native_#{src} (VALUE self, CArray *ca, int axis#{extra})"
    io.puts "{"
    io.puts "  VALUE   vout = rb_ca_template_with_type(self, INT2NUM(#{oi[:ca]}),"
    io.puts "                                          INT2NUM(0));"
    io.puts "  CArray *co;"
    io.puts "  GetCArray(vout, co);"
    io.puts
    io.puts "  /* 1-axis per-fiber sort: slab = the sort axis only.  Both"
    io.puts "     input and output share the same slab_axes so per-fiber"
    io.puts "     positions align between iterators. */"
    io.puts "  int8_t slab_axes[CA_RANK_MAX];"
    io.puts "  slab_axes[0] = (int8_t) axis;"
    if rank && mask_skip
      io.puts "  /* :rank + mask_self: :skip: create output mask BEFORE iter"
      io.puts "     init so st_out captures the mask buffer (mo retrieved by"
      io.puts "     next_slab_axes will then be non-NULL).  Created up-front"
      io.puts "     when input has any mask. */"
      io.puts "  if ( ca_has_mask(ca) ) ca_create_mask(co);"
    end
    # The buffers are taken before the walks open: an allocation that
    # raises inside them would jump past their finish.  The slab is the
    # sort axis alone, so a fiber holds ca->dim[axis] cells.
    io.puts "  ca_size_t fiber_n = ca->dim[axis];"
    if src == :object
      # The object comparator calls <=>, so the sort can raise part way.
      # ALLOCV frees these buffers whether the function returns or unwinds.
      # A full sort also needs aux: ca_sort_merge_pair_object is a mergesort.
      io.puts "  volatile VALUE hbuf = 0, haux = 0;"
      io.puts "  #{name}_pair_#{src} *buf = ALLOCV_N(#{name}_pair_#{src}, hbuf, fiber_n);"
      if partition
        io.puts "  (void) haux;"
      else
        io.puts "  #{name}_pair_#{src} *aux = ALLOCV_N(#{name}_pair_#{src}, haux, fiber_n);"
      end
    else
      io.puts "  volatile VALUE hbuf = 0, haux = 0;"
      io.puts "  #{name}_pair_#{src} *buf = ALLOCV_N(#{name}_pair_#{src}, hbuf, fiber_n);"
    end
    if has_kind && %i[f32 f64].include?(src)
      # aux is the mergesort's ping-pong buffer and, before that, the
      # scratch of the NaN pre-partition, so a float kernel always takes it.
      io.puts "  #{name}_pair_#{src} *aux = ALLOCV_N(#{name}_pair_#{src}, haux, fiber_n);"
    elsif has_kind && src != :object && src != :fixlen
      # The aux pair buffer for ca_sort_merge_pair_<src> (a ping-pong
      # bottom-up mergesort), taken once outside the fiber loop.  The fixlen
      # lane sorts with qsort and needs none.
      io.puts "  #{name}_pair_#{src} *aux = NULL;"
      io.puts "  if ( do_stable ) {"
      io.puts "    aux = ALLOCV_N(#{name}_pair_#{src}, haux, fiber_n);"
      io.puts "  }"
    elsif src != :object
      io.puts "  (void) haux;"
    end

    io.puts "  ca_iter_state st_in, st_out;"
    io.puts "  int rc;"
    io.puts "  rc = ca_iter_state_init_l2(&st_in,  ca, CA_SLAB_AXES,"
    io.puts "                             slab_axes, 1, 0);"
    io.puts "  if ( rc != CA_ITER_OK ) {"
    io.puts %Q[    rb_raise(rb_eRuntimeError, "%s: input init failed rc=%d", ca_calling_method_name(), rc);]
    io.puts "  }"
    io.puts "  rc = ca_iter_state_init_l2_paired(&st_out, &st_in, co, CA_SLAB_AXES,"
    io.puts "                             slab_axes, 1, CA_KERNEL_WRITE);"
    io.puts "  if ( rc != CA_ITER_OK ) {"
    io.puts "    ca_iter_state_finish(&st_in);"
    io.puts %Q[    rb_raise(rb_eRuntimeError, "%s: output init failed rc=%d", ca_calling_method_name(), rc);]
    io.puts "  }"

    if view_flat
      io.puts
      io.puts "  /* :view_flat semantics: kernel computes view-flat address"
      io.puts "     (= row-major position in ca's shape, 0..elements-1) for"
      io.puts "     each cell.  Used to feed CARemap.idx directly (= sort"
      io.puts "     method's view-by-default path). */"
      io.puts "  /* Row-major view-flat stride table (in cells): "
      io.puts "       vstride[m] = Π_{m' > m} ca->dim[m']                    */"
      io.puts "  ca_size_t vstride[CA_RANK_MAX];"
      io.puts "  {"
      io.puts "    ca_size_t s = 1;"
      io.puts "    for ( int8_t m = ca->ndim - 1; m >= 0; m-- ) {"
      io.puts "      vstride[m] = s;"
      io.puts "      s *= ca->dim[m];"
      io.puts "    }"
      io.puts "  }"
      io.puts "  ca_size_t axis_vstride = vstride[axis];"
      io.puts "  /* Kernel-local outer index counter.  Required because"
      io.puts "     ca_iter_state.outer_idx advances PAST the current slab"
      io.puts "     before next_slab_axes returns (= post-increment), so we"
      io.puts "     can't read the current slab's outer position from it. */"
      io.puts "  ca_size_t cur_outer_idx[CA_RANK_MAX];"
      io.puts "  for ( int8_t m = 0; m < st_in.outer_ndim; m++ ) cur_outer_idx[m] = 0;"
    end

    io.puts
    io.puts "  char       *pi, *po;"
    io.puts "  boolean8_t *mi, *mo;"
    io.puts "  while ( ca_iter_state_next_slab_axes(&st_in,  &pi, &mi) &&"
    io.puts "          ca_iter_state_next_slab_axes(&st_out, &po, &mo) ) {"
    io.puts "    ca_size_t istride = st_in.slab_strides[0];"
    io.puts "    ca_size_t ostride = st_out.slab_strides[0];"

    if view_flat
      io.puts "    /* Compute current slab's outer offset in view-flat space. */"
      io.puts "    ca_size_t outer_off = 0;"
      io.puts "    for ( int8_t m = 0; m < st_in.outer_ndim; m++ ) {"
      io.puts "      outer_off += cur_outer_idx[m] * vstride[st_in.outer_axes[m]];"
      io.puts "    }"
      payload = ->(kexpr) { "outer_off + #{kexpr} * axis_vstride" }
      if mask_sentinel
        io.puts "    /* Load fiber values + view-flat addresses, split by mask"
        io.puts "       (masked_position policy) -- see emit_sort_mask_split_load"
        io.puts "       in mkkernel.rb. */"
        emit_sort_mask_split_load(io, is_fixlen, si, payload)
      else
        io.puts "    /* Load fiber values + view-flat addresses. */"
        io.puts "    for ( ca_size_t k = 0; k < fiber_n; k++ ) {"
        if is_fixlen
          io.puts "      buf[k].vp = pi + k * istride; buf[k].nb = (ca_size_t) ca->bytes;"
        else
          io.puts "      memcpy(&buf[k].v, pi + k * istride, sizeof(buf[k].v));"
        end
        io.puts "      buf[k].i = #{payload.call("k")};"
        io.puts "    }"
      end
    elsif rank && mask_skip
      io.puts "    /* Load only UNMASKED (value, axis-local-position) pairs; */"
      io.puts "    /* masked positions are tracked via mi and handled at write time. */"
      io.puts "    ca_size_t mstride = st_in.slab_mask_strides[0];"
      io.puts "    ca_size_t k_unmasked = 0;"
      io.puts "    for ( ca_size_t k = 0; k < fiber_n; k++ ) {"
      io.puts "      if ( mi && mi[k * mstride] ) continue;"
      if is_fixlen
        io.puts "      buf[k_unmasked].vp = pi + k * istride; buf[k_unmasked].nb = (ca_size_t) ca->bytes;"
      else
        io.puts "      memcpy(&buf[k_unmasked].v, pi + k * istride, sizeof(buf[k_unmasked].v));"
      end
      io.puts "      buf[k_unmasked].i = k;"
      io.puts "      k_unmasked++;"
      io.puts "    }"
    elsif mask_sentinel
      io.puts "    /* Load fiber values + fiber-local indices, split by mask"
      io.puts "       (masked_position policy) -- see emit_sort_mask_split_load"
      io.puts "       in mkkernel.rb. */"
      emit_sort_mask_split_load(io, is_fixlen, si, ->(kexpr) { kexpr })
    else
      io.puts "    /* Load fiber values + fiber-local indices. */"
      io.puts "    for ( ca_size_t k = 0; k < fiber_n; k++ ) {"
      if is_fixlen
        io.puts "      buf[k].vp = pi + k * istride; buf[k].nb = (ca_size_t) ca->bytes;"
      else
        io.puts "      memcpy(&buf[k].v, pi + k * istride, sizeof(buf[k].v));"
      end
      io.puts "      buf[k].i = k;"
      io.puts "    }"
    end

    if partition
      io.puts "    /* Quickselect at fiber-local kth -- only that position is"
      io.puts "       guaranteed; order within < and > regions is unspecified. */"
      if mask_sentinel
        io.puts "    /* kth indexes the full [0, fiber_n) arrangement, and the"
        io.puts "       mask split above already placed the masked block at"
        io.puts "       the configured end -- so a kth landing in the masked"
        io.puts "       block needs no selection (order within it is"
        io.puts "       unspecified, same as the < / > regions below); only a"
        io.puts "       kth landing in [sort_lo, sort_lo+sort_n) selects among"
        io.puts "       unmasked values. */"
        io.puts "    if ( kth >= sort_lo && kth < sort_lo + sort_n && sort_n > 1 ) {"
        io.puts "      #{name}_quickselect_#{src}(buf, sort_lo, sort_lo + sort_n - 1, kth);"
        io.puts "    }"
      else
        io.puts "    if ( fiber_n > 1 ) {"
        io.puts "      #{name}_quickselect_#{src}(buf, 0, fiber_n - 1, kth);"
        io.puts "    }"
      end
    else
      sort_n_expr = if mask_sentinel
                      "sort_n"
                    elsif rank && mask_skip
                      "k_unmasked"
                    else
                      "fiber_n"
                    end
      buf_expr     = mask_sentinel ? "(buf + sort_lo)" : "buf"
      is_fp_kernel = %i[f32 f64].include?(src)
      is_object    = (src == :object)
      # bool storage is a 1-byte 0/1, layout-identical to uint8; route the
      # shared ca_pair_/ca_sort_*_pair_ helpers through u8 (the per-kernel
      # #{name}_pair_bool buffer keeps boolean8_t v and casts cleanly).
      pair_src     = (src == :bool) ? :u8 : src
      io.puts "    /* P.4 / §9.5.2 Option γ: portable textbook pair quick or merge"
      io.puts "       sort.  Both forms use the (value, fiber-local index) pair"
      io.puts "       layout (= ca_pair_#{src}) with index tie-break, so both are"
      io.puts "       algorithmically stable; do_stable: 1 selects bottom-up"
      io.puts "       mergesort (= aux ping-pong, sorted-skip merge), do_stable: 0"
      io.puts "       selects introsort with mergesort escape (= AC1 1.88x payoff)."
      if mask_sentinel
        io.puts "       Only the unmasked sub-range [sort_lo, sort_lo+sort_n) is"
        io.puts "       sorted -- see emit_sort_mask_split_load in mkkernel.rb. */"
      else
        io.puts "     */"
      end
      if is_object
        # CA_OBJECT sorts with the emitted _cmp_object (rb_funcall(<=>)
        # based) through ca_sort_merge_pair_object rather than libc qsort: the
        # comparator raises on a pair that does not compare, and the raise
        # must not unwind through libc's frames.  The cmp tie-breaks on the
        # original index, so the order is the same for both kinds, and
        # do_stable is ignored.  NaN partition is skipped (Float#<=> answers
        # nil for NaN, which the comparator reports as ArgumentError).
        io.puts "    (void) do_stable;   /* CA_OBJECT: one stable sort serves both kinds */"
        io.puts "    ca_sort_merge_pair_object((ca_pair_object *) #{buf_expr}, (ca_pair_object *) aux, (ca_size_t) #{sort_n_expr}, #{name}_cmp_#{src});"
      elsif is_fixlen
        io.puts "    /* CA_FIXLEN: libc qsort with the memcmp comparator.  qsort isn't"
        io.puts "       stable, but #{name}_cmp_#{src} tie-breaks on the original index,"
        io.puts "       so the result is effectively stable.  do_stable ignored (same"
        io.puts "       as the CA_OBJECT path -- no typed pair quick/merge helper). */"
        io.puts "    (void) do_stable;"
        io.puts "    qsort(#{buf_expr}, (size_t) #{sort_n_expr}, sizeof(#{name}_pair_#{src}), #{name}_cmp_#{src});"
      elsif is_fp_kernel
        io.puts "    /* P.3/P.4: NaN pre-partition for float argsort -- NaN pairs are"
        io.puts "       pushed to the tail (= NaN-at-end policy, matches sort_copy"
        io.puts "       AC8).  Only the finite slice is sorted. */"
        io.puts "    ca_size_t finite_n = ca_partition_nan_pair_#{src}((ca_pair_#{src} *) #{buf_expr}, (ca_size_t) #{sort_n_expr}, (ca_pair_#{src} *) aux);"
        io.puts "    if ( do_stable ) {"
        io.puts "      ca_sort_merge_pair_#{src}((ca_pair_#{src} *) #{buf_expr}, (ca_pair_#{src} *) aux, finite_n);"
        io.puts "    } else {"
        io.puts "      ca_sort_quick_pair_#{src}((ca_pair_#{src} *) #{buf_expr}, finite_n);"
        io.puts "    }"
      else
        io.puts "    if ( do_stable ) {"
        io.puts "      ca_sort_merge_pair_#{pair_src}((ca_pair_#{pair_src} *) #{buf_expr}, (ca_pair_#{pair_src} *) aux, (ca_size_t) #{sort_n_expr});"
        io.puts "    } else {"
        io.puts "      ca_sort_quick_pair_#{pair_src}((ca_pair_#{pair_src} *) #{buf_expr}, (ca_size_t) #{sort_n_expr});"
        io.puts "    }"
      end
    end

    if rank
      rank_n = mask_skip ? "k_unmasked" : "fiber_n"
      io.puts "    /* Pre-clear output fiber to 0 (= sentinel at masked positions). */"
      io.puts "    for ( ca_size_t k = 0; k < fiber_n; k++ ) {"
      io.puts "      *(#{oi[:c]} *) (po + k * ostride) = (#{oi[:c]}) 0;"
      io.puts "    }"
      io.puts "    /* Scatter ranks: output[buf[r].i] = out_r for sorted position r."
      io.puts "       ordinal (dense: 0): out_r == r, every cell gets a distinct rank."
      io.puts "       dense (dense: 1): out_r only advances when the value changes from"
      io.puts "       the previous sorted cell, so tied values share one rank -- the"
      io.puts "       gaps ordinal would have spent on the tie are never used, so a"
      io.puts "       later out_r stays <= the ordinal r at that position, preserving"
      io.puts "       both the ascending order and (via the order() method's"
      io.puts "       descending transform) the descending order.  NaN cells tie"
      io.puts "       with each other, as sort_addr and the value-hash family treat"
      io.puts "       every NaN as one value. */"
      io.puts "    ca_size_t out_r = 0;"
      io.puts "    for ( ca_size_t r = 0; r < #{rank_n}; r++ ) {"
      io.puts "      if ( r > 0 ) {"
      io.puts "        if ( dense ) {"
      if is_object
        io.puts "          if ( ! ( ( CA_OBJ_ISNAN(buf[r].v) && CA_OBJ_ISNAN(buf[r - 1].v) )"
        io.puts "                   || ca_obj_equal(buf[r].v, buf[r - 1].v) ) ) out_r++;"
      elsif is_fixlen
        io.puts "          if ( memcmp(buf[r].vp, buf[r - 1].vp, (size_t) buf[r].nb) != 0 ) out_r++;"
      elsif FLOAT_DTYPES.include?(src)
        io.puts "          if ( buf[r].v != buf[r - 1].v"
        io.puts "               && ! ( isnan(buf[r].v) && isnan(buf[r - 1].v) ) ) out_r++;"
      else
        io.puts "          if ( buf[r].v != buf[r - 1].v ) out_r++;"
      end
      io.puts "        } else {"
      io.puts "          out_r = r;"
      io.puts "        }"
      io.puts "      }"
      io.puts "      *(#{oi[:c]} *) (po + buf[r].i * ostride) = (#{oi[:c]}) out_r;"
      io.puts "    }"
      # dense == 2 (from rank_index(descending: true, method: :dense)): descending dense ranks, the
      # largest value 0, the NaN cells (sorted to the end) after the numbers.
      nan_test = if is_object then "CA_OBJ_ISNAN(buf[nan_start - 1].v)"
                 elsif FLOAT_DTYPES.include?(src) then "isnan(buf[nan_start - 1].v)"
                 end
      io.puts "    if ( dense == 2 && #{rank_n} > 0 ) {"
      io.puts "      ca_size_t nan_start = #{rank_n};"
      io.puts "      while ( nan_start > 0 && #{nan_test} ) nan_start--;" if nan_test
      io.puts "      #{oi[:c]} top = nan_start > 0"
      io.puts "        ? *(#{oi[:c]} *) (po + buf[nan_start - 1].i * ostride) : (#{oi[:c]}) -1;"
      io.puts "      for ( ca_size_t r = 0; r < #{rank_n}; r++ ) {"
      io.puts "        #{oi[:c]} *o = (#{oi[:c]} *) (po + buf[r].i * ostride);"
      io.puts "        *o = ( r < nan_start ) ? top - *o : top + 1;"
      io.puts "      }"
      io.puts "    }"
      if mask_skip
        io.puts "    /* Mirror input mask to output (= UNDEF rank for masked"
        io.puts "       cells).  Write via co->mask->ptr directly, because a"
        io.puts "       mask written through a WRITE walk's cursor does not"
        io.puts "       reach the array.  co is a fresh row-major entity and"
        io.puts "       the walk cuts its slabs from a buffer laid out the"
        io.puts "       same way, so the slab's offset from st_out.alias_ptr"
        io.puts "       is its offset in co. */"
        io.puts "    if ( mi && co->mask ) {"
        io.puts "      boolean8_t *omask_base = (boolean8_t *) co->mask->ptr"
        io.puts "                              + ((po - st_out.alias_ptr) / (ca_size_t) co->bytes);"
        io.puts "      ca_size_t mostride = st_out.slab_mask_strides[0];"
        io.puts "      for ( ca_size_t k = 0; k < fiber_n; k++ ) {"
        io.puts "        if ( mi[k * mstride] ) omask_base[k * mostride] = 1;"
        io.puts "      }"
        io.puts "    }"
      end
    else
      sort_or_part = partition ? "partitioned" : "sorted"
      payload_desc = view_flat ? "view-flat addresses" : "fiber-local indices"
      io.puts "    /* Write #{sort_or_part} #{payload_desc} to output fiber. */"
      io.puts "    for ( ca_size_t k = 0; k < fiber_n; k++ ) {"
      io.puts "      *(#{oi[:c]} *) (po + k * ostride) = (#{oi[:c]}) buf[k].i;"
      io.puts "    }"
    end
    io.puts "    ca_iter_state_sync_slab(&st_out);"

    if view_flat
      io.puts "    /* Advance kernel-local outer index, row-major (last axis ticks fastest). */"
      io.puts "    for ( int8_t m = st_in.outer_ndim - 1; m >= 0; m-- ) {"
      io.puts "      if ( ++cur_outer_idx[m] < st_in.outer_dims[m] ) break;"
      io.puts "      cur_outer_idx[m] = 0;"
      io.puts "    }"
    end

    io.puts "  }"
    io.puts "  ALLOCV_END(hbuf);"
    io.puts "  ALLOCV_END(haux);"
    io.puts "  ca_iter_state_finish(&st_in);"
    io.puts "  ca_iter_state_finish(&st_out);"
    io.puts "  return vout;"
    io.puts "}"
  end

  # Shared sort-family Face gate.  Every kernel of the family answers
  # positions, so it runs on the array the Face's order is read from
  # (ca_order_key): the storage of an ORDERABLE Face, the Face's own dense
  # rank for a fixlen storage that is not ORDERABLE (CAConstString's offsets,
  # a record's bytes), and a refusal otherwise.  `src`/`self` are rebound to
  # that array.
  def self.emit_sort_face_gate(io, name)
    io.puts "  if ( ca_is_face(src) ) {"
    io.puts "    self = ca_order_key(self, ca_calling_method_name());"
    io.puts "    GetCArray(self, src);"
    io.puts "  }"
  end

  # Reduce-family Face gate.  Descends an ORDERABLE Face to its storage and
  # refuses any other (ca_face_require_orderable): a fixlen storage is
  # reduced by memcmp only when the Face declares that its bytes are its
  # order (CAFixlenString).  CAConstString and CARecord, whose bytes are no
  # order, answer min / max / minmax in Ruby and do not reach this gate.
  # self/src are rebound to storage.  When
  # `relift` is set (value-returning kernels), the original Face is saved to
  # the function-scope `_reduce_face` so the dispatcher can re-lift the output.
  # A boolean array is read as `bool_as` (its 0/1 cells, mask kept), so the
  # answer is the one that data type gives.
  def self.emit_reduce_bool_as(io, bool_as)
    io.puts "  if ( src->data_type == CA_BOOLEAN && ! ca_is_face(src) ) {"
    io.puts "    self = rb_ca_wrap_readonly(self, INT2NUM(#{DTYPES[bool_as][:ca]}));"
    io.puts "    GetCArray(self, src);"
    io.puts "  }"
  end

  def self.emit_reduce_face_gate(io, name, relift)
    if relift
      io.puts "  volatile VALUE _reduce_face = Qnil;   /* original Face, for output re-lift */"
    end
    io.puts "  if ( ca_is_face(src) ) {"
    io.puts "    VALUE _face = self;"
    io.puts "    VALUE _st;"
    io.puts "    CArray *_sc;"
    io.puts %Q[    ca_face_require_orderable(_face, ca_calling_method_name(), "order");]
    io.puts "    _st = rb_ca_strip_face_value(self);"
    io.puts "    GetCArray(_st, _sc);"
    if relift
      io.puts "    _reduce_face = _face;"
    end
    io.puts "    self = _st;"
    io.puts "    src = _sc;"
    io.puts "  }"
  end

  # Re-lift a value-returning reduction result back into the Face captured by
  # emit_reduce_face_gate.  Full-reduction scalar -> storage_to_element hook;
  # per-axis CArray -> ca_face_relift_entity (tail, mask and copy_state).
  # All-masked full reductions leave CA_UNDEF untouched.
  def self.emit_reduce_face_relift(io)
    io.puts "  if ( _reduce_face != Qnil && RB_TYPE_P(result, T_ARRAY) ) {"
    io.puts "    /* a multi-output reduction (minmax): re-lift each output. */"
    io.puts "    long _i;"
    io.puts "    for ( _i = 0; _i < RARRAY_LEN(result); _i++ ) {"
    io.puts "      VALUE _r = rb_ary_entry(result, _i);"
    io.puts "      if ( _r == CA_UNDEF || _r == Qnil ) continue;"
    io.puts "      if ( rb_obj_is_kind_of(_r, rb_cCArray) ) {"
    io.puts "        _r = ca_face_relift_entity(_reduce_face, _r);"
    io.puts "      }"
    io.puts "      else {"
    io.puts "        CArray *_fca;"
    io.puts "        GetCArray(_reduce_face, _fca);"
    io.puts "        CA_FACE_STORAGE_TO_ELEMENT_IF_FACE(_r, _reduce_face, _fca);"
    io.puts "      }"
    io.puts "      rb_ary_store(result, _i, _r);"
    io.puts "    }"
    io.puts "  }"
    io.puts "  else if ( _reduce_face != Qnil && result != CA_UNDEF && result != Qnil ) {"
    io.puts "    if ( rb_obj_is_kind_of(result, rb_cCArray) ) {"
    io.puts "      /* per-axis: re-lift the storage result as a Face of the same class. */"
    io.puts "      result = ca_face_relift_entity(_reduce_face, result);"
    io.puts "    }"
    io.puts "    else {"
    io.puts "      /* full reduction: decode the scalar via the registered hook. */"
    io.puts "      CArray *_fca;"
    io.puts "      GetCArray(_reduce_face, _fca);"
    io.puts "      CA_FACE_STORAGE_TO_ELEMENT_IF_FACE(result, _reduce_face, _fca);"
    io.puts "    }"
    io.puts "  }"
  end

  def self.emit_sort_dispatch(io, k)
    name          = k[:name]
    partition     = (k[:algorithm] == :partition)
    rank          = (k[:algorithm] == :rank)
    has_kind      = !partition   # :full and :rank gain kind: dispatch (Option γ)
    mask_sentinel = (k[:mask_self] == :sentinel)
    # bind_ruby: false kernels are consumed by other .c files at the C
    # level (carray_sort.c / carray_partition.c call the _mp twins).
    # Emit extern linkage so the symbol is reachable across translation
    # units.  bind_ruby: true kernels stay static (only referenced by
    # Init_carray_kernels in this file).
    #
    # c_callable: true is the third state -- the kernel keeps its Ruby
    # binding (bind_ruby semantics intact) AND gets extern linkage so
    # other .c files can call rb_ca_<name>_ki* directly without going
    # through rb_funcall + kwarg hash building.  Used by sort_index /
    # partition_index / rank_index, which are consumed at the C level
    # by carray_order.c (= ordering helpers like nlargest, order).
    storage = (k[:bind_ruby] == false || k[:c_callable]) ? "" : "static "
    # bind_ruby: false + mask_self: :sentinel kernels are reached only
    # through their _mp twins, so the fixed-masked_last entries below
    # would have no caller.
    mp_only = (k[:mask_self] == :sentinel && k[:bind_ruby] == false)
    # PROPOSAL_PORTABLE_TEXTBOOK_SORT §9.5.2 Option γ:
    #   For algorithm :full / :rank, dispatch emits THREE C-level entries:
    #     rb_ca_<name>_ki_quick  (self, vaxis)  -> do_stable=0
    #     rb_ca_<name>_ki_stable (self, vaxis)  -> do_stable=1
    #     rb_ca_<name>_ki        (self, vaxis)  -> alias of _ki_quick
    #   All arity 2 (C-level); _ki binds to Ruby at arity 1 -- same as
    #   before.  This structurally avoids the distributed signature mismatch
    #   root cause documented in §9.4 (= the P.6.1 crash).
    #
    #   For algorithm :partition (kth, no kind concept): unchanged,
    #     rb_ca_<name>_ki (self, vaxis, vkth).
    #
    # mask_self: :sentinel kernels additionally thread a `masked_last`
    # runtime parameter through the dispatcher (see MASKED_POSITION rev1
    # doc on MkKernel.sort above).  The 2-/3-arg convenience entries
    # (_ki_quick / _ki_stable / _ki) hardcode masked_last=1 (:last) so
    # existing C-level callers (carray_order.c topk / order) keep their
    # arity and now silently accept masked input instead of raising.
    # bind_ruby: false kernels (sort_addr / partition_addr) additionally
    # get `_mp`-suffixed extern twins taking an explicit masked_last, so
    # the cross-file consumers that expose masked_position: to Ruby
    # (carray_sort.c sort/sort_copy, carray_partition.c partition/
    # partition_copy) can pass the user's choice through.
    if has_kind
      # Internal dispatcher with do_stable (+ masked_last / dense)
      # parameter.  Always static (not bound to Ruby, not called from
      # other .c -- cross-file callers go through the _mp / _dense
      # twins below).
      dispatch_extra  = mask_sentinel ? ", int masked_last" : ""
      dispatch_extra += rank ? ", int dense" : ""
      io.puts
      io.puts "static VALUE"
      io.puts "#{name}_ki_dispatch (VALUE self, VALUE vaxis, int do_stable#{dispatch_extra})"
      io.puts "{"
      io.puts "  CArray *src;"
      io.puts "  GetCArray(self, src);"
      emit_lazy_evaluated(io)
      io.puts "  /* Face gate: run on the array the Face's order is read from."
      io.puts "     It is never a Face, so the switch below and every index/addr"
      io.puts "     template output build on a plain array, not a face-lifted"
      io.puts "     (NULL-ptr) view. */"
      emit_sort_face_gate(io, name)
      if k[:mask_self] == :raise
        io.puts "  /* sort family rejects masked sources globally (R3 / Q3): "
        io.puts "     masked elements would break the ordering invariant. */"
        io.puts "  if ( ca_has_mask(src) ) {"
        io.puts %Q[    rb_raise(rb_eArgError, "%s: masked input not supported (use ca.value or ca.strip_mask(fill))", ca_calling_method_name());]
        io.puts "  }"
      end
      io.puts "  int axis = ca_normalize_axis_arg(vaxis, src->ndim, NULL);"
      io.puts "  switch ( src->data_type ) {"
      k[:source].each do |s|
        si = DTYPES[s]
        native_extra  = mask_sentinel ? ", masked_last" : ""
        native_extra += rank ? ", dense" : ""
        io.puts "    case #{si[:ca]}: CA_RETURN_KEEPING(self, #{name}_ki_native_#{s}(self, src, axis, do_stable#{native_extra}));"
      end
      io.puts "    default:"
      io.puts %Q[      ca_face_refuse_numeric(self, ca_calling_method_name(), rb_eCADataTypeError);]
      io.puts %Q[      rb_raise(rb_eCADataTypeError, "%s: source data_type :%s not supported (expected one of: #{MkKernel.type_names(k[:source])})", ca_calling_method_name(), ca_type_name[src->data_type]);]
      io.puts "  }"
      io.puts "  return Qnil;  /* unreachable */"
      io.puts "}"

      # Default extra args for the 2-arg convenience entries: masked_last=1
      # (:last) for mask_self: :sentinel kernels, dense=0 (:ordinal) for
      # :rank -- both preserve pre-existing behavior for callers that
      # don't know about the new parameter (mutually exclusive in
      # practice: no kernel is both mask_self: :sentinel and :rank).
      dispatch_call_last  = mask_sentinel ? ", 1" : ""
      dispatch_call_last += rank ? ", 0" : ""

      unless mp_only
        # _ki_quick: arity 2 (self, vaxis).  Linkage = storage.
        io.puts
        io.puts "#{storage}VALUE"
        io.puts "rb_ca_#{name}_ki_quick (VALUE self, VALUE vaxis)"
        io.puts "{"
        io.puts "  return #{name}_ki_dispatch(self, vaxis, 0#{dispatch_call_last});"
        io.puts "}"

        # _ki_stable: arity 2 (self, vaxis).  Linkage = storage.
        io.puts
        io.puts "#{storage}VALUE"
        io.puts "rb_ca_#{name}_ki_stable (VALUE self, VALUE vaxis)"
        io.puts "{"
        io.puts "  return #{name}_ki_dispatch(self, vaxis, 1#{dispatch_call_last});"
        io.puts "}"

        # _ki: arity 2 alias of _ki_quick (= preserves existing arity-1
        # Ruby binding and existing C extern callers).
        io.puts
        io.puts "#{storage}VALUE"
        io.puts "rb_ca_#{name}_ki (VALUE self, VALUE vaxis)"
        io.puts "{"
        io.puts "  return rb_ca_#{name}_ki_quick(self, vaxis);"
        io.puts "}"

      end

      if mask_sentinel && k[:bind_ruby] == false
        # _mp twins: explicit masked_last, non-Ruby (plain C int, no
        # rb_scan_args), extern linkage for cross-file consumers
        # (carray_sort.c's `sort` / `sort_copy` masked_position: kwarg).
        io.puts
        io.puts "VALUE"
        io.puts "rb_ca_#{name}_ki_quick_mp (VALUE self, VALUE vaxis, int masked_last)"
        io.puts "{"
        io.puts "  return #{name}_ki_dispatch(self, vaxis, 0, masked_last);"
        io.puts "}"

        io.puts
        io.puts "VALUE"
        io.puts "rb_ca_#{name}_ki_stable_mp (VALUE self, VALUE vaxis, int masked_last)"
        io.puts "{"
        io.puts "  return #{name}_ki_dispatch(self, vaxis, 1, masked_last);"
        io.puts "}"
      end

      if rank
        # _kind_dense: explicit kind (0 :quick / 1 :stable) and dense
        # (0 :ordinal / 1 :dense), extern for carray_order.c's `order`
        # (sugar over rank_index, defined in a different file, so it needs
        # a non-static entry point the same way the mask_self: :sentinel
        # kernels' _mp twins do).
        io.puts
        io.puts "VALUE"
        io.puts "rb_ca_#{name}_ki_kind_dense (VALUE self, VALUE vaxis, int stable, int dense)"
        io.puts "{"
        io.puts "  return #{name}_ki_dispatch(self, vaxis, stable, dense);"
        io.puts "}"
      end
    else
      # :partition path.  Body now lives in a static #{name}_ki_dispatch
      # helper (+ masked_last for mask_self: :sentinel); rb_ca_<name>_ki
      # keeps its original 3-arg signature (masked_last hardcoded 1) so
      # existing callers/arity are unchanged.
      dispatch_extra = mask_sentinel ? ", int masked_last" : ""
      io.puts
      io.puts "static VALUE"
      io.puts "#{name}_ki_dispatch (VALUE self, VALUE vaxis, VALUE vkth#{dispatch_extra})"
      io.puts "{"
      io.puts "  CArray *src;"
      io.puts "  GetCArray(self, src);"
      emit_lazy_evaluated(io)
      io.puts "  /* Face gate (partition): same as the sort dispatcher. */"
      emit_sort_face_gate(io, name)
      if k[:mask_self] == :raise
        io.puts "  /* sort family rejects masked sources globally (R3 / Q3): "
        io.puts "     masked elements would break the ordering invariant. */"
        io.puts "  if ( ca_has_mask(src) ) {"
        io.puts %Q[    rb_raise(rb_eArgError, "%s: masked input not supported (use ca.value or ca.strip_mask(fill))", ca_calling_method_name());]
        io.puts "  }"
      end
      io.puts "  int axis = ca_normalize_axis_arg(vaxis, src->ndim, NULL);"
      io.puts "  ca_size_t kth_raw = (ca_size_t) ca_integer_arg(vkth, \"kth\", NULL);"
      io.puts "  ca_size_t kth = kth_raw;"
      io.puts "  ca_size_t axis_n = src->dim[axis];"
      io.puts "  if ( kth < 0 ) kth += axis_n;"
      io.puts "  if ( kth < 0 || kth >= axis_n ) {"
      io.puts %Q[    rb_raise(rb_eArgError, "%s: kth %lld out of range for length %lld", ca_calling_method_name(), (long long) kth_raw, (long long) axis_n);]
      io.puts "  }"
      io.puts "  switch ( src->data_type ) {"
      k[:source].each do |s|
        si = DTYPES[s]
        native_extra = mask_sentinel ? ", masked_last" : ""
        io.puts "    case #{si[:ca]}: CA_RETURN_KEEPING(self, #{name}_ki_native_#{s}(self, src, axis, kth#{native_extra}));"
      end
      io.puts "    default:"
      io.puts %Q[      ca_face_refuse_numeric(self, ca_calling_method_name(), rb_eCADataTypeError);]
      io.puts %Q[      rb_raise(rb_eCADataTypeError, "%s: source data_type :%s not supported (expected one of: #{MkKernel.type_names(k[:source])})", ca_calling_method_name(), ca_type_name[src->data_type]);]
      io.puts "  }"
      io.puts "  return Qnil;  /* unreachable */"
      io.puts "}"

      unless mp_only
        io.puts
        io.puts "#{storage}VALUE"
        io.puts "rb_ca_#{name}_ki (VALUE self, VALUE vaxis, VALUE vkth)"
        io.puts "{"
        io.puts "  return #{name}_ki_dispatch(self, vaxis, vkth#{mask_sentinel ? ", 1" : ""});"
        io.puts "}"
      end

      if mask_sentinel && k[:bind_ruby] == false
        # _mp twin: explicit masked_last, extern for carray_partition.c's
        # `partition` / `partition_copy` masked_position: kwarg.
        io.puts
        io.puts "VALUE"
        io.puts "rb_ca_#{name}_ki_mp (VALUE self, VALUE vaxis, VALUE vkth, int masked_last)"
        io.puts "{"
        io.puts "  return #{name}_ki_dispatch(self, vaxis, vkth, masked_last);"
        io.puts "}"
      end
    end

    # Kwarg trampoline (= the surface that replaces the legacy Ruby
    # wrapper).  When public_method: is set, emit a -1-argc
    # entry that parses `axis:` (and `kind:` for has_kind, and
    # `masked_position:` for mask_self: :sentinel, and `method:` for
    # :rank) kwarg with default nil (= whole array) / :quick / :last /
    # :ordinal and dispatches to the appropriate positional entry.
    # For :partition algorithm, kth is accepted as a single positional
    # argument before the kwarg.
    if k[:public_method]
      legacy_name = k[:public_method].to_s
      io.puts
      io.puts "static VALUE"
      io.puts "rb_ca_#{name}_kw (int argc, VALUE *argv, VALUE self)"
      io.puts "{"
      io.puts "  volatile VALUE ropt = rb_pop_options(&argc, &argv);"
      io.puts "  volatile VALUE raxis = Qnil;"
      scan_keys = ["axis"]
      scan_keys << "kind" if has_kind
      scan_keys << "masked_position" if mask_sentinel
      scan_keys << "method" if rank
      if has_kind
        io.puts "  volatile VALUE rkind = Qnil;"
      end
      if mask_sentinel
        io.puts "  volatile VALUE rmasked_position = Qnil;"
      end
      if rank
        io.puts "  volatile VALUE rmethod = Qnil;"
      end
      scan_targets = ["&raxis"]
      scan_targets << "&rkind" if has_kind
      scan_targets << "&rmasked_position" if mask_sentinel
      scan_targets << "&rmethod" if rank
      io.puts "  rb_scan_options(ropt, \"#{scan_keys.join(",")}\", #{scan_targets.join(", ")});"
      # No axis means the whole array, as for sort: flatten and walk the
      # single fiber.  rank_index keeps self's shape (a rank belongs to a
      # cell, as for order); the position lists keep the flat shape.
      io.puts "  volatile VALUE whole_src = Qnil;" if rank
      io.puts "  if ( NIL_P(raxis) ) {   /* no axis: the whole array */"
      io.puts "    whole_src = self;" if rank
      # The flattened view of a lazy expression is not one itself, so the
      # dispatcher would not see an expression to hand over: ask here.
      io.puts "    {"
      io.puts "      volatile VALUE evaluated = ca_lazy_evaluated(self);"
      io.puts "      if ( ! NIL_P(evaluated) ) self = evaluated;"
      io.puts "    }"
      io.puts "    self  = rb_ca_flatten(self);"
      io.puts "    raxis = INT2NUM(0);"
      io.puts "  }"
      if rank
        # method: :ordinal (default) / :dense -> dense int.  :ordinal
        # assigns every cell a distinct rank (ties broken by original
        # position); :dense assigns tied values the same rank (no gaps),
        # the standard "dense rank" used to compose rank as a sort_addr
        # priority key without silently dropping lower-priority keys on
        # ties (see MASKED_POSITION's sibling proposal thread).
        io.puts "  int dense = NIL_P(rmethod) ? 0 : ca_symbol_choice(rmethod, \"method\", \"ordinal\", \"dense\", NULL);"
      end
      if mask_sentinel
        # masked_position: :last (default) / :first -> masked_last int.
        # Shared by both the has_kind and :partition branches below.
        io.puts "  int masked_last = NIL_P(rmasked_position) ? 1 : ca_symbol_choice(rmasked_position, \"masked_position\", \"first\", \"last\", NULL);"
      end
      if partition
        # partition_index(kth, axis: nil, masked_position: :last) -- kth
        # positional, axis/masked_position kwargs.
        io.puts "  if ( argc != 1 ) {"
        io.puts %Q[    rb_raise(rb_eArgError, "#{legacy_name}: wrong number of positional arguments (given %d, expected 1: kth)", argc);]
        io.puts "  }"
        if mask_sentinel
          io.puts "  return #{name}_ki_dispatch(self, raxis, argv[0], masked_last);"
        else
          io.puts "  return rb_ca_#{name}_ki(self, raxis, argv[0]);"
        end
      else
        # sort_index(axis: nil, kind: :quick, masked_position: :last) --
        # no positional, kwargs only.
        io.puts "  if ( argc != 0 ) {"
        io.puts %Q[    rb_raise(rb_eArgError, "#{legacy_name}: takes no positional arguments (given %d); give the axis and the other options as keywords, e.g. a.#{legacy_name}(axis: 0)", argc);]
        io.puts "  }"
        # kind: dispatch (:quick default, :stable optional).
        io.puts "  int do_stable = NIL_P(rkind) ? 0 : ca_symbol_choice(rkind, \"kind\", \"quick\", \"stable\", NULL);"
        if mask_sentinel
          io.puts "  return #{name}_ki_dispatch(self, raxis, do_stable, masked_last);"
        elsif rank
          io.puts "  VALUE out = #{name}_ki_dispatch(self, raxis, do_stable, dense);"
          io.puts "  if ( ! NIL_P(whole_src) ) {"
          io.puts "    CArray *src;"
          io.puts "    VALUE shape_argv[CA_RANK_MAX];"
          io.puts "    GetCArray(whole_src, src);"
          io.puts "    for ( int k = 0; k < src->ndim; k++ ) {"
          io.puts "      shape_argv[k] = SIZE2NUM(src->dim[k]);"
          io.puts "    }"
          io.puts "    out = rb_ca_reshape((int) src->ndim, shape_argv, out);"
          io.puts "  }"
          io.puts "  return out;"
        else
          io.puts "  return do_stable ? rb_ca_#{name}_ki_stable(self, raxis)"
          io.puts "                   : rb_ca_#{name}_ki_quick(self, raxis);"
        end
      end
      io.puts "}"
    end
  end

  # ---- search emitter (S.1.2a: case A scalar query) --------------------
  #
  # Case A (= scalar val) only at S.1.2a.  Case B (val.shape append to
  # output tail) and Case C (val.shape == base_shape, per-slice query)
  # land at S.1.2b.
  #
  # Generated signature: rb_ca_<name>_ki(VALUE self, VALUE rval, VALUE raxis)
  # bound as `<name>_ki(val, axis)` (2 positional args).
  #
  # Author body bindings (per the kernel author surface, Q1=B sparring):
  #   slab_ptr    char *           per-slab base pointer (slab axis = search axis)
  #   slab_n      ca_size_t        slab length (= ca->dim[axis])
  #   slab_stride ca_size_t        byte stride along slab axis
  #   query_val   T_LOAD           query value (= rval converted to source data_type)
  #   mask_in     boolean8_t *     per-slab mask base (NULL if no mask), see mask_self:
  #   result      ca_size_t        OUTPUT: write match position or no-match sentinel
  #
  # In the body, T_LOAD is textually substituted with the source data_type's
  # C type (= per-data_type native helper).  T_OUT is substituted with the
  # output data_type's C type.
  #
  # Scalar return path (= self.ndim == 1): if result equals no_match,
  # return Qnil; else SIZE2NUM(result).  Array return: result -1 (or the
  # configured no_match sentinel) is written into the output cell as-is.
  # UNDEF/mask propagation for array no-match cells is deferred to S.1.3
  # (= mask creation cost for the case where the demo kernel is wanted
  # mask-free).
  def self.emit_search(io, k)
    io.puts
    io.puts "/* ===== #{k[:name]}_ki ============================================ */"
    k[:source].each do |src|
      emit_native_for(io, k, src, guard: true) { |o| emit_search_native(o, k, src) }
    end
    emit_search_dispatch(io, k)
  end

  def self.emit_search_native(io, k, src)
    si        = DTYPES[src]
    oi        = output_info(k, src)
    name      = k[:name]
    no_match  = k[:no_match]
    has_eps   = k[:runtime_args].include?(:eps)
    is_float  = float_data_type?(src)
    is_object = (src == :object)
    is_fixlen = (src == :fixlen)
    is_cmplx  = CMPLX_DTYPES.include?(src)
    # The default tolerance is eps_def times the size of the query: |q| for
    # a real query, the modulus for a complex one.
    eps_scale = is_cmplx ?
      "(isfinite(creal(query_val)) && isfinite(cimag(query_val)) ? (double)(EPS) * cabs((ca_u_cmplx128_t) query_val) : 0.0)" :
      "(isfinite((double)query_val) ? (double)(EPS) * fabs((double)query_val) : 0.0)"
    # eps / distance arithmetic is ill-defined for both CA_OBJECT and
    # CA_FIXLEN (arbitrary objects / byte blobs), so they share the
    # "no eps" branches below.
    no_eps    = is_object || is_fixlen
    eps_def   = eps_default_for(src) unless is_fixlen

    # body: Hash form picks per-data_type-kind branch (= :int / :float /
    # :object / :fixlen); String form is uniform.
    # PROPOSAL_MKKERNEL_OBJECT_DTYPE_BRANCH Phase 4: :object branch added for
    # CA_OBJECT (equality via ca_obj_equal, ordering via rb_funcall(<=>)).
    # PROPOSAL_SEARCH_SEMANTICS_UNIFY S2: :fixlen branch added for CA_FIXLEN
    # (the cell is a runtime-width byte blob; comparison is memcmp over
    # ca->bytes, the same total order fixlen bincmp uses).
    body_kind = if is_object then :object
                elsif is_fixlen then :fixlen
                elsif is_cmplx then :complex
                elsif is_float then :float
                else :int
                end
    body_src  = k[:body].is_a?(Hash) ? k[:body][body_kind] : k[:body]
    body      = body_src.gsub("T_LOAD", si[:c]).gsub("T_OUT", oi[:c])
    body_indented_8  = body.each_line.map { |l| "        " + l }.join
    body_indented_10 = body.each_line.map { |l| "          " + l }.join

    # Signature: runtime args (= :eps) become extra params.  reps is the
    # Ruby VALUE (Qnil or Float).  query_eps is the resolved double.
    extra_params      = has_eps ? ", VALUE reps" : ""
    extra_passdown    = has_eps ? ", reps" : ""

    # mask_self: :skip exposes mask_in + slab_mask_stride to body; :raise
    # keeps them but adds (void) suppression for unused-var warnings.
    mask_unused_decl = (k[:mask_self] == :skip) ? "" : "          (void) mask_in;\n          (void) slab_mask_stride;  /* mask_self: :raise rejects upstream */"
    mask_unused_decl_bc = (k[:mask_self] == :skip) ? "" : "            (void) mask_in;\n            (void) slab_mask_stride;  /* mask_self: :raise rejects upstream */"

    # eps resolution boilerplate (only emitted when runtime_args includes :eps)
    # PROPOSAL_MKKERNEL_OBJECT_DTYPE_BRANCH Phase 4: CA_OBJECT has no
    # meaningful eps semantic (= arbitrary Ruby objects, no scalar
    # multiplier on query_val).  When src == :object, eps is silently
    # treated as 0 (= exact equality only) regardless of user-supplied
    # `reps`.  Casting VALUE to double would be a compile error otherwise.
    eps_setup_a = if has_eps && !no_eps
                    <<~C.chomp
                      int eps_is_default = NIL_P(reps);
                      double user_eps    = eps_is_default ? 0.0 : NUM2DBL(reps);
                      double query_eps   = eps_is_default ? #{eps_scale.sub("EPS", eps_def)} : user_eps;
                    C
                  elsif has_eps && no_eps
                    "(void) reps;  /* #{is_fixlen ? "CA_FIXLEN" : "CA_OBJECT"}: eps ignored, exact match only */\n          double query_eps = 0.0; (void) query_eps;"
                  else
                    "double query_eps = 0.0; (void) query_eps;  /* unused in this kernel */"
                  end
    eps_setup_bc = if has_eps && !no_eps
                     "int eps_is_default = NIL_P(reps);\n        double user_eps    = eps_is_default ? 0.0 : NUM2DBL(reps);"
                   elsif has_eps && no_eps
                     "(void) reps;  /* #{is_fixlen ? "CA_FIXLEN" : "CA_OBJECT"}: eps ignored */"
                   else
                     ""
                   end
    eps_percell  = if has_eps && !no_eps
                     "double query_eps = eps_is_default ? #{eps_scale.sub("EPS", eps_def)} : user_eps;"
                   else
                     "double query_eps = 0.0; (void) query_eps;"
                   end

    view_flat = (k[:semantics] == :view_flat)

    # case A scalar-query setup.  numeric/object: coerce into a native cell.
    # fixlen: the query is a runtime-width byte blob, so allocate ca->bytes
    # and let rb_ca_obj2ptr pack it; `query_val` is then a char* the memcmp
    # body reads (mirrors the legacy flat bsearch ALLOCA_N path).
    query_setup_a = if is_fixlen
                      "volatile VALUE query_val_holder = 0;\n" \
                      "          char *query_val = ALLOCV_N(char, query_val_holder, ca->bytes);\n" \
                      "          rb_ca_obj2ptr(self, rval, query_val);"
                    else
                      (INT_DTYPES.include?(src) ? "ca_check_integer_fits(rval, #{si[:ca]});\n          " : "") +
                      "#{si[:c]} query_val_buf;\n" \
                      "          rb_ca_obj2ptr(self, rval, &query_val_buf);\n" \
                      "          #{si[:c]} query_val = query_val_buf;"
                    end

    # The object lane calls Ruby for every cell of the case B/C walk, which
    # runs between a direct attach and detach of self and val; a raise there
    # would leave both attached.  An entity holds no attach, so the lane
    # reads an entity copy of whichever is a view, or an entity that leaves
    # ptr NULL at rest (a CASource).
    entity_bc = if is_object
                  <<~C.chomp
                    volatile VALUE vca_entity = self;
                            if ( ! ca_is_entity(ca) || ! ca->ptr ) {
                              vca_entity = rb_ca_copy(self);
                              GetCArray(vca_entity, ca);
                            }
                            if ( ! ca_is_entity(cv) || ! cv->ptr ) {
                              vsrc_val = rb_ca_copy(vsrc_val);
                              GetCArray(vsrc_val, cv);
                            }
                  C
                else
                  ""
                end

    # case B/C query coercion.  numeric/object: wrap-readonly to self's
    # data_type when they differ.  fixlen: require a CA_FIXLEN query of the
    # same byte width (no scalar coercion exists for blobs), so the per-cell
    # memcmp width (ca->bytes) matches the query stride (cv->bytes).
    coerce_bc = if is_fixlen
                  <<~C.chomp
                    (void) vsrc_val;  /* fixlen: no wrap-readonly coercion */
                            if ( cv->data_type != CA_FIXLEN || cv->bytes != ca->bytes ) {
                              rb_raise(rb_eArgError,
                                       "%s: CA_FIXLEN query must be CA_FIXLEN of the same byte width (= %ld)", ca_calling_method_name(), (long) ca->bytes);
                            }
                  C
                else
                  <<~C.chomp
                    if ( ca->data_type != cv->data_type ) {
                              vsrc_val = rb_ca_wrap_readonly(rval, INT2NUM(ca->data_type));
                              GetCArray(vsrc_val, cv);
                            }
                  C
                end

    # case B/C per-cell query load.  numeric/object: read a native cell.
    # fixlen: `query_val` is a char* into the query blob (cv->bytes wide,
    # == ca->bytes by the coerce check above); the memcmp body reads it.
    query_load_bc = if is_fixlen
                      "char *query_val = cv->ptr + val_offset;"
                    else
                      "#{si[:c]}   query_val = *(#{si[:c]} *)(cv->ptr + val_offset);"
                    end

    # view_flat: transform `result` (= axis-local position from body) to
    # outer_off + result * axis_vstride before writing to op[].  The
    # no_match sentinel (= -1 typical) is preserved unchanged so the
    # downstream `op[0] == no_match` check still fires the Qnil return.
    write_expr = view_flat \
      ? "(result == (#{oi[:c]})(#{no_match})) ? (#{oi[:c]})(#{no_match}) : (#{oi[:c]})(outer_off + (ca_size_t)result * axis_vstride)" \
      : "result"

    # undef_no_match (PROPOSAL_SEARCH_SEMANTICS_UNIFY S1): a per-fiber /
    # per-cell no-match marks the output cell UNDEF (masked) instead of
    # writing the raw -1 sentinel, unifying "not found" with the no-axis
    # flat array path.  op_mask is lazily allocated on the first no-match.
    undef_nm = k[:undef_no_match]
    nm_cond  = "result == (#{oi[:c]})(#{no_match})"
    # A masked query cell yields a masked output cell, so an undetermined
    # query cannot be answered from the value that happens to sit under the
    # mask.  Shares op_mask with undef_no_match.
    op_mask_decl = "boolean8_t *op_mask = NULL;   /* lazily allocated on the first masked output cell */"

    # Case A scalar UNDEF query (also reached by the A1 single-element
    # reduction when that element is masked): every output cell is
    # undetermined, so short-circuit before the query is coerced to a number.
    undef_query_a = <<~C.chomp
      if ( rval == CA_UNDEF ) {
            int8_t  undef_axes[1] = { (int8_t) axis };
            VALUE   voutu = rb_ca_new_reduced(self, undef_axes, 1, #{oi[:ca]}, 0);
            CArray *cou;
            GetCArray(voutu, cou);
            MEMZERO((#{oi[:c]} *) cou->ptr, #{oi[:c]}, cou->elements);
            ca_create_mask(cou);
            memset(cou->mask->ptr, 1, (size_t) cou->elements);
            if ( ca->ndim == 1 ) { return Qnil; }
            return voutu;
          }
    C

    # Case B/C query mask base.  NULL when the query carries no mask.
    cv_mask_decl_bc = "boolean8_t *cv_mask_base = ca_has_mask(cv) ? (boolean8_t *) cv->mask->ptr : NULL;"

    # Per-cell guard wrapping the body + write in case B/C.  A masked query
    # cell skips the body entirely and marks the output cell instead.
    undef_query_open_bc = <<~C.chomp
      if ( cv_mask_base && cv_mask_base[val_offset / cv->bytes] ) {
            if ( ! op_mask ) { ca_create_mask(co); op_mask = (boolean8_t *) co->mask->ptr; }
            op_mask[flat] = 1;
            op[flat] = (#{oi[:c]}) 0;   /* undetermined query; the mask bit is what counts */
          } else {
    C
    undef_query_close_bc = "}"

    # Per-cell write block for case A (scalar query).  `out_i` is the output
    # cursor, `co` the output CArray.  When undef_no_match: a no-match masks
    # the cell (UNDEF) instead of writing the raw sentinel.
    case_a_write = if undef_nm
                     "if ( #{nm_cond} ) {\n" \
                     "              if ( ! op_mask ) { ca_create_mask(co); op_mask = (boolean8_t *) co->mask->ptr; }\n" \
                     "              op_mask[out_i] = 1;\n" \
                     "              op[out_i++] = (#{oi[:c]}) 0;   /* sentinel; mask bit is what counts */\n" \
                     "            } else {\n" \
                     "              op[out_i++] = #{write_expr};\n" \
                     "            }"
                   else
                     "op[out_i++] = #{write_expr};"
                   end

    # Per-cell write block for case B/C (CArray query).  `flat` is the output
    # cursor, `co` the output CArray.  Reached only by fiber_local kernels
    # (view_flat raises NotImpError for CArray query), so result is the
    # axis-local position with no view-flat transform.
    case_bc_write = if undef_nm
                      "if ( #{nm_cond} ) {\n" \
                      "            if ( ! op_mask ) { ca_create_mask(co); op_mask = (boolean8_t *) co->mask->ptr; }\n" \
                      "            op_mask[flat] = 1;\n" \
                      "            op[flat] = (#{oi[:c]}) 0;   /* sentinel; mask bit is what counts */\n" \
                      "          } else {\n" \
                      "            op[flat] = result;\n" \
                      "          }"
                    else
                      "op[flat] = result;"
                    end

    # Scalar (ndim == 1) no-match test: with undef_no_match the masked cell
    # carries a 0 sentinel in op[0], so the Qnil decision reads op_mask.
    scalar_nm_check = if undef_nm
                        "op_mask && op_mask[0]"
                      else
                        (k[:no_match_check] || "op[0] == (#{oi[:c]}) (#{no_match})")
                      end

    io.puts
    io.puts <<~C
      static VALUE
      #{name}_ki_native_#{src} (VALUE self, CArray *ca, VALUE rval, int axis#{extra_params})
      {
        /* rev4 A1 via single-element CArray: convert CScalar / [1] 1-D /
           all dim==1 etc. to a Ruby Float and route it through the Case A
           scalar path. The data type matches ca (= rb_ca_obj2ptr coerces it
           downstream). */
        if ( rb_obj_is_carray(rval) ) {
          CArray *cv_pre_;
          GetCArray(rval, cv_pre_);
          if ( cv_pre_->elements == 1 ) {
            rval = rb_funcall(rval, rb_intern("[]"), 1, INT2NUM(0));
          }
        }
        /* ===== case A: scalar val (= non-CArray Ruby value) ===== */
        if ( ! rb_obj_is_carray(rval) ) {
          #{undef_query_a}
          #{query_setup_a}
          #{eps_setup_a}

          int8_t slab_axes[1] = { (int8_t) axis };
          VALUE   vout = rb_ca_new_reduced(self, slab_axes, 1, #{oi[:ca]}, 0);
          CArray *co;
          GetCArray(vout, co);
          #{oi[:c]} *op = (#{oi[:c]} *) co->ptr;
          #{undef_nm ? op_mask_decl : ""}

          ca_iter_state st;
          int rc = ca_iter_state_init_l2(&st, ca, CA_SLAB_AXES,
                                         slab_axes, 1, 0);
          if ( rc != CA_ITER_OK ) {
            rb_raise(rb_eRuntimeError,
                     "%s: kernel_iterator init failed rc=%d", ca_calling_method_name(), rc);
          }
    C

    if view_flat
      # view_flat semantics: compute view-flat strides + initialise
      # outer-position counter so each slab can transform fiber-local
      # result -> view-flat addr at write time.
      io.puts <<~C
              ca_size_t vstride[CA_RANK_MAX];
              ca_size_t cur_outer_idx[CA_RANK_MAX];
              {
                ca_size_t s_v = 1;
                for ( int8_t mm = (int8_t)(ca->ndim - 1); mm >= 0; mm-- ) {
                  vstride[mm] = s_v;
                  s_v *= ca->dim[mm];
                }
              }
              ca_size_t axis_vstride = vstride[axis];
              for ( int8_t mm = 0; mm < st.outer_ndim; mm++ ) cur_outer_idx[mm] = 0;
      C
    end

    io.puts <<~C
          char       *p;
          boolean8_t *m;
          ca_size_t   out_i = 0;
          while ( ca_iter_state_next_slab_axes(&st, &p, &m) ) {
            char       *slab_ptr        = p;
            ca_size_t   slab_n          = st.slab_dims[0];
            ca_size_t   slab_stride     = st.slab_strides[0];
            boolean8_t *mask_in         = m;
            ca_size_t   slab_mask_stride = st.slab_mask_strides[0];
      #{mask_unused_decl}
    C

    if view_flat
      io.puts <<~C
                ca_size_t outer_off = 0;
                for ( int8_t mm = 0; mm < st.outer_ndim; mm++ ) {
                  outer_off += cur_outer_idx[mm] * vstride[st.outer_axes[mm]];
                }
      C
    end

    io.puts <<~C
            #{oi[:c]} result;
            {
      #{body_indented_8.chomp}
            }
            #{case_a_write}
    C

    if view_flat
      io.puts <<~C
                /* Advance kernel-local outer index, row-major (last axis ticks fastest). */
                for ( int8_t mm = (int8_t)(st.outer_ndim - 1); mm >= 0; mm-- ) {
                  if ( ++cur_outer_idx[mm] < st.outer_dims[mm] ) break;
                  cur_outer_idx[mm] = 0;
                }
      C
    end

    io.puts <<~C
          }
          ca_iter_state_finish(&st);

          if ( ca->ndim == 1 ) {
            if ( #{scalar_nm_check} ) return Qnil;
            return #{oi[:ruby]}(op[0]);
          }
          return vout;
        }
    C

    if view_flat
      # view_flat case B/C (CArray val with broadcast) deferred --
      # scalar val covers the common consumer pattern; broadcast path
      # would need per-element outer_off + result * axis_vstride
      # transformation in two more inner loops.
      io.puts <<~C
              /* view_flat semantics + CArray val: NotImpError (deferred). */
              rb_raise(rb_eNotImpError, "%s: view_flat semantics with CArray val (broadcast) not yet supported", ca_calling_method_name());
      C
    end

    io.puts <<~C
        /* ===== case B/C: CArray val (rev4 strict acceptance) =====
           PROPOSAL_LINEAR_INTERP_PER_FIBER_MATCHED rev4: 5 forms only,
           outer product / implicit broadcast fallback removed.

             A1   scalar / 0-D                 -> handled in Case A above
             A2   1-D length M (shared)        -> axis k replaced by M
             A2.5 N-D base_shape (per-fiber)   -> axis k removed
             A3   N-D self_shape, axis k free  -> axis k replaced by M
             else                              -> raise

           Algorithm priority (= specific first, generic fallback):
             1. val.ndim == self.ndim, non-target axes match -> A3
             2. val.ndim == self.ndim - 1, val.shape == base_shape -> A2.5
             3. val.ndim == 1, length >= 1 -> A2
             4. else -> raise
        */
        CArray *cv;
        GetCArray(rval, cv);
        /* volatile: once the query is wrapped below, only cv is used, and
           the wrapper must stay reachable while its cells are read. */
        volatile VALUE vsrc_val = rval;
        #{coerce_bc}

        /* base_shape = self.shape with axis removed.  base_to_self[bk] =
           self axis index that base axis bk corresponds to. */
        int8_t base_ndim = ca->ndim - 1;
        ca_size_t base_dim[CA_RANK_MAX];
        int8_t    base_to_self[CA_RANK_MAX];
        for ( int8_t i = 0, j = 0; i < ca->ndim; i++ ) {
          if ( i != axis ) { base_dim[j] = ca->dim[i]; base_to_self[j] = i; j++; }
        }

        /* rev5 form detection (= A1 -> A3 -> A2 -> A2.5 priority; preserves
           the §3.1 unified rule across all self.ndim).

           A3 (cv.ndim == ca.ndim): commit on non-target match, raise on mismatch
           A2 (cv.ndim == 1): commit for M >= 1 (= 1-D is unconditionally shared)
           A2.5 (cv.ndim >= 2 AND cv.ndim == base_ndim): commit for
                val.shape == base_shape (= the ndim constraint structurally
                excludes a dispatch collision with a 1-D val)
           else raise

           rev4 -> rev5 priority flip: 1-D val is placed above A2.5. The
           reason is detailed in §3.2 (numerics-side 2026-06-17 feedback,
           preserving the §3.1 unified rule).
        */
        enum { CV_FORM_A3, CV_FORM_A25, CV_FORM_A2 } cv_form;
        int cv_form_set = 0;

        if ( cv->ndim == ca->ndim ) {
          /* A3 commit-or-raise */
          for ( int8_t i = 0; i < ca->ndim; i++ ) {
            if ( i == axis ) continue;
            if ( cv->dim[i] != ca->dim[i] ) {
              rb_raise(rb_eArgError,
                       "%s: val shape mismatch (A3 candidate, axis %d non-target dim[%d] = %ld != self.dim[%d] = %ld; expected scalar / [M] / base_shape (ndim>=2) / self.shape with axis dim free)", ca_calling_method_name(),
                       axis, (int) i, (long) cv->dim[i], (int) i, (long) ca->dim[i]);
            }
          }
          if ( cv->dim[axis] < 1 ) {
            rb_raise(rb_eArgError,
                     "%s: empty query (val.dim[%d] = 0)", ca_calling_method_name(), axis);
          }
          cv_form = CV_FORM_A3;
          cv_form_set = 1;
        }

        if ( ! cv_form_set && cv->ndim == 1 ) {
          /* A2: 1-D shared M-query (M >= 1); placed above A2.5 in rev5 */
          if ( cv->dim[0] < 1 ) {
            rb_raise(rb_eArgError,
                     "%s: empty query (val.dim[0] = 0)", ca_calling_method_name());
          }
          cv_form = CV_FORM_A2;
          cv_form_set = 1;
        }

        if ( ! cv_form_set && cv->ndim >= 2 && cv->ndim == base_ndim ) {
          /* A2.5: per-fiber scalar query, restricted to ndim>=2. A collision
             with a 1-D val is structurally excluded by cv->ndim >= 2 (rev5). */
          int match = 1;
          for ( int8_t k = 0; k < base_ndim; k++ ) {
            if ( cv->dim[k] != base_dim[k] ) { match = 0; break; }
          }
          if ( match ) {
            cv_form = CV_FORM_A25;
            cv_form_set = 1;
          }
        }

        if ( ! cv_form_set ) {
          rb_raise(rb_eArgError,
                   "%s: val shape not accepted (val.ndim = %d; expected scalar / [M] / base_shape (ndim>=2, = %d) / self.shape with axis dim free (ndim = %d))", ca_calling_method_name(),
                   (int) cv->ndim, (int) base_ndim, (int) ca->ndim);
        }

        /* out_dim build per form */
        int8_t    out_ndim;
        ca_size_t out_dim[CA_RANK_MAX];
        switch ( cv_form ) {
          case CV_FORM_A3:
            out_ndim = ca->ndim;
            for ( int8_t i = 0; i < ca->ndim; i++ ) {
              out_dim[i] = (i == axis) ? cv->dim[axis] : ca->dim[i];
            }
            break;
          case CV_FORM_A25:
            out_ndim = base_ndim;
            for ( int8_t k = 0; k < base_ndim; k++ ) out_dim[k] = base_dim[k];
            break;
          case CV_FORM_A2:
            out_ndim = ca->ndim;
            for ( int8_t i = 0; i < ca->ndim; i++ ) {
              out_dim[i] = (i == axis) ? cv->dim[0] : ca->dim[i];
            }
            break;
        }

        /* out_ndim == 0 is unreachable here (A1 handled above; A2.5 with
           base_ndim == 0 means self is 1-D, but then ca->ndim == 1 routes
           to A3 candidate path, leaving base_ndim path inaccessible). */
        VALUE   vout = rb_carray_new(#{oi[:ca]}, out_ndim, out_dim, 0, NULL);
        CArray *co;
        GetCArray(vout, co);
        #{oi[:c]} *op = (#{oi[:c]} *) co->ptr;
        #{op_mask_decl}

        #{entity_bc}
        /* The output mask is made before the window opens, since making it
           allocates; it comes off again below when no cell needed it. */
        if ( #{undef_nm ? "1" : "ca_has_mask(cv)"} ) {
          ca_create_mask(co);
          op_mask = (boolean8_t *) co->mask->ptr;
        }
        /* Attach self + val; rev4 uses raw row-major byte addressing. */
        ca_attach_n(2, ca, cv);   /* window: numeric bodies do not raise; the object lane reads entities */

        /* self_byte_stride[j] = bytes to advance along self axis j (row-major). */
        ca_size_t self_byte_stride[CA_RANK_MAX];
        {
          ca_size_t s = ca->bytes;
          for ( int8_t j = ca->ndim - 1; j >= 0; j-- ) {
            self_byte_stride[j] = s;
            s *= ca->dim[j];
          }
        }
        ca_size_t slab_stride = self_byte_stride[axis];
        ca_size_t slab_n      = ca->dim[axis];

        /* val_byte_stride[j] = bytes to advance along val axis j (row-major). */
        ca_size_t val_byte_stride[CA_RANK_MAX];
        {
          ca_size_t s = cv->bytes;
          for ( int8_t j = cv->ndim - 1; j >= 0; j-- ) {
            val_byte_stride[j] = s;
            s *= cv->dim[j];
          }
        }

        /* Mask base pointer + per-axis slab mask stride (in mask elements,
           = bytes since boolean8_t).  mask_self: :skip exposes both to body;
           :raise already rejected upstream so these stay NULL/0 if mask
           absent. */
        boolean8_t *ca_mask_base    = ca_has_mask(ca) ? (boolean8_t *)ca->mask->ptr : NULL;
        ca_size_t   slab_mask_stride = self_byte_stride[axis] / ca->bytes;
        #{cv_mask_decl_bc}

        /* eps runtime arg resolution (only used when runtime_args :eps). */
        #{eps_setup_bc}

        /* Per-output-axis byte contributions to self slab base and val element.
           A2:   self skips axis k (slab base unchanged along axis k iteration),
                 val advances by val.byte_stride[0] only at axis k.
           A2.5: self advances by self.byte_stride[base_to_self[k]] for each out axis,
                 val advances by val.byte_stride[k] (= val matches base 1:1).
           A3:   self skips axis k (slab base unchanged along axis k iteration),
                 val advances by val.byte_stride[i] for each i (= val matches self).
        */
        ca_size_t self_base_strides[CA_RANK_MAX];
        ca_size_t val_strides[CA_RANK_MAX];
        for ( int8_t k = 0; k < out_ndim; k++ ) {
          self_base_strides[k] = 0;
          val_strides[k]       = 0;
        }
        switch ( cv_form ) {
          case CV_FORM_A3:
            for ( int8_t i = 0; i < ca->ndim; i++ ) {
              self_base_strides[i] = (i == axis) ? 0 : self_byte_stride[i];
              val_strides[i]       = val_byte_stride[i];
            }
            break;
          case CV_FORM_A25:
            for ( int8_t k = 0; k < base_ndim; k++ ) {
              self_base_strides[k] = self_byte_stride[base_to_self[k]];
              val_strides[k]       = val_byte_stride[k];
            }
            break;
          case CV_FORM_A2:
            for ( int8_t i = 0; i < ca->ndim; i++ ) {
              self_base_strides[i] = (i == axis) ? 0 : self_byte_stride[i];
              val_strides[i]       = (i == axis) ? val_byte_stride[0] : 0;
            }
            break;
        }

        /* Walk output flat, row-major, computing self_slab_offset + val_offset
           via per-axis accumulation (out_idx tracking). */
        ca_size_t out_idx[CA_RANK_MAX];
        for ( int8_t k = 0; k < out_ndim; k++ ) out_idx[k] = 0;
        ca_size_t out_elements = co->elements;

        for ( ca_size_t flat = 0; flat < out_elements; flat++ ) {
          ca_size_t self_slab_offset = 0;
          ca_size_t val_offset = 0;
          for ( int8_t k = 0; k < out_ndim; k++ ) {
            self_slab_offset += out_idx[k] * self_base_strides[k];
            val_offset       += out_idx[k] * val_strides[k];
          }
          char       *slab_ptr  = ca->ptr + self_slab_offset;
          #{query_load_bc}
          boolean8_t *mask_in   = ca_mask_base ? (ca_mask_base + self_slab_offset / ca->bytes) : NULL;
          #{eps_percell}
      #{mask_unused_decl_bc}
          #{oi[:c]} result;
          #{undef_query_open_bc}
          {
      #{body_indented_10.chomp}
          }
          #{case_bc_write}
          #{undef_query_close_bc}

          /* Increment out_idx row-major (last axis ticks fastest). */
          for ( int8_t k = out_ndim - 1; k >= 0; k-- ) {
            if ( ++out_idx[k] < out_dim[k] ) break;
            out_idx[k] = 0;
          }
        }

        ca_detach(ca);
        ca_detach(cv);
        if ( op_mask && ! memchr(op_mask, 1, (size_t) co->elements) ) {
          CArray *unused = co->mask;
          co->mask = NULL;
          ca_free(unused);
        }
        return vout;
      }
    C
  end

  def self.emit_search_dispatch(io, k)
    name    = k[:name]
    has_eps = k[:runtime_args].include?(:eps)
    extra_arg = has_eps ? ", reps" : ""

    # Non-static linkage so kwarg trampolines in carray_order.c
    # (rb_ca_bsearch_kw etc.) can call these directly without going
    # through Ruby method lookup.
    io.puts
    io.puts "VALUE"
    if has_eps
      io.puts "rb_ca_#{name}_ki (int argc, VALUE *argv, VALUE self)"
    else
      io.puts "rb_ca_#{name}_ki (VALUE self, VALUE rval, VALUE raxis)"
    end
    io.puts "{"
    io.puts "  CArray *src;"
    io.puts "  int self_was_face = 0;"
    io.puts "  GetCArray(self, src);"
    emit_lazy_evaluated(io)
    io.puts "  /* Face gate (self): a Face reference is searched on its numeric"
    io.puts "     storage, which ORDERABLE licenses; the query gate below brings"
    io.puts "     the reference and the query into one space and descends. */"
    io.puts "  if ( ca_is_face(src) ) {"
    io.puts %Q[    ca_face_require_orderable(self, ca_calling_method_name(), "order");]
    io.puts "    self_was_face = 1;"
    io.puts "  }"

    if has_eps
      # arity = -1, accept (val, axis) or (val, axis, eps).  eps is the
      # only runtime arg supported in S.3 (PROPOSAL_SEARCH_AXIS §2.6,
      # 3.0 breaking from positional to keyword postponed to S.5).
      io.puts "  rb_check_arity(argc, 2, 3);"
      io.puts "  VALUE rval  = argv[0];"
      io.puts "  VALUE raxis = argv[1];"
      io.puts "  VALUE reps  = (argc >= 3) ? argv[2] : Qnil;"
      io.puts "  /* A tolerance is a distance: a negative one (or NaN) means nothing. */"
      io.puts "  if ( ! NIL_P(reps) ) {"
      io.puts "    double eps_given = NUM2DBL(reps);"
      io.puts "    if ( ! ( eps_given >= 0.0 ) ) {"
      io.puts %Q[      rb_raise(rb_eArgError, "%s: tol: must be zero or positive (got %"PRIsVALUE")", ca_calling_method_name(), rb_inspect(reps));]
      io.puts "    }"
      io.puts "  }"
    end
    io.puts "  /* Query gate: the reference Face and the query are brought into one"
    io.puts "     space (ca_face_reconcile_pair), then the reference descends to"
    io.puts "     its storage. */"
    io.puts "  if ( self_was_face ) {"
    io.puts "    volatile VALUE ref = self, query = rval;"
    io.puts "    ca_face_reconcile_pair(&ref, &query, ca_calling_method_name());"
    io.puts "    rval = query;"
    io.puts "    self = rb_ca_strip_face_value(ref);"
    io.puts "    GetCArray(self, src);"
    io.puts "  }"

    # The query and the reference are compared in the type they match in,
    # as `a.eq(q)` compares (ca_query_match_type): the reference is read
    # through a cast view of that type, so the query is never cut to the
    # reference's type.
    io.puts "  if ( ca_query_match_applies(src, rval) ) {"
    io.puts "    int8_t qt = ca_query_match_type(src->data_type, rval);"
    io.puts "    if ( qt != src->data_type ) {"
    io.puts "      self = rb_ca_wrap_readonly(self, INT2NUM(qt));"
    io.puts "      GetCArray(self, src);"
    io.puts "    }"
    io.puts "  }"
    io.puts "  self = ca_fixlen_widen_for_query(self, rval);"
    io.puts "  GetCArray(self, src);"

    case k[:mask_self]
    when :raise
      io.puts "  /* mask_self: :raise -- global reject if self has any masked element. */"
      io.puts "  if ( ca_is_any_masked(src) ) {"
      io.puts %Q[    rb_raise(rb_eArgError, "%s: self should not have any masked elements", ca_calling_method_name());]
      io.puts "  }"
    when :skip, :ignore
      # body handles mask_in or ignores it
    end

    io.puts "  int axis = ca_normalize_axis_arg(raxis, src->ndim, NULL);"
    io.puts "  switch ( src->data_type ) {"
    k[:source].each do |s|
      si = DTYPES[s]
      io.puts "    case #{si[:ca]}: CA_RETURN_KEEPING(self, #{name}_ki_native_#{s}(self, src, rval, axis#{extra_arg}));"
    end
    io.puts "    default:"
    io.puts %Q[      ca_face_refuse_numeric(self, ca_calling_method_name(), rb_eCADataTypeError);]
    io.puts %Q[      rb_raise(rb_eCADataTypeError, "%s: source data_type :%s not supported (expected one of: #{MkKernel.type_names(k[:source])})", ca_calling_method_name(), ca_type_name[src->data_type]);]
    io.puts "  }"
    io.puts "  return Qnil;  /* unreachable */"
    io.puts "}"
  end

  # ---- P.5b.1 monop emit (mkmath-compatible) ------------------------------

  # Per-data_type suffix used in math family symbol names
  # (`ca_monop_<name>_<suffix>`).  mkmath uses typedef names
  # `float32_t` / `float64_t` here, not the raw C types `float` / `double`,
  # so that `ca_monop_dispatch.c`'s extern references stay ABI-stable.
  # For all other data_types, the suffix is `DTYPES[src][:c]` without the
  # `ca_u_` of its unaligned cell typedef (ca_u_int32_t -> int32_t).
  def self.math_suffix(src)
    case src
    when :f32 then "float32_t"
    when :f64 then "float64_t"
    when :fixlen then "fixlen"   # symbol suffix differs from c-type "char"
    else DTYPES[src][:c].sub(/\Aca_u_/, "")
    end
  end

  # EPSILON helper: per-float-data_type machine epsilon symbol used by bincmp
  # `feq` (= fuzzy equality).  Returns the C identifier for the epsilon
  # constant from <float.h>.
  EPSILON_FOR = {
    :f32 => "FLT_EPSILON",
    :f64 => "DBL_EPSILON",
  }.freeze


  # Resolve per-(op, data_type) expression for a monop kernel.  Returns the
  # mkmath-style string with `#1` / `#2` placeholders intact (substitution
  # happens later at the inner-loop emit site).  When the kernel's expr
  # is a Hash keyed by family alias (`:bool` / `:numeric` / `:complex` /
  # `:object`), pick the entry that matches `src`.  Returns nil when no
  # entry applies (= data_type slot fills `ca_monop_not_implement`).
  def self.monop_expr_for(k, src)
    expr = k[:expr]
    return expr if expr.is_a?(String)
    return nil unless expr.is_a?(Hash)
    # Two key formats supported:
    # 1. Symbol family alias (:bool / :numeric / :complex / :object /
    #    :int / :float / :default)
    # 2. Array of data_type symbols (= mkmath idiom, e.g. INT_TYPES, etc.)
    # The first matching entry wins (= declaration order matters when
    # arrays overlap, mirroring Ruby Hash iteration order).
    expr.each do |key, val|
      case key
      when Array
        return val if key.include?(src)
      when Symbol
        return val if monop_expr_family_match?(key, src)
      end
    end
    expr[:default]
  end

  def self.monop_expr_family_match?(family, src)
    case family
    when :bool    then src == :bool
    when :numeric then ALL_NUMERIC.include?(src)
    when :int     then ALL_NUMERIC.include?(src) && (src.to_s.start_with?("i") || src.to_s.start_with?("u"))
    when :sint    then SINT_DTYPES.include?(src)
    when :uint    then UINT_DTYPES.include?(src)
    when :float   then FLOAT_DTYPES.include?(src)
    when :complex then CMPLX_DTYPES.include?(src)
    when :object  then src == :object
    else false
    end
  end

  def self.emit_monop(io, k)
    io.puts
    io.puts "/* ===== monop #{k[:name]} ============================================ */"
    k[:source].each do |src|
      next if src == :reserved
      next unless monop_expr_for(k, src)
      emit_monop_native(io, k, src)
    end
    emit_monop_table(io, k)
    emit_monop_wrappers(io, k)
  end

  def self.emit_monop_native(io, k, src)
    ty = DTYPES[src]
    c_type_in  = ty[:c]
    # Output data_type: same as input for :preserve / fixed data_type, or family-
    # dispatched via Hash form (= data_type-changing monop like abs cmplx->f64).
    oi         = output_info(k, src)
    c_type_out = oi[:c]
    suffix = math_suffix(src)
    raw = monop_expr_for(k, src)
    expr_body = raw.gsub(/#1/, "*p1").gsub(/#2/, "*p2")
    # Some monops (e.g. zero / one / frac-int) don't read input — emit a leaner
    # body without p1/q1 to avoid -Wunused-but-set-variable on p1.
    uses_input = raw.include?("#1")
    # SL.2.x phase 2 (monop emit substrate hardening, MEMO_MONOP_STRIDED_AUDIT.md):
    # 3-way split (mask / contig / strided) symmetric with binop SL.2.x phase 1.
    # contig branch (i1==1 && i2==1) uses index form + `omp simd` (`__restrict__`
    # only when input and output are apart).
    # strided branch uses `p += i` increment form (per-iter multiply removed).
    # mask branch unchanged (per-cell predicate, not SIMD-amenable).
    if uses_input
      io.print <<~C

        static void
        ca_monop_#{k[:name]}_#{suffix} (ca_size_t n, boolean8_t *m,
                                         char *ptr1, ca_size_t i1,
                                         char *ptr2, ca_size_t i2)
        {
          #{c_type_in}  *q1 = (#{c_type_in}  *) ptr1;
          #{c_type_out} *q2 = (#{c_type_out} *) ptr2;
          ca_size_t k;
          if ( m ) {
            #{c_type_in}  *p1 = q1;
            #{c_type_out} *p2 = q2;
            boolean8_t *pm;
            for (k=0; k<n; k++) {
              pm = m + k;
              if ( ! *pm ) {
                p1 = q1 + k*i1;
                p2 = q2 + k*i2;
                { #{expr_body} }
              }
            }
          } else if ( i1 == 1 && i2 == 1 ) {
            /* contig branch: SIMD-friendly form.  Index-form `q[k]` exposes
               the unit-stride access to the vectorizer.  Element-wise monop
               has no reassoc, so ε-close numeric contract is unaffected.
               The input and output are either apart, the same cells (a
               bang, or the lazy scratch applied in place), or overlapping
               otherwise; `__restrict__` is promised only when apart, since
               the body may store part of a cell before it has read it. */
            #{c_type_in}  *p1;
            #{c_type_out} *p2;
            (void)p1; (void)p2;
            uintptr_t a1 = (uintptr_t) q1, a2 = (uintptr_t) q2;
            if ( a2 + n * sizeof(*q2) <= a1 || a1 + n * sizeof(*q1) <= a2 ) {
              #{c_type_in}  * __restrict__ r1 = q1;
              #{c_type_out} * __restrict__ r2 = q2;
              #pragma omp simd
              for (k=0; k<n; k++) {
                p1 = r1 + k; p2 = r2 + k;
                { #{expr_body} }
              }
            }
            else if ( a1 == a2 && sizeof(*q1) == sizeof(*q2) ) {
              /* in place: an iteration reads and writes only its own cell */
              #pragma omp simd
              for (k=0; k<n; k++) {
                p1 = q1 + k; p2 = q2 + k;
                { #{expr_body} }
              }
            }
            else {
              for (k=0; k<n; k++) {
                p1 = q1 + k; p2 = q2 + k;
                { #{expr_body} }
              }
            }
          } else {
            /* strided branch: numo-shape `p += s` increment form. */
            #{c_type_in}  *p1 = q1;
            #{c_type_out} *p2 = q2;
            for (k=0; k<n; k++) {
              { #{expr_body} }
              p1 += i1; p2 += i2;
            }
          }
        }
      C
    else
      io.print <<~C

        static void
        ca_monop_#{k[:name]}_#{suffix} (ca_size_t n, boolean8_t *m,
                                         char * __restrict__ ptr1, ca_size_t i1,
                                         char * __restrict__ ptr2, ca_size_t i2)
        {
          #{c_type_out} * __restrict__ q2 = (#{c_type_out} *) ptr2;
          ca_size_t k;
          (void) ptr1; (void) i1;  /* input ignored by this op */
          if ( m ) {
            #{c_type_out} *p2 = q2;
            boolean8_t *pm;
            for (k=0; k<n; k++) {
              pm = m + k;
              if ( ! *pm ) {
                p2 = q2 + k*i2;
                { #{expr_body} }
              }
            }
          } else if ( i2 == 1 ) {
            /* contig branch: input-free generator (zero/one/etc.) */
            #{c_type_out} *p2;
            (void)p2;
            #pragma omp simd
            for (k=0; k<n; k++) {
              p2 = q2 + k;
              { #{expr_body} }
            }
          } else {
            /* strided branch */
            #{c_type_out} *p2 = q2;
            for (k=0; k<n; k++) {
              { #{expr_body} }
              p2 += i2;
            }
          }
        }
      C
    end
  end

  def self.emit_monop_table(io, k)
    io.puts
    io.puts "ca_monop_func_t"
    io.puts "ca_monop_#{k[:name]}[CA_NTYPE] = {"
    CA_NTYPE_ORDER.each do |dt|
      if dt != :reserved && k[:source].include?(dt) && monop_expr_for(k, dt)
        io.puts "  ca_monop_#{k[:name]}_#{math_suffix(dt)},"
      else
        io.puts "  ca_monop_not_implement,"
      end
    end
    io.puts "};"
    io.puts

    # Per-op output data_type table: only emitted when output is not :preserve
    # (= data_type-changing monop like abs).  Maps input data_type to output
    # data_type (CA_INT8 etc.).  Consumed by rb_ca_call_monop_typed to allocate
    # the right output data_type per input.  -1 = not implemented.
    if k[:output] != :preserve
      io.puts "int8_t ca_monop_#{k[:name]}_out_data_type[CA_NTYPE] = {"
      CA_NTYPE_ORDER.each do |dt|
        if dt != :reserved && k[:source].include?(dt) && monop_expr_for(k, dt)
          oi = output_info(k, dt)
          io.puts "  #{oi[:ca]},"
        else
          io.puts "  -1,"
        end
      end
      io.puts "};"
      io.puts
    end
  end

  def self.emit_monop_wrappers(io, k)
    name = k[:name]
    # P.5b.2: rb_ca_<name> emitted as non-static (= ABI-visible across
    # translation units) so hand-written wrappers in ext/carray_math.c
    # (e.g. rb_ca_abs which dispatches to rb_ca_abs_i) can still link
    # against kernels now living in ext/carray_kernels.c.
    #
    # Dtype-changing (output: Hash form): wrapper dispatches via
    # rb_ca_call_monop_typed with the per-op output data_type table.  No bang
    # form is emitted (= data_type change in-place is ill-defined; user must
    # use the non-bang form which returns a fresh array of new data_type).
    if k[:output].is_a?(Hash)
      io.print <<~C
        VALUE rb_ca_#{name} (VALUE self)
        { return rb_ca_call_monop_typed(self, ca_monop_#{name}, ca_monop_#{name}_out_data_type); }

        /* bang form: legal only when output data_type == input data_type (= the
           current source family resolves to :preserve in the Hash output
           form, e.g. numeric abs).  For source data_types where output data_type
           differs (e.g. complex abs -> f64), raise. */
        VALUE rb_ca_#{name}_bang (VALUE self)
        {
          CArray *ca;
          int8_t  in_dt;
          TypedData_Get_Struct(self, CArray, &carray_data_type, ca);
          in_dt = ca->data_type;
          if ( ca_monop_#{name}_out_data_type[in_dt] <= CA_NONE ) {
            rb_raise(rb_eCADataTypeError,
                     "#{name}!: source data_type :%s not supported", ca_type_name[in_dt]);
          }
          if ( ca_monop_#{name}_out_data_type[in_dt] != in_dt ) {
            rb_raise(rb_eCADataTypeError,
                     "#{name}!: #{name} of :%s is :%s, which cannot be written back in place; "
                     "use #{name}", ca_type_name[in_dt],
                     ca_type_name[ca_monop_#{name}_out_data_type[in_dt]]);
          }
          return rb_ca_call_monop_bang(self, ca_monop_#{name});
        }
      C
    elsif k[:widening]
      io.print <<~C
        VALUE rb_ca_#{name} (VALUE self)
        {
          if ( rb_ca_is_integer_type(self) ) {
            self = rb_ca_wrap_readonly(self, INT2NUM(CA_FLOAT64));
          }
          return rb_ca_call_monop(self, ca_monop_#{name});
        }

        VALUE rb_ca_#{name}_bang (VALUE self)
        { return rb_ca_call_monop_bang(self, ca_monop_#{name}); }
      C
    else
      io.print <<~C
        VALUE rb_ca_#{name} (VALUE self)
        { return rb_ca_call_monop(self, ca_monop_#{name}); }

        VALUE rb_ca_#{name}_bang (VALUE self)
        { return rb_ca_call_monop_bang(self, ca_monop_#{name}); }
      C
    end
    if k[:cmath]
      io.print <<~C

        VALUE rb_cmath_#{name} (VALUE mod, VALUE arg)
        { return ca_math_call(mod, arg, rb_intern("#{name}")); }
      C
    end
  end

  # ---- P.5b.3 binop emit (mkmath-compatible) ------------------------------

  def self.emit_binop(io, k)
    io.puts
    io.puts "/* ===== binop #{k[:name]} ============================================ */"
    k[:source].each do |src|
      next if src == :reserved
      next unless monop_expr_for(k, src)   # reuse monop expr resolver
      emit_binop_native(io, k, src)
    end
    emit_binop_table(io, k)
    emit_binop_wrappers(io, k)
  end

  def self.emit_binop_native(io, k, src)
    ty = DTYPES[src]
    c_type = ty[:c]
    suffix = math_suffix(src)
    raw = monop_expr_for(k, src)
    # binop uses #1, #2 for inputs and #3 for output
    # P.5b.5: also substitute <type> placeholder (= mkmath idiom, e.g.
    # `op_powi_<type>` resolves to `op_powi_int8_t` for int8 source).
    # Substitution uses math_suffix (= typedef name, matches the suffix
    # used in op_powi macro instantiations in ca_op_powi.h).
    # An object body calls Ruby on every cell and does not vectorize; the
    # pragma there only adds a "loop not vectorized" warning.
    simd = ( src == :object ) ? "" : "#pragma omp simd"
    expr_body = raw.gsub(/#1/, "*p1").gsub(/#2/, "*p2").gsub(/#3/, "*p3").gsub(/<type>/, suffix)
    # Option B+C pilot (binop emit substrate hardening, MEMO_BINOP_STRIDED_AUDIT.md):
    # The no-mask body is split into a contig branch (i1==i2==i3==1) using the
    # `q[k]` index form with `#pragma omp simd` (`__restrict__`-qualified only
    # when the output is apart from both inputs)
    # (SL.2.x-style insurance, element-wise has no reassoc -> ε-close unaffected),
    # and a strided branch using `p += i` increment form (numo-shape inner loop).
    # `i1`/`i2`/`i3` remain element units (NOT byte) -- byte-flip is Option A scope.
    # The mask branch is left unchanged: masked binop is not a hot path and
    # branching would not auto-vec under the per-cell mask test anyway.
    io.print <<~C

      static void
      ca_binop_#{k[:name]}_#{suffix} (ca_size_t n, boolean8_t *m,
                                       char *ptr1, ca_size_t i1,
                                       char *ptr2, ca_size_t i2,
                                       char *ptr3, ca_size_t i3)
      {
        #{c_type} *q1 = (#{c_type} *) ptr1;
        #{c_type} *q2 = (#{c_type} *) ptr2;
        #{c_type} *q3 = (#{c_type} *) ptr3;
        ca_size_t k;
        if ( m ) {
          #{c_type} *p1 = q1, *p2 = q2, *p3 = q3;
          boolean8_t *pm;
          for (k=0; k<n; k++) {
            pm = m + k;
            if ( ! *pm ) {
              p1 = q1 + k*i1;
              p2 = q2 + k*i2;
              p3 = q3 + k*i3;
              { #{expr_body} }
            }
          }
        } else if ( i1 == 1 && i2 == 1 && i3 == 1 ) {
          /* contig branch: SIMD-friendly form.  Index-form `q[k]` exposes
             the unit-stride access to the vectorizer.  Element-wise binop
             has no reassoc, so ε-close numeric contract is unaffected.
             The output is apart from each input, the same cells as it (a
             bang), or overlaps it otherwise; `__restrict__` is promised
             only when apart from both, since the body may store part of a
             cell before it has read it. */
          #{c_type} *p1, *p2, *p3;
          uintptr_t a1 = (uintptr_t) q1, a2 = (uintptr_t) q2, a3 = (uintptr_t) q3;
          uintptr_t nb = (uintptr_t) n * sizeof(*q3);
          int apart1 = ( a3 + nb <= a1 || a1 + nb <= a3 );
          int apart2 = ( a3 + nb <= a2 || a2 + nb <= a3 );
          (void)p1; (void)p2; (void)p3;
          if ( apart1 && apart2 ) {
            #{c_type} * __restrict__ r1 = q1;
            #{c_type} * __restrict__ r2 = q2;
            #{c_type} * __restrict__ r3 = q3;
            #{simd}
            for (k=0; k<n; k++) {
              p1 = r1 + k; p2 = r2 + k; p3 = r3 + k;
              { #{expr_body} }
            }
          }
          else if ( ( apart1 || a1 == a3 ) && ( apart2 || a2 == a3 ) ) {
            /* in place: an iteration reads and writes only its own cell */
            #{simd}
            for (k=0; k<n; k++) {
              p1 = q1 + k; p2 = q2 + k; p3 = q3 + k;
              { #{expr_body} }
            }
          }
          else {
            for (k=0; k<n; k++) {
              p1 = q1 + k; p2 = q2 + k; p3 = q3 + k;
              { #{expr_body} }
            }
          }
        } else if ( i3 == 1 && ( ( i1 == 1 && i2 == 0 ) || ( i1 == 0 && i2 == 1 ) ) ) {
          /* scalar branch: one operand is a scalar (stride 0).  It is read
             into a local before the loop, so a store to the output cannot
             change it and the loop vectorizes like the contig branch. */
          #{c_type} sv = ( i1 == 0 ) ? *q1 : *q2;
          #{c_type} *qa = ( i1 == 0 ) ? q2 : q1;
          #{c_type} *p1, *p2, *p3;
          uintptr_t aa = (uintptr_t) qa, a3 = (uintptr_t) q3;
          uintptr_t nb = (uintptr_t) n * sizeof(*q3);
          (void)p1; (void)p2; (void)p3;
          if ( i1 == 0 ) {
            p1 = &sv;
            if ( a3 + nb <= aa || aa + nb <= a3 ) {
              #{c_type} * __restrict__ ra = qa;
              #{c_type} * __restrict__ r3 = q3;
              #{simd}
              for (k=0; k<n; k++) {
                p2 = ra + k; p3 = r3 + k;
                { #{expr_body} }
              }
            }
            else if ( aa == a3 ) {
              #{simd}
              for (k=0; k<n; k++) {
                p2 = qa + k; p3 = q3 + k;
                { #{expr_body} }
              }
            }
            else {
              for (k=0; k<n; k++) {
                p2 = qa + k; p3 = q3 + k;
                { #{expr_body} }
              }
            }
          }
          else {
            p2 = &sv;
            if ( a3 + nb <= aa || aa + nb <= a3 ) {
              #{c_type} * __restrict__ ra = qa;
              #{c_type} * __restrict__ r3 = q3;
              #{simd}
              for (k=0; k<n; k++) {
                p1 = ra + k; p3 = r3 + k;
                { #{expr_body} }
              }
            }
            else if ( aa == a3 ) {
              #{simd}
              for (k=0; k<n; k++) {
                p1 = qa + k; p3 = q3 + k;
                { #{expr_body} }
              }
            }
            else {
              for (k=0; k<n; k++) {
                p1 = qa + k; p3 = q3 + k;
                { #{expr_body} }
              }
            }
          }
        } else {
          /* strided branch: numo-shape `p += s` increment form. */
          #{c_type} *p1 = q1, *p2 = q2, *p3 = q3;
          for (k=0; k<n; k++) {
            { #{expr_body} }
            p1 += i1; p2 += i2; p3 += i3;
          }
        }
      }
    C
  end

  def self.emit_binop_table(io, k)
    io.puts
    io.puts "ca_binop_func_t"
    io.puts "ca_binop_#{k[:name]}[CA_NTYPE] = {"
    CA_NTYPE_ORDER.each do |dt|
      if dt != :reserved && k[:source].include?(dt) && monop_expr_for(k, dt)
        io.puts "  ca_binop_#{k[:name]}_#{math_suffix(dt)},"
      else
        io.puts "  ca_binop_not_implement,"
      end
    end
    io.puts "};"
    io.puts
  end

  def self.emit_binop_wrappers(io, k)
    name = k[:name]
    op   = k[:op]
    # When op is present, the wrapper falls back to
    # `rb_ca_binop_pass_to_other` for non-castable RHS, allowing Ruby's
    # double dispatch on (e.g.) `Integer#coerce`.  When op is nil
    # (internal kernels like and_i / or_i / xor_i), no pass_to_other
    # path -- the caller is expected to be a coercing wrapper.
    if op
      # Kleene boolean AND/OR wrap the value-kernel result in the three-valued
      # mask fixup (no-op unless the output is boolean with a mask).  The bang
      # variant stays blind: it overwrites self in place, so the original left
      # operand is gone by the time a fixup would run.
      call = "rb_ca_call_binop(self, other, ca_binop_#{name})"
      if k[:kleene]
        call = "ca_kleene_bool_fixup(#{call}, self, other, #{k[:kleene] == :or ? 1 : 0})"
      end
      io.print <<~C
        VALUE rb_ca_#{name} (VALUE self, VALUE other)
        {
          if ( ! rb_ca_test_castable(other) ) {
            return rb_ca_binop_pass_to_other(self, other, rb_intern("#{op}"));
          }
          return #{call};
        }

        VALUE rb_ca_#{name}_bang (VALUE self, VALUE other)
        { return rb_ca_call_binop_bang(self, other, ca_binop_#{name}); }
      C
    else
      io.print <<~C
        VALUE rb_ca_#{name} (VALUE self, VALUE other)
        { return rb_ca_call_binop(self, other, ca_binop_#{name}); }

        VALUE rb_ca_#{name}_bang (VALUE self, VALUE other)
        { return rb_ca_call_binop_bang(self, other, ca_binop_#{name}); }
      C
    end
  end

  # ---- triop emit -------------------------------------------------------

  def self.emit_triop(io, k)
    io.puts
    io.puts "/* ===== triop #{k[:name]} ============================================ */"
    k[:source].each do |src|
      next if src == :reserved
      next unless monop_expr_for(k, src)   # reuse monop expr resolver
      emit_triop_native(io, k, src)
    end
    emit_triop_table(io, k)
    emit_triop_wrappers(io, k)
  end

  def self.emit_triop_native(io, k, src)
    ty = DTYPES[src]
    c_type = ty[:c]
    suffix = math_suffix(src)
    raw = monop_expr_for(k, src)
    expr_body = raw
                  .gsub(/#1/, "*p1").gsub(/#2/, "*p2")
                  .gsub(/#3/, "*p3").gsub(/#4/, "*p4")
                  .gsub(/<type>/, suffix)
    io.print <<~C

      static void
      ca_triop_#{k[:name]}_#{suffix} (ca_size_t n, boolean8_t *m,
                                       char *ptr1, ca_size_t i1,
                                       char *ptr2, ca_size_t i2,
                                       char *ptr3, ca_size_t i3,
                                       char *ptr4, ca_size_t i4)
      {
        #{c_type} *q1 = (#{c_type} *) ptr1, *q2 = (#{c_type} *) ptr2,
                  *q3 = (#{c_type} *) ptr3, *q4 = (#{c_type} *) ptr4;
        #{c_type} *p1 = q1, *p2 = q2, *p3 = q3, *p4 = q4;
        ca_size_t k;
        if ( m ) {
          boolean8_t *pm;
          for (k=0; k<n; k++) {
            pm = m + k;
            if ( ! *pm ) {
              p1 = q1 + k*i1;
              p2 = q2 + k*i2;
              p3 = q3 + k*i3;
              p4 = q4 + k*i4;
              { #{expr_body} }
            }
          }
        } else {
          for (k=0; k<n; k++) {
            p1 = q1 + k*i1;
            p2 = q2 + k*i2;
            p3 = q3 + k*i3;
            p4 = q4 + k*i4;
            { #{expr_body} }
          }
        }
      }
    C
  end

  def self.emit_triop_table(io, k)
    io.puts
    io.puts "ca_triop_func_t"
    io.puts "ca_triop_#{k[:name]}[CA_NTYPE] = {"
    CA_NTYPE_ORDER.each do |dt|
      if dt != :reserved && k[:source].include?(dt) && monop_expr_for(k, dt)
        io.puts "  ca_triop_#{k[:name]}_#{math_suffix(dt)},"
      else
        io.puts "  ca_triop_not_implement,"
      end
    end
    io.puts "};"
    io.puts
  end

  def self.emit_triop_wrappers(io, k)
    name = k[:name]
    io.print <<~C
      VALUE rb_ca_#{name} (VALUE self, VALUE other2, VALUE other3)
      { return rb_ca_call_triop(self, other2, other3, ca_triop_#{name}); }
    C
    # bang: false kernels get no bang method, so no bang entry either.
    return if k[:bang] == false
    io.print <<~C

      VALUE rb_ca_#{name}_bang (VALUE self, VALUE other2, VALUE other3)
      { return rb_ca_call_triop_bang(self, other2, other3, ca_triop_#{name}); }
    C
  end

  # ---- P.5b.4 moncmp / bincmp emit (mkmath-compatible) ---------------------

  # Substitute mkmath placeholders `<type>` and `<epsilon>` for a given
  # source data_type.  Used by feq and any future bincmp using these macros.
  def self.cmp_expr_resolve_placeholders(expr_body, src)
    c_type  = (src == :fixlen) ? "char" : DTYPES[src][:c]
    epsilon = EPSILON_FOR[src] || ""
    expr_body.gsub(/<type>/, c_type).gsub(/<epsilon>/, epsilon)
  end

  def self.emit_moncmp(io, k)
    io.puts
    io.puts "/* ===== moncmp #{k[:name]} ============================================ */"
    k[:source].each do |src|
      next if src == :reserved
      next unless monop_expr_for(k, src)
      emit_moncmp_native(io, k, src)
    end
    emit_moncmp_table(io, k)
    emit_moncmp_wrappers(io, k)
  end

  def self.emit_moncmp_native(io, k, src)
    ty = DTYPES[src]
    c_type = ty[:c]
    suffix = math_suffix(src)
    raw = monop_expr_for(k, src)
    expr_body = cmp_expr_resolve_placeholders(raw, src).gsub(/#1/, "*p1").gsub(/#2/, "*p2")
    io.print <<~C

      static void
      ca_moncmp_#{k[:name]}_#{suffix} (ca_size_t n, boolean8_t *m,
                                        char *ptr1, ca_size_t i1,
                                        boolean8_t *ptr2, ca_size_t i2)
      {
        #{c_type} *q1 = (#{c_type} *) ptr1;
        #{c_type} *p1 = q1;
        boolean8_t *q2 = (boolean8_t *) ptr2;
        boolean8_t *p2 = q2;
        ca_size_t k;
        (void) p1;   /* expr may not reference *p1 (e.g. constant predicate) */
        if ( m ) {
          boolean8_t *pm;
          for (k=0; k<n; k++) {
            pm = m + k;
            if ( ! *pm ) {
              p1 = q1 + k*i1;
              p2 = q2 + k*i2;
              { #{expr_body} }
            }
          }
        } else {
          for (k=0; k<n; k++) {
            p1 = q1 + k*i1;
            p2 = q2 + k*i2;
            { #{expr_body} }
          }
        }
      }
    C
  end

  def self.emit_moncmp_table(io, k)
    io.puts
    io.puts "ca_moncmp_func_t"
    io.puts "ca_moncmp_#{k[:name]}[CA_NTYPE] = {"
    CA_NTYPE_ORDER.each do |dt|
      lookup_dt = (dt == :fixlen_slot) ? :fixlen : dt
      if dt != :reserved && k[:source].include?(lookup_dt) && monop_expr_for(k, lookup_dt)
        io.puts "  ca_moncmp_#{k[:name]}_#{math_suffix(lookup_dt)},"
      else
        io.puts "  ca_moncmp_not_implement,"
      end
    end
    io.puts "};"
    io.puts
  end

  def self.emit_moncmp_wrappers(io, k)
    name = k[:name]
    io.print <<~C
      VALUE rb_ca_#{name} (VALUE self)
      { return rb_ca_call_moncmp(self, ca_moncmp_#{name}); }
    C
  end

  def self.emit_bincmp(io, k)
    io.puts
    io.puts "/* ===== bincmp #{k[:name]} ============================================ */"
    k[:source].each do |src|
      next if src == :reserved
      next unless monop_expr_for(k, src)
      emit_bincmp_native(io, k, src)
    end
    emit_bincmp_table(io, k)
    emit_bincmp_wrappers(io, k)
  end

  def self.emit_bincmp_native(io, k, src)
    suffix = math_suffix(src)
    raw = monop_expr_for(k, src)
    expr_body = cmp_expr_resolve_placeholders(raw, src).gsub(/#1/, "*p1").gsub(/#2/, "*p2").gsub(/#3/, "*p3")
    # IC.1: non-tolerance ops ignore tol via (void) tol; tolerance ops
    # reference it in expr.  Either way the signature is uniform.
    tol_unused = k[:tolerance] ? "" : " (void) tol;"

    if src == :fixlen
      # FIXLEN kernel: operates on raw char* with b1/b2/b3-byte stride.
      io.print <<~C

        static void
        ca_bincmp_#{k[:name]}_#{suffix} (ca_size_t n, boolean8_t *m,
                                          char *ptr1, ca_size_t b1, ca_size_t i1,
                                          char *ptr2, ca_size_t b2, ca_size_t i2,
                                          char *ptr3, ca_size_t b3, ca_size_t i3,
                                          double tol)
        {
          char *q1 = ptr1, *q2 = ptr2;
          char *p1 = q1, *p2 = q2;
          boolean8_t *q3 = (boolean8_t *) ptr3;
          boolean8_t *p3 = q3;
          ca_size_t s1 = b1*i1, s2 = b2*i2, s3 = b3*i3;
          ca_size_t k;
         #{tol_unused}
          if ( m ) {
            boolean8_t *pm;
            for (k=0; k<n; k++) {
              pm = m + k;
              if ( ! *pm ) {
                p1 = q1 + k*s1;
                p2 = q2 + k*s2;
                p3 = q3 + k*s3;
                { #{expr_body} }
              }
            }
          } else {
            for (k=0; k<n; k++) {
              p1 = q1 + k*s1;
              p2 = q2 + k*s2;
              p3 = q3 + k*s3;
              { #{expr_body} }
            }
          }
        }
      C
    else
      c_type = DTYPES[src][:c]
      io.print <<~C

        static void
        ca_bincmp_#{k[:name]}_#{suffix} (ca_size_t n, boolean8_t *m,
                                          char *ptr1, ca_size_t b1, ca_size_t i1,
                                          char *ptr2, ca_size_t b2, ca_size_t i2,
                                          char *ptr3, ca_size_t b3, ca_size_t i3,
                                          double tol)
        {
          #{c_type} *q1 = (#{c_type} *) ptr1, *q2 = (#{c_type} *) ptr2;
          #{c_type} *p1 = q1, *p2 = q2;
          boolean8_t *q3 = (boolean8_t *) ptr3;
          boolean8_t *p3 = q3;
          ca_size_t k;
          (void) b1; (void) b2; (void) b3;  /* unused for non-fixlen kernels */
         #{tol_unused}
          if ( m ) {
            boolean8_t *pm;
            for (k=0; k<n; k++) {
              pm = m + k;
              if ( ! *pm ) {
                p1 = q1 + k*i1;
                p2 = q2 + k*i2;
                p3 = q3 + k*i3;
                { #{expr_body} }
              }
            }
          } else if ( i3 == 1 && i1 == 1 && i2 == 0 ) {
            /* scalar on the right: read it once, so the boolean store
               cannot be taken to change it and the loop vectorizes */
            #{c_type} sv = *q2;
            p2 = &sv;
            for (k=0; k<n; k++) {
              p1 = q1 + k;
              p3 = q3 + k;
              { #{expr_body} }
            }
          } else if ( i3 == 1 && i1 == 0 && i2 == 1 ) {
            #{c_type} sv = *q1;
            p1 = &sv;
            for (k=0; k<n; k++) {
              p2 = q2 + k;
              p3 = q3 + k;
              { #{expr_body} }
            }
          } else {
            for (k=0; k<n; k++) {
              p1 = q1 + k*i1;
              p2 = q2 + k*i2;
              p3 = q3 + k*i3;
              { #{expr_body} }
            }
          }
        }
      C
    end
  end

  def self.emit_bincmp_table(io, k)
    io.puts
    io.puts "ca_bincmp_func_t"
    io.puts "ca_bincmp_#{k[:name]}[CA_NTYPE] = {"
    CA_NTYPE_ORDER.each do |dt|
      lookup_dt = (dt == :fixlen_slot) ? :fixlen : dt
      if dt != :reserved && k[:source].include?(lookup_dt) && monop_expr_for(k, lookup_dt)
        io.puts "  ca_bincmp_#{k[:name]}_#{math_suffix(lookup_dt)},"
      else
        io.puts "  ca_bincmp_not_implement,"
      end
    end
    io.puts "};"
    io.puts
  end

  def self.emit_bincmp_wrappers(io, k)
    name = k[:name]
    op   = k[:op]
    # Same dispatch pattern as binop: pass_to_other for non-castable RHS.
    op_intern = op || name.to_s
    if k[:tolerance]
      # IC.1: tolerance ops take a positional `tol` argument from Ruby
      # and forward it to rb_ca_call_bincmp.  pass_to_other forwards
      # both other + tol (= 1 + 1 args after self).
      io.print <<~C
        VALUE rb_ca_#{name} (VALUE self, VALUE other, VALUE tol_val)
        {
          double tol = ca_tolerance_arg(tol_val, "#{name}");
          if ( ! rb_ca_test_castable(other) ) {
            return rb_funcall(other, rb_intern("#{op_intern}"), 2, self, tol_val);
          }
          return rb_ca_call_bincmp(self, other, ca_bincmp_#{name}, tol);
        }
      C
    else
      io.print <<~C
        VALUE rb_ca_#{name} (VALUE self, VALUE other)
        {
          if ( ! rb_ca_test_castable(other) ) {
            return rb_ca_binop_pass_to_other(self, other, rb_intern("#{op_intern}"));
          }
          return rb_ca_call_bincmp(self, other, ca_bincmp_#{name}, 0.0);
        }
      C
    end
  end

  # The Init_carray_kernels_<suffix>(void) inside one split file: the kernels
  # and aliases belonging to that (kind, subgroup), in KERNELS order.
  def self.emit_init_for_tag(io, kind, subgroup)
    suffix = file_suffix(kind, subgroup)
    io.puts
    io.puts "void"
    io.puts "Init_carray_kernels_#{suffix} (void)"
    io.puts "{"
    KERNELS.each do |k|
      k_kind, k_sub = file_tag(k)
      next unless k_kind == kind && k_sub == subgroup
      emit_init_line(io, k)
    end
    io.puts "}"
  end

  # The aggregator init.c, where Init_carray_kernels() calls each per-tag
  # Init_<suffix>() in file_tags order.  No tag depends on another: an alias
  # already sits after its target within its own file.
  # ---------------------------------------------------------------------
  # The kernel bodies, as text, for a caller that has to compute the same
  # thing somewhere other than in these kernels -- a compiler handed an
  # expression tree, which must produce what the eager kernel produces.
  # Emitting the table here rather than reading this generator at runtime
  # keeps a build-time tool out of the running process.
  #
  # The bodies keep their `#1` / `#2` / `#3` and `<type>` placeholders: the
  # caller substitutes its own operands.  Object-lane bodies are left out,
  # since they call back into the interpreter and cannot be compiled apart
  # from it.
  #
  # A comparison is keyed by the data type it compares, not by what it
  # answers, which is always boolean.
  # ---------------------------------------------------------------------

  BODY_TABLE_DTYPES = %i[i8 u8 i16 u16 i32 u32 i64 u64 f32 f64
                         bool cmplx64 cmplx128].freeze

  # Kernels written outside this generator that a lazy expression can still
  # hold.  A Float or Complex array to an Integer power is CABinOp's ipow
  # (ext/ca_op_ipower.c, ca_ipow_<type>): #2 is an int64, converted as an
  # int64 cell is converted to the base's type, then the power body.
  EXTRA_BODY_ROWS = [
    ["binop", "ipow", "float32",  pow_short("powf((#1), (float)(double)(#2))")],
    ["binop", "ipow", "float64",  pow_short("pow((#1), (double)(#2))")],
    ["binop", "ipow", "cmplx64",  pow_short("cpow((#1), (float)(double)(#2))")],
    ["binop", "ipow", "cmplx128", pow_short("cpow((#1), (double)(#2))")],
  ].freeze

  # The helpers the bodies call that are not in the C standard library:
  # the part of ca_op_powi.h between its markers, as it stands.
  def self.kernel_helpers
    text = File.read(File.join(__dir__, "ca_op_powi.h"))
    text[%r{/\* BEGIN kernel helpers \*/\n(.*)/\* END kernel helpers \*/}m, 1] or
      raise "ca_op_powi.h: kernel helper markers not found"
  end

  # A lazy cast node (CAMonOp with op_id CAST_BASE + target) converts cell
  # by cell through ca_cast_block, which for a numeric target is a plain C
  # conversion (ext/carray_cast_func.rb).  It is keyed as cast_<target> at
  # the source's data type.  Left out: a boolean target, which checks its
  # input and raises, and a float or complex source to an integer target,
  # where an out-of-range value or NaN has no defined C result for a
  # second compilation to agree on.  An int64 or uint64 source to float32
  # or cmplx64 goes through double, as ca_cast_block does.
  CAST_SOURCES = %i[bool i8 u8 i16 u16 i32 u32 i64 u64 f32 f64
                    cmplx64 cmplx128].freeze
  CAST_TARGETS = %i[i8 u8 i16 u16 i32 u32 i64 u64 f32 f64
                    cmplx64 cmplx128].freeze
  CAST_INEXACT = %i[f32 f64 cmplx64 cmplx128].freeze

  # The plain C type of a data type, for a body that leaves this file
  # (CArray.__kernel_body__, a fusion plan): the unaligned typedef in :c is
  # about how a kernel reaches a cell, not about the value.
  def self.value_c(src)
    { "ca_u_float32_t" => "float", "ca_u_float64_t" => "double" }
      .fetch(DTYPES[src][:c]) { |c| c.sub(/\Aca_u_/, "") }
  end

  def self.cast_body_rows
    CAST_SOURCES.product(CAST_TARGETS).filter_map { |src, dst|
      next if CAST_INEXACT.include?(src) && !CAST_INEXACT.include?(dst)
      name = DTYPES[dst][:ca].sub(/\ACA_/, "").downcase
      via  = ( %i[i64 u64].include?(src) && %i[f32 cmplx64].include?(dst) ) ? "(double)" : ""
      ["monop", "cast_#{name}", DTYPES[src][:ca].sub(/\ACA_/, "").downcase,
       "(#2) = (#{value_c(dst)})#{via}(#1);"]
    }
  end

  def self.body_table_rows
    rows = EXTRA_BODY_ROWS.map(&:dup) + cast_body_rows
    KERNELS.each do |k|
      next unless %i[monop binop triop moncmp bincmp].include?(k[:kind])
      BODY_TABLE_DTYPES.each do |src|
        body = monop_expr_for(k, src)
        next unless body.is_a?(String)
        next if body.include?("rb_funcall")
        rows << [k[:kind].to_s, k[:name].to_s,
                 DTYPES[src][:ca].sub(/\ACA_/, "").downcase, body]
      end
    end
    rows
  end

  # The block forms keep gsub from reading the backslashes in the
  # replacement as references to the match.
  def self.c_string_literal(text)
    '"' + text.gsub("\\") { "\\\\" }.gsub('"') { '\\"' }.gsub("\n") { '\\n' } + '"'
  end

  def self.emit_kernel_bodies(io)
    rows = body_table_rows
    io.puts
    io.puts "/* The text of every kernel body, for a caller that compiles the same"
    io.puts "   operation elsewhere.  Placeholders are left in place. */"
    io.puts
    io.puts "typedef struct {"
    io.puts "  const char *kind;"
    io.puts "  const char *name;"
    io.puts "  const char *data_type;"
    io.puts "  const char *body;"
    io.puts "} ca_kernel_body_t;"
    io.puts
    io.puts "static const ca_kernel_body_t ca_kernel_bodies[] = {"
    rows.each do |kind, name, dtype, body|
      io.puts "  { #{c_string_literal(kind)}, #{c_string_literal(name)}, " \
              "#{c_string_literal(dtype)},"
      io.puts "    #{c_string_literal(body)} },"
    end
    io.puts "};"
    io.puts
    io.puts "static const int ca_kernel_bodies_count = #{rows.size};"
    io.puts
    io.puts <<~C
      /* CArray.__kernel_body__(kind, name, data_type) -> String, or nil where
         this operation has no body at that data type. */
      static VALUE
      rb_ca_s_kernel_body (VALUE klass, VALUE rkind, VALUE rname, VALUE rtype)
      {
        VALUE kind = rb_obj_as_string(rkind);
        VALUE name = rb_obj_as_string(rname);
        VALUE type = rb_obj_as_string(rtype);
        const char *k = StringValueCStr(kind);
        const char *n = StringValueCStr(name);
        const char *t = StringValueCStr(type);
        int i;
        for ( i = 0; i < ca_kernel_bodies_count; i++ ) {
          const ca_kernel_body_t *e = &ca_kernel_bodies[i];
          if ( strcmp(e->kind, k) == 0 &&
               strcmp(e->name, n) == 0 &&
               strcmp(e->data_type, t) == 0 ) {
            return rb_str_new_cstr(e->body);
          }
        }
        return Qnil;
      }

      /* CArray.__kernel_helpers__ -> String: the C a body above may call
         beyond the standard library, for the caller to put ahead of it. */
      static const char ca_kernel_helpers[] =
        #{c_string_literal(kernel_helpers)};

      static VALUE
      rb_ca_s_kernel_helpers (VALUE klass)
      {
        return rb_str_new_cstr(ca_kernel_helpers);
      }
    C
  end

  def self.emit_aggregator_init(io, tags)
    io.puts "/* GENERATED aggregator: dispatches to per-tag Init_carray_kernels_<tag>() */"
    io.puts "#include \"carray.h\""
    io.puts
    tags.each do |kind, sub|
      io.puts "void Init_carray_kernels_#{file_suffix(kind, sub)} (void);"
    end
    io.puts
    emit_kernel_bodies(io)
    io.puts
    io.puts "void"
    io.puts "Init_carray_kernels (void)"
    io.puts "{"
    tags.each do |kind, sub|
      io.puts "  Init_carray_kernels_#{file_suffix(kind, sub)}();"
    end
    io.puts "  rb_define_singleton_method(rb_cCArray, \"__kernel_body__\","
    io.puts "                             rb_ca_s_kernel_body, 3);"
    io.puts "  rb_define_singleton_method(rb_cCArray, \"__kernel_helpers__\","
    io.puts "                             rb_ca_s_kernel_helpers, 0);"
    io.puts "}"
  end

  # Single-stream Init_carray_kernels(): every kind emitted in order inside
  # one function.
  def self.emit_init(io)
    emit_kernel_bodies(io)
    io.puts
    io.puts "void"
    io.puts "Init_carray_kernels (void)"
    io.puts "{"
    KERNELS.each { |k| emit_init_line(io, k) }
    io.puts "  rb_define_singleton_method(rb_cCArray, \"__kernel_body__\","
    io.puts "                             rb_ca_s_kernel_body, 3);"
    io.puts "  rb_define_singleton_method(rb_cCArray, \"__kernel_helpers__\","
    io.puts "                             rb_ca_s_kernel_helpers, 0);"
    io.puts "}"
  end

  # One kernel's registration line, shared by the single-stream and split
  # forms.  `next` inside a method returns nil, which is the same skip the
  # KERNELS.each loop used to express.
  # A kernel named `<x>_i` is an internal part (the type-keeping magnitude
  # behind `.real`, the lazy `arg`, the object-only `quo`, the kernel behind
  # `&` `|` `^`): its own name and its bang are bound privately.  The
  # operator a binop is bound to (`&` for bit_and_i) stays public.
  def self.define_fn (name)
    name.to_s.match?(/_i!?\z/) ? "rb_define_private_method" : "rb_define_method"
  end

  def self.emit_init_line(io, k)
      # P.5b.1: monop kernels register as `<op>` / `<op>!` (= mkmath
      # surface) + optional CAMath module function, NOT as `<name>_ki`.
      if k[:kind] == :monop
        io.puts %Q[  #{define_fn(k[:op])}(rb_cCArray, "#{k[:op]}", rb_ca_#{k[:name]}, 0);] if k[:bind]
        io.puts %Q[  #{define_fn("#{k[:name]}!")}(rb_cCArray, "#{k[:name]}!", rb_ca_#{k[:name]}_bang, 0);] if k[:bang]
        io.puts %Q[  rb_define_module_function(rb_mCAMath, "#{k[:name]}", rb_cmath_#{k[:name]}, 1);] if k[:cmath] && define_fn(k[:name]) == "rb_define_method"
        return
      end
      # P.5b.2: monop alias = rb_define_alias to an existing monop method
      # (e.g. "-@" alias of "neg").  rb_define_alias requires the source
      # method to already be registered, so declarations must order
      # alias_monop AFTER the corresponding monop.
      if k[:kind] == :monop_alias
        io.puts %Q[  rb_define_alias(rb_cCArray, "#{k[:op]}", "#{k[:name]}");]
        return
      end
      # P.5b.3: binop kernel = `<op>` + `<name>!` (= mkmath surface).
      if k[:kind] == :binop
        io.puts %Q[  #{define_fn(k[:op])}(rb_cCArray, "#{k[:op]}", rb_ca_#{k[:name]}, 1);] if k[:op] && k[:bind]
        io.puts %Q[  #{define_fn("#{k[:name]}!")}(rb_cCArray, "#{k[:name]}!", rb_ca_#{k[:name]}_bang, 1);] if k[:bind]
        return
      end
      # triop kernel = `<op>` (arity 2) + `<name>!` (arity 2).  Self is
      # the implicit receiver; the two extra operands are explicit.
      if k[:kind] == :triop
        io.puts %Q[  rb_define_method(rb_cCArray, "#{k[:op]}", rb_ca_#{k[:name]}, 2);] if k[:op] && k[:bind]
        io.puts %Q[  #{define_fn("#{k[:name]}!")}(rb_cCArray, "#{k[:name]}!", rb_ca_#{k[:name]}_bang, 2);] if k[:bang] != false
        return
      end
      # P.5b.3: binop alias = rb_define_alias (e.g. "add" alias of "+").
      if k[:kind] == :binop_alias
        io.puts %Q[  rb_define_alias(rb_cCArray, "#{k[:alias_name]}", "#{k[:target_name]}");]
        return
      end
      # P.5b.4: moncmp kernel = `<op>` only (no bang form; predicate).
      if k[:kind] == :moncmp
        io.puts %Q[  rb_define_method(rb_cCArray, "#{k[:op]}", rb_ca_#{k[:name]}, 0);] if k[:op]
        return
      end
      # P.5b.4: bincmp kernel = `<op>` (no bang form; predicate).
      # IC.1: tolerance ops take 2 args (other + tol).
      if k[:kind] == :bincmp
        bincmp_arity = k[:tolerance] ? 2 : 1
        io.puts %Q[  rb_define_method(rb_cCArray, "#{k[:op]}", rb_ca_#{k[:name]}, #{bincmp_arity});] if k[:op]
        return
      end
      # P.5b.4: bincmp alias.
      if k[:kind] == :bincmp_alias
        io.puts %Q[  rb_define_alias(rb_cCArray, "#{k[:alias_name]}", "#{k[:target_name]}");]
        return
      end
      arity = case k[:kind]
              when :reduce then -1   # axis: kwarg + optional weights/value positional
              when :scan   then -1   # axis: kwarg (Integer required)
              when :sort
                # SO.3+ (rev8): :partition algorithm takes (axis, kth) = arity 2
                (k[:algorithm] == :partition) ? 2 : 1
              when :search
                # (val, axis) base; runtime_args adds optional positionals
                # -> variadic argc when any runtime arg is configured.
                k[:runtime_args].empty? ? 2 : -1
              end
      # E.8: reductions no longer expose `<name>_ki` Ruby binding.
      # The 14 reduction _ki names were a transitional surface for
      # bench A/B comparison during Phase E (E.1-E.5); after E.7 they
      # are retired.  Maps and scans keep their `_ki` names because
      # they have no user-facing equivalent yet (cumsum etc. pending
      # rewire).
      #
      # SO.2 rev6 (2026-06-04): sort kernels can opt out of the _ki
      # binding via bind_ruby: false (= internal-only kernels consumed
      # only at the C level).  Used by sort_addr_ki which feeds the
      # public sort(axis:) method without exposing its own surface.
      # bind_ruby resolves per-kind:
      #   reduce: default false (E.8 retire), opt-in via bind_ruby: true
      #           (used by CF.1 count_equal smoke + future kernel testing)
      #   sort:   default true,  opt-out via bind_ruby: false
      #   scan:   bound as <name>_ki, or only privately as <name> (private:)
      bind = case k[:kind]
             when :reduce then k[:bind_ruby] == true
             when :sort   then k[:bind_ruby] != false
             when :scan   then ! k[:private]
             else true
             end
      if k[:kind] == :scan && k[:private]
        io.puts %Q[  rb_define_private_method(rb_cCArray, "#{k[:name]}", rb_ca_#{k[:name]}_ki, #{arity});]
      end
      # Smoke kernels (e.g. count_equal) expose their _ki binding only
      # in dev builds, gated by CARRAY_DEV_BUILD.  See
      # devel/PROPOSAL_SMOKE_DEV_BUILD_GATE.md.
      # `<name>_ki` is the kernel's own name, not a public method.  When a
      # public name below reaches the same function (a scan with
      # axis_default: :flatten, or public_method: outside sort), the `_ki`
      # name is not bound at all; otherwise it is bound privately, for the
      # lib wrappers and the C callers that reach it by name.
      bind = false if (k[:kind] == :scan && k[:axis_default] == :flatten && ! k[:private]) ||
                      (k[:public_method] && k[:kind] != :sort)
      io.puts "#ifdef CARRAY_DEV_BUILD" if bind && k[:smoke]
      io.puts %Q[  rb_define_private_method(rb_cCArray, "#{k[:name]}_ki", rb_ca_#{k[:name]}_ki, #{arity});] if bind
      io.puts "#endif /* CARRAY_DEV_BUILD */" if bind && k[:smoke]
      # Scan kernels with axis_default: :flatten also bind the public
      # name (= same kernel name without the _ki suffix) so the pre-3.0
      # idiom `a.cumsum` / `a.cumsum(axis: k)` reaches rb_ca_<name>_ki
      # directly without a Ruby wrapper.  This is paired with
      # axis_default: :flatten because both express the legacy-compat
      # convenience of these specific scan kernels.
      if k[:kind] == :scan && k[:axis_default] == :flatten && ! k[:private]
        io.puts %Q[  rb_define_method(rb_cCArray, "#{k[:name]}", rb_ca_#{k[:name]}_ki, #{arity});]
      end
      # Phase E rewire: when this kernel replaces a legacy CArray method,
      # rebind the legacy name to the ki entry.  The legacy rb_ca_<name>
      # function in carray_stat_proc.c was removed in E.7.
      #
      # Sort form uses a kwarg trampoline (_kw) instead of the positional
      # _ki so the public surface is `name(axis: 0)` / `name(kth, axis: 0)`.
      if k[:public_method]
        legacy_name = k[:public_method] == true ? k[:name].to_s : k[:public_method].to_s
        if k[:kind] == :sort
          io.puts %Q[  /* Sort kwarg surface: '#{legacy_name}' dispatches via #{k[:name]}_kw trampoline */]
          io.puts %Q[  rb_define_method(rb_cCArray, "#{legacy_name}", rb_ca_#{k[:name]}_kw, -1);]
        else
          io.puts %Q[  /* Phase E rewire: legacy '#{legacy_name}' now dispatches via #{k[:name]}_ki */]
          io.puts %Q[  rb_define_method(rb_cCArray, "#{legacy_name}", rb_ca_#{k[:name]}_ki, #{arity});]
        end
      end
  end
end

# ---- kernel definitions ------------------------------------------------

# PROPOSAL_BOOLEAN_REDUCE_ACCEPT (2026-06-15): :bool source added with
# u64 output (= count of true).  Restores 2.x idiom `(a > 0).sum`
# (count of true cells).  Comment in DTYPES[:bool] (line ~68)
# is still relevant for min/max/variance — those stay rejected because
# they overlap semantically with .all / .any / Bernoulli-variance which
# users should request explicitly.  sum / mean are the "natural numeric
# extension" cases (= count / proportion).
MkKernel.reduce :sum,
  init:            { numeric: "0", complex: "0", bool: "0",
                     object:  "INT2FIX(0)" },
  reduce:          { numeric: "acc += v", complex: "acc += v", bool: "acc += v",
                     object:  'acc = rb_funcall(acc, rb_intern("+"), 1, v)' },
  reduction_kind:  :plus,     # SL.1.0: DSL wiring verification (stub forward = no behavior change)
  source:          MkKernel::ALL_NUMERIC + MkKernel::CMPLX_DTYPES + [:bool, :object],
  output:          { numeric: :f64, complex: :cmplx128, bool: :u64,
                     object:  :object },
  ruby_scalar:     :auto,     # per-output-data_type: f64 -> rb_float_new, cmplx128 -> CC2NUM, u64 -> ULL2NUM, object -> (VALUE)
  fallback:        :raise,    # was :wrap_to_f64 (silent NUM2DBL on bool/object); 3.0 breaking
  mask_policy:     :min_count,   # Phase E: accept :min_count / :fill_value opts
  identity_on_empty: true,       # ERI.0: empty / all-masked -> 0 (additive identity), not UNDEF
  integer_total:   :sum_wrapping, # an integer array: the exact total, float64 past the range
  public_method: true          # Phase E: rebind "sum" -> rb_ca_sum_ki

MkKernel.reduce :prod,
  init:            { numeric: "1", complex: "1", bool: "1",
                     object:  "INT2FIX(1)" },
  reduce:          { numeric: "acc *= v", complex: "acc *= v", bool: "acc *= v",
                     object:  'acc = rb_funcall(acc, rb_intern("*"), 1, v)' },
  reduction_kind:  :star,        # SL.1.4
  source:          MkKernel::ALL_NUMERIC + MkKernel::CMPLX_DTYPES + [:bool, :object],
  output:          { numeric: :f64, complex: :cmplx128, bool: :u64, object: :object },
  ruby_scalar:     :auto,
  fallback:        :raise,
  mask_policy:     :min_count,   # Phase E
  identity_on_empty: true,       # ERI.1: empty / all-masked -> 1 (multiplicative identity)
  integer_total:   :prod_wrapping, # an integer array: the exact product, float64 past the range
  public_method: true          # Phase E: rebind "prod" -> rb_ca_prod_ki

# The integer folds behind sum and prod (integer_total:), not bound to Ruby;
# ca_integer_total (carray_integer_total.c) reads them.
#
# sum_wrapping: a signed array folds in int64 and an unsigned one in uint64,
# wrapping at 2**64.  For cells of 4 bytes or fewer and fewer than 2**31 of
# them, the total cannot wrap.
MkKernel.reduce :sum_wrapping,
  init:            "0",
  reduce:          "acc += v",
  reduction_kind:  :plus,
  source:          MkKernel::INT_DTYPES,
  output:          { sint: :i64, uint: :u64 },
  ruby_scalar:     :auto,
  fallback:        :raise,
  mask_policy:     :min_count,
  identity_on_empty: true

# sum_parts: the exact sum of 8-byte cells, as its low 64 bits `low` and
# the bits above them `top` (T = top * 2**64 + low), in one pass.  It keeps
# the wrapping sum acc (= T mod 2**64) and the sum hi of each cell's high
# 32 bits, which does not wrap for fewer than 2**31 cells.  T = hi * 2**32 +
# lo, lo the sum of the low 32 bits (below 2**63), so with X = (hi mod
# 2**32) * 2**32, T = (hi >> 32) * 2**64 + X + lo, and X + lo passed 2**64
# exactly where acc < X.  T is in range where top is the sign extension of
# low (0 for an unsigned array).
MkKernel.reduce :sum_parts,
  state:           { acc: "uint64_t", hi: "int64_t" },
  init:            { acc: "0", hi: "0" },
  reduce:          "acc += (uint64_t) v; hi += (int64_t) (v >> 32);",
  outputs:         2,
  finish:          { low: "(int64_t) acc",
                     top: "(hi >> 32) + (int64_t) (acc < ((uint64_t) hi << 32))" },
  reduction_kind:  { acc: :plus, hi: :plus },
  source:          %i[i64 u64],
  output:          { sint: :i64, uint: :u64 },
  ruby_scalar:     :auto,
  fallback:        :raise,
  mask_policy:     :min_count,
  identity_on_empty: true

# prod_wrapping: the product in int64 / uint64, wrapping at 2**64.
MkKernel.reduce :prod_wrapping,
  init:            "1",
  reduce:          "acc *= v",
  reduction_kind:  :star,
  source:          MkKernel::INT_DTYPES,
  output:          { sint: :i64, uint: :u64 },
  ruby_scalar:     :auto,
  fallback:        :raise,
  mask_policy:     :min_count,
  identity_on_empty: true

MkKernel.reduce :min,
  # PROPOSAL_MKKERNEL_OBJECT_DTYPE_BRANCH Phase 3: :object uses Qundef
  # sentinel + "first cell as init" pattern (Q1 case A).  No identity
  # value exists for arbitrary Comparable; the first reduce() call
  # adopts v as acc.  mask_policy: :min_count ensures masked cells are
  # skipped before reduce() fires, so the sentinel check fires exactly
  # once per slab on the first unmasked cell.  All-masked slabs never
  # reach finish (= min_count trigger writes UNDEF), so the dangling
  # Qundef is safe.
  init:            { numeric: "T_LIMIT_HI", bool: "T_LIMIT_HI", object: "Qundef" },
  # SL.1.2: ternary form (= branchless) lets clang vectorize under
  # `#pragma omp simd reduction(min:acc)`.  The `if (v < acc) acc = v`
  # form is semantically equivalent but clang does not pattern-match
  # it for SIMD reduction; ternary is canonical for the OpenMP min:
  # reduction clause.  NaN behaviour: `(NaN < acc)` is false → acc
  # stays, byte-identical to the `if` form.
  # bool: same ternary on boolean8_t storage (false < true).  Output
  # u64 (not :preserve) so min/max of a bool array return Integer 0/1,
  # not true/false -- boolean participates in reductions as its 0/1
  # numeric storage; the boolean-returning twin is `all` (= bool min).
  reduce:          { numeric: "acc = (v < acc) ? v : acc",
                     # bool acc is u64 (numeric output); cast the boolean8_t
                     # load to match and avoid a signed/unsigned compare.
                     bool:    "acc = ((uint64_t) v < acc) ? (uint64_t) v : acc",
                     object:  'if (acc == Qundef || ca_obj_extremum_replaces(v, acc, rb_intern("<"))) acc = v;' },
  reduction_kind:  :min,     # SL.1.2
  all_nan_result:  :nan,
  # CA_FIXLEN: memcmp lexicographic min (byte order == the fixlen sort
  # order); the numeric reduce/init above are unused for fixlen (bespoke
  # slab walk, see the fixlen: option in MkKernel.reduce).
  fixlen:          :min,
  source:          MkKernel::ALL_NUMERIC + [:bool, :object, :fixlen],
  output:          { numeric: :preserve, bool: :u64, object: :preserve },
  ruby_scalar:     :auto,
  fallback:        :raise,
  mask_policy:     :min_count,   # Phase E
  # An ORDERABLE Face descends to numeric storage, then the result is
  # re-lifted into the Face (scalar via storage_to_element, per-axis via
  # ca_face_relift_entity).  This replaces per-Face lib overrides.
  face_gate:       :relift,
  public_method: true          # Phase E: rebind "min" -> rb_ca_min_ki

MkKernel.reduce :max,
  init:            { numeric: "T_LIMIT_LO", bool: "T_LIMIT_LO", object: "Qundef" },
  # SL.1.2: ternary form for clang OpenMP `reduction(max:acc)`
  # vectorization.  See :min for rationale.  bool: u64 output (Integer
  # 0/1); the boolean-returning twin is `any` (= bool max).
  reduce:          { numeric: "acc = (v > acc) ? v : acc",
                     bool:    "acc = ((uint64_t) v > acc) ? (uint64_t) v : acc",
                     object:  'if (acc == Qundef || ca_obj_extremum_replaces(v, acc, rb_intern(">"))) acc = v;' },
  reduction_kind:  :max,     # SL.1.2
  all_nan_result:  :nan,
  # CA_FIXLEN: memcmp lexicographic max (byte order == the fixlen sort order).
  fixlen:          :max,
  source:          MkKernel::ALL_NUMERIC + [:bool, :object, :fixlen],
  output:          { numeric: :preserve, bool: :u64, object: :preserve },
  ruby_scalar:     :auto,
  fallback:        :raise,
  mask_policy:     :min_count,   # Phase E
  face_gate:       :relift,
  public_method: true          # Phase E: rebind "max" -> rb_ca_max_ki

# all / any reduce: bool input -> bool output, axis-aware.  Replaces the
# flat-only hand-written rb_ca_all_equal_p / rb_ca_any_equal_p /
# all_close? / any_close? / all_equiv? / any_equiv? in carray_stat.c
# (the predicate bridge methods were dropped 2026-06-23 as galapagos
# thin wrappers; canonical idiom is `a.eq(v).all` / `a.is_close(v, t).any`).
#
# Mask policy: default (no propagation flag) -- masked input cells are
# simply skipped by CA_SLAB_REDUCE_T's mask-aware branch, so acc keeps
# its identity value (1 for all, 0 for any) for those cells.  An all-
# masked slab returns the identity (all([]) == true, any([]) == false).
#
# The walk stops once the answer is settled (settled:): any at the first
# true, all and none at the first false / true.  The test runs between
# blocks of branch-free `acc |= v` / `acc &= v`, so a slab that never
# settles keeps the speed of the plain fold.
MkKernel.header_block <<~C
  /* The square root of a variance: an ε-negative from rounding becomes 0,
     a NaN stays NaN (fmax(NaN, 0.0) is 0.0). */
  #ifndef CARRAY_SQRT_CLAMP_DEFINED
  #define CARRAY_SQRT_CLAMP_DEFINED
  static inline double ca_sqrt_clamp (double v) { return sqrt(v < 0.0 ? 0.0 : v); }
  #endif
C

MkKernel.header_block <<~C
  /* An object mean or variance divides by a count with quo where the
     value has it, so an Integer total gives an exact Rational (3/2, not
     the floor 1) and a Float or a BigDecimal one stays in its kind; a
     value without quo divides with /. */
  #ifndef CARRAY_OBJECT_QUO_DEFINED
  #define CARRAY_OBJECT_QUO_DEFINED
  static inline VALUE ca_object_quo (VALUE a, VALUE b)
  {
    ID id_quo = rb_intern("quo");
    return rb_funcall(a, rb_respond_to(a, id_quo) ? id_quo : rb_intern("/"), 1, b);
  }
  #endif
C

MkKernel.header_block <<~C
  /* BOOL2VAL: bool -> Ruby (Qtrue/Qfalse).  Used as ruby_scalar wrapper
     for the all/any flat-reduction Ruby surface so `a.all` / `a.any`
     return real true/false, not Integer 0/1.  (BOOL2OBJ already exists
     but returns Integer per CArray's boolean-as-int convention.)  */
  #ifndef CARRAY_BOOL2VAL_DEFINED
  #define CARRAY_BOOL2VAL_DEFINED
  static inline VALUE BOOL2VAL (boolean8_t x) { return x ? Qtrue : Qfalse; }
  #endif
C

MkKernel.reduce :all,
  init:            "1",
  reduce:          "acc &= v",
  settled:         "!acc",
  reduction_kind:  :min,
  source:          [:bool],
  output:          :bool,
  ruby_scalar:     :BOOL2VAL,
  fallback:        :raise,
  public_method: :all   # bind public surface `all` to rb_ca_all_ki

MkKernel.reduce :any,
  init:            "0",
  reduce:          "acc |= v",
  settled:         "acc",
  reduction_kind:  :max,
  source:          [:bool],
  output:          :bool,
  ruby_scalar:     :BOOL2VAL,
  fallback:        :raise,
  public_method: :any   # bind public surface `any` to rb_ca_any_ki

# none: returns true iff no cell is true.  identity = 1 (empty / fully
# masked slab -> true, matching `!any([])` and Ruby Enumerable#none?).
# acc &= !v zeros out once any true cell is seen; SIMD-friendly via the
# same reduction(&:acc) license as :all.  Sibling of :all / :any,
# avoids the per-axis `.not` ping-pong in the none_*? predicate family.
MkKernel.reduce :none,
  init:            "1",
  reduce:          "acc &= !v",
  settled:         "!acc",
  reduction_kind:  :min,
  source:          [:bool],
  output:          :bool,
  ruby_scalar:     :BOOL2VAL,
  fallback:        :raise,
  public_method: :none  # bind public surface `none` to rb_ca_none_ki

# ---- multi-state form (state + finish) ---------------------------------

# mean_ki — sum / count, with mask-aware count.
# REDUCE updates two state vars per cell; finish does the division
# (guarded against empty / all-masked slabs).
# PROPOSAL_BOOLEAN_REDUCE_ACCEPT (2026-06-15): :bool source added with
# f64 output (= proportion of true cells, Bernoulli mean).  Companion
# to bool sum above.
MkKernel.reduce :mean,
  state:           { acc: :acc_type, cnt: :int64_t },
  init:            { acc: { numeric: "0", complex: "0", bool: "0",
                            object:  "INT2FIX(0)" },
                     cnt: "0" },
  reduce:          { numeric: "(acc += v, cnt++)",
                     complex: "(acc += v, cnt++)",
                     bool:    "(acc += v, cnt++)",
                     object:  '(acc = rb_funcall(acc, rb_intern("+"), 1, v), cnt++)' },
  reduction_kind:  { acc: :plus, cnt: :induction },   # SL.1.0: DSL wiring verification
  # 8-way accumulator split follow-up (2026-07-19): mean's cnt is the
  # count of valid (non-masked) cells, which equals slab_elements minus
  # masked_cnt at slab end.  Declaring cnt as state_from_slab_size lets
  # the 8-way emit path drop `cnt++` from the per-cell reduce (which
  # can't ride the fixed-op 8-way loop) and derive cnt from that
  # identity after the SUM8 call.  Predicted i7 win: sum path already
  # ~3.5x from horizontal fix; mean was flat because the multi-state
  # gate excluded it.  This closes that follow-up.
  state_from_slab_size: [:cnt],
  finish:          { numeric: "cnt ? acc / (T_OUT) cnt : 0",
                     complex: "cnt ? acc / (T_OUT) cnt : 0",
                     bool:    "cnt ? acc / (T_OUT) cnt : 0",
                     object:  'cnt ? ca_object_quo(acc, LONG2NUM(cnt)) : Qnil' },
  source:          MkKernel::ALL_NUMERIC + MkKernel::CMPLX_DTYPES + [:bool, :object],
  output:          { numeric: :f64, complex: :cmplx128, bool: :f64, object: :object },
  ruby_scalar:     :auto,
  fallback:        :raise,
  mask_policy:     :min_count,   # Phase E
  public_method: true          # Phase E: rebind "mean" -> rb_ca_mean_ki

# variancep / variance / stddevp / stddev — centred two-pass algorithm.
#
# Pass 1: sum = Σx  (SIMD :plus reduction via CA_SLAB_REDUCE_T_PLUS_EX)
# Pass 2: M2  = Σ(x - mean)²  (same macro, centred REDUCE)
# variance = M2 / n  (population) or M2 / (n-1)  (sample)
# stddev  = sqrt(fmax(variance, 0.0))
#
# Migration rationale (rev1, 2026-07-17): the one-pass sum-of-squares
# form Σx² - (Σx)²/n loses precision catastrophically for large absolute
# values (e.g. mean=1e5 K temperatures with variance 1.0 -> rel_err 1e-2;
# mean >= 1e8 flips the sign of the raw diff and produces sqrt(neg)=NaN
# or values off by orders of magnitude).  Two-pass centred subtracts the
# mean first, so (x - mean) is O(spread) and its square has no
# cancellation.  Both passes use the existing SL.1.1 SIMD :plus macro
# so vectorization is preserved; PoC (M2 Max, 1M f64) shows 1.75x
# slowdown vs the one-pass form -- much smaller than Welford's 31x.
#
# Real:    Var(X) = E[(X-μ)²]                 -- output f64
# Complex: Var(X) = E[|X - μ|²]  (non-negative real) -- output f64
# Object:  same, via Ruby numeric tower (BigDecimal / Rational exact)
#          -- variance keeps :object output, stddev drops to f64 because
#          Integer/Rational lack #sqrt and BigDecimal#sqrt needs a
#          precision arg.  Users needing exact stddev take variance
#          (exact :object) and BigMath.sqrt(var, prec) themselves.
#
# fmax(variance, 0.0) in stddev finish defends against ε-level negatives
# produced by SIMD lane reassociation of the Pass-2 sum on constant /
# near-constant slabs.  Mathematically M2 >= 0.
#
# Legacy degenerate cases preserved:
#   variancep (divisor n): n_valid == 0 => UNDEF (mask_policy default).
#   variance  (divisor n-1): n_valid == 0 => UNDEF; n_valid == 1 => 0
#     (not UNDEF), matching the pre-migration `cnt > 1 ? formula : 0`.

MkKernel.reduce :variancep,
  algorithm:        :two_pass_centred,
  divisor:          :n,
  source:           MkKernel::ALL_NUMERIC + MkKernel::CMPLX_DTYPES + [:bool, :object],
  output:           { numeric: :f64, complex: :f64, bool: :f64, object: :object },
  ruby_scalar:      :auto,
  fallback:         :raise,
  mask_policy:      :min_count,
  public_method:    true

MkKernel.reduce :variance,
  algorithm:        :two_pass_centred,
  divisor:          :n_minus_1,
  source:           MkKernel::ALL_NUMERIC + MkKernel::CMPLX_DTYPES + [:bool, :object],
  output:           { numeric: :f64, complex: :f64, bool: :f64, object: :object },
  ruby_scalar:      :auto,
  fallback:         :raise,
  mask_policy:      :min_count,
  public_method:    true

MkKernel.reduce :stddevp,
  algorithm:        :two_pass_centred,
  divisor:          :n,
  output_transform: :sqrt_clamp,
  source:           MkKernel::ALL_NUMERIC + MkKernel::CMPLX_DTYPES + [:bool, :object],
  output:           :f64,
  ruby_scalar:      :rb_float_new,
  fallback:         :raise,
  mask_policy:      :min_count,
  public_method:    true

MkKernel.reduce :stddev,
  algorithm:        :two_pass_centred,
  divisor:          :n_minus_1,
  output_transform: :sqrt_clamp,
  source:           MkKernel::ALL_NUMERIC + MkKernel::CMPLX_DTYPES + [:bool, :object],
  output:           :f64,
  ruby_scalar:      :rb_float_new,
  fallback:         :raise,
  mask_policy:      :min_count,
  public_method:    true

# ---- minmax (FM.1.0, PROPOSAL_FUSED_MINMAX) --------------------------

# minmax_ki -- single-pass fused min+max reduction.  Returns Ruby Array
# [min_val, max_val] for flat reduction, [min_ca, max_ca] for per-axis.
#
# PoC (devel/poc_minmax.c) shows i64 1.73x / f64 2.00x speedup over
# `a.min; a.max` separate calls on Apple Silicon M2 (clang -O3 -march=native
# -fopenmp-simd).  The 2x f64 speedup survives SL.1.2's reduction(min/max:)
# vectorizer reject because fminnm + fmaxnm dual-issue on M2's two FP pipes.
#
# if-form discipline for multi-reduction fused kernels:
# the body uses `if (v < lo) lo = v;` etc, NOT ternary `lo = (v < lo) ? v : lo;`.
# DO NOT change to ternary — pragma-less ILP path depends on if-form.
#
# FM.1.0 scope: mask not yet propagated (FM.1.5).  Numeric data types only.

MkKernel.reduce :minmax,
  state:           { lo: :load_type, hi: :load_type },
  init:            { lo: { numeric: "T_LIMIT_HI", bool: "T_LIMIT_HI", object: "Qundef" },
                     hi: { numeric: "T_LIMIT_LO", bool: "T_LIMIT_LO", object: "Qundef" } },
  reduce:          { numeric: "if (v < lo) lo = v; if (v > hi) hi = v;",
                     bool:    "if (v < lo) lo = v; if (v > hi) hi = v;",
                     # PROPOSAL_MKKERNEL_OBJECT_DTYPE_BRANCH Phase 3.5:
                     # CA_OBJECT minmax via Qundef sentinel + first-cell-init.
                     # One sentinel guards both lo + hi (they go Qundef
                     # together on init, get set together on first reduce).
                     object:  'if (lo == Qundef) { lo = v; hi = v; } else { if (ca_obj_extremum_replaces(v, lo, rb_intern("<"))) lo = v; if (ca_obj_extremum_replaces(v, hi, rb_intern(">"))) hi = v; }' },
  outputs:         2,
  all_nan_result:  :nan,
  finish:          { min: "lo", max: "hi" },
  source:          MkKernel::ALL_NUMERIC + [:bool, :object],
  # bool: u64 (Integer 0/1) so minmax returns [0/1, 0/1], not
  # [false/true, ...] -- boolean participates as its numeric storage.
  output:          { bool: :u64, default: :preserve },
  ruby_scalar:     :auto,
  fallback:        :raise,
  mask_policy:     :min_count,   # FM.1.5: match existing min / max behaviour
  face_gate:       :relift,
  public_method: :minmax    # bind public name `minmax` -> rb_ca_minmax_ki
                              # (= surface-name override, no actual legacy)

# ---- argmin / argmax (multi-state + idx binding) ---------------------

# argmin_ki / argmax_ki -- return the flat slab-row-major index of the
# (first) minimum or maximum element.  Two-state walk: the macro's
# accumulator is the running best value (best_v, source data_type); the
# secondary state tracks the index (best_i, int64_t).  The implicit
# `idx` from CA_SLAB_REDUCE_T provides the current cell's position.
#
# When the first state var isn't named `acc`, the generator threads the
# actual name (`best_v` here) through to the macro -- the macro accepts
# any identifier as its accumulator argument.
#
# Exposed as Ruby `min_index` / `max_index` (= the naming rule that a
# method returning a position uses the `_index` suffix; see the rules
# table in guides/devel/00_glossary.md).  These
# replace the legacy `min_addr` / `max_addr` retired in E.7 stat_proc
# retire (commit f5c7ecd).  3.0 breaking: name change from `*_addr` to
# `*_index` is intentional.
#
# best_i starts at -1 (no cell taken yet), so the first unmasked non-NaN
# cell is taken even when it equals the starting limit (an all-+Infinity
# or all-INT_MAX fiber).  `v == v` keeps a NaN from being taken first; a
# fiber of NaN only is left to the all-NaN fixup (UNDEF).

MkKernel.reduce :argmin,
  state:           { best_v: :load_type, best_i: :int64_t },
  init:            { best_v: { numeric: "T_LIMIT_HI", bool: "T_LIMIT_HI", object: "Qundef" },
                     best_i: "-1" },
  reduce:          { numeric: "if (v < best_v || (best_i < 0 && v == v)) { best_v = v; best_i = idx; }",
                     bool:    "if (v < best_v || (best_i < 0 && v == v)) { best_v = v; best_i = idx; }",
                     object:  'if (!CA_OBJ_ISNAN(v) && (best_v == Qundef || ca_obj_cmp(v, best_v) < 0)) { best_v = v; best_i = idx; }' },
  finish:          "best_i",
  # CA_FIXLEN: position of the memcmp-lexicographic min (first-wins on ties).
  fixlen:          :argmin,
  source:          MkKernel::ALL_NUMERIC + [:bool, :object, :fixlen],
  output:          :i64,
  ruby_scalar:     :LL2NUM,
  fallback:        :raise,
  mask_policy:     :min_count,
  # An ORDERABLE Face descends to its numeric storage (position output needs
  # no re-lift; the axis-local index is identical for Face and storage).
  face_gate:       :strip,
  all_nan_result:  :undef,
  public_method: :min_index

MkKernel.reduce :argmax,
  state:           { best_v: :load_type, best_i: :int64_t },
  init:            { best_v: { numeric: "T_LIMIT_LO", bool: "T_LIMIT_LO", object: "Qundef" },
                     best_i: "-1" },
  reduce:          { numeric: "if (v > best_v || (best_i < 0 && v == v)) { best_v = v; best_i = idx; }",
                     bool:    "if (v > best_v || (best_i < 0 && v == v)) { best_v = v; best_i = idx; }",
                     object:  'if (!CA_OBJ_ISNAN(v) && (best_v == Qundef || ca_obj_cmp(v, best_v) > 0)) { best_v = v; best_i = idx; }' },
  finish:          "best_i",
  # CA_FIXLEN: position of the memcmp-lexicographic max (first-wins on ties).
  fixlen:          :argmax,
  source:          MkKernel::ALL_NUMERIC + [:bool, :object, :fixlen],
  output:          :i64,
  ruby_scalar:     :LL2NUM,
  fallback:        :raise,
  mask_policy:     :min_count,
  face_gate:       :strip,
  all_nan_result:  :undef,
  public_method: :max_index

# ---- argmin_addr / argmax_addr (view-flat address variants) ---------
#
# Same machinery as argmin / argmax but with :view_flat semantics --
# the kernel transforms the fiber-local best_i into a view-flat
# (row-major) address into self, suitable for direct
# +self.flatten[addrs]+ gather via CARemap M.9 (= no Ruby-side
# axis-local-to-flat-addr round-trip).
#
# Paired with the sort family's sort_addr(axis:) (= already public)
# and partition family's partition_addr_ki (= internal).  `_addr`
# is OK to expose for a per-axis primitive that returns a real flat
# address: the dual API is `_index` for an axis-local position, `_addr`
# for a view-flat one.
#
# Runtime constraints:
#   - naxes == 1 (single-axis reduce): view-flat transform applied
#   - naxes == ca->ndim (full reduce): identity (slab walk ==
#     view-flat row-major), no transform needed
#   - 1 < naxes < ndim: raises ArgumentError (multi-axis partial
#     view_flat would require slab→view-flat decomposition; not
#     implemented in W.1)
#
# Replaces the Ruby-side _argaddr_along_axis helper added in the
# PROPOSAL_TAKE_ALONG_AXIS rev2 follow-up commit (now removed; the
# kernel below is the canonical impl).

MkKernel.reduce :argmin_addr,
  state:           { best_v: :load_type, best_i: :int64_t },
  init:            { best_v: { numeric: "T_LIMIT_HI", bool: "T_LIMIT_HI", object: "Qundef" },
                     best_i: "-1" },
  reduce:          { numeric: "if (v < best_v || (best_i < 0 && v == v)) { best_v = v; best_i = idx; }",
                     bool:    "if (v < best_v || (best_i < 0 && v == v)) { best_v = v; best_i = idx; }",
                     object:  'if (!CA_OBJ_ISNAN(v) && (best_v == Qundef || ca_obj_cmp(v, best_v) < 0)) { best_v = v; best_i = idx; }' },
  finish:          "best_i",
  source:          MkKernel::ALL_NUMERIC + [:bool, :object],
  output:          :i64,
  ruby_scalar:     :LL2NUM,
  fallback:        :raise,
  mask_policy:     :min_count,
  semantics:       :view_flat,
  face_gate:       :strip,
  all_nan_result:  :undef,
  public_method: :min_addr

MkKernel.reduce :argmax_addr,
  state:           { best_v: :load_type, best_i: :int64_t },
  init:            { best_v: { numeric: "T_LIMIT_LO", bool: "T_LIMIT_LO", object: "Qundef" },
                     best_i: "-1" },
  reduce:          { numeric: "if (v > best_v || (best_i < 0 && v == v)) { best_v = v; best_i = idx; }",
                     bool:    "if (v > best_v || (best_i < 0 && v == v)) { best_v = v; best_i = idx; }",
                     object:  'if (!CA_OBJ_ISNAN(v) && (best_v == Qundef || ca_obj_cmp(v, best_v) > 0)) { best_v = v; best_i = idx; }' },
  finish:          "best_i",
  source:          MkKernel::ALL_NUMERIC + [:bool, :object],
  output:          :i64,
  ruby_scalar:     :LL2NUM,
  fallback:        :raise,
  mask_policy:     :min_count,
  semantics:       :view_flat,
  face_gate:       :strip,
  all_nan_result:  :undef,
  public_method: :max_addr

# accumulate -- sum that preserves input data_type (legacy rb_ca_accum,
# retired in E.7).  Same machinery as sum_ki but output: :preserve so
# int8 stays int8 (will overflow on long arrays = legacy behaviour).
# Use :sum for the safe widening f64 variant.
#
# Boolean: output: :preserve keeps the result boolean, so the accumulation
# must stay in {0, 1}.  `acc ^= v` (parity / XOR-reduce) is the boolean
# "sum with per-type overflow" (mod 2): the result is whether an odd number
# of trues were seen.  This keeps the boolean type invariant (never emits a
# 2), matching accumulate's contract of overflowing within the input type's
# own width -- here that width is one bit.  It rides the generic reduce macro
# (no_simd_src) since XOR is not the `+` its :plus reduction_kind licenses.
# (For the widening count-of-trues use `sum`, which outputs u64.)
#
# Empty / all-masked -> 0 (additive identity, identity_on_empty), matching
# legacy accumulate.  UNDEF is opt-in via min_count: K.

MkKernel.reduce :accumulate,
  init:            { numeric: "0", complex: "0", bool: "0",
                     object:  "INT2FIX(0)" },
  reduce:          { numeric: "acc += v", complex: "acc += v", bool: "acc ^= v",
                     object:  'acc = rb_funcall(acc, rb_intern("+"), 1, v)' },
  reduction_kind:  :plus,        # SL.1.4c: same mechanism as :sum, output preserve
  no_simd_src:     [:bool],      # boolean lane is XOR, not the `+` :plus implies
  source:          MkKernel::ALL_NUMERIC + MkKernel::CMPLX_DTYPES + [:bool, :object],
  output:          :preserve,
  ruby_scalar:     :auto,
  fallback:        :raise,
  mask_policy:     :min_count,
  identity_on_empty: true,       # ERI.1: empty / all-masked -> 0 (additive identity)
  public_method: true

# count_true / count_false -- boolean-only reduction (E.6a).
# Per-axis support via the standard mkkernel reduction machinery; flatten
# (= no axis arg) returns Ruby Integer directly via :LL2NUM ruby_scalar.
# Output data_type = :i64, matching count_equal (= count(v) numeric): a
# count is bounded by `elements`, which can exceed INT32_MAX on large
# arrays, so i64 is the safe, family-consistent width.  (Earlier this was
# :i32 for parity with the retired carray_stat.c count_true/false; that
# parity no longer applies.)  count_masked / count_not_masked reduce the
# boolean mask through these kernels and inherit the i64 output.
# public_method: true rebinds Ruby `count_true` / `count_false` from
# the hand-written rb_ca_count_true / rb_ca_count_false in carray_stat.c
# to the kernel_iterator-based implementation generated here.
#
# mask_policy :min_count keeps legacy `(min_count, fill_value)` option
# semantics: masked cells are skipped silently.  A count has identity 0,
# so with no :min_count given an all-masked slab yields 0 (ERI, the count
# over the empty set), not UNDEF; with :min_count: K, slabs with fewer
# than K valid cells yield UNDEF (or fill_value).
#
# Since boolean8_t stores values in {0, 1}, `acc += v` counts trues
# without branching.  count_false counts cells where v == 0 via
# `acc += !v`.

MkKernel.reduce :count_true,
  init:        "0",
  reduce:      "acc += v",
  reduction_kind: :plus,         # SL.1.4c
  source:      [:bool],
  output:      :i64,
  ruby_scalar: :LL2NUM,
  mask_policy: :min_count,
  identity_on_empty: true        # ERI.2: empty / all-masked -> 0 (count over the empty set)
  # CF.7 (2026-06-04): public_method retired -- the new user-facing
  # entry is `a.count(true)` on bool data_type which dispatches to this
  # kernel via rb_ca_count in carray_count.c.  The kernel itself stays
  # bound only for internal C dispatch (no Ruby surface).

MkKernel.reduce :count_false,
  init:        "0",
  reduce:      "acc += !v",
  reduction_kind: :plus,         # SL.1.4c
  source:      [:bool],
  output:      :i64,
  ruby_scalar: :LL2NUM,
  mask_policy: :min_count,
  identity_on_empty: true        # ERI.2: empty / all-masked -> 0 (count over the empty set)
  # CF.7: see count_true above; `a.count(false)` is the user-facing entry.

# count_equal -- CF.1 first user of the value_arg: DSL framework.
# Numeric value-comparison count: counts cells where v == value_arg.
# value_arg is cast to the source data_type at the dispatcher boundary so
# integer == comparisons stay in integer space (no f64 round-trip),
# and the inner loop is a single-state SIMD-friendly counter.
#
# Internal kernel: forwarded to from `a.count(v)` numeric path
# (rb_ca_count_equal_ki call site in carray_count.c).  No Ruby binding;
# the value_arg DSL framework is pinned via test_cf1_count_equal_ki.rb
# through the count(v) surface.
#
# Output data_type = :i64 (large arrays may exceed INT32_MAX matches).

MkKernel.reduce :count_equal,
  init:        "0",
  # The object lane compares with ca_obj_equal (= Ruby ==, a NaN equal to
  # nothing), not the C ==, which on two VALUEs would ask whether they are
  # the same object.
  reduce:      { numeric: "if (v == value_arg) acc += 1",
                 object:  "if (ca_obj_equal(v, value_arg)) acc += 1" },
  reduction_kind: :plus,         # SL.1.4 (conditional predication; clang predicates safely under reduction(+:acc))
  source:      MkKernel::ALL_NUMERIC + [:object, :fixlen],
  fixlen:      :count_equal,   # bespoke memcmp walk (a blob has no scalar C type)
  output:      :i64,
  ruby_scalar: :LL2NUM,
  fallback:    :raise,
  value_arg:   { target: :T_IN },
  mask_policy: :min_count,
  identity_on_empty: true,       # ERI.2: empty / all-masked -> 0 (count of matches in the empty set)
  bind_ruby:   false  # internal-only; count(v) dispatcher in carray_count.c
                      # is the user-facing entry

# ---- weighted reduction family migration (W.2) -----------------------
#
# W.1 framework smoke (:wsum_smoke + spec_ai/test_w1_array_arg_framework.rb)
# was retired once W.2 :wsum landed -- the production kernel below now
# serves as the sole array_arg DSL contract pin via spec_ai/test_w2_wsum.rb.

# wsum -- W.2 production migration of legacy rb_ca_wsum (carray_stat.c
# proc_wsum macro retired in same commit).  array_arg framework user.
#
# 3.0 breaking semantic changes vs legacy:
#   - **calling convention**: legacy `wsum(weights, min_count, fill_value)`
#     positional only (flatten-only) -> new `wsum(weights, *axes,
#     min_count:, fill_value:)` axes positional + opts keyword.  Legacy
#     `a.wsum(w, 0)` (= min_count: 0) is now `a.wsum(w, min_count: 0)`;
#     the old form now means "reduce axis 0" (= per-axis).
#   - **min_count semantic**: legacy was "max masked tolerable" (count >
#     min_count -> UNDEF), new is "min valid required" (valid_count <
#     min_count -> UNDEF).  Phase E sum/mean precedent (= feature_mask_spec
#     line 371-374 documents the mapping).
#   - **complex / CA_OBJECT dropped**: legacy CMPLX64/CMPLX128/CA_OBJECT
#     paths removed (= ALL_NUMERIC + :raise fallback).  Re-add via demand-
#     driven complex specialization or CA_OBJECT bridge phase.
#   - **per-axis support gained**: `a.wsum(w, 0)`, `a.wsum(w, 0, 1)`, etc.
#     (= the original "open per-axis" goal: every reduction gains an
#     axis form).
#
# public_method: true rebinds `wsum` from legacy rb_ca_wsum to
# rb_ca_wsum_ki at Init time.

MkKernel.reduce :wsum,
  init:            "0.0",
  reduce:          "acc += (double) v * (double) w",
  reduction_kind:  :plus,        # SL.1.4b: FMA-friendly weighted sum
  source:          MkKernel::ALL_NUMERIC,
  output:          :f64,
  ruby_scalar:     :rb_float_new,
  fallback:        :raise,
  array_arg:       { name: :weights, data_type: :promote,
                     shape: :rev5_strict, mask: :overlay },
  mask_policy:     :min_count,
  identity_on_empty: true,       # ERI.2: empty / all-masked -> 0.0 (weighted sum identity)
  object_escape:   :wsum_object,   # CA_OBJECT -> (w*self).sum (runtime.rb)
  bool_as:         :u8,            # a boolean array weighs its 0/1 cells
  integer_total:   :wsum_wrapping, # integer values and weights: the exact total, float64 past the range
  bind_ruby:       true,
  public_method: true

# wsum_wrapping: the weighted sum of an integer array with integer weights,
# in int64 / uint64, wrapping at 2**64.  Each product is taken modulo 2**64
# too, so the total is exact modulo 2**64.  The weights are read as int64,
# which keeps the bits of a uint64 weight.  ca_integer_total reads it.
MkKernel.reduce :wsum_wrapping,
  init:            "0",
  reduce:          "acc += (uint64_t) v * (uint64_t) w",
  reduction_kind:  :plus,
  source:          MkKernel::INT_DTYPES,
  output:          { sint: :i64, uint: :u64 },
  ruby_scalar:     :auto,
  fallback:        :raise,
  array_arg:       { name: :weights, data_type: :int64,
                     shape: :rev5_strict, mask: :overlay },
  mask_policy:     :min_count,
  identity_on_empty: true

# wmean -- W.3 production migration of legacy rb_ca_wmean.  Same array_arg
# framework as wsum, but uses state+finish form (= sum + den) for the
# normalisation `mean = Σv*w / Σw` semantic.
#
# Weights summing to zero (den == 0 with cells present, weights of 0 or of
# both signs) leave the mean undefined: the cell is UNDEF, as for a slab
# with no valid cell, rather than 0/0 = NaN or x/0 = +-Infinity.
#
# 3.0 breaking semantic changes vs legacy (= identical to wsum W.2):
#   - calling convention positional -> kwargs (axes positional, opts kw)
#   - min_count semantic "max masked" -> "min valid required" (Phase E)
#   - complex (CMPLX64/128) dropped (= ALL_NUMERIC + :raise)
#   - per-axis support gained
# CA_OBJECT is handled via object_escape (runtime.rb wmean_object), not
# the numeric kernel: weight-coerce vs object arithmetic is cleaner as a
# (w*self).sum / Σw composition than a dedicated :object kernel branch.

MkKernel.reduce :wmean,
  state:           { sum: :acc_type, den: :acc_type },
  init:            { sum: "0",        den: "0" },
  reduce:          "(sum += (double) v * (double) w, den += (double) w)",
  reduction_kind:  { sum: :plus, den: :plus },     # SL.1.4b
  finish:          "sum / den",
  undefined_if:    "den == 0",
  source:          MkKernel::ALL_NUMERIC,
  output:          :f64,
  ruby_scalar:     :rb_float_new,
  fallback:        :raise,
  array_arg:       { name: :weights, data_type: :promote,
                     shape: :rev5_strict, mask: :overlay },
  mask_policy:     :min_count,
  object_escape:   :wmean_object,  # CA_OBJECT -> weighted mean via runtime.rb
  bool_as:         :u8,            # a boolean array weighs its 0/1 cells
  bind_ruby:       true,
  public_method: true

# ---- scan kernels (cumulative / prefix scan along one axis) ----------

# cumsum / cumprod: data_type-conditional output (numeric -> f64 widening,
# complex -> cmplx128 widening).  Matches the pre-Phase E hand-written
# rb_ca_cumsum / rb_ca_cumprod which widened cmplx64/cmplx128 inputs to
# cmplx128 outputs.  Object / bool / fixlen raise explicitly via
# fallback: :raise (3.0 breaking from the old :wrap_to_f64 that silently
# cast everything through NUM2DBL).  Migration for object:
# `a.as_float64.cumsum`; for bool: `a.cumcount` or `a.as_int32.cumsum`.

MkKernel.scan :cumsum,
  source:       MkKernel::ALL_NUMERIC + MkKernel::CMPLX_DTYPES + [:bool, :object],
  output:       { numeric: :f64, complex: :cmplx128, bool: :u64, object: :object },
  init:         { numeric: "0", complex: "0", bool: "0", object: "INT2FIX(0)" },
  step:         { numeric: "acc += v; r = acc",
                  complex: "acc += v; r = acc",
                  bool:    "acc += v; r = acc",
                  object:  'acc = rb_funcall(acc, rb_intern("+"), 1, v); r = acc' },
  fallback:     :raise,
  axis_default: :flatten,
  integer_total: :cumsum_wrapping

# The running sum of an integer array in int64 / uint64, wrapping: the
# integer half of cumsum (ca_integer_scan checks it against the float64
# scan where it may have wrapped).
MkKernel.scan :cumsum_wrapping,
  source:       MkKernel::INT_DTYPES,
  output:       { sint: :i64, uint: :u64 },
  init:         "0",
  step:         "acc += v; r = acc",
  fallback:     :raise,
  axis_default: :flatten,
  private:      true

# The running sum in the source's own integer type, added without a range
# check (int64 wraps, as accumulate does).  CATimedelta#cumsum reads it
# for an exact running sum of durations.
MkKernel.scan :cumsum_in_own_type,
  source:       MkKernel::INT_DTYPES,
  output:       :preserve,
  init:         "0",
  step:         "acc += v; r = acc",
  fallback:     :raise,
  axis_default: :flatten,
  private:      true

MkKernel.scan :cumprod,
  source:       MkKernel::ALL_NUMERIC + MkKernel::CMPLX_DTYPES + [:bool, :object],
  output:       { numeric: :f64, complex: :cmplx128, bool: :u64, object: :object },
  init:         { numeric: "1", complex: "1", bool: "1", object: "INT2FIX(1)" },
  step:         { numeric: "acc *= v; r = acc",
                  complex: "acc *= v; r = acc",
                  bool:    "acc *= v; r = acc",
                  object:  'acc = rb_funcall(acc, rb_intern("*"), 1, v); r = acc' },
  fallback:     :raise,
  axis_default: :flatten,
  integer_total: :cumprod_wrapping

# The running product of an integer array in int64 / uint64, wrapping: the
# integer half of cumprod.
MkKernel.scan :cumprod_wrapping,
  source:       MkKernel::INT_DTYPES,
  output:       { sint: :i64, uint: :u64 },
  init:         "1",
  step:         "acc *= v; r = acc",
  fallback:     :raise,
  axis_default: :flatten,
  private:      true

# cummax / cummin: running extremum with no identity.  Until a fiber's
# first present (unmasked) cell, the running extremum is undefined, so the
# output cell is UNDEF (empty: :undef -> seen-gated, CA_SLAB_SCAN_T_GATED).
# This matches the reduction contract (empty max / min = UNDEF) and the
# axis-group scan family.  Numeric init is the type limit (never observed
# in the output: leading cells are masked, not sentinel-filled); the object
# init Qnil is the "no running extremum yet" sentinel, also never leaked
# (unseen cells are masked).  First unmasked cell adopts v as acc;
# subsequent unmasked cells compare via rb_funcall(:>) / rb_funcall(:<).
# The float lane starts at NaN and folds with C99 fmin / fmax, whose
# rule is exactly the one wanted: a lone number beats NaN, two NaNs give
# NaN.  So a prefix that has seen only NaN answers NaN instead of leaking
# +/-INFINITY -- the running form of the rule min / max follow
# (all_nan_result:).  fmin / fmax are exact on a float at either width,
# so the f32 lane needs no narrowing.  Integer and boolean have no NaN
# and keep the limit init and the plain compare.
MkKernel.scan :cummax,
  face_gate:    :relift,
  source:       MkKernel::ALL_NUMERIC + [:bool, :object],
  output:       { bool: :u64, default: :preserve },
  init:         { float: "NAN", numeric: "T_LIMIT_LO", bool: "T_LIMIT_LO", object: "Qnil" },
  step:         { float: "acc = fmax(acc, v); r = acc",
                  numeric: "if (v > acc) acc = v; r = acc",
                  bool:    "if ((uint64_t) v > acc) acc = v; r = acc",
                  object:  'if (acc == Qnil || ca_obj_extremum_replaces(v, acc, rb_intern(">"))) acc = v; r = acc' },
  fallback:     :raise,
  axis_default: :flatten,
  empty:        :undef

# The float lane starts at NaN and folds with C99 fmin / fmax, whose
# rule is exactly the one wanted: a lone number beats NaN, two NaNs give
# NaN.  So a prefix that has seen only NaN answers NaN instead of leaking
# +/-INFINITY -- the running form of the rule min / max follow
# (all_nan_result:).  fmin / fmax are exact on a float at either width,
# so the f32 lane needs no narrowing.  Integer and boolean have no NaN
# and keep the limit init and the plain compare.
MkKernel.scan :cummin,
  face_gate:    :relift,
  source:       MkKernel::ALL_NUMERIC + [:bool, :object],
  output:       { bool: :u64, default: :preserve },
  init:         { float: "NAN", numeric: "T_LIMIT_HI", bool: "T_LIMIT_HI", object: "Qnil" },
  step:         { float: "acc = fmin(acc, v); r = acc",
                  numeric: "if (v < acc) acc = v; r = acc",
                  bool:    "if ((uint64_t) v < acc) acc = v; r = acc",
                  object:  'if (acc == Qnil || ca_obj_extremum_replaces(v, acc, rb_intern("<"))) acc = v; r = acc' },
  fallback:     :raise,
  axis_default: :flatten,
  empty:        :undef

# cumcount: running count of unmasked cells.  Output data_type = int64.
# `(void) v` silences unused-variable warning for the unmasked path
# (compiler DCEs the v load when STEP doesn't reference it).  The count
# reads only the mask, so a data type outside source: (object, complex,
# boolean, fixlen, a Face) is counted off the mask without converting its
# values (fallback: :mask_count).
MkKernel.scan :cumcount,
  source:       MkKernel::ALL_NUMERIC,
  output:       :i64,
  init:         "0",
  step:         "(void) v; r = ++acc",
  fallback:     :mask_count,
  axis_default: :flatten

# uniq_scan: per-axis adjacent-compare scan returning a boolean
# "is duplicate" flag.  Output[i] = true iff the value at position i
# along the scan axis equals the most recent unmasked value already
# seen (= the "kept" element of the current run).  First unmasked
# cell of each fiber is always kept (r = 0).  Masked input cells are
# skipped: they neither update the accumulator nor produce a "kept"
# decision (output written as 0, which is harmless because the
# downstream pipeline ORs the result into the parent mask whose
# masked positions are already set).
#
# Designed for use AFTER sort_addr(axis:) gather, so equal values
# already cluster together adjacent along the scan axis.  See
# PROPOSAL_UNIQ_AXIS.md §3 for the full pipeline.
#
# acc_type: :load_type -> acc carries T_LOAD (= last seen input value).
# STEP additionally sees `first` (int) marking the first live cell of
# the fiber.  Output data_type = :bool.  No production consumer remains:
# every data type's mask_duplicates now uses the O(distinct) seen-set hash
# lane (__mask_duplicates__, with boolean riding its uint8 lane), which
# has no sort buffers.  The numeric widths are kept as a standalone scan
# kernel (a sort-path reference oracle in the mask_duplicates tests).
# The :bool source was retired once boolean mask_duplicates moved to the
# hash lane; object / fixlen never rode this scan.
MkKernel.scan :uniq_scan,
  source:   MkKernel::ALL_NUMERIC,
  output:   :bool,
  acc_type: :load_type,
  init:     "0",   # value doesn't matter; `first` guards the first cell
  step:     "if (first) { acc = v; r = 0; } else if (v == acc) { r = 1; } else { acc = v; r = 0; }",
  fallback: :raise

# ---- Sort family kernels (PROPOSAL_SORT_AXIS.md SO.1 / SO.2) -----------
#
# sort_index: per-axis sort index.  Returns CA_SIZE array of fiber-local
# indices (= 0..dim[axis]-1) giving the sorted order along axis k.
# Stability guaranteed via (value, idx) pair
# tie-break inside the cmp function (= sort_addr.c pattern, see
# emit_sort_cmp).  CA_FIXLEN / CA_OBJECT deferred (no demand yet).
MkKernel.sort :sort_index,
  source:          MkKernel::ALL_NUMERIC + [:bool] + [:object] + [:fixlen],
  output:          :ca_size,
  semantics:       :fiber_local,
  nan_policy:      :end,
  fallback:        :raise,
  mask_self:       :sentinel,  # masked cells sort to masked_position: :first/:last (default :last)
  public_method: :sort_index,  # binds public sort_index(axis: nil, masked_position: :last) via _kw trampoline
  c_callable:      true          # extern linkage for carray_order.c (nlargest / order family)

# sort_addr: per-axis argsort returning view-flat addresses (=
# 0..elements-1, row-major position).  Identical machinery to
# sort_index but the kernel writes view-flat addresses instead of
# fiber-local indices, so the output can feed directly into
# ca_remap_new as a CARemap.idx.  Internal-only (bind_ruby: false):
# used by `a.sort(axis: k)` at the C level via rb_ca_sort_addr_ki_*_mp.
# rev3 of PROPOSAL_SORT_AXIS defers `sort_addr(axis: k)` as a public
# method to a future phase; here we just need the kernel machinery.
MkKernel.sort :sort_addr,
  source:     MkKernel::ALL_NUMERIC + [:bool] + [:object] + [:fixlen],
  output:     :ca_size,
  semantics:  :view_flat,
  nan_policy: :end,
  fallback:   :raise,
  mask_self:  :sentinel,  # masked cells sort to masked_position: :first/:last (default :last)
  bind_ruby:  false

# partition_index: per-axis partition index along axis k.
# Returns CA_SIZE of fiber-local indices such that the kth position
# holds the (fiber-local) index of the kth-smallest value, with all
# positions before it indexing values <= and all after >=.  Order
# WITHIN those regions is unspecified.
# Average O(n) per fiber via quickselect with median-of-three pivot.
# Public Ruby surface: a.partition_index_ki(axis, kth).
MkKernel.sort :partition_index,
  source:          MkKernel::ALL_NUMERIC + [:bool] + [:object] + [:fixlen],
  output:          :ca_size,
  semantics:       :fiber_local,
  nan_policy:      :end,
  fallback:        :raise,
  algorithm:       :partition,
  mask_self:       :sentinel,  # masked cells sort to masked_position: :first/:last (default :last)
  public_method: :partition_index, # binds partition_index(kth, axis: nil, masked_position: :last) via _kw trampoline
  c_callable:      true              # extern linkage for carray_order.c (nlargest / nsmallest)

# partition_addr: view-flat-address variant of partition_index, parallel
# to sort_addr_ki.  Output is suitable for direct feed into ca_remap_new
# (= CARemap.idx).  Internal-only (bind_ruby: false): consumed by the
# public partition(kth, axis: k) Ruby surface in lib/carray/ordering.rb,
# which feeds the addrs into the indexer's M.9 same-shape routing to
# build a CARemap view.
MkKernel.sort :partition_addr,
  source:     MkKernel::ALL_NUMERIC + [:bool] + [:object] + [:fixlen],
  output:     :ca_size,
  semantics:  :view_flat,
  nan_policy: :end,
  fallback:   :raise,
  mask_self:  :sentinel,  # masked cells sort to masked_position: :first/:last (default :last)
  bind_ruby:  false,
  algorithm:  :partition

# ---- rank_index (= per-fiber rank, sort_index ** -1) ----------------------
#
# Per-fiber rank: output[i] = "axis-local rank of self[i] among the
# fiber's unmasked cells" (= scipy.stats.rankdata 'ordinal' style,
# stable for ties).  Output shape == self.shape; output data_type = CA_SIZE.
#
# Mask handling (mask_self: :skip): per-fiber, masked input cells are
# omitted from the sort.  Ranks 0..k-1 fill the unmasked positions in
# value order; masked positions in self produce UNDEF in the output
# (= output mask bit set, value 0 sentinel).
#
# Algorithmic identity: rank = sort_index ** -1 (inverse permutation),
# computed in one pass as "sort by value, then scatter rank at original
# axis-local position".  The public CArray#rank_index (with descending: and
# method:) is bound in carray_order.c on top of this kernel.
MkKernel.sort :rank_index,
  source:          MkKernel::ALL_NUMERIC + [:bool] + [:object] + [:fixlen],
  output:          :ca_size,
  semantics:       :fiber_local,
  nan_policy:      :end,
  fallback:        :raise,
  algorithm:       :rank,
  mask_self:       :skip,
  c_callable:      true          # extern linkage for carray_order.c (rank_index)

# ---- search family ------------------------------------------------------
#
# Phase S.1 (PROPOSAL_SEARCH_AXIS_S1.md): demo kernel for the search form.
# S.1.2a scope: case A (= scalar query) only.  S.1.2b will extend case B
# (val.shape append to output tail) and case C (val.shape == base_shape).
# S.2-S.4 will land production family kernels (bsearch / search /
# search_nearest) using this same DSL form.
#
# find_value_index_ki: per-slice linear scan returning the first matching
# position (first index where slice == v).  No-match returns
# -1 sentinel (mapped to nil in scalar return path).  mask_self: :raise
# matches bsearch family semantics.
MkKernel.search :find_value_index,
  source:    MkKernel::ALL_NUMERIC + [:bool, :object, :fixlen],
  output:    :ca_size,
  body:      {
    int: <<~C,
      result = (ca_size_t) -1;
      for ( ca_size_t i = 0; i < slab_n; i++ ) {
        T_LOAD v = *(T_LOAD *)(slab_ptr + i * slab_stride);
        if ( v == query_val ) { result = i; break; }
      }
    C
    float: <<~C,
      result = (ca_size_t) -1;
      for ( ca_size_t i = 0; i < slab_n; i++ ) {
        T_LOAD v = *(T_LOAD *)(slab_ptr + i * slab_stride);
        if ( v == query_val ) { result = i; break; }
      }
    C
    object: <<~C,
      result = (ca_size_t) -1;
      for ( ca_size_t i = 0; i < slab_n; i++ ) {
        T_LOAD v = *(T_LOAD *)(slab_ptr + i * slab_stride);
        if ( ca_obj_equal(v, query_val) ) { result = i; break; }
      }
    C
    fixlen: <<~C,
      /* CA_FIXLEN: cells are ca->bytes-wide blobs; exact match via memcmp. */
      result = (ca_size_t) -1;
      for ( ca_size_t i = 0; i < slab_n; i++ ) {
        char *v = slab_ptr + i * slab_stride;
        if ( memcmp(v, query_val, (size_t) ca->bytes) == 0 ) { result = i; break; }
      }
    C
  },
  no_match:  "-1",
  undef_no_match: true,
  mask_self: :raise,
  fallback:  :raise

# bsearch_ki: per-slice binary search returning the first matching position
# (assumes a sorted slab; of equal cells, the first).  NaN handling: NaN sorts to end; query == NaN
# never matches.  Hand-rolled strided binary search (= libc bsearch()
# requires contig memory; slab_stride may be > sizeof(T_LOAD) for a
# non-innermost search axis).  NaN guards are dead code for integer
# data_types and the compiler optimises them away.  mask_self: :raise
# (= global reject if self has any masked element; the sorted invariant
# assumes no masks).
#
# Source coverage: ALL_NUMERIC + object (rb_funcall <=> ordering) + fixlen
# (memcmp lexicographic).  This is the sole bsearch implementation: the
# no-axis (flat) surface routes here via flatten + axis 0
# (PROPOSAL_SEARCH_SEMANTICS_UNIFY S2/S3; the legacy flat scan was removed).
MkKernel.search :bsearch,
  source:    MkKernel::ALL_NUMERIC + [:bool, :object, :fixlen],
  output:    :ca_size,
  body:      {
    int: <<~C,
      result = (ca_size_t) -1;
      if ( ! isnan((double) query_val) ) {
        ca_size_t lo = 0;
        ca_size_t hi = slab_n;
        while ( lo < hi ) {
          ca_size_t mid = lo + (hi - lo) / 2;
          T_LOAD v = *(T_LOAD *)(slab_ptr + mid * slab_stride);
          if ( v < query_val ) lo = mid + 1;
          else if ( v > query_val ) hi = mid;
          else { result = mid; hi = mid; }   /* keep looking left: the first equal cell */
        }
      }
    C
    float: <<~C,
      result = (ca_size_t) -1;
      if ( ! isnan((double) query_val) ) {   /* a NaN query matches nothing */
        ca_size_t lo = 0;
        ca_size_t hi = slab_n;
        while ( lo < hi ) {
          ca_size_t mid = lo + (hi - lo) / 2;
          T_LOAD v = *(T_LOAD *)(slab_ptr + mid * slab_stride);
          int c = CA_FLOAT_ORDER_CMP(v, query_val);
          if ( c < 0 ) lo = mid + 1;
          else if ( c > 0 ) hi = mid;
          else { result = mid; hi = mid; }   /* keep looking left: the first equal cell */
        }
      }
    C
    object: <<~C,
      /* CA_OBJECT bsearch: the object order (ca_obj_order_cmp), which the
         slab is assumed to be sorted by; a NaN query matches nothing, as in
         float. */
      result = (ca_size_t) -1;
      ca_size_t lo = 0;
      ca_size_t hi = CA_OBJ_ISNAN(query_val) ? 0 : slab_n;   /* NaN matches nothing */
      while ( lo < hi ) {
        ca_size_t mid = lo + (hi - lo) / 2;
        T_LOAD v = *(T_LOAD *)(slab_ptr + mid * slab_stride);
        int c = ca_obj_order_cmp(v, query_val);
        if ( c < 0 ) lo = mid + 1;
        else if ( c > 0 ) hi = mid;
        else { result = mid; hi = mid; }   /* keep looking left: the first equal cell */
      }
    C
    fixlen: <<~C,
      /* CA_FIXLEN bsearch: lexicographic ordering via memcmp over ca->bytes
         (= the same total order fixlen bincmp `<`/`>` uses, so the sorted
         invariant the slab must satisfy is consistent with the surface). */
      result = (ca_size_t) -1;
      ca_size_t lo = 0;
      ca_size_t hi = slab_n;
      while ( lo < hi ) {
        ca_size_t mid = lo + (hi - lo) / 2;
        char *v = slab_ptr + mid * slab_stride;
        int c = memcmp(v, query_val, (size_t) ca->bytes);
        if ( c < 0 ) lo = mid + 1;
        else if ( c > 0 ) hi = mid;
        else { result = mid; hi = mid; }   /* keep looking left: the first equal cell */
      }
    C
  },
  no_match:  "-1",
  undef_no_match: true,
  mask_self: :raise,
  fallback:  :raise

# search_ki: per-slice linear scan returning the first matching position,
# with optional eps tolerance.  mask_self: :skip (= per-slice mask skip;
# masked self cells are passed over).  eps is a positional 3rd arg on the
# kernel (the Ruby surface exposes it positionally too).
#
# Per-data_type body: int uses exact `v == query_val` (eps ignored); float
# uses `fabs(v - query_val) <= query_eps` (eps_default = FLT_EPSILON*|val|
# or DBL_EPSILON*|val|); object uses ca_obj_equal (eps ignored); fixlen uses
# memcmp exact match (eps ignored).  Sole search implementation: the
# no-axis (flat) surface routes here via flatten + axis 0
# (PROPOSAL_SEARCH_SEMANTICS_UNIFY S2/S3; the legacy flat scan was removed).
MkKernel.search :search,
  source:    MkKernel::ALL_NUMERIC + MkKernel::CMPLX_DTYPES + [:bool, :object, :fixlen],
  output:    :ca_size,
  body:      {
    int: <<~C,
      result = (ca_size_t) -1;
      (void) query_eps;  /* int data_type: exact match, eps ignored */
      for ( ca_size_t i = 0; i < slab_n; i++ ) {
        if ( mask_in && mask_in[i * slab_mask_stride] ) continue;
        T_LOAD v = *(T_LOAD *)(slab_ptr + i * slab_stride);
        if ( v == query_val ) { result = i; break; }
      }
    C
    float: <<~C,
      result = (ca_size_t) -1;
      for ( ca_size_t i = 0; i < slab_n; i++ ) {
        if ( mask_in && mask_in[i * slab_mask_stride] ) continue;
        T_LOAD v = *(T_LOAD *)(slab_ptr + i * slab_stride);
        if ( v == query_val || fabs((double)(v - query_val)) <= query_eps ) { result = i; break; }
      }
    C
    complex: <<~C,
      /* complex: equal, or within query_eps of the query in modulus */
      result = (ca_size_t) -1;
      for ( ca_size_t i = 0; i < slab_n; i++ ) {
        if ( mask_in && mask_in[i * slab_mask_stride] ) continue;
        T_LOAD v = *(T_LOAD *)(slab_ptr + i * slab_stride);
        if ( v == query_val || cabs((ca_u_cmplx128_t)(v - query_val)) <= query_eps ) { result = i; break; }
      }
    C
    object: <<~C,
      /* CA_OBJECT search: exact equality via ca_obj_equal.  eps is silently
         ignored (= no meaningful tolerance on arbitrary Ruby objects). */
      result = (ca_size_t) -1;
      (void) query_eps;
      for ( ca_size_t i = 0; i < slab_n; i++ ) {
        if ( mask_in && mask_in[i * slab_mask_stride] ) continue;
        T_LOAD v = *(T_LOAD *)(slab_ptr + i * slab_stride);
        if ( ca_obj_equal(v, query_val) ) { result = i; break; }
      }
    C
    fixlen: <<~C,
      /* CA_FIXLEN search: exact match via memcmp; eps ignored (no scalar
         tolerance on byte blobs). */
      result = (ca_size_t) -1;
      (void) query_eps;
      for ( ca_size_t i = 0; i < slab_n; i++ ) {
        if ( mask_in && mask_in[i * slab_mask_stride] ) continue;
        char *v = slab_ptr + i * slab_stride;
        if ( memcmp(v, query_val, (size_t) ca->bytes) == 0 ) { result = i; break; }
      }
    C
  },
  no_match:     "-1",
  undef_no_match: true,
  mask_self:    :skip,
  runtime_args: %i[eps],
  fallback:     :raise

# search_nearest_ki: per-slice scan returning the position of the slab
# element nearest to query_val.  mask_self: :skip (per-slice mask skip);
# no eps argument (exact distance metric, no fuzzy tolerance).  All-masked
# / all-NaN slab -> no candidate -> UNDEF (S1).
#
# Numeric: minimum of |v - query_val|, both cast to double before
# subtraction (avoids int over/underflow; precision loss above 2^53 is
# acceptable for "nearest").  NaN cells give dist=NaN, never < best_dist,
# so they are skipped.  CA_OBJECT: minimum of query_val.distance(cell)
# compared with `<` (the metric the legacy flat search_nearest used).
# Sole nearest implementation: the no-axis surface routes here via flatten
# + axis 0 (the unification that removed the duplicate code path -- moving
# the object distance metric into _ki let the flat function go).
MkKernel.search :search_nearest,
  source:    MkKernel::ALL_NUMERIC + [:bool, :object],
  output:    :ca_size,
  body:      {
    int: <<~C,
      /* The distance is exact in uint64: a double loses the difference
         between neighbouring int64 values above 2**53. */
      result = (ca_size_t) -1;
      uint64_t best_dist = 0;
      for ( ca_size_t i = 0; i < slab_n; i++ ) {
        if ( mask_in && mask_in[i * slab_mask_stride] ) continue;
        T_LOAD v = *(T_LOAD *)(slab_ptr + i * slab_stride);
        uint64_t dist = ( v >= query_val ) ? (uint64_t) v - (uint64_t) query_val
                                           : (uint64_t) query_val - (uint64_t) v;
        if ( result == (ca_size_t) -1 || dist < best_dist ) { best_dist = dist; result = i; }
      }
      (void) query_eps;  /* unused: search_nearest has no eps semantics */
    C
    float: <<~C,
      result = (ca_size_t) -1;
      double best_dist = INFINITY;
      for ( ca_size_t i = 0; i < slab_n; i++ ) {
        if ( mask_in && mask_in[i * slab_mask_stride] ) continue;
        T_LOAD v = *(T_LOAD *)(slab_ptr + i * slab_stride);
        /* An equal value is at distance 0 even when both are infinite
           (Inf - Inf is NaN); a NaN distance never wins. */
        double dist = ( v == query_val ) ? 0.0 : fabs((double)v - (double)query_val);
        if ( dist != dist ) continue;
        if ( result == (ca_size_t) -1 || dist < best_dist ) { best_dist = dist; result = i; }
      }
      (void) query_eps;  /* unused: search_nearest has no eps semantics */
    C
    object: <<~C,
      /* CA_OBJECT nearest: minimum of query_val.distance(cell), compared
         with `<` (matches the legacy flat proc_nearest_addr_VALUE). */
      /* Nearest needs a metric.  #distance is the protocol the 2.0 flat
         kernel used, back when Numeric#distance was a monkey patch; it
         is an opt-in refinement now, and a refinement does not reach an
         rb_funcall from C -- so a number reaching here answers no more
         than a String does.  Measure a number the way #distance itself
         does, keep #distance for anything that defines a real one, and
         refuse the rest by name rather than let a bare NoMethodError out
         of the loop below. */
      ID nearest_id = rb_intern("distance");
      int nearest_by_distance = rb_respond_to(query_val, nearest_id);
      if ( ! nearest_by_distance && ! rb_obj_is_kind_of(query_val, rb_cNumeric) ) {
        rb_raise(rb_eCADataTypeError,
                 "%s: nearest needs a distance, and %s is neither a "
                 "number nor answers #distance (define one on the stored "
                 "objects, or use search / bsearch for an exact match)",
                 ca_calling_method_name(), rb_obj_classname(query_val));
      }
      result = (ca_size_t) -1;
      VALUE best = Qnil;
      for ( ca_size_t i = 0; i < slab_n; i++ ) {
        if ( mask_in && mask_in[i * slab_mask_stride] ) continue;
        T_LOAD v = *(T_LOAD *)(slab_ptr + i * slab_stride);
        VALUE dist = ca_obj_equal(v, query_val) ? INT2FIX(0)
                   : nearest_by_distance
                   ? rb_funcall(query_val, nearest_id, 1, v)
                   : rb_funcall(rb_funcall(query_val, '-', 1, v),
                                rb_intern("abs"), 0);
        if ( CA_OBJ_ISNAN(dist) ) continue;   /* a NaN is no distance, as in float */
        if ( NIL_P(best) || RTEST(rb_funcall(dist, rb_intern("<"), 1, best)) ) {
          best = dist; result = i;
        }
      }
      (void) query_eps;  /* unused: search_nearest has no eps semantics */
    C
  },
  no_match:  "-1",
  undef_no_match: true,
  mask_self: :skip,
  fallback:  :raise

# ---- *_addr variants (= :view_flat semantics) ----------------------------
#
# Same kernel bodies as bsearch / search / search_nearest, but the result
# (= axis-local position) is transformed to a view-flat (row-major) address
# into self by the dispatcher.  Paired with the *_index family
# (= bsearch / search / search_nearest already returning axis-local
# positions per the dual `_index` / `_addr` API: `_index` for an
# axis-local position, `_addr` for a view-flat one).
#
# Scope: scalar val path only (= case A).  CArray val + broadcast
# path (case B/C) raises NotImpError until extended (= the per-element
# inner loops would need the same outer_off + result * axis_vstride
# transform).
MkKernel.search :bsearch_addr,
  source:    MkKernel::ALL_NUMERIC + [:bool, :object, :fixlen],
  output:    :ca_size,
  body:      {
    int: <<~C,
      result = (ca_size_t) -1;
      if ( ! isnan((double) query_val) ) {
        ca_size_t lo = 0;
        ca_size_t hi = slab_n;
        while ( lo < hi ) {
          ca_size_t mid = lo + (hi - lo) / 2;
          T_LOAD v = *(T_LOAD *)(slab_ptr + mid * slab_stride);
          if ( v < query_val ) lo = mid + 1;
          else if ( v > query_val ) hi = mid;
          else { result = mid; hi = mid; }   /* keep looking left: the first equal cell */
        }
      }
    C
    float: <<~C,
      result = (ca_size_t) -1;
      if ( ! isnan((double) query_val) ) {   /* a NaN query matches nothing */
        ca_size_t lo = 0;
        ca_size_t hi = slab_n;
        while ( lo < hi ) {
          ca_size_t mid = lo + (hi - lo) / 2;
          T_LOAD v = *(T_LOAD *)(slab_ptr + mid * slab_stride);
          int c = CA_FLOAT_ORDER_CMP(v, query_val);
          if ( c < 0 ) lo = mid + 1;
          else if ( c > 0 ) hi = mid;
          else { result = mid; hi = mid; }   /* keep looking left: the first equal cell */
        }
      }
    C
    object: <<~C,
      result = (ca_size_t) -1;
      ca_size_t lo = 0;
      ca_size_t hi = CA_OBJ_ISNAN(query_val) ? 0 : slab_n;   /* NaN matches nothing */
      while ( lo < hi ) {
        ca_size_t mid = lo + (hi - lo) / 2;
        T_LOAD v = *(T_LOAD *)(slab_ptr + mid * slab_stride);
        int c = ca_obj_order_cmp(v, query_val);
        if ( c < 0 ) lo = mid + 1;
        else if ( c > 0 ) hi = mid;
        else { result = mid; hi = mid; }   /* keep looking left: the first equal cell */
      }
    C
    fixlen: <<~C,
      /* CA_FIXLEN bsearch_addr: lexicographic ordering via memcmp. */
      result = (ca_size_t) -1;
      ca_size_t lo = 0;
      ca_size_t hi = slab_n;
      while ( lo < hi ) {
        ca_size_t mid = lo + (hi - lo) / 2;
        char *v = slab_ptr + mid * slab_stride;
        int c = memcmp(v, query_val, (size_t) ca->bytes);
        if ( c < 0 ) lo = mid + 1;
        else if ( c > 0 ) hi = mid;
        else { result = mid; hi = mid; }   /* keep looking left: the first equal cell */
      }
    C
  },
  no_match:  "-1",
  undef_no_match: true,
  mask_self: :raise,
  fallback:  :raise,
  semantics: :view_flat

MkKernel.search :search_addr,
  source:    MkKernel::ALL_NUMERIC + MkKernel::CMPLX_DTYPES + [:bool, :object, :fixlen],
  output:    :ca_size,
  body:      {
    int: <<~C,
      result = (ca_size_t) -1;
      (void) query_eps;
      for ( ca_size_t i = 0; i < slab_n; i++ ) {
        if ( mask_in && mask_in[i * slab_mask_stride] ) continue;
        T_LOAD v = *(T_LOAD *)(slab_ptr + i * slab_stride);
        if ( v == query_val ) { result = i; break; }
      }
    C
    float: <<~C,
      result = (ca_size_t) -1;
      for ( ca_size_t i = 0; i < slab_n; i++ ) {
        if ( mask_in && mask_in[i * slab_mask_stride] ) continue;
        T_LOAD v = *(T_LOAD *)(slab_ptr + i * slab_stride);
        if ( v == query_val || fabs((double)v - (double)query_val) <= query_eps ) { result = i; break; }
      }
    C
    complex: <<~C,
      /* complex: equal, or within query_eps of the query in modulus */
      result = (ca_size_t) -1;
      for ( ca_size_t i = 0; i < slab_n; i++ ) {
        if ( mask_in && mask_in[i * slab_mask_stride] ) continue;
        T_LOAD v = *(T_LOAD *)(slab_ptr + i * slab_stride);
        if ( v == query_val || cabs((ca_u_cmplx128_t)(v - query_val)) <= query_eps ) { result = i; break; }
      }
    C
    object: <<~C,
      result = (ca_size_t) -1;
      (void) query_eps;
      for ( ca_size_t i = 0; i < slab_n; i++ ) {
        if ( mask_in && mask_in[i * slab_mask_stride] ) continue;
        T_LOAD v = *(T_LOAD *)(slab_ptr + i * slab_stride);
        if ( ca_obj_equal(v, query_val) ) { result = i; break; }
      }
    C
    fixlen: <<~C,
      /* CA_FIXLEN search_addr: exact match via memcmp; eps ignored. */
      result = (ca_size_t) -1;
      (void) query_eps;
      for ( ca_size_t i = 0; i < slab_n; i++ ) {
        if ( mask_in && mask_in[i * slab_mask_stride] ) continue;
        char *v = slab_ptr + i * slab_stride;
        if ( memcmp(v, query_val, (size_t) ca->bytes) == 0 ) { result = i; break; }
      }
    C
  },
  no_match:     "-1",
  undef_no_match: true,
  mask_self:    :skip,
  runtime_args: [:eps],
  fallback:     :raise,
  semantics:    :view_flat

MkKernel.search :search_nearest_addr,
  source:    MkKernel::ALL_NUMERIC + [:bool, :object],
  output:    :ca_size,
  body:      {
    int: <<~C,
      /* The distance is exact in uint64: a double loses the difference
         between neighbouring int64 values above 2**53. */
      result = (ca_size_t) -1;
      uint64_t best_dist = 0;
      for ( ca_size_t i = 0; i < slab_n; i++ ) {
        if ( mask_in && mask_in[i * slab_mask_stride] ) continue;
        T_LOAD v = *(T_LOAD *)(slab_ptr + i * slab_stride);
        uint64_t dist = ( v >= query_val ) ? (uint64_t) v - (uint64_t) query_val
                                           : (uint64_t) query_val - (uint64_t) v;
        if ( result == (ca_size_t) -1 || dist < best_dist ) { best_dist = dist; result = i; }
      }
      (void) query_eps;
    C
    float: <<~C,
      result = (ca_size_t) -1;
      double best_dist = INFINITY;
      for ( ca_size_t i = 0; i < slab_n; i++ ) {
        if ( mask_in && mask_in[i * slab_mask_stride] ) continue;
        T_LOAD v = *(T_LOAD *)(slab_ptr + i * slab_stride);
        /* An equal value is at distance 0 even when both are infinite
           (Inf - Inf is NaN); a NaN distance never wins. */
        double dist = ( v == query_val ) ? 0.0 : fabs((double)v - (double)query_val);
        if ( dist != dist ) continue;
        if ( result == (ca_size_t) -1 || dist < best_dist ) { best_dist = dist; result = i; }
      }
      (void) query_eps;
    C
    object: <<~C,
      /* CA_OBJECT nearest (view_flat addr): minimum of
         query_val.distance(cell), compared with `<`. */
      /* Nearest needs a metric.  #distance is the protocol the 2.0 flat
         kernel used, back when Numeric#distance was a monkey patch; it
         is an opt-in refinement now, and a refinement does not reach an
         rb_funcall from C -- so a number reaching here answers no more
         than a String does.  Measure a number the way #distance itself
         does, keep #distance for anything that defines a real one, and
         refuse the rest by name rather than let a bare NoMethodError out
         of the loop below. */
      ID nearest_id = rb_intern("distance");
      int nearest_by_distance = rb_respond_to(query_val, nearest_id);
      if ( ! nearest_by_distance && ! rb_obj_is_kind_of(query_val, rb_cNumeric) ) {
        rb_raise(rb_eCADataTypeError,
                 "%s: nearest needs a distance, and %s is neither a "
                 "number nor answers #distance (define one on the stored "
                 "objects, or use search / bsearch for an exact match)",
                 ca_calling_method_name(), rb_obj_classname(query_val));
      }
      result = (ca_size_t) -1;
      VALUE best = Qnil;
      for ( ca_size_t i = 0; i < slab_n; i++ ) {
        if ( mask_in && mask_in[i * slab_mask_stride] ) continue;
        T_LOAD v = *(T_LOAD *)(slab_ptr + i * slab_stride);
        VALUE dist = ca_obj_equal(v, query_val) ? INT2FIX(0)
                   : nearest_by_distance
                   ? rb_funcall(query_val, nearest_id, 1, v)
                   : rb_funcall(rb_funcall(query_val, '-', 1, v),
                                rb_intern("abs"), 0);
        if ( CA_OBJ_ISNAN(dist) ) continue;   /* a NaN is no distance, as in float */
        if ( NIL_P(best) || RTEST(rb_funcall(dist, rb_intern("<"), 1, best)) ) {
          best = dist; result = i;
        }
      }
      (void) query_eps;
    C
  },
  no_match:  "-1",
  undef_no_match: true,
  mask_self: :skip,
  fallback:  :raise,
  semantics: :view_flat

# ---- LINEAR_INTERP_AXIS (L.1, PROPOSAL_LINEAR_INTERP_AXIS rev2) ----------
#
# Per-axis 1-D linear interpolation family, replacing legacy section /
# section_linear / vectorized_section{,_linear} / fetch_linear_addr{,_*} /
# find_linear_addr_* (8 methods).  Three kernels:
#
#   linear_section_binary -- sorted self + val -> fractional index,
#                            binary-search backend (= legacy `linear_index`
#                            helper, ext/carray_order.c line 1233)
#   linear_section_linear -- self + val -> fractional index, linear-scan
#                            backend (= legacy `linear_index_linear`, line 1491)
#   linear_fetch          -- self + addr (fractional idx) -> interpolated
#                            value (= legacy `fetch_linear_addr`, line 1684)
#
# All three: data_type = CA_FLOAT64 fixed (source: [:f64], output: :f64).
# Integer self is cast in the Ruby wrapper (lib/carray/ordering.rb).
#
# No-match sentinel = NaN.  Scalar return path uses isnan() detection
# (= via the no_match_check: DSL hook added in L.1) to return Qnil.
# Array return path leaves NaN in the output cell (= matches existing
# search family pattern, no mask creation; future work per §2.6).
#
# SLAB API (= MkKernel.search form) chosen per §3.5 Reject: FIBER catalog
# adoption is out of scope.  F.7 phase (Landed 2026-06-07) confirmed SLAB
# verdict for the same kind of early-break + scalar-output kernels.

MkKernel.search :linear_section_binary,
  source:         [:f64],
  output:         :f64,
  no_match:       "NAN",
  no_match_check: "isnan(op[0])",
  mask_self:      :raise,
  body: <<~C,
    result = NAN;
    if ( slab_n <= 1 ) {
      /* A one-point axis has no segment: only the point itself is in
       * range, at 0.  An empty one has nothing in range. */
      if ( slab_n == 1 && query_val == *(ca_u_float64_t *)slab_ptr ) {
        result = 0.0;
      }
    }
    else {
      double y0 = *(ca_u_float64_t *)(slab_ptr + 0 * slab_stride);
      double yn = *(ca_u_float64_t *)(slab_ptr + (slab_n - 1) * slab_stride);
      int ascending = ( yn >= y0 );   /* grid direction (monotonic assumed) */
      ca_size_t x1 = 0;
      int       found = 0;

      /* At or beyond an endpoint -> use the boundary segment.  An exact
       * endpoint yields a valid index (0 or slab_n-1); a query genuinely
       * outside the grid yields an index outside [0, slab_n-1] that the
       * final range check below turns into NaN (no extrapolation).
       * Comparisons are direction-aware so descending grids route
       * interior values into the search below, not into a boundary case. */
      if ( ascending ? (query_val <= y0) : (query_val >= y0) ) {
        x1 = 0; found = 1;
      }
      else if ( ascending ? (query_val >= yn) : (query_val <= yn) ) {
        x1 = slab_n - 2; found = 1;
      }
      else {
        /* equispaced lucky-guess (ratio + bracket test are direction-safe) */
        if ( yn != y0 ) {
          double  gd = (query_val - y0) / (yn - y0) * (double)(slab_n - 1);
          if ( gd >= 0.0 && gd < (double)(slab_n - 1) ) {
            ca_size_t ag = (ca_size_t) gd;
            double yga  = *(ca_u_float64_t *)(slab_ptr + ag * slab_stride);
            double ygb  = *(ca_u_float64_t *)(slab_ptr + (ag + 1) * slab_stride);
            if ( (yga - query_val) * (ygb - query_val) <= 0 ) {
              x1 = ag; found = 1;
            }
          }
        }
        if ( ! found ) {
          /* binary section: the bracket test (ya-q)*(yc-q) <= 0 holds for
           * both ascending and descending grids, so no direction handling
           * is needed here.  The query is guaranteed interior (endpoints
           * handled above), hence the bracket always converges. */
          ca_size_t a = 0, b = slab_n - 1;
          double    ya = y0;
          while ( (b - a) > 1 ) {
            ca_size_t c  = (a + b) / 2;
            double    yc = *(ca_u_float64_t *)(slab_ptr + c * slab_stride);
            if ( (ya - query_val) * (yc - query_val) <= 0 ) { b = c; }
            else { a = c; ya = yc; }
          }
          x1 = a; found = 1;
        }
      }

      if ( found ) {
        double y1 = *(ca_u_float64_t *)(slab_ptr + x1 * slab_stride);
        double y2 = *(ca_u_float64_t *)(slab_ptr + (x1 + 1) * slab_stride);
        double rest = (query_val - y1) / (y2 - y1);
        if ( y2 != 0.0 && fabs(y2 - query_val) / fabs(y2) < DBL_EPSILON * 100 ) {
          result = (double)(x1 + 1);
        }
        else if ( y1 != 0.0 && fabs(y1 - query_val) / fabs(y1) < DBL_EPSILON * 100 ) {
          result = (double) x1;
        }
        else {
          result = rest + (double) x1;
        }
      }

      /* Out of range -> no answer (NaN).  linear_section's codomain is
       * [0, slab_n-1]; an index outside it means the query lies beyond
       * the grid.  Keeps :binary and :linear in agreement and matches
       * linear_fetch's valid range.  Extrapolation, if ever needed, is a
       * future opt-in rather than the default. */
      if ( result < 0.0 || result > (double)(slab_n - 1) ) {
        result = NAN;
      }
    }
  C
  fallback: :raise

MkKernel.search :linear_section_linear,
  source:         [:f64],
  output:         :f64,
  no_match:       "NAN",
  no_match_check: "isnan(op[0])",
  mask_self:      :raise,
  body: <<~C,
    result = NAN;
    if ( slab_n <= 1 ) {
      /* A one-point axis has no segment: only the point itself is in
       * range, at 0.  An empty one has nothing in range. */
      if ( slab_n == 1 && query_val == *(ca_u_float64_t *)slab_ptr ) {
        result = 0.0;
      }
    }
    else {
      ca_size_t x1 = 0;
      int       found = 0;
      for ( ca_size_t k = 0; k < slab_n - 1; k++ ) {
        double yk  = *(ca_u_float64_t *)(slab_ptr + k * slab_stride);
        double yk1 = *(ca_u_float64_t *)(slab_ptr + (k + 1) * slab_stride);
        if ( (query_val - yk) * (query_val - yk1) <= 0 ) {
          x1 = k; found = 1; break;
        }
      }
      if ( found ) {
        double y1 = *(ca_u_float64_t *)(slab_ptr + x1 * slab_stride);
        double y2 = *(ca_u_float64_t *)(slab_ptr + (x1 + 1) * slab_stride);
        result = (query_val - y1) / (y2 - y1) + (double) x1;
      }

      /* Shared family invariant: result is in [0, slab_n-1] or NaN.  The
       * scan above only brackets adjacent pairs, so this never fires for an
       * in-range query; out-of-range queries already left result = NaN.
       * Kept explicit so :binary and :linear share one out-of-range rule. */
      if ( result < 0.0 || result > (double)(slab_n - 1) ) {
        result = NAN;
      }
    }
  C
  fallback: :raise

MkKernel.search :linear_fetch,
  source:         [:f64],
  output:         :f64,
  no_match:       "NAN",
  no_match_check: "isnan(op[0])",
  mask_self:      :raise,
  body: <<~C,
    result = NAN;
    if ( slab_n >= 1 && query_val >= 0.0 && query_val <= (double)(slab_n - 1) ) {
      ca_size_t il = (ca_size_t) floor(query_val);
      ca_size_t iu = (ca_size_t) ceil(query_val);
      double    w  = query_val - floor(query_val);
      double    yl = *(ca_u_float64_t *)(slab_ptr + il * slab_stride);
      double    yu = *(ca_u_float64_t *)(slab_ptr + iu * slab_stride);
      result = yu * w + yl * (1.0 - w);
    }
  C
  fallback: :raise

# ---- P.5b.1: math family (monop / monfunc / binop / moncmp / bincmp) ----
#
# Phase 5b B1: migrate eager math kernel declarations from
# ext/carray_math.rb to mkkernel.rb so a single op definition emits both
# the eager surface (= `rb_ca_<name>` + `ca_<form>_<name>[CA_NTYPE]`
# table) AND, via ca_<form>_dispatch.c which extern-references the
# tables, the lazy (CAMonOp / CABinOp / CAMonCmp / CABinCmp) dispatch
# path.  Calling convention preserved (= ABI unchanged).
#
# PoC: zero (= simplest monop).  Subsequent sub-steps migrate the
# remaining 82 declarations.

MkKernel.monop :zero,
  source: MkKernel::MATH_TYPES,
  expr:   {
    bool:    "(#2) = 0;",
    numeric: "(#2) = 0;",
    complex: "(#2) = 0.0;",
    object:  "(#2) = INT2FIX(0);",
  }

MkKernel.monop :one,
  source: MkKernel::MATH_TYPES,
  expr:   {
    bool:    "(#2) = 1;",
    numeric: "(#2) = 1;",
    complex: "(#2) = 1.0;",
    object:  "(#2) = INT2FIX(1);",
  }

MkKernel.monop :frac,
  source: (MkKernel::ALL_NUMERIC + [:object]),
  expr:   {
    int:     "(#2) = 0;",
    float:   "(#2) = ((#1)>0.0) ? (#1)-floor(#1) : ((#1)<0.0) ? (#1)-ceil(#1) : (#1);",
    object:  '(#2) = rb_funcall((#1), rb_intern("frac"), 0);',
  }

MkKernel.monop :neg,
  source: MkKernel::MATH_NUMERIC + [:object],
  expr:   {
    numeric: "(#2) = -(#1);",
    complex: "(#2) = -(#1);",
    object:  '(#2) = rb_funcall((#1), rb_intern("-@"), 0);',
  }

MkKernel.monop :bit_neg,
  source: (MkKernel::INT_DTYPES + [:bool, :object]),
  expr:   {
    bool:    "(#2) = (#1) ? 0 : 1;",
    int:     "(#2) = ~(#1);",
    object:  '(#2) = rb_funcall((#1), rb_intern("~"), 0);',
  }

MkKernel.alias_monop :"-@", :neg
MkKernel.alias_monop :"~",  :bit_neg

MkKernel.monop :abs_i,
  source: MkKernel::MATH_TYPES,
  expr:   {
    MkKernel::SINT_SMALL_DTYPES => "(#2) = abs(#1);",
    MkKernel::SINT64_DTYPES     => "(#2) = llabs(#1);",
    MkKernel::UINT_DTYPES       => "(#2) = (#1);",
    MkKernel::FLOAT_DTYPES      => "(#2) = fabs((float64_t)#1);",
    [:cmplx64]                  => "(#2) = cabsf(#1);",
    [:cmplx128]                 => "(#2) = cabs(#1);",
    [:object]                   => '(#2) = rb_funcall((#1), rb_intern("abs"), 0);',
  }

# abs: data_type-changing monop (the framework-piece test customer for monop
# Hash output form).  numeric input -> preserve data_type (= int/float abs),
# complex input -> the real component width of that complex data_type
# (= magnitude is real, and a cmplx64 magnitude is a float32 just as
# `.real` and `.imag` are).  Replaces the hand-
# written rb_ca_abs / rb_ca_abs_bang in ext/carray_math.c.  Object data_type
# kept on abs_i (= bind: false on object would need a different output
# rule; deferred).  The abs_i monop above remains the primary kernel for
# Ruby surface that needs cmplx-in/cmplx-out magnitude-with-imag-zero
# (= used by .real chain composition); abs is the user-facing op that
# returns the real-valued magnitude entity.
MkKernel.monop :abs,
  source: MkKernel::ALL_NUMERIC + MkKernel::CMPLX_DTYPES + [:object],
  output: { numeric: :preserve, complex: :real_of_source, object: :preserve },
  expr:   {
    [:object]                   => '(#2) = rb_funcall((#1), rb_intern("abs"), 0);',
    MkKernel::SINT_SMALL_DTYPES => "(#2) = abs(#1);",
    MkKernel::SINT64_DTYPES     => "(#2) = llabs(#1);",
    MkKernel::UINT_DTYPES       => "(#2) = (#1);",
    MkKernel::FLOAT_DTYPES      => "(#2) = fabs(#1);",
    # complex -> the real magnitude, at that complex type's own width
    [:cmplx64]                  => "(#2) = cabsf(#1);",
    [:cmplx128]                 => "(#2) = cabs(#1);",
  }

# abs2: squared magnitude.  For real x this is x*x (identical to :square
# on real inputs); for complex z it is creal(z)^2 + cimag(z)^2 without
# the cabs() sqrt.  Provided as a first-class primitive so that code
# working over either real or complex arrays can use the same idiom, and
# so that "distance squared" style expressions (Mandelbrot escape,
# optics, signal processing) do not pay for a sqrt they immediately
# square away.
#
# Output data_type follows :abs: numeric preserved, complex demoted to
# its own real component width.
MkKernel.monop :abs2,
  source: MkKernel::ALL_NUMERIC + MkKernel::CMPLX_DTYPES,
  output: { numeric: :preserve, complex: :real_of_source },
  expr:   {
    numeric: "(#2) = (#1) * (#1);",
  }.merge(MkKernel.cmplx_widths(
    "{ <t> _r = creal<f>(#1); <t> _i = cimag<f>(#1); (#2) = _r * _r + _i * _i; }"))

MkKernel.monop :conj,
  source: MkKernel::MATH_NUMERIC + [:object],
  expr:   {
    numeric: "(#2) = (#1);",
    object:  '(#2) = rb_funcall((#1), rb_intern("conj"), 0);',
  }.merge(MkKernel.cmplx_widths("(#2) = conj<f>(#1);"))

# arg: data_type-changing monop — phase angle of the complex plane.
# Mathematically `arg(z)` for z = re + im*i is `atan2(im, re)` in
# (-pi, pi].  Real inputs are treated as z = x + 0i, so:
#   x > 0 -> 0
#   x < 0 -> pi
#   x = 0 -> 0 (carg convention; -0.0 gives pi via standard carg)
# Replaces the hand-written rb_ca_arg in ext/carray_numeric.c (which
# was f64-only, float-or-complex parent, also computed `carg`).
#
# Output data_type keeps the width the input carries its real values in:
# a float stays that float, a complex demotes to its own real component
# width (cmplx64 -> f32, cmplx128 -> f64).  Integers are the exception
# and go to f64, because pi does not fit any integer slot — preserving
# the int data_type would silently truncate `arg(-1) = pi` to 3.
#
# 3.0 breaking (vs hand-written rb_ca_arg):
#   - integer input is now accepted (was a raise).  Returns f64
#     0 / pi by sign via carg semantics.
# sign: element-wise sign (signum) function — mathematically correct
# across all numeric data_types, including complex.  Replaces the
# multi-pass Ruby `def sign` in lib/carray/math.rb which:
#   - did 3-4 passes (zero + lt(0) + gt(0) + is_nan masks)
#   - was incorrect for complex (treated `z < 0` as scalar order, which
#     is undefined for the complex field)
#
# Semantics (mathematical signum):
#   signed int   x > 0 -> 1, x < 0 -> -1, x == 0 -> 0
#   unsigned int x > 0 -> 1,             x == 0 -> 0   (no negatives)
#   bool         true -> 1, false -> 0
#   float        +Inf -> 1, -Inf -> -1, NaN -> NaN, otherwise like int
#   complex      z == 0 -> 0, otherwise z / |z|  (unit vector on
#                                                 the unit circle)
#
# Output data_type preserves the input data_type for all source kinds (= a
# single CArray of the same type holds the result; for complex the
# unit-vector lives in the same complex slot).
MkKernel.monop :sign,
  source: [:bool] + MkKernel::ALL_NUMERIC + MkKernel::CMPLX_DTYPES,
  expr:   {
    bool:                          "(#2) = (#1) ? 1 : 0;",
    MkKernel::UINT_DTYPES       => "(#2) = ((#1) > 0) ? 1 : 0;",
    MkKernel::SINT_DTYPES       => "(#2) = ((#1) > 0) - ((#1) < 0);",
    MkKernel::FLOAT_DTYPES      => "(#2) = isnan(#1) ? (#1) : (((#1) > 0) - ((#1) < 0));",
  }.merge(MkKernel.cmplx_widths(
    "{ <t> _m = cabs<f>(#1); (#2) = (_m == 0) ? 0 : ((#1) / _m); }"))

MkKernel.monop :arg,
  source: MkKernel::ALL_NUMERIC + MkKernel::CMPLX_DTYPES,
  output: { int: :f64, float: :preserve, complex: :real_of_source },
  expr:   {
    numeric: "(#2) = carg((cmplx128_t)(#1));",
  }.merge(MkKernel.cmplx_widths("(#2) = carg<f>(#1);"))

# imag_i: data_type-preserving kernel that places the imag part in the
# slot (= cimag for complex stores into the real component since cmplx
# assignment from a double zeros the imag; 0 for non-complex).  Used as
# the first node in the lazy `.imag` chain: numeric returns all-zero,
# complex returns CAMonOp(imag_i) -> CAMonOp(cast_<float>) producing
# the original imaginary as a float array.  Same pattern as abs_i;
# higher-level `.imag` Ruby method (lib/carray/math.rb) keeps the eager
# CAField path for entity parents and uses CAMonOp chains for lazy.
MkKernel.monop :imag_i,
  source: MkKernel::MATH_NUMERIC + [:object],
  expr:   {
    numeric: "(#2) = 0;",
    object:  '(#2) = rb_funcall((#1), rb_intern("imaginary"), 0);',
  }.merge(MkKernel.cmplx_widths("(#2) = cimag<f>(#1);"))

# real_i: each cell's `real`, for an object array (a numeric or complex
# array's real part is a view of it, which CArray#real returns instead).
MkKernel.monop :real_i,
  source: [:object],
  expr:   {
    object:  '(#2) = rb_funcall((#1), rb_intern("real"), 0);',
  }

# arg_i: data_type-preserving kernel that writes the complex argument
# (phase angle) into the slot.  For complex input, cassignment from a
# double zeros the imag, so cimag stays 0 (same trick as abs_i / imag_i);
# a chain cast_<float> node then extracts the real part.  For float
# input, the value is written directly.  Used as the first node in the
# lazy `.arg` chain (lib/carray/lazy.rb).
#
# The public data_type-changing `arg` kernel above stays for the eager
# path via rb_ca_call_monop_typed; arg_i is the lazy substrate variant
# that fits CAMonOp's cast-before invariant.
MkKernel.monop :arg_i,
  source: MkKernel::FLOAT_DTYPES + MkKernel::CMPLX_DTYPES,
  expr:   {
    # A real cell's argument is 0, pi or NaN.  Taken in double and rounded,
    # as the eager arg does; cargf returns pi one ulp low.
    [:f32]      => "(#2) = carg((cmplx128_t)(#1));",
    [:f64]      => "(#2) = carg((cmplx128_t)(#1));",
    [:cmplx64]  => "(#2) = cargf(#1);",
    [:cmplx128] => "(#2) = carg(#1);",
  }

MkKernel.monop :not,
  source: [:bool, :object],
  expr:   {
    bool:   "(#2) = (#1) ? 0 : 1;",
    object: "(#2) = (RTEST(#1)) ? Qfalse : Qtrue;",
  }

# ---- monfunc: float-family kernels with automatic integer auto-cast --

MkKernel.monfunc :rad,
  source: MkKernel::FLOAT_DTYPES + [:object],
  expr:   {
    float:  "(#2) = (0.0174532925199433*(#1));",
    object: MkKernel.obj_float_math("0.0174532925199433 * (<v>)", "rad"),
  }

MkKernel.monfunc :deg,
  source: MkKernel::FLOAT_DTYPES + [:object],
  expr:   {
    float:  "(#2) = (57.2957795130823*(#1));",
    object: MkKernel.obj_float_math("57.2957795130823 * (<v>)", "deg"),
  }

MkKernel.monfunc :ceil,
  source: MkKernel::ALL_NUMERIC + [:object],
  expr:   {
    int:    "(#2) = (#1);",
    float:  "(#2) = ceil(#1);",
    object: '(#2) = rb_funcall((#1), rb_intern("ceil"), 0);',
  }

MkKernel.monfunc :floor,
  source: MkKernel::ALL_NUMERIC + [:object],
  expr:   {
    int:    "(#2) = (#1);",
    float:  "(#2) = floor(#1);",
    object: '(#2) = rb_funcall((#1), rb_intern("floor"), 0);',
  }

# round: the Ruby methods `round(ndigits)` / `round!(ndigits)` are defined in
# carray_round.c on top of this kernel, so none is registered here.
MkKernel.monfunc :round,
  bind: false,
  bang: false,
  source: MkKernel::ALL_NUMERIC + [:object],
  expr:   {
    int:    "(#2) = (#1);",
    # Half away from zero, as Float#round.  floor(x + 0.5) would round in
    # the addition: 0.49999999999999994 + 0.5 is 1.0.
    float:  "(#2) = round(#1);",
    object: '(#2) = rb_funcall((#1), rb_intern("round"), 0);',
  }

MkKernel.monfunc :rcp,
  source: MkKernel::MATH_NUMERIC + [:object],
  expr:   {
    MkKernel::UINT_DTYPES => "if ((#1)==0) {ca_zerodiv();}; (#2) = 1/(#1);",
    # 1 / x floored: 1 for 1, -1 for every negative x, 0 otherwise.
    int:     "if ((#1)==0) {ca_zerodiv();}; (#2) = ((#1)==1) ? 1 : ((#1) < 0) ? -1 : 0;",
    float:   "(#2) = 1/(#1);",
    [:cmplx64]  => "(#2) = op_crcp_cmplx64(#1);",
    [:cmplx128] => "(#2) = 1/(#1);",
    object:  '(#2) = rb_funcall(INT2NUM(1), rb_intern("/"), 1, (#1));',
  }

# ---- transcendental family: float + complex + object via OBJ_FLOAT_MATH

{
  sqrt:  "sqrt",
  exp:   "exp",
  sin:   "sin",
  cos:   "cos",
  tan:   "tan",
  asin:  "asin",
  acos:  "acos",
  atan:  "atan",
}.each do |op, c_fn|
  MkKernel.monfunc op,
    source: MkKernel::FLOAT_DTYPES + MkKernel::CMPLX_DTYPES + [:object],
    expr:   {
      object:  MkKernel.obj_float_math("#{c_fn}(<v>)", c_fn),
    }.merge(MkKernel.float_widths("(#2) = #{c_fn}<f>(#1);"))
     .merge(MkKernel.cmplx_widths("(#2) = c#{c_fn}<f>(#1);"))
end

# log is the one member of the family whose complex form cancels, so it
# does not follow the others onto `clogf`.  The real part of `clog(z)` is
# `log|z|`, which vanishes on the unit circle; computing |z| at the
# operand's width rounds away everything the logarithm then needs, and
# the answer comes back with a relative error near 400 instead of 1e-7.
# The complex branch therefore stays on the double-taking `clog`, the way
# `*` and `/` do -- see ca_op_cmplx64.h.  Real `log` has no such step:
# its operand is the argument itself, and `logf` measures at one float
# epsilon right through x = 1.
MkKernel.monfunc :log,
  source: MkKernel::FLOAT_DTYPES + MkKernel::CMPLX_DTYPES + [:object],
  expr:   {
    complex: "(#2) = clog(#1);",
    object:  MkKernel.obj_float_math("log(<v>)", "log"),
  }.merge(MkKernel.float_widths("(#2) = log<f>(#1);"))

# exp2 special case: complex variant uses cpow(2, x), not cexp2 (which
# isn't standardized in C99/POSIX).
MkKernel.monfunc :exp2,
  source: MkKernel::FLOAT_DTYPES + MkKernel::CMPLX_DTYPES + [:object],
  expr:   {
    # cpow(a, z) is cexp(z * clog(a)), so it inherits clog's cancellation
    # and stays on the double-taking form for both complex data_types.
    complex: "(#2) = cpow(2, (#1));",
    object:  MkKernel.obj_float_math("exp2(<v>)", "exp2"),
  }.merge(MkKernel.float_widths("(#2) = exp2<f>(#1);"))

# log10, log2, logb: no complex variant in the original mkmath emit
{
  log10: "log10",
  log2:  "log2",
  logb:  "logb",
}.each do |op, c_fn|
  MkKernel.monfunc op,
    source: MkKernel::FLOAT_DTYPES + [:object],
    expr:   {
      object: MkKernel.obj_float_math("#{c_fn}(<v>)", c_fn),
    }.merge(MkKernel.float_widths("(#2) = #{c_fn}<f>(#1);"))
end

# exp10: special object expr (= bypass OBJ_FLOAT_MATH for the
# non-numeric branch which uses INT2NUM(10) ** arg).
MkKernel.monfunc :exp10,
  source: MkKernel::FLOAT_DTYPES + MkKernel::CMPLX_DTYPES + [:object],
  expr:   {
    object:  <<~SNIPPET,
      {
        VALUE _obj_arg = (#1);
        if (RB_FLOAT_TYPE_P(_obj_arg) || RB_INTEGER_TYPE_P(_obj_arg) || RB_TYPE_P(_obj_arg, T_RATIONAL)) {
          (#2) = DBL2NUM(pow(10, NUM2DBL(_obj_arg)));
        } else {
          (#2) = rb_funcall(INT2NUM(10), rb_intern("**"), 1, _obj_arg);
        }
      }
    SNIPPET
    complex: "(#2) = cpow(10, (#1));",   # see exp2 on why cpow stays wide
  }.merge(MkKernel.float_widths("(#2) = pow<f>(10, (#1));"))

# Hyperbolic family: float uses the real-typed C function, complex uses
# the C99 `c`-prefixed one.  Passing a `double _Complex` to `sinh(double)`
# discards the imaginary part, so the complex branch must not share the
# real-typed name.
{
  sinh:  "sinh",
  cosh:  "cosh",
  tanh:  "tanh",
  asinh: "asinh",
  acosh: "acosh",
  atanh: "atanh",
}.each do |op, c_fn|
  MkKernel.monfunc op,
    source: MkKernel::FLOAT_DTYPES + MkKernel::CMPLX_DTYPES + [:object],
    expr:   {
      object:  MkKernel.obj_float_math("#{c_fn}(<v>)", c_fn),
    }.merge(MkKernel.float_widths("(#2) = #{c_fn}<f>(#1);"))
     .merge(MkKernel.cmplx_widths("(#2) = c#{c_fn}<f>(#1);"))
end

# ---- M.1 (PyTorch alignment): additional monfunc / monop ------------------

# expm1, log1p: float + object only (C99 doesn't standardise complex
# variants).  Widening monfunc — integer input auto-casts to f64.
# CAMath.expm1 / log1p are defined in lib/carray/math.rb instead: Ruby's
# Math has neither, so the generated front-end could not take a Numeric.
{
  expm1: "expm1",
  log1p: "log1p",
}.each do |op, c_fn|
  MkKernel.monfunc op, cmath: false,
    source: MkKernel::FLOAT_DTYPES + [:object],
    expr:   {
      object: MkKernel.obj_float_math("#{c_fn}(<v>)", c_fn),
    }.merge(MkKernel.float_widths("(#2) = #{c_fn}<f>(#1);"))
end

# rsqrt: 1 / sqrt(x).  float + complex + object (complex via 1.0 / csqrt).
MkKernel.monfunc :rsqrt,
  source: MkKernel::FLOAT_DTYPES + MkKernel::CMPLX_DTYPES + [:object],
  expr:   {
    object:  MkKernel.obj_float_math("1.0 / sqrt(<v>)", "rsqrt"),
  }.merge(MkKernel.float_widths("(#2) = ((<t>)1.0) / sqrt<f>(#1);"))
   .merge(MkKernel.cmplx_widths("(#2) = ((<t>)1.0) / csqrt<f>(#1);"))

# trunc: toward-zero rounding.  Preserve-data_type form like ceil / floor /
# round — int branch is identity, float branch uses C99 trunc, object
# delegates to #truncate (Ruby's standard name).
MkKernel.monfunc :trunc,
  source: MkKernel::ALL_NUMERIC + [:object],
  expr:   {
    int:    "(#2) = (#1);",
    float:  "(#2) = trunc(#1);",
    object: '(#2) = rb_funcall((#1), rb_intern("truncate"), 0);',
  }

# square: x * x.  Preserve-data_type monop, all numeric (including
# complex which has natural * semantics).
MkKernel.monop :square,
  source: MkKernel::MATH_NUMERIC + [:object],
  expr:   {
    numeric: "(#2) = (#1) * (#1);",
    complex: "(#2) = (#1) * (#1);",
    object:  '(#2) = rb_funcall((#1), rb_intern("*"), 1, (#1));',
  }

# ---- M.4: angle normalisation migration from carray_mathfunc.c -----------
#
# deg_360 / deg_180 / rad_2pi / rad_pi: fold an angle into a half-open
# canonical range.  These were hand-written in ext/carray_mathfunc.c
# with f64-forced input/output via ca_call_cfunc_1_1; the mkkernel form
# preserves the same numeric behaviour but rides the lazy substrate +
# kernel_iterator engine.  Widening monfunc: integer input auto-casts
# to f64, float input preserves data type.

# deg_360: fold into [0, 360).  Use double-typed local for the fold
# computation regardless of input precision (matches legacy hand-written
# semantic; f32 input widens to double via assignment).
MkKernel.monfunc :deg_360,
  source: MkKernel::FLOAT_DTYPES + [:object],
  expr:   {
    float:  <<~C,
      {
        double _fa = (double)(#1) / 360.0;
        (#2) = (_fa - floor(_fa)) * 360.0;
        if ( (#2) >= 360.0 ) (#2) = 0.0;     /* a tiny negative rounds to the top */
      }
    C
    object: <<~SNIPPET,
      {
        VALUE _obj_arg = (#1);
        if (RB_FLOAT_TYPE_P(_obj_arg) || RB_INTEGER_TYPE_P(_obj_arg) || RB_TYPE_P(_obj_arg, T_RATIONAL)) {
          double _fa = NUM2DBL(_obj_arg) / 360.0;
          double _r = (_fa - floor(_fa)) * 360.0;
          (#2) = DBL2NUM(_r >= 360.0 ? 0.0 : _r);
        } else {
          (#2) = rb_funcall(_obj_arg, rb_intern("deg_360"), 0);
        }
      }
    SNIPPET
  }

# deg_180: fold into (-180, 180].  Preserves trailing `if (b <= -180)
# b += 360` guard from the legacy implementation.
MkKernel.monfunc :deg_180,
  source: MkKernel::FLOAT_DTYPES + [:object],
  expr:   {
    float:  <<~C,
      {
        double _a = (double)(#1);
        double _fa = (_a + 180.0) / 360.0;
        double _b = (_a >= 0)
                      ? (_fa - floor(_fa)) * 360.0 - 180.0
                      : (_fa - ceil(_fa))  * 360.0 - 180.0;
        if (_b <= -180.0) _b += 360.0;
        (#2) = _b;
      }
    C
    object: <<~SNIPPET,
      {
        VALUE _obj_arg = (#1);
        if (RB_FLOAT_TYPE_P(_obj_arg) || RB_INTEGER_TYPE_P(_obj_arg) || RB_TYPE_P(_obj_arg, T_RATIONAL)) {
          double _a = NUM2DBL(_obj_arg);
          double _fa = (_a + 180.0) / 360.0;
          double _b = (_a >= 0) ? (_fa - floor(_fa)) * 360.0 - 180.0
                                : (_fa - ceil(_fa))  * 360.0 - 180.0;
          if (_b <= -180.0) _b += 360.0;
          (#2) = DBL2NUM(_b);
        } else {
          (#2) = rb_funcall(_obj_arg, rb_intern("deg_180"), 0);
        }
      }
    SNIPPET
  }

# rad_2pi: fold into [0, 2pi).
MkKernel.monfunc :rad_2pi,
  source: MkKernel::FLOAT_DTYPES + [:object],
  expr:   {
    float:  <<~C,
      {
        double _two_pi = 2.0 * M_PI;
        double _fa = (double)(#1) / _two_pi;
        (#2) = (_fa - floor(_fa)) * _two_pi;
        if ( (#2) >= _two_pi ) (#2) = 0.0;   /* a tiny negative rounds to the top */
      }
    C
    object: <<~SNIPPET,
      {
        VALUE _obj_arg = (#1);
        if (RB_FLOAT_TYPE_P(_obj_arg) || RB_INTEGER_TYPE_P(_obj_arg) || RB_TYPE_P(_obj_arg, T_RATIONAL)) {
          double _two_pi = 2.0 * M_PI;
          double _fa = NUM2DBL(_obj_arg) / _two_pi;
          double _r = (_fa - floor(_fa)) * _two_pi;
          (#2) = DBL2NUM(_r >= _two_pi ? 0.0 : _r);
        } else {
          (#2) = rb_funcall(_obj_arg, rb_intern("rad_2pi"), 0);
        }
      }
    SNIPPET
  }

# rad_pi: fold into [-pi, pi).
MkKernel.monfunc :rad_pi,
  source: MkKernel::FLOAT_DTYPES + [:object],
  expr:   {
    float:  <<~C,
      {
        double _two_pi = 2.0 * M_PI;
        double _a = (double)(#1);
        double _fa = (_a + M_PI) / _two_pi;
        double _b = (_a >= 0)
                      ? (_fa - floor(_fa)) * _two_pi - M_PI
                      : (_fa - ceil(_fa))  * _two_pi - M_PI;
        if (_b <= -M_PI) _b += _two_pi;
        (#2) = _b;
      }
    C
    object: <<~SNIPPET,
      {
        VALUE _obj_arg = (#1);
        if (RB_FLOAT_TYPE_P(_obj_arg) || RB_INTEGER_TYPE_P(_obj_arg) || RB_TYPE_P(_obj_arg, T_RATIONAL)) {
          double _two_pi = 2.0 * M_PI;
          double _a = NUM2DBL(_obj_arg);
          double _fa = (_a + M_PI) / _two_pi;
          double _b = (_a >= 0) ? (_fa - floor(_fa)) * _two_pi - M_PI
                                : (_fa - ceil(_fa))  * _two_pi - M_PI;
          if (_b <= -M_PI) _b += _two_pi;
          (#2) = DBL2NUM(_b);
        } else {
          (#2) = rb_funcall(_obj_arg, rb_intern("rad_pi"), 0);
        }
      }
    SNIPPET
  }

# ---- P.5b.3: binop family --------------------------------------------------

# Pair-wise max / min — two flavours:
#
#   pmax / pmin      CArray legacy names (kept for backwards compat),
#                    NaN-skip semantics, as C99 fmax / fmin.
#   maximum / minimum  NaN-propagate semantics: if either operand is
#                    NaN the result is NaN.  Distinct kernel — cannot be
#                    aliased onto pmax.
#
# Integer branches are identical across all three (no NaN).  The float
# and object branches differ: pmax / pmin let a NaN lose (an object cell's
# Float NaN included), maximum / minimum let it win.  In both flavours, of
# two zeros the max is +0 and the min is -0 in either order.  C's fmax /
# fmin leave that choice to the library (glibc and macOS answer
# differently), so the float branch does not call them.  The sign of a
# zero is read with copysign(1, x) rather than signbit(x): GCC does not
# vectorize signbit on a double, which left the float64 kernels 17x
# slower than float32.  NaN is handled before, so copysign never sees one.
MkKernel.binop :pmax,
  source: MkKernel::ALL_NUMERIC + [:object],
  expr:   {
    int:    "(#3) = (#1) > (#2) ? (#1) : (#2);",
    object: '(#3) = ca_obj_extremum_replaces((#2), (#1), rb_intern(">")) ? (#2) : (#1);',
  }.merge(MkKernel.float_widths("(#3) = isnan(#1) ? (#2) : isnan(#2) ? (#1) : ((#1) > (#2) || ((#1) == (#2) && copysign<f>(1, (#1)) > 0)) ? (#1) : (#2);"))

MkKernel.binop :pmin,
  source: MkKernel::ALL_NUMERIC + [:object],
  expr:   {
    int:    "(#3) = (#1) < (#2) ? (#1) : (#2);",
    object: '(#3) = ca_obj_extremum_replaces((#2), (#1), rb_intern("<")) ? (#2) : (#1);',
  }.merge(MkKernel.float_widths("(#3) = isnan(#1) ? (#2) : isnan(#2) ? (#1) : ((#1) < (#2) || ((#1) == (#2) && copysign<f>(1, (#1)) < 0)) ? (#1) : (#2);"))

# NaN-propagate variants.  Float
# branch tests both operands for NaN and short-circuits to NaN; non-
# float branches reuse the comparison form.  Of two zeros, maximum is +0
# and minimum is -0 in either order: a bare comparison would answer with
# whichever came second.
MkKernel.binop :maximum,
  source: MkKernel::ALL_NUMERIC + [:object],
  expr:   {
    int:    "(#3) = (#1) > (#2) ? (#1) : (#2);",
    object: '(#3) = CA_OBJ_ISNAN(#1) ? (#1) : CA_OBJ_ISNAN(#2) ? (#2) : ca_obj_cmp((#2), (#1)) > 0 ? (#2) : (#1);',
  }.merge(MkKernel.float_widths("(#3) = isnan(#1) ? (#1) : isnan(#2) ? (#2) : ((#1) > (#2) || ((#1) == (#2) && copysign<f>(1, (#1)) > 0)) ? (#1) : (#2);"))

MkKernel.binop :minimum,
  source: MkKernel::ALL_NUMERIC + [:object],
  expr:   {
    int:    "(#3) = (#1) < (#2) ? (#1) : (#2);",
    object: '(#3) = CA_OBJ_ISNAN(#1) ? (#1) : CA_OBJ_ISNAN(#2) ? (#2) : ca_obj_cmp((#2), (#1)) < 0 ? (#2) : (#1);',
  }.merge(MkKernel.float_widths("(#3) = isnan(#1) ? (#1) : isnan(#2) ? (#2) : ((#1) < (#2) || ((#1) == (#2) && copysign<f>(1, (#1)) < 0)) ? (#1) : (#2);"))

# + and - work on the parts independently, so one generic expression
# covers every numeric data_type at any width.
{
  add: ["+", "+"],
  sub: ["-", "-"],
}.each do |name, (op, c_op)|
  MkKernel.binop name,
    op:     op,
    source: MkKernel::MATH_NUMERIC + [:object],
    expr:   {
      numeric: "(#3) = (#1) #{c_op} (#2);",
      complex: "(#3) = (#1) #{c_op} (#2);",
      object:  %{(#3) = rb_funcall((#1), rb_intern("#{op}"), 1, (#2));},
    }
end

# * does not: a complex product subtracts two products of the parts, and
# that subtraction cancels.  A cmplx64 gets it in double, where there are
# bits left underneath -- see ca_op_cmplx64.h.  Unlike the divide this
# costs speed rather than saving it, and is paid for the accuracy alone.
MkKernel.binop :mul,
  op:     "*",
  source: MkKernel::MATH_NUMERIC + [:object],
  expr:   {
    numeric:     "(#3) = (#1) * (#2);",
    [:cmplx64]  => "(#3) = op_cmul_cmplx64((#1), (#2));",
    [:cmplx128] => "(#3) = (#1) * (#2);",
    object:      '(#3) = rb_funcall((#1), rb_intern("*"), 1, (#2));',
  }

# div: `/`.  Integer division floors toward -inf (= Ruby `Integer#/` and
# NumPy `floor_divide`), so that `(a / b) * b + a % b == a` holds for
# every sign combination.  C's `/` truncates toward zero, so the signed
# lanes correct the quotient by one when the division is inexact and the
# operands have opposite signs.  Unsigned operands can never disagree in
# sign, so they keep the bare C form.  Float `/` is true division and is
# unchanged (matching Ruby `Float#/`); the identity above therefore holds
# for integers only, exactly as in Ruby.
#
# A signed divisor of -1 is taken apart from C's `/`: MIN / -1 does not
# fit, and the hardware's answer to it differs (x86 traps, ARM returns
# MIN).  The quotient is the negation wrapped like any other overflow, so
# MIN / -1 is MIN and MIN % -1 is 0 on every machine.
MkKernel.binop :div,
  op:     "/",
  source: MkKernel::MATH_NUMERIC + [:object],
  expr:   {
    MkKernel::UINT_DTYPES => "if ((#2)==0) {ca_zerodiv();}; (#3) = (#1) / (#2);",
    int:     %{
      if ((#2)==0) {ca_zerodiv();};
      if ((#2)==-1) { (#3) = (<type>) (0 - (uint64_t) (#1)); }
      else {
        <type> _q = (#1) / (#2);
        if ( (#1) % (#2) != 0 && (((#1) < 0) != ((#2) < 0)) ) { _q -= 1; }
        (#3) = _q;
      }
    },
    float:   "(#3) = (#1) / (#2);",
    # A cmplx64 divide is computed in double and rounded once: see
    # ca_op_cmplx64.h for why that is both faster and correctly rounded,
    # and how Annex G survives it.  cmplx128 has no wider type to
    # borrow, so it stays on the compiler's helper.
    [:cmplx64]  => "(#3) = op_cdiv_cmplx64((#1), (#2));",
    [:cmplx128] => "(#3) = (#1) / (#2);",
    object:  '(#3) = rb_funcall((#1), rb_intern("/"), 1, (#2));',
  }

# quo_i (op:nil but registered as method "quo_i" via its name; rb_define
# emits "<name>!" only when op==nil, so we keep "quo_i" callable by
# setting op = "quo_i" explicitly).  Source: OBJ_TYPES only.
MkKernel.binop :quo_i,
  op:     "quo_i",
  source: [:object],
  expr:   {
    object: '(#3) = rb_funcall((#1), rb_intern("quo"), 1, (#2));',
  }

# rcp_mul: `a.rcp_mul(b)` is `b / a`, and divides as `/` does.
MkKernel.binop :rcp_mul,
  op:     "rcp_mul",
  source: MkKernel::MATH_NUMERIC + [:object],
  expr:   {
    MkKernel::UINT_DTYPES => "if ((#1)==0) {ca_zerodiv();}; (#3) = (#2) / (#1);",
    int:     %{
      if ((#1)==0) {ca_zerodiv();};
      if ((#1)==-1) { (#3) = (<type>) (0 - (uint64_t) (#2)); }
      else {
        <type> _q = (#2) / (#1);
        if ( (#2) % (#1) != 0 && (((#2) < 0) != ((#1) < 0)) ) { _q -= 1; }
        (#3) = _q;
      }
    },
    float:   "(#3) = (#2) / (#1);",
    [:cmplx64]  => "(#3) = op_cdiv_cmplx64((#2), (#1));",
    [:cmplx128] => "(#3) = (#2) / (#1);",
    object:  '(#3) = rb_funcall((#2), rb_intern("/"), 1, (#1));',
  }

# mod: `%`.  Floored modulo -- the result carries the sign of the divisor
# (= Ruby `%` and NumPy `np.mod`), and pairs with the floored `/` above.
# C's `%` and `fmod` carry the sign of the dividend instead, so the signed
# lanes add the divisor back when the remainder is non-zero and disagrees
# in sign with it.  A zero remainder is given the divisor's sign so the
# rule holds without exception (float only; integers have no signed zero).
# Unsigned operands already satisfy the rule.  The truncating form stays
# available as `fmod`.
MkKernel.binop :mod,
  op:     "%",
  source: MkKernel::ALL_NUMERIC + [:object],
  expr:   {
    MkKernel::UINT_DTYPES => "if ((#2)==0) {ca_zerodiv();}; (#3) = (#1) % (#2);",
    int:    %{
      if ((#2)==0) {ca_zerodiv();};
      if ((#2)==-1) { (#3) = 0; }
      else {
        <type> _r = (#1) % (#2);
        if ( _r != 0 && ((_r < 0) != ((#2) < 0)) ) { _r += (#2); }
        (#3) = _r;
      }
    },
    float:  %{
      {
        <type> _r = fmod((#1), (#2));
        if ( _r != 0 ) {
          if ( (_r < 0) != ((#2) < 0) ) { _r += (#2); }
        }
        else { _r = copysign((<type>) 0, (#2)); }
        (#3) = _r;
      }
    },
    object: '(#3) = rb_funcall((#1), rb_intern("%"), 1, (#2));',
  }

# fmod: the truncating counterpart of `%` -- the remainder carries the
# sign of the dividend, as C's `fmod` and `%` do.  Defined over integers
# too (`%` no longer reaches that form since it floors), where it is C's
# `%` with the same zero-divisor guard.  Ruby's `Numeric#remainder` is
# this same operation, so the object lane delegates to it and keeps the
# element's class (an Integer stays an Integer).
MkKernel.binop :fmod,
  source: MkKernel::ALL_NUMERIC + [:object],
  expr:   {
    MkKernel::UINT_DTYPES => "if ((#2)==0) {ca_zerodiv();}; (#3) = (#1) % (#2);",
    int:    "if ((#2)==0) {ca_zerodiv();}; (#3) = ((#2)==-1) ? 0 : (#1) % (#2);",
    object: '(#3) = rb_funcall((#1), rb_intern("remainder"), 1, (#2));',
  }.merge(MkKernel.float_widths("(#3) = fmod<f>((#1), (#2));"))

MkKernel.binop :bit_and_i,
  op:     "&",
  kleene: :and,
  source: MkKernel::INT_DTYPES + [:bool, :object],
  expr:   {
    bool:   "(#3) = (#1) & (#2);",
    int:    "(#3) = (#1) & (#2);",
    object: '(#3) = rb_funcall((#1), rb_intern("&"), 1, (#2));',
  }

MkKernel.binop :bit_or_i,
  op:     "|",
  kleene: :or,
  source: MkKernel::INT_DTYPES + [:bool, :object],
  expr:   {
    # 0 / 1 even when a side is a masked cell: its byte is not defined, and
    # an OR that Kleene resolves to true keeps the value written here.
    bool:   "(#3) = ((#1) | (#2)) ? 1 : 0;",
    int:    "(#3) = (#1) | (#2);",
    object: '(#3) = rb_funcall((#1), rb_intern("|"), 1, (#2));',
  }

MkKernel.binop :bit_xor_i,
  op:     "^",
  source: MkKernel::INT_DTYPES + [:bool, :object],
  expr:   {
    bool:   "(#3) = ((#1) != (#2)) ? 1 : 0;",
    int:    "(#3) = (#1) ^ (#2);",
    object: '(#3) = rb_funcall((#1), rb_intern("^"), 1, (#2));',
  }

# Shifts take the meaning Integer#<< and #>> give them: a negative count
# shifts the other way, and a count of the width or more shifts every bit
# out (0, or -1 for a negative value shifted right).  C leaves both, and a
# left shift of a negative value, undefined.  The value is widened to 64
# bits and shifted there -- unsigned for a left shift -- and the result
# narrowed back, which keeps the low bits a shift within the width gives.
# The bodies are self-contained, since carray-jit compiles them as they are.
MkKernel.binop :bit_lshift,
  op:     "<<",
  source: MkKernel::INT_DTYPES + [:object],
  expr:   {
    MkKernel::UINT_DTYPES => "(#3) = ((uint64_t) (#2) >= 8 * sizeof(<type>)) ? 0 : (<type>) ((uint64_t) (#1) << (#2));",
    int:    %{
      {
        int64_t _x = (int64_t) (#1), _n = (int64_t) (#2), _r;
        const int64_t _w = (int64_t) (8 * sizeof(<type>));
        if ( _n >= _w )       _r = 0;
        else if ( _n <= -_w ) _r = _x < 0 ? -1 : 0;
        else if ( _n < 0 )    _r = _x >> -_n;
        else                  _r = (int64_t) ((uint64_t) _x << _n);
        (#3) = (<type>) _r;
      }
    },
    object: '(#3) = rb_funcall((#1), rb_intern("<<"), 1, (#2));',
  }

MkKernel.binop :bit_rshift,
  op:     ">>",
  source: MkKernel::INT_DTYPES + [:object],
  expr:   {
    MkKernel::UINT_DTYPES => "(#3) = ((uint64_t) (#2) >= 8 * sizeof(<type>)) ? 0 : (<type>) ((uint64_t) (#1) >> (#2));",
    int:    %{
      {
        int64_t _x = (int64_t) (#1), _n = (int64_t) (#2), _r;
        const int64_t _w = (int64_t) (8 * sizeof(<type>));
        if ( _n >= _w )       _r = _x < 0 ? -1 : 0;
        else if ( _n <= -_w ) _r = 0;
        else if ( _n < 0 )    _r = (int64_t) ((uint64_t) _x << -_n);
        else                  _r = _x >> _n;
        (#3) = (<type>) _r;
      }
    },
    object: '(#3) = rb_funcall((#1), rb_intern(">>"), 1, (#2));',
  }

# Boolean binops (= direct bind, no Ruby-level coercion).  3.0 breaking:
# the old hand-written rb_ca_and / rb_ca_or / rb_ca_xor wrappers in
# ext/carray_math.c implicitly coerced non-bool operands to boolean
# (via rb_ca_wrap_readonly with CA_BOOLEAN); that auto-coercion is
# removed.  Users now pass boolean CArrays explicitly:
#   a.and(b.as_boolean)   # was: a.and(b) with implicit coerce
# Rationale: CArray's general convention is explicit data_type handling
# (= sum on complex requires explicit cast); auto-coercion on bool ops
# alone was asymmetric and surprising.
MkKernel.binop :and,
  op:     "and",
  source: [:bool, :object],
  expr:   {
    bool:   "(#3) = (#1) && (#2);",
    object: '(#3) = ((RTEST(#1)!=0) && (RTEST(#2)!=0)) ? Qtrue : Qfalse;',
  }

MkKernel.binop :or,
  op:     "or",
  source: [:bool, :object],
  expr:   {
    bool:   "(#3) = (#1) || (#2);",
    object: '(#3) = ((RTEST(#1)!=0) || (RTEST(#2)!=0)) ? Qtrue : Qfalse;',
  }

MkKernel.binop :xor,
  op:     "xor",
  source: [:bool, :object],
  expr:   {
    bool:   "(#3) = (((#1)==0) == ((#2)==0)) ? 0 : 1;",
    object: '(#3) = ((RTEST(#1)) == (RTEST(#2))) ? Qfalse : Qtrue;',
  }

# Binop aliases (= rb_define_alias of the Ruby operator method).

MkKernel.alias_binop :add,         :"+"
MkKernel.alias_binop :sub,         :"-"
MkKernel.alias_binop :mul,         :"*"
MkKernel.alias_binop :div,         :"/"
MkKernel.alias_binop :mod,         :"%"
MkKernel.alias_binop :bit_and,     :"&"
MkKernel.alias_binop :bit_or,      :"|"
MkKernel.alias_binop :bit_xor,     :"^"
MkKernel.alias_binop :bit_lshift,  :"<<"
MkKernel.alias_binop :bit_rshift,  :">>"

# P.5b.5: power binop.  Integer variants use `op_powi_<type>` from
# ca_op_powi.h (binary exponentiation, O(log p)).  Float / complex use
# pow / cpow.  Object uses Ruby's `**`.  No Ruby method: CArray#pow,
# #** and #pow! (ext/ca_op_ipower.c) call rb_ca_power / rb_ca_power_bang.
MkKernel.header_block <<~C
  #include "ca_op_powi.h"
  #include "ca_op_cmplx64.h"
C

# ---- triop family ---------------------------------------------------------

# fma: fused multiply-add — `self * op2 + op3` in a single rounding step
# (= C99 `fma(x, y, z)` and HW FMA3/FMA4 / ARM FMA instructions).  More
# accurate than the equivalent two-op `a*b + c` expression which rounds
# twice.  float32 calls fmaf: fma in double followed by a narrowing is a
# second rounding, and can land 1 ulp off.  Used in Horner evaluation, linear interpolation, dot product,
# Newton iteration.
MkKernel.triop :fma,
  source: MkKernel::MATH_NUMERIC + [:object],
  expr:   {
    int:     "(#4) = (#1) * (#2) + (#3);",
    complex: "(#4) = (#1) * (#2) + (#3);",
    object:  '(#4) = rb_funcall(rb_funcall((#1), rb_intern("*"), 1, (#2)), rb_intern("+"), 1, (#3));',
  }.merge(MkKernel.float_widths("(#4) = fma<f>((#1), (#2), (#3));"))

# fms: fused multiply-subtract — `self * op2 - op3` in a single rounding.
# Useful in cross products and complex multiplication primitives.
MkKernel.triop :fms,
  source: MkKernel::MATH_NUMERIC + [:object],
  expr:   {
    int:     "(#4) = (#1) * (#2) - (#3);",
    complex: "(#4) = (#1) * (#2) - (#3);",
    object:  '(#4) = rb_funcall(rb_funcall((#1), rb_intern("*"), 1, (#2)), rb_intern("-"), 1, (#3));',
    # fma(a, b, -c) = a*b - c with single rounding (= C99 / IEEE 754 hint).
  }.merge(MkKernel.float_widths("(#4) = fma<f>((#1), (#2), -(#3));"))

# clip: per-element clamp into [lo, hi].  3.0 migration: was a hand-
# written eager-only method in ext/carray_generate.c that only accepted
# Numeric scalar bounds; now a proper triop kernel that also accepts
# CArray bounds (= per-element variable lo / hi).
#
# 3.0 breaking notes:
#   - Existing scalar usage `a.clip(0.0, 1.0)` keeps working byte-identically.
#   - NEW: `a.clip(lo_array, hi_array)` (per-element bounds) now supported.
#   - The `fill_value` 3rd positional arg of the old `rb_ca_clip` is
#     NOT carried over (= use `a.clip(lo, hi)[mask] = fill` idiom; the
#     UNDEF-fill case can now be expressed as `out = a.clip(lo, hi);
#     out[a.lt(lo) | a.gt(hi)] = UNDEF`).  Pinned in test.
#
# Bound at the C level as `clamp_between` (made private by lazy.rb).  The
# public `CArray#clip` is a Ruby wrapper in lib/carray/math.rb that
# restores the rich pre-3.0 API surface (nil-bound one-sided clip +
# optional fill).  `clip!` is retired in 3.0 (view-by-default
# convention) so the bang form is suppressed via `bang: false`.
MkKernel.triop :clip,
  op:     "clamp_between",
  bang:   false,
  source: MkKernel::ALL_NUMERIC + [:object],
  expr:   {
    int:    "(#4) = ((#1) < (#2)) ? (#2) : (((#1) > (#3)) ? (#3) : (#1));",
    # Float branch uses `fmax / fmin` so the compiler can autovectorise
    # the inner loop to SIMD max / min instructions.  The leading
    # isnan(#1) guard preserves NaN; without it fmin/fmax would silently
    # turn NaN into lo or hi (= C99 fmin/fmax skip NaN).  Branchless
    # besides the NaN check, so a
    # NaN-free hot loop still vectorises.
    float:  "(#4) = isnan(#1) ? (#1) : fmin(fmax((#1), (#2)), (#3));",
    object: '{ VALUE _v=(#1); ' \
            'if (rb_funcall(_v, rb_intern("<"), 1, (#2))) _v=(#2); ' \
            'else if (rb_funcall(_v, rb_intern(">"), 1, (#3))) _v=(#3); ' \
            '(#4) = _v; }',
  }

# select: the per-cell choice a lazy `then_else` makes (#1 is the
# condition, converted to the branches' common type; #2 / #3 are the
# branches).  No Ruby method: CArray#then_else builds the node.
MkKernel.triop :select,
  bind:   false,
  bang:   false,
  source: MkKernel::MATH_NUMERIC + [:bool],
  expr:   {
    int:     "(#4) = (#1) ? (#2) : (#3);",
    float:   "(#4) = (#1) ? (#2) : (#3);",
    complex: "(#4) = (#1) ? (#2) : (#3);",
    bool:    "(#4) = (#1) ? (#2) : (#3);",
  }

MkKernel.binop :power,
  bind:   false,
  source: MkKernel::MATH_NUMERIC + [:object],
  expr:   {
    int:     "(#3) = op_powi_<type>((#1), (#2));",
    complex: MkKernel.pow_short("cpow((#1), (#2))"),   # see exp2 on why cpow stays wide
    object:  '(#3) = rb_funcall((#1), rb_intern("**"), 1, (#2));',
  }.merge(MkKernel.float_widths(MkKernel.pow_short("pow<f>((#1), (#2))")))

# ---- M.2 + M.3 (PyTorch alignment): float-only binop family --------------
#
# These C99 / POSIX library binops have no complex counterpart and no
# meaningful integer semantic — integer input is rejected at the kernel
# table layer (= caller must cast to f64 explicitly).  Method-form on
# CArray follows PyTorch's tensor-method convention (= y.atan2(x) for
# atan2's y-first math convention; symmetric ops are unambiguous).  The
# `CAMath.<op>(...)` module-function form is registered in
# carray_math.rb.

{
  copysign:  ["copysign",  "copysign"],
  logaddexp: [nil,         nil],          # custom expr — see below
  nextafter: ["nextafter", "nextafter"],
  atan2:     ["atan2",     "atan2"],
  hypot:     ["hypot",     "hypot"],
}.each do |op_name, (c_fn, ruby_fb)|
  next if c_fn.nil?  # logaddexp handled separately
  MkKernel.binop op_name,
    source: MkKernel::FLOAT_DTYPES + [:object],
    expr:   {
      object: <<~SNIPPET,
        {
          VALUE _l = (#1);
          VALUE _r = (#2);
          if ((RB_FLOAT_TYPE_P(_l) || RB_INTEGER_TYPE_P(_l) || RB_TYPE_P(_l, T_RATIONAL)) &&
              (RB_FLOAT_TYPE_P(_r) || RB_INTEGER_TYPE_P(_r) || RB_TYPE_P(_r, T_RATIONAL))) {
            (#3) = DBL2NUM(#{c_fn}(NUM2DBL(_l), NUM2DBL(_r)));
          } else {
            (#3) = rb_funcall(_l, rb_intern(#{ruby_fb.inspect}), 1, _r);
          }
        }
      SNIPPET
    }.merge(MkKernel.float_widths("(#3) = #{c_fn}<f>((#1), (#2));"))
end

# logaddexp: log(exp(x) + exp(y)).  Numerically stable form:
#   max(x, y) + log1p(exp(-|x - y|))
# avoids overflow when x or y is large.
MkKernel.binop :logaddexp,
  source: MkKernel::FLOAT_DTYPES + [:object],
  expr:   {
    object: <<~SNIPPET,
      {
        VALUE _l = (#1);
        VALUE _r = (#2);
        if ((RB_FLOAT_TYPE_P(_l) || RB_INTEGER_TYPE_P(_l) || RB_TYPE_P(_l, T_RATIONAL)) &&
            (RB_FLOAT_TYPE_P(_r) || RB_INTEGER_TYPE_P(_r) || RB_TYPE_P(_r, T_RATIONAL))) {
          double _lx = NUM2DBL(_l), _rx = NUM2DBL(_r);
          double _mx = (_lx > _rx) ? _lx : _rx;
          double _df = fabs(_lx - _rx);
          (#3) = DBL2NUM(_mx + log1p(exp(-_df)));
        } else {
          (#3) = rb_funcall(_l, rb_intern("logaddexp"), 1, _r);
        }
      }
    SNIPPET
  }.merge(MkKernel.float_widths(
    "(#3) = fmax<f>((#1), (#2)) + log1p<f>(exp<f>(-fabs<f>((#1) - (#2))));"))

# ---- P.5b.4: moncmp family (predicates returning bool) ----------------

MkKernel.moncmp :is_nan,
  source: MkKernel::MATH_NUMERIC + [:object],
  expr:   {
    int:     "(#2) = 0;",
    float:   "(#2) = isnan(#1);",
    complex: "(#2) = (isnan(creal(#1)) || isnan(cimag(#1)));",
    # A Float answers by its bits; an Integer or a Rational is never NaN;
    # anything else answers through its own #nan?.
    object:  '(#2) = RB_FLOAT_TYPE_P(#1) ? isnan(RFLOAT_VALUE(#1)) : '\
             '(RB_INTEGER_TYPE_P(#1) || RB_TYPE_P((#1), T_RATIONAL)) ? 0 : '\
             'RTEST(rb_funcall((#1), rb_intern("nan?"), 0));',
  }

MkKernel.moncmp :is_inf,
  source: MkKernel::MATH_NUMERIC + [:object],
  expr:   {
    int:     "(#2) = 0;",
    float:   "(#2) = isinf(#1);",
    complex: "(#2) = (isinf(creal(#1)) || isinf(cimag(#1)));",
    object:  '(#2) = RTEST(rb_funcall((#1), rb_intern("infinite?"), 0));',
  }

MkKernel.moncmp :is_finite,
  source: MkKernel::MATH_NUMERIC + [:object],
  expr:   {
    int:     "(#2) = 1;",
    float:   "(#2) = isfinite(#1);",
    complex: "(#2) = (isfinite(creal(#1)) && isfinite(cimag(#1)));",
    object:  '(#2) = RTEST(rb_funcall((#1), rb_intern("finite?"), 0));',
  }

# is_invalid = !is_finite (MS.1 mask SET family redesign): NaN or Inf
# predicate. For integer / bool data_types always false (mirrors is_finite
# always true).  Object delegates to ! finite?.  bool included to
# preserve legacy hand-written rb_ca_is_invalid coverage (= ALL_NUMERIC
# alone misses :bool).
MkKernel.moncmp :is_invalid,
  source: [:bool] + MkKernel::MATH_NUMERIC + [:object],
  expr:   {
    bool:    "(#2) = 0;",
    int:     "(#2) = 0;",
    float:   "(#2) = (!isfinite(#1));",
    complex: "(#2) = (!isfinite(creal(#1)) || !isfinite(cimag(#1)));",
    object:  '(#2) = (RTEST(rb_funcall((#1), rb_intern("finite?"), 0)) ? 0 : 1);',
  }

# M.1: signbit — sign-bit test, true for negative values (including
# -0.0).  Integer branch: sint = (#1) < 0, uint = always 0.  Float branch
# uses C99 signbit (handles -0.0 / NaN sign correctly).  No complex
# variant (signbit on a complex is ambiguous; rejected at this layer).
# `:sint` / `:uint` aren't family aliases — use the array-of-types form.
MkKernel.moncmp :signbit,
  source: MkKernel::SINT_DTYPES + MkKernel::UINT_DTYPES +
          MkKernel::FLOAT_DTYPES + [:object],
  expr:   {
    MkKernel::SINT_DTYPES => "(#2) = ((#1) < 0);",
    MkKernel::UINT_DTYPES => "(#2) = 0;",
    float:  "(#2) = signbit(#1);",
    # A Float answers by its sign bit (-0.0 and -NaN are negative), as
    # the float branch does; anything else through #negative?.
    object: '(#2) = RB_FLOAT_TYPE_P(#1) ? (signbit(RFLOAT_VALUE(#1)) != 0) : '\
            '(RTEST(rb_funcall((#1), rb_intern("negative?"), 0)) ? 1 : 0);',
  }

# ---- P.5b.4: bincmp family (predicates returning bool) ----------------

# feq: float-only fuzzy equality using <epsilon> placeholder.
MkKernel.bincmp :feq,
  source: MkKernel::FLOAT_DTYPES,
  expr:   {
    float: %{
      <type> f1a = fabs((float64_t) #1);
      <type> f2a = fabs((float64_t) #2);
      <type> fmax = (f1a > f2a) ? f1a : f2a;
      (#3) = ( fabs(((float64_t) #1)-( (float64_t) #2)) <= fmax * <epsilon> ) ? 1 : 0;
    },
  }

# eq, ne, gt, lt, ge, le: support fixlen (= byte-comparison) + bool + numeric
# + complex + object.  The shared structure makes a metaprogramming loop
# the natural form.
{
  eq: {
    op: "eq",
    fixlen: "(#3) = ( b1 == b2 && (! memcmp(p1, p2, b1)) );",
    bool_numeric: "(#3) = ( (#1) == (#2) );",
    complex: "(#3) = (#1) == (#2);",
    object: '(#3) = RTEST(rb_funcall((#1), rb_intern("=="), 1, (#2))) ? 1 : 0;',
  },
  ne: {
    op: "ne",
    fixlen: "(#3) = ( b1 != b2 || memcmp(p1, p2, b1) );",
    bool_numeric: "(#3) = ( (#1) != (#2) );",
    complex: "(#3) = (#1) != (#2);",
    object: '(#3) = RTEST(rb_funcall((#1), rb_intern("=="), 1, (#2))) ? 0 : 1;',
  },
  gt: {
    op: "gt",
    fixlen: %{
      int cmp = memcmp(p1, p2, b1 < b2 ? b1 : b2);
      (#3) = ( cmp > 0 || ( cmp == 0 && b1 > b2 ) );
    },
    bool_numeric: "(#3) = ( (#1) > (#2) );",
    object: '(#3) = RTEST(rb_funcall((#1), rb_intern(">"), 1, (#2))) ? 1 : 0;',
  },
  lt: {
    op: "lt",
    fixlen: %{
      int cmp = memcmp(p1, p2, b1 < b2 ? b1 : b2);
      (#3) = ( cmp < 0 || ( cmp == 0 && b1 < b2 ) );
    },
    bool_numeric: "(#3) = ( (#1) < (#2) );",
    object: '(#3) = RTEST(rb_funcall((#1), rb_intern("<"), 1, (#2))) ? 1 : 0;',
  },
  ge: {
    op: "ge",
    fixlen: %{
      int cmp = memcmp(p1, p2, b1 < b2 ? b1 : b2);
      (#3) = ( cmp > 0 || ( cmp == 0 && b1 >= b2 ) );
    },
    bool_numeric: "(#3) = ( (#1) >= (#2) );",
    object: '(#3) = RTEST(rb_funcall((#1), rb_intern(">="), 1, (#2))) ? 1 : 0;',
  },
  le: {
    op: "le",
    fixlen: %{
      int cmp = memcmp(p1, p2, b1 < b2 ? b1 : b2);
      (#3) = ( cmp < 0 || ( cmp == 0 && b1 <= b2 ) );
    },
    bool_numeric: "(#3) = ( (#1) <= (#2) );",
    object: '(#3) = RTEST(rb_funcall((#1), rb_intern("<="), 1, (#2))) ? 1 : 0;',
  },
}.each do |name, spec|
  source = [:fixlen, :bool] + MkKernel::ALL_NUMERIC + [:object]
  source += MkKernel::CMPLX_DTYPES if spec[:complex]
  expr = {
    [:fixlen]                          => spec[:fixlen],
    ([:bool] + MkKernel::ALL_NUMERIC)  => spec[:bool_numeric],
  }
  expr[MkKernel::CMPLX_DTYPES] = spec[:complex] if spec[:complex]
  expr[[:object]] = spec[:object]
  MkKernel.bincmp name, op: spec[:op], source: source, expr: expr
end

# match: regex match for fixlen and object.  Fixlen expr uses
# rb_str_new(p1, b1) to construct a Ruby String from the byte buffer.
MkKernel.bincmp :match,
  source: [:fixlen, :object],
  expr:   {
    [:fixlen] => %{
      (#3) = RTEST(rb_funcall(rb_str_new(p1,b1), rb_intern("=~"), 1, (#2)));
    },
    [:object] => '(#3) = RTEST(rb_funcall((#1), rb_intern("=~"), 1, (#2)));',
  }

# is_kind_of: Object-only, uses rb_obj_is_kind_of.
MkKernel.bincmp :is_kind_of,
  source: [:object],
  expr:   {
    [:object] => '(#3) = RTEST(rb_obj_is_kind_of((#1), (#2)));',
  }

# ---- bincmp aliases ----------------------------------------------------
MkKernel.alias_bincmp :">",  :gt
MkKernel.alias_bincmp :"<",  :lt
MkKernel.alias_bincmp :">=", :ge
MkKernel.alias_bincmp :"<=", :le
MkKernel.alias_bincmp :"=~", :match

# ---- IC.2: tolerance bincmp family (= is_close / is_equiv) -----------
#
# Migrated from carray_stat.c hand-written rb_ca_is_close / rb_ca_is_equiv
# to bincmp form (kernel_iterator + lazy fuse).  Runtime tol slot is
# passed via the new `double tol` arg added uniformly in IC.1.
#
# is_close: |a - b| <= tol (absolute tolerance)
# is_equiv: |a - b| / max(|a|, |b|) <= tol (relative tolerance),
#           NaN-safe via (#1) == (#2) short-circuit for identical values
#           including 0 / 0 (= legacy semantics).
#
# Integer ops take the difference exactly.  Below 8 bytes it is a double
# (|a - b| < 2**33); for 8-byte types it is a uint64 (|a - b| of two cells
# of one type is below 2**64), compared with tol without rounding it to
# double.  Operands no single integer type holds are answered before the
# kernel (ca_bincmp_tolerance_integer_prepare).
# Complex ops use cabs().

MkKernel.bincmp :is_close,
  source:    MkKernel::ALL_NUMERIC + MkKernel::CMPLX_DTYPES,
  tolerance: true,
  expr: {
    int:     %{
      if ( sizeof(<type>) < 8 ) {
        (#3) = ( fabs((double)(#1) - (double)(#2)) <= tol ) ? 1 : 0;
      }
      else {
        uint64_t d = ( (#1) >= (#2) ) ? (uint64_t)(#1) - (uint64_t)(#2)
                                      : (uint64_t)(#2) - (uint64_t)(#1);
        (#3) = ( tol >= 18446744073709551616.0 || d <= (uint64_t) tol ) ? 1 : 0;
      }
    },
    float:   "(#3) = (fabs((#1) - (#2)) <= tol) ? 1 : 0;",
    complex: "(#3) = (cabs((#1) - (#2)) <= tol) ? 1 : 0;",
  }

MkKernel.bincmp :is_equiv,
  source:    MkKernel::ALL_NUMERIC + MkKernel::CMPLX_DTYPES,
  tolerance: true,
  expr: {
    int:     %{
      double a = (double)(#1), b = (double)(#2);
      double aa = fabs(a), ab = fabs(b);
      double m = (aa > ab) ? aa : ab;
      double d;
      if ( sizeof(<type>) < 8 ) {
        d = fabs(a - b);
      }
      else {
        d = (double) ( ( (#1) >= (#2) ) ? (uint64_t)(#1) - (uint64_t)(#2)
                                        : (uint64_t)(#2) - (uint64_t)(#1) );
      }
      (#3) = ( (#1) == (#2) || (m > 0 && d / m <= tol) ) ? 1 : 0;
    },
    float:   %{
      <type> aa = fabs((#1)), ab = fabs((#2));
      <type> m = (aa > ab) ? aa : ab;
      (#3) = ( (#1) == (#2) || (m > 0 && fabs((#1) - (#2)) / m <= tol) ) ? 1 : 0;
    },
    complex: %{
      double aa = cabs((#1)), ab = cabs((#2));
      double m = (aa > ab) ? aa : ab;
      (#3) = ( m > 0 && cabs((#1) - (#2)) / m <= tol ) ? 1 : 0;
    },
  }

# CLI entry.  No argument: the single-stream form on stdout.  With a
# directory: the split form, writing carray_kernels_<tag>.c plus
# carray_kernels_init.c into it.
if __FILE__ == $PROGRAM_NAME
  if ARGV[0]
    MkKernel.emit(ARGV[0])
  else
    MkKernel.emit
  end
end
