# ---------------------------------------------------------------------------
#
# Per-op lazy-or-eager method redefinition on CArray.
#
# For each of the monop/monfunc methods, keep the existing eager
# implementation as an UnboundMethod and redefine `<name>` to dispatch:
#
#   - if self.lazy_view? → CAMonOp.__build__(self, OP_<NAME>)
#     (cast node insertion handled in C if data_type mismatch)
#   - else                   → the eager implementation
#
# CAREFUL: the redefinition must run once at load time AFTER the eager
# methods are bound by Init_carray_math.  carray_ext.bundle Init order
# guarantees this file loads after ext-level binding.
#
# The lazy branch sits at the entry of CArray#<op> and does only a cheap
# type check, so the pure-eager path is essentially unaffected.
# ---------------------------------------------------------------------------

class CArray
  # op_name => CAMonOp::OP_<NAME>
  LAZY_MONOP_OP_IDS = {
    # Preserve-data_type monop (8)
    zero:    CAMonOp::OP_ZERO,
    one:     CAMonOp::OP_ONE,
    frac:    CAMonOp::OP_FRAC,
    neg:     CAMonOp::OP_NEG,
    bit_neg: CAMonOp::OP_BIT_NEG,
    abs_i:   CAMonOp::OP_ABS_I,
    conj:    CAMonOp::OP_CONJ,
    not:     CAMonOp::OP_NOT,

    # Preserve-data_type monfunc (4)
    ceil:    CAMonOp::OP_CEIL,
    floor:   CAMonOp::OP_FLOOR,
    round:   CAMonOp::OP_ROUND,
    rcp:     CAMonOp::OP_RCP,

    # Widening monfunc (22)
    rad:     CAMonOp::OP_RAD,
    deg:     CAMonOp::OP_DEG,
    sqrt:    CAMonOp::OP_SQRT,
    exp:     CAMonOp::OP_EXP,
    exp2:    CAMonOp::OP_EXP2,
    exp10:   CAMonOp::OP_EXP10,
    log:     CAMonOp::OP_LOG,
    log10:   CAMonOp::OP_LOG10,
    log2:    CAMonOp::OP_LOG2,
    logb:    CAMonOp::OP_LOGB,
    sin:     CAMonOp::OP_SIN,
    cos:     CAMonOp::OP_COS,
    tan:     CAMonOp::OP_TAN,
    asin:    CAMonOp::OP_ASIN,
    acos:    CAMonOp::OP_ACOS,
    atan:    CAMonOp::OP_ATAN,
    sinh:    CAMonOp::OP_SINH,
    cosh:    CAMonOp::OP_COSH,
    tanh:    CAMonOp::OP_TANH,
    asinh:   CAMonOp::OP_ASINH,
    acosh:   CAMonOp::OP_ACOSH,
    atanh:   CAMonOp::OP_ATANH,

    # Additional monfunc
    expm1:   CAMonOp::OP_EXPM1,
    log1p:   CAMonOp::OP_LOG1P,
    rsqrt:   CAMonOp::OP_RSQRT,
    trunc:   CAMonOp::OP_TRUNC,
    square:  CAMonOp::OP_SQUARE,

    # Angle normalisation
    deg_360: CAMonOp::OP_DEG_360,
    deg_180: CAMonOp::OP_DEG_180,
    rad_2pi: CAMonOp::OP_RAD_2PI,
    rad_pi:  CAMonOp::OP_RAD_PI,

    # Sign function (preserves the data type).  bool/uint → 0/1, sint → -1/0/1,
    # float → -1/0/1 NaN-preserving, complex → unit vector or 0.
    sign:    CAMonOp::OP_SIGN,

    # imag_i: type-preserving primitive (0 for numeric, cimag for complex
    # in the real slot).  Primarily consumed by the `imag` special case
    # below but also directly callable via `a.lazy.imag_i`; entry here
    # so the direct call fuses instead of falling to eager.
    imag_i:  CAMonOp::OP_IMAG_I,
  }.freeze

  # The lazy-or-eager dispatch of the operators, in a module in front of
  # the eager methods: each reaches its eager method with super.  The
  # blocks are shareable (they capture an op id at most), so the operators
  # can be called from any Ractor.
  module LazyDispatch; end
  prepend LazyDispatch
  private_constant :LazyDispatch

  CArray.send(:define_named_methods, LazyDispatch,
              LAZY_MONOP_OP_IDS.reject { |name, _| name == :round }, template: <<~'RUBY')
    def __NAME__
      if lazy_view?
        CAMonOp.__build__(self, __VALUE__)
      else
        super()
      end
    end
  RUBY

  # A kernel named `<x>_i` is an internal part, bound privately in C; its
  # lazy dispatch is private too.
  LazyDispatch.send(:private, *LAZY_MONOP_OP_IDS.keys.grep(/_i\z/))

  # round takes digits, which the lazy node does not carry: rounding to
  # digits evaluates the expression and rounds the result.
  module LazyDispatch
    def round(*digits)
      if digits.empty? && lazy_view?
        CAMonOp.__build__(self, CAMonOp::OP_ROUND)
      else
        super
      end
    end
  end

  # Operator aliases (`~` -> bit_neg, `-@` -> neg) were installed in
  # CArray by rb_define_alias at Init time (see MkKernel.alias_monop in
  # ext/carray_kernels_monop.c), and name the eager C function: `~a` on a
  # lazy view would materialise instead of building a CAMonOp node.  Made
  # again here, an alias resolves through the prepended modules, so the
  # operator form takes the dispatch above.
  alias_method :"~",  :bit_neg
  alias_method :"-@", :neg

  # ---------------------------------------------------------------------------
  # abs lazy fuse (post-IC follow-up): the hand-written rb_ca_abs in
  # ext/carray_math.c is NOT in LAZY_MONOP_OP_IDS because it does
  # complex-specific dispatch (= magnitude as float).  Re-express that
  # dispatch via chain composition over existing lazy ops so abs rides
  # the lazy substrate fully:
  #   numeric parent: CAMonOp(OP_ABS_I)                            (1 node)
  #   complex parent: CAMonOp(cast_<float>) ∘ CAMonOp(OP_ABS_I)    (2 nodes)
  # The complex chain works because ca_monop_abs_i stores |z| in the
  # real slot with imag=0, then the cast picks up the real part —
  # semantically identical to the eager abs.  The cast target is the
  # real component width of the operand (cmplx64 -> f32, cmplx128 ->
  # f64), matching the eager kernel's `complex: :real_of_source`.
  # No new C kernel, no new op_id required.
  # ---------------------------------------------------------------------------

  # @private
  module LazyDispatch
    def abs
      if lazy_view?
        # A boolean has no absolute value: the eager abs refuses it.
        return super() if boolean?
        abs_i_node = CAMonOp.__build__(self, CAMonOp::OP_ABS_I)
        if complex?
          # float_dt is a Symbol; convert via data_type_code so the cast
          # op_id can be computed by Integer arithmetic.
          float_dt = (data_type == CA_CMPLX64) ? CA_FLOAT32 : CA_FLOAT64
          CAMonOp.__build__(abs_i_node,
                            CAMonOp::CAST_BASE + CArray.data_type_code(float_dt))
        else
          abs_i_node
        end
      else
        super()
      end
    end
  end

  # ---------------------------------------------------------------------------
  # real / imag lazy fuse (post-IC follow-up):
  #
  # Eager `real`/`imag` in lib/carray/math.rb return CAField views
  # (zero-copy, mutable byte-offset access into complex storage) or
  # fresh template entities for non-complex.  Both break a lazy chain
  # when applied to a lazy parent (CAField materialises the parent into
  # an entity to byte-offset into).  For lazy parents we re-express via
  # chain composition so the chain stays fused:
  #
  #   complex parent .real → CAMonOp(cast_<float>)
  #     (cmplx128→f64 / cmplx64→f32 casts pick up the real part —
  #      verified equivalent to existing CAField path for read-only
  #      consumption)
  #
  #   complex parent .imag → CAMonOp(cast_<float>) ∘ CAMonOp(imag_i)
  #     (imag_i puts cimag in the real component of a same-data_type slot,
  #      cast then extracts it as float — same trick as abs)
  #
  #   non-complex parent .real → self (= pass-through, chain unchanged)
  #
  #   non-complex parent .imag → CAMonOp(imag_i) (= same-shape lazy zero)
  #
  # Eager parents fall through to the existing math.rb implementation
  # (= CAField for complex, CARefer/template for non-complex) so the
  # mutable-setter use cases (`.real = val` / `.imag = val`) remain
  # supported.  Lazy views are inherently read-only so the loss of
  # mutability on the lazy path is not a regression.
  # ---------------------------------------------------------------------------

  # @private
  module LazyDispatch
    def real
      if lazy_view?
        refuse_partless("real")
        return super() if object?
        if complex?
          float_dt = (data_type == CA_CMPLX64) ? CA_FLOAT32 : CA_FLOAT64
          # float_dt is a Symbol; convert via data_type_code for kernel
          # op_id arithmetic.
          CAMonOp.__build__(self,
                            CAMonOp::CAST_BASE + CArray.data_type_code(float_dt))
        else
          # `real` of a real array is the array itself; preserve the lazy
          # chain unchanged (eager returns self[] = CARefer wrap, but for
          # lazy chain consumption returning self keeps streaming intact).
          self
        end
      else
        super()
      end
    end
  end

  # @!visibility private
  module LazyDispatch
    def imag
      if lazy_view?
        refuse_partless("imag")
        imag_i_node = CAMonOp.__build__(self, CAMonOp::OP_IMAG_I)
        if boolean?
          # imag_i reads a boolean as int64; the eager imag stays boolean.
          CAMonOp.__build__(imag_i_node,
                            CAMonOp::CAST_BASE + CArray.data_type_code(CA_BOOLEAN))
        elsif complex?
          float_dt = (data_type == CA_CMPLX64) ? CA_FLOAT32 : CA_FLOAT64
          # float_dt is a Symbol; convert via data_type_code for kernel
          # op_id arithmetic.
          CAMonOp.__build__(imag_i_node,
                            CAMonOp::CAST_BASE + CArray.data_type_code(float_dt))
        else
          imag_i_node
        end
      else
        super()
      end
    end
  end

  # ---------------------------------------------------------------------------
  # arg lazy fuse: eager `arg` is a data_type-changing monop (see
  # MkKernel.monop :arg output rule).
  # CAMonOp's cast-before invariant requires input data type == output data type
  # at each in-place step, so `arg` can't sit directly in the substrate.
  # Chain compose via the type-preserving `arg_i` primitive:
  #
  #   integer / bool parent → cast_f64 ∘ arg_i (result f64)
  #   float parent         → arg_i             (result same float)
  #   complex parent       → cast_<float> ∘ arg_i   (arg_i writes real
  #                          component of complex slot; cast extracts
  #                          the real part, same trick as abs / imag)
  #
  # Both paths keep the operand's float / complex width (f32 → f32,
  # cmplx64 → f32), and both send integers to f64 since pi does not fit
  # an integer slot.
  # ---------------------------------------------------------------------------

  # @private
  module LazyDispatch
    def arg
      if lazy_view?
        return super() if boolean?             # the eager arg refuses it
        parent = self
        if integer?
          parent = CAMonOp.__build__(parent,
                                     CAMonOp::CAST_BASE +
                                     CArray.data_type_code(CA_FLOAT64))
        end
        arg_i_node = CAMonOp.__build__(parent, CAMonOp::OP_ARG_I)
        if complex?
          float_dt = (data_type == CA_CMPLX64) ? CA_FLOAT32 : CA_FLOAT64
          CAMonOp.__build__(arg_i_node,
                            CAMonOp::CAST_BASE + CArray.data_type_code(float_dt))
        else
          arg_i_node
        end
      else
        super()
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Binop dispatch.  Operator entries are redefined so a lazy operand on
  # either side routes into CABinOp.__build__.  Op scope:
  #   - 5 arithmetic: + - * / **
  #   - 3 bitwise:    & | ^
  #   - 2 shifts:     << >>
  #   - 2 misc:       %, rcp_mul
  # ---------------------------------------------------------------------------

  LAZY_BINOP_OP_IDS = {
    :+         => CABinOp::OP_ADD,
    :-         => CABinOp::OP_SUB,
    :*         => CABinOp::OP_MUL,
    :/         => CABinOp::OP_DIV,
    :**        => CABinOp::OP_POW,
    :&         => CABinOp::OP_BIT_AND,
    :|         => CABinOp::OP_BIT_OR,
    :^         => CABinOp::OP_BIT_XOR,
    :<<        => CABinOp::OP_BIT_LSHIFT,
    :>>        => CABinOp::OP_BIT_RSHIFT,
    :%         => CABinOp::OP_MOD,
    :rcp_mul   => CABinOp::OP_RCP_MUL,

    # Float-only binops registered eagerly by mkkernel; the lazy entries
    # here pick them up so `a.lazy.hypot(b)` etc. ride the substrate.
    :copysign  => CABinOp::OP_COPYSIGN,
    :logaddexp => CABinOp::OP_LOGADDEXP,
    :nextafter => CABinOp::OP_NEXTAFTER,
    :fmod      => CABinOp::OP_FMOD,
    :atan2     => CABinOp::OP_ATAN2,
    :hypot     => CABinOp::OP_HYPOT,

    # Pair-wise max / min (NaN-skip via C99 fmax/fmin on float branch).
    :pmax      => CABinOp::OP_PMAX,
    :pmin      => CABinOp::OP_PMIN,

    # Pair-wise max / min, NaN-propagate variant.
    :maximum   => CABinOp::OP_MAXIMUM,
    :minimum   => CABinOp::OP_MINIMUM,

    # Boolean word forms (bool + object; plain mask propagation, no
    # Kleene fixup — see the CA_BINOP_AND note in ca_binop_dispatch.h).
    :and       => CABinOp::OP_AND,
    :or        => CABinOp::OP_OR,
    :xor       => CABinOp::OP_XOR,

    # IEEE 754 remainder (distinct semantics from `%` / `mod`: float
    # branch uses C99 `remainder`, round-half-to-even).
  }.freeze

  # A Face answers an operator by its own values (a label, an instant, a
  # String) and refuses what it can't answer; the lazy kernels read the
  # storage and see neither.  With a Face among the operands the operator is
  # the eager one, on the lazy operands computed.
  module LazyDispatch
    private

    def face_among_operands? (*operands)
      operands.any? { |o| o.is_a?(CArray) && o.face? }
    end

    def computed_operand (operand)
      ( operand.is_a?(CArray) && operand.lazy_view? ) ? operand.copy : operand
    end
  end

  # `**` is written out below, for its Integer exponent.
  CArray.send(:define_named_methods, LazyDispatch,
              LAZY_BINOP_OP_IDS.reject { |name, _| name == :** }, template: <<~'RUBY')
    def __NAME__(other)
      if lazy_view? || (other.is_a?(CArray) && other.lazy_view?)
        if face_among_operands?(self, other)
          return computed_operand(self).__send__(__method__, computed_operand(other))
        end
        CABinOp.__build__(self, other, __VALUE__)
      else
        super(other)
      end
    end
  RUBY

  # The shift count of an Integer is brought into the array's type before
  # either form sees it (see CArray::IntegerShiftCount).
  prepend IntegerShiftCount

  # Binop word aliases (`add` -> `+`, `mul` -> `*`, `bit_and` -> `&`, …) were
  # installed in CArray by rb_define_alias at Init time (see
  # MkKernel.alias_binop in ext/carray_kernels_*.c) and name the eager C
  # function, so `a.lazy.add(1)` would materialise.  Made again here, an
  # alias resolves through the prepended modules -- IntegerShiftCount, then
  # LazyDispatch -- so the word form takes the operator's.
  {
    add:        :+,
    sub:        :-,
    mul:        :*,
    div:        :/,
    mod:        :%,
    bit_and:    :&,
    bit_or:     :|,
    bit_xor:    :^,
    bit_lshift: :<<,
    bit_rshift: :>>,
  }.each do |word, op|
    alias_method word, op
  end

  # ---------------------------------------------------------------------------
  # Triop dispatch (fma / fms / clip).  CATriOp is the CABinOp analog for
  # three-operand element-wise ops.  Each Ruby method redefined below
  # dispatches to CATriOp.__build__ when any of self / op2 / op3 is a
  # lazy view, and falls to the eager C method otherwise.
  #
  # `clip` is the strict-clamp entry (`clamp_between`, called by the
  # lib/carray/basics.rb `clip` wrapper's both-bounds-present path).  The
  # nil-bound one-sided cases route through the wrapper's `pmax` / `pmin`
  # calls, which themselves lazy-fuse via LAZY_BINOP_OP_IDS above — so
  # `a.lazy.clip(nil, hi)` and `a.lazy.clip(lo, nil)` fuse without a
  # dedicated triop entry.
  # ---------------------------------------------------------------------------

  LAZY_TRIOP_OP_IDS = {
    fma:           CATriOp::OP_FMA,
    fms:           CATriOp::OP_FMS,
    clamp_between: CATriOp::OP_CLIP,
  }.freeze

  CArray.send(:define_named_methods, LazyDispatch, LAZY_TRIOP_OP_IDS, template: <<~'RUBY')
    def __NAME__(op2, op3)
      lazy_receiver = lazy_view? ||
                      (op2.is_a?(CArray) && op2.lazy_view?) ||
                      (op3.is_a?(CArray) && op3.lazy_view?)
      if lazy_receiver
        if face_among_operands?(self, op2, op3)
          return computed_operand(self).__send__(__method__, computed_operand(op2),
                                                 computed_operand(op3))
        end
        CATriOp.__build__(self, op2, op3, __VALUE__)
      else
        super(op2, op3)
      end
    end
  RUBY
  # The clip kernel takes both bounds; the public entry is `clip`.
  private :clamp_between
  LazyDispatch.send(:private, :clamp_between)

  # `**` with an Integer exponent.
  #
  # The eager `rb_ca_pow` sends a Float / Complex array to an Integer power
  # through `rb_ca_ipower` (ext/ca_op_ipower.c), which keeps the exponent
  # an int64 and computes each cell with pow / powf / cpow, the answer the
  # `power` kernel gives for the same exponent held in an array.  The lazy
  # form builds the matching CABinOp(OP_IPOWER) node:
  #   - lazy parent + Integer exponent + Float/Complex parent data_type
  #     -> wrap exponent as CScalar.int64 + CABinOp(OP_IPOWER)
  #   - lazy parent (other cases) -> CABinOp(OP_POW)
  #   - else -> eager
  #
  # Integer parents stay on OP_POW: the `power` kernel's `int:` expr is
  # `op_powi_<type>`, binary exponentiation in the integer type.
  module LazyDispatch
    def **(other)
      if ( lazy_view? || (other.is_a?(CArray) && other.lazy_view?) ) &&
         face_among_operands?(self, other)
        return computed_operand(self) ** computed_operand(other)
      end
      # An exponent beyond int64 is taken as a Float, as the eager pow does.
      if other.is_a?(Integer) && (float? || complex?) &&
         ! other.between?(-2**63, 2**63 - 1)
        other = other.to_f
      end
      if other.is_a?(Integer) && (float? || complex?) &&
         (lazy_view? || (other.is_a?(CArray) && other.lazy_view?))
        CABinOp.__build__(self, CScalar.int64.tap { |s| s[0] = other },
                          CABinOp::OP_IPOWER)
      elsif lazy_view? || (other.is_a?(CArray) && other.lazy_view?)
        CABinOp.__build__(self, other, CABinOp::OP_POW)
      else
        super(other)
      end
    end
  end

  # `pow` is the canonical C method (defined by rb_define_method in
  # ext/ca_op_ipower.c) that `**` is rb_define_alias'd to.  The `**`
  # dispatch in this file does not reach `pow` through the C alias, so
  # `a.lazy.pow(2)` would fall to eager; `pow` is defined again here to
  # call `**`.  It is a method of its own rather than an alias so that a
  # message names `pow` when `pow` was called (a frame of an alias carries
  # the original name).
  #
  # An Integer exponent on an integer array is a count before either form
  # sees it (see CArray::IntegerPowerCount); prepended first, so that `**`
  # goes through it.
  prepend IntegerPowerCount
  def pow (other)
    self ** other
  end

  # coerce: when self is a lazy view and the scalar appears on the LEFT
  # (e.g. `2 * a.lazy`), Ruby's Numeric#* calls a.lazy.coerce(2).  The
  # default coerce would unwrap the lazy-ness via eager scalar promotion;
  # here we keep it lazy by returning [scalar_as_cscalar, self], so the
  # subsequent operator call ends up with a lazy receiver and triggers
  # the CABinOp builder.
  # ---------------------------------------------------------------------------
  # bincmp / moncmp dispatch.
  #
  # Comparison output is always boolean8_t, so it cannot reuse the CABinOp
  # in-place trick.  CABinCmp pulls both operands into operand-data_type
  # scratches and writes boolean to the output buffer.  Integer is_nan /
  # is_inf / is_finite use existing per-data_type kernels (which handle the
  # integer const-false/true result and mask skip).
  #
  # Scope: 7 bincmp + 3 moncmp + operator aliases (`<` / `>` / `<=` / `>=`)
  # for canonical Ruby comparison syntax.  Note: `==` / `eql?` are NOT
  # comparison ops — eager `CArray#==` (rb_ca_equal) is array-level
  # equality returning bool, not element-wise.  Element-wise equality is
  # `eq` / `feq`.
  #
  # A comparison with UNDEF goes to the eager method, which answers `eq` /
  # `ne` from the mask and refuses the others, and so does one with nil on
  # an array that can not hold it.
  #
  # `feq` is arity 1 in eager (compile-time FLT_EPSILON / DBL_EPSILON);
  # we mirror that here.  Runtime eps is a future extension (struct field
  # already reserved).
  # ---------------------------------------------------------------------------

  LAZY_BINCMP_OP_IDS = {
    # Canonical method names + operator aliases (rb_define_alias in C
    # creates separate dispatch entries, so we override both).
    :lt  => CABinCmp::OP_LT,
    :<   => CABinCmp::OP_LT,
    :gt  => CABinCmp::OP_GT,
    :>   => CABinCmp::OP_GT,
    :le  => CABinCmp::OP_LE,
    :<=  => CABinCmp::OP_LE,
    :ge  => CABinCmp::OP_GE,
    :>=  => CABinCmp::OP_GE,
    :eq  => CABinCmp::OP_EQ,
    :ne  => CABinCmp::OP_NE,
    :feq => CABinCmp::OP_FEQ,
  }.freeze

  CArray.send(:define_named_methods, LazyDispatch, LAZY_BINCMP_OP_IDS, template: <<~'RUBY')
    def __NAME__(other)
      if UNDEF.equal?(other)
        super(other)
      elsif lazy_view? || (other.is_a?(CArray) && other.lazy_view?)
        if face_among_operands?(self, other)
          return computed_operand(self).__send__(__method__, computed_operand(other))
        end
        CABinCmp.__build__(self, other, __VALUE__)
      else
        super(other)
      end
    end
  RUBY

  # tolerance-bearing bincmp ops (= is_close / is_equiv) use the same
  # CABinCmp dispatch but with a 2nd `tol` positional arg.  Kept in a
  # separate dict because the LAZY_BINCMP_OP_IDS template above
  # uses arity 1 (|other|); these need arity 2 (|other, tol|).
  LAZY_BINCMP_TOL_OP_IDS = {
    :is_close => CABinCmp::OP_IS_CLOSE,
    :is_equiv => CABinCmp::OP_IS_EQUIV,
  }.freeze

  CArray.send(:define_named_methods, LazyDispatch, LAZY_BINCMP_TOL_OP_IDS, template: <<~'RUBY')
    def __NAME__(other, tol)
      if UNDEF.equal?(other)
        super(other, tol)
      elsif lazy_view? || (other.is_a?(CArray) && other.lazy_view?)
        if face_among_operands?(self, other)
          return computed_operand(self).__send__(__method__, computed_operand(other), tol)
        end
        CABinCmp.__build__(self, other, __VALUE__, tol)
      else
        super(other, tol)
      end
    end
  RUBY

  # @!visibility private
  LAZY_MONCMP_OP_IDS = {
    is_nan:     CAMonCmp::OP_IS_NAN,
    is_inf:     CAMonCmp::OP_IS_INF,
    is_finite:  CAMonCmp::OP_IS_FINITE,
    is_invalid: CAMonCmp::OP_IS_INVALID,
    signbit:    CAMonCmp::OP_SIGNBIT,
  }.freeze

  CArray.send(:define_named_methods, LazyDispatch, LAZY_MONCMP_OP_IDS, template: <<~'RUBY')
    def __NAME__
      if lazy_view?
        CAMonCmp.__build__(self, __VALUE__)
      else
        super()
      end
    end
  RUBY

  # A lazy receiver takes the scalar the eager coerce makes, and stays
  # lazy itself: the builder promotes the pair as the eager operator does.
  # @!visibility private
  module LazyDispatch
    def coerce(other)
      begin
        scalar, receiver = super(other)
      rescue RangeError => e
        raise unless other.is_a?(Integer)
        return [OutOfRangeInteger.new(other, self, e), self]
      end
      lazy_view? ? [scalar, self] : [scalar, receiver]
    end
  end

  # An Integer the array's type cannot hold, on the left of an operator.
  # A comparison is answered from the array's side, where it compares by
  # value, and so are + * & | ^, which give the same answer either way round
  # (and -, as the negated difference): the array takes the Integer modulo
  # 2 ** bits.  ** takes it as the base of each power.  Any other operator
  # refuses the Integer as the array would.
  class OutOfRangeInteger
    def initialize (value, array, error)
      @value, @array, @error = value, array, error
    end

    def <  (other) = flip(other, :>)
    def <= (other) = flip(other, :>=)
    def >  (other) = flip(other, :<)
    def >= (other) = flip(other, :<=)

    def + (other) = flip(other, :+)
    def * (other) = flip(other, :*)
    def & (other) = flip(other, :&)
    def | (other) = flip(other, :|)
    def ^ (other) = flip(other, :^)

    def - (other)
      return -flip(other, :-)
    end

    # the base cut to the type where the exponent is 0 or more, 0 where it
    # is negative (CArray::IntegerPowerCount#power_with_unfit_base)
    def ** (other)
      raise @error unless other.equal?(@array)
      return @array.send(:power_with_unfit_base, @value)
    end

    def method_missing (*)
      raise @error
    end

    def respond_to_missing? (*) = false

    private

    def flip (other, op)
      raise @error unless other.equal?(@array)
      @array.send(op, @value)
    end
  end
  private_constant :OutOfRangeInteger
end

# ---------------------------------------------------------------------------
# CAMonOp / CALazyMarker surface methods.
#
# Materialise-on-first-touch for Enumerable receivers, MV export reject,
# inspect/dump_tree summary that does NOT materialise.
# ---------------------------------------------------------------------------

class CAMonOp
  # op_id => :name reverse lookup
  OP_NAMES = CArray::LAZY_MONOP_OP_IDS.invert.freeze

  # --- inspect / dump_tree (no materialise) ----------------------------

  def op_label
    op_id = __op_id__
    if op_id >= CAMonOp::CAST_BASE
      "cast_#{CArray.data_type_name(op_id - CAMonOp::CAST_BASE)}"
    elsif op_id == CAMonOp::OP_BYTE_SWAP
      "swap_bytes"       # a view of its own, not a lazy operation by name
    else
      (OP_NAMES[op_id] || "op_#{op_id}").to_s
    end
  end
  private :op_label

  def tree_operands = [parent]
  private :tree_operands

  # @overload each { |value| ... }
  #   Materialises `self` and yields each element of the resulting
  #   entity.
  #   @yieldparam value [Object]
  #   @return [Object]
  def each(&block)
    to_ca.each(&block)
  end

  # @overload to_a
  #   Materialises `self` and returns the resulting Array.
  #   @return [Array]
  def to_a
    to_ca.to_a
  end

  # --- MemoryView export → TypeError + .copy recommendation -----------

  # bulk-memory-view / Numo / Apache Arrow consumers go through the MV
  # protocol, which requires a contiguous backing buffer.  Lazy views
  # have no backing buffer until materialised; raise with a clear hint.
  #
  # MemoryView is consulted via to_memory_view_internal on the receiver
  # in some setups; the safest cross-cutting hook is the to_memory_view
  # method (defined by carray_memory_view producer).  We override to
  # raise.  Importers that probe via `rb_memory_view_get` will hit the
  # producer slot, which we DON'T currently override at C-level — but
  # the MV producer for CAView rejects backing-bufferless views by
  # default; tests below verify both Ruby-level and C-level reject.
  # @overload to_memory_view
  #   Not supported: a lazy view has no backing buffer.
  #   @return [void]
  #   @raise [TypeError] always; call `.copy` first.
  def to_memory_view
    raise TypeError,
          "lazy view (CAMonOp) has no backing buffer; call `.copy` " \
          "first to materialise into an entity before exporting via " \
          "MemoryView."
  end
end

# Lazy element-wise view of a binary operation on two operands.  Nothing is
# computed until the chain is forced, so a composed expression evaluates in
# one pass instead of materialising an intermediate per operator.
#
# Produced by an operator on `.lazy` operands or inside `CArray.fuse`, not
# constructed directly.
class CABinOp
  # op_id => :name reverse lookup
  OP_NAMES = CArray::LAZY_BINOP_OP_IDS.invert.merge(
    OP_IPOWER => :ipow,
  ).freeze

  def op_label
    op_id = __op_id__
    (OP_NAMES[op_id] || "op_#{op_id}").to_s
  end
  private :op_label

  def tree_operands = [parent, __binop_right__]
  private :tree_operands

  # @overload parents
  #   Returns the two operands, left then right, as the expression holds
  #   them.  The first is also what `parent` returns.  The Array is a new
  #   one on each call.
  #   @return [Array<CArray>]
  def parents
    [parent, __binop_right__]
  end

  # @overload each { |value| ... }
  #   Materialises `self` and yields each element.
  #   @return [Object]
  def each(&block)
    to_ca.each(&block)
  end

  # @overload to_a
  #   Materialises `self` and returns the resulting Array.
  #   @return [Array]
  def to_a
    to_ca.to_a
  end

  # @overload to_memory_view
  #   Not supported for lazy binops.
  #   @raise [TypeError] always.
  def to_memory_view
    raise TypeError,
          "lazy view (CABinOp) has no backing buffer; call `.to_ca` " \
          "first to materialise into an entity before exporting via " \
          "MemoryView."
  end
end

class CABinCmp
  # @overload parents
  #   Returns the two operands of the comparison, left then right, as the
  #   expression holds them.  The first is also what `parent` returns.  The
  #   Array is a new one on each call.
  #   @return [Array<CArray>]
  def parents
    [parent, __bincmp_right__]
  end
end

class CATriOp
  # @overload parents
  #   Returns the three operands in order, as the expression holds them.
  #   The first is also what `parent` returns.  The Array is a new one on
  #   each call.
  #   @return [Array<CArray>]
  def parents
    [parent, __triop_op2__, __triop_op3__]
  end
end

class CATriOp
  OP_NAMES = {
    OP_FMA => :fma, OP_FMS => :fms, OP_CLIP => :clip, OP_SELECT => :select,
  }.freeze

  def op_label
    op_id = __op_id__
    (OP_NAMES[op_id] || "op_#{op_id}").to_s
  end
  private :op_label

  def tree_operands = [parent, __triop_op2__, __triop_op3__]
  private :tree_operands
end

class CAMonCmp
  OP_NAMES = CArray::LAZY_MONCMP_OP_IDS.invert.freeze

  def op_label
    op_id = __op_id__
    (OP_NAMES[op_id] || "op_#{op_id}").to_s
  end
  private :op_label

  def tree_operands = [parent]
  private :tree_operands
end

class CABinCmp
  # The symbol of an operator (:<) is listed after its word (:lt), so it
  # is the name the inverted table keeps.
  OP_NAMES = CArray::LAZY_BINCMP_OP_IDS.merge(CArray::LAZY_BINCMP_TOL_OP_IDS)
                                       .invert.freeze

  def op_label
    op_id = __op_id__
    (OP_NAMES[op_id] || "op_#{op_id}").to_s
  end
  private :op_label

  def tree_operands = [parent, __bincmp_right__]
  private :tree_operands
end

# inspect and dump_tree of every lazy operation.  An operand that is itself a
# lazy operation is described the same way; any other operand (an array, a
# scalar, a marker) by its class, data type and shape, not its values, so the
# description evaluates nothing and does not enter an operand that holds the
# expression in a cell.
[CAMonOp, CABinOp, CATriOp, CAMonCmp, CABinCmp].each do |klass|
  klass.class_eval do
    # @overload inspect
    #   Returns a summary of the lazy expression, naming each operation and
    #   showing the other operands by class, data type and shape.  Does not
    #   materialise.
    #   @return [String]
    def inspect
      operands = tree_operands.map { |child|
        lazy_operation?(child) ? child.inspect : operand_summary(child)
      }
      "#<#{self.class} #{op_label}(#{operands.join(", ")})>"
    end

    # @overload dump_tree(indent = 0)
    #   Returns an ASCII summary of the lazy expression tree, one line per
    #   node, with the operands of each operation indented under it.
    #   Operands that are lazy operations are expanded; other operands are
    #   shown by class, data type and shape.  Does not materialise.
    #   @param indent [Integer] leading indentation depth.
    #   @return [String]
    def dump_tree (indent = 0)
      out = +"#{"  " * indent}#{op_label}\n"
      tree_operands.each do |child|
        out << if lazy_operation?(child)
                 child.dump_tree(indent + 1)
               else
                 "#{"  " * (indent + 1)}#{operand_summary(child)}\n"
               end
      end
      out
    end

    private

    def lazy_operation? (child)
      child.is_a?(CAMonOp) || child.is_a?(CABinOp) || child.is_a?(CATriOp) ||
        child.is_a?(CAMonCmp) || child.is_a?(CABinCmp)
    end

    def operand_summary (child)
      "#{child.class}(#{child.data_type_name}, #{child.shape.inspect})"
    end
  end
end

class CALazyMarker
  # @overload inspect
  #   Returns a short summary naming the wrapped array by class, data type
  #   and shape.
  #   @return [String]
  def inspect
    "#<CALazyMarker over #{parent.class}(#{parent.data_type_name}, #{parent.shape.inspect})>"
  end

  # @overload dump_tree(indent = 0)
  #   Returns an ASCII summary of the marker and its parent entity.
  #   @return [String]
  def dump_tree(indent = 0)
    pad = "  " * indent
    "#{pad}lazy(marker)\n" \
      "#{"  " * (indent + 1)}#{parent.class}(#{parent.data_type_name}, #{parent.shape.inspect})\n"
  end

  # @overload each { |value| ... }
  #   Yields each element of the wrapped entity (no materialise
  #   needed).
  #   @return [Object]
  def each(&block)
    parent.each(&block)
  end

  # @overload to_a
  #   Returns the wrapped entity's Array.
  #   @return [Array]
  def to_a
    parent.to_a
  end

  # @overload to_memory_view
  #   Not supported: markers do not own a backing buffer.
  #   @raise [TypeError] always; call `.copy` first.
  def to_memory_view
    raise TypeError,
          "lazy marker (CALazyMarker) has no backing buffer; call " \
          "`.copy` first to materialise into an entity before " \
          "exporting via MemoryView."
  end
end

# ---------------------------------------------------------------------------
# Lazy views override `to_ca` to force evaluation.
#
# `CArray#to_ca` returns `self` (a concrete-backed CArray — entity or data
# view — is already a CArray, no copy needed).  A lazy view has no data until
# evaluated, so `to_ca` must produce it: it materialises into a new entity,
# matching the Ruby `Enumerable#to_a` / lazy `force` convention.  (`copy` is
# the materialise path; on a lazy view it evaluates the expression.)
#
# That entity is detached from the operands, so writes to it reach nothing:
# `writable: true` is refused rather than answered with a result that would
# swallow them.
# ---------------------------------------------------------------------------
[CAMonOp, CABinOp, CATriOp, CAMonCmp, CABinCmp, CALazyMarker].each do |klass|
  klass.class_eval do
    def to_ca(writable: false)
      writable = CArray.send(:bool_arg, writable, "writable", "to_ca")
      if writable
        raise "#{self.class}#to_ca evaluates into a new entity; " \
              "it can't satisfy `writable: true'"
      end
      copy
    end

    # Where something is registered to compute an expression -- a compiler,
    # say -- it is asked here, and the walk below is what happens when it
    # declines, when nothing is registered, or when the array is small
    # enough that walking is the faster answer.
    def copy
      return super unless CArray.expression_evaluator
      CArray::Fusion.evaluate(self) || super
    end
  end
end

# ---------------------------------------------------------------------------
# CArray.fuse
#
# Transient lazy-fusion scope: wraps each CArray argument with `.lazy`,
# yields the wrappers (and any non-CArray args pass-through unchanged)
# to the block, then on block exit auto-materialises a bare lazy view
# return value into an entity.  Non-lazy return values (Numeric, plain
# CArray, Array, nil, etc.) pass through as-is.
#
# Design notes:
#   - Non-CArray args pass through eager (= polymorphic numeric helper
#     idiom: `magnus(25.0)` → Float and `magnus(arr)` → CArray carried by
#     a single helper definition, combined with the `CArray::CoreExtensions`
#     refinement which gives Float/Integer/Rational the same postfix math
#     API as CArray instances).
#   - Shadow args are read-only (CA_FLAG_READ_ONLY via `.lazy`), so
#     destructive ops on them raise naturally.
#   - A nested fuse materialises at its own inner exit.
#   - A bare lazy return auto-materialises; escaping the lazy view (e.g.
#     stashing it in an Array) is the user's responsibility.
# ---------------------------------------------------------------------------
# CArray.fuse
#
# Builds an expression instead of evaluating it, so that it is computed in
# one pass with no array standing for a step along the way.  The block is
# read rather than called; see CArray::FuseSource for why, and for what
# happens where its source cannot be read.
# ---------------------------------------------------------------------------
class << CArray
  # The object asked to compute an expression, or nil.  CArray can always
  # walk one, so nothing has to be registered and nothing changes when
  # nothing is; what a registered evaluator adds is a second way to arrive
  # at the same answer, and it may decline.
  #
  # It is called as `call(plan, out)` -- see {CArray::Fusion} for what a
  # plan holds -- and answers by filling `out` and returning something
  # true, or by returning something false having written nothing.  Raising
  # is not an answer: one that raises is dropped, with a warning, and
  # expressions are walked from there on.
  #
  # Only the main Ractor asks it: it is registered there, and is not
  # shared with the others, where expressions are walked.
  #
  # @return [#call, nil]
  def expression_evaluator
    Ractor.current == Ractor.main ? @expression_evaluator : nil
  end

  # @param object [#call, nil] see {#expression_evaluator}
  # @raise [ArgumentError] when it cannot be called.
  def expression_evaluator= (object)
    if object && ! object.respond_to?(:call)
      raise ArgumentError,
            "an expression evaluator must respond to #call(plan, out)"
    end
    @expression_evaluator = object
  end

  # @overload fuse { <expression> }
  #   Builds the expression rather than evaluating it, so that it is
  #   computed in one pass with no array standing for a step along the way.
  #
  #   The block is not called.  Its source is read, every name in it that
  #   holds a CArray is given `.lazy`, and the result is evaluated back in
  #   the block's own binding -- so `self`, instance variables, methods and
  #   constants are what they were where it was written.
  #
  #     out[] = CArray.fuse { (a + b) * (c - a) }
  #     total = CArray.fuse { a * weight }.sum
  #
  #   What comes back is the expression, not an array: it is computed where
  #   it is used -- stored into an array, reduced, or asked for one with
  #   `to_ca`.  A block holding anything but an expression over arrays comes
  #   back as whatever it evaluated to.
  #
  #   @return [Object] the expression, as a lazy view
  #   @raise [LocalJumpError] when no block is given.
  #   @raise [ArgumentError] when the block's source cannot be read -- in
  #     irb, in `eval`, or from a file that is gone.  Write `.lazy` on the
  #     operands there: `a.lazy + b.lazy`.
  def fuse (*args, &block)
    raise LocalJumpError, "CArray.fuse requires a block" unless block
    unless args.empty?
      raise ArgumentError,
            "CArray.fuse takes no arguments: write the expression itself, " \
            "`CArray.fuse { a + b }`, and the names in it are read from " \
            "where the block was written"
    end
    CArray.const_get(:FuseSource).evaluate(block)
  end
end
