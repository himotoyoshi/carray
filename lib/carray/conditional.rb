# ----------------------------------------------------------------------------
#
#  carray/conditional.rb
#
#  Element-wise conditional selection primitives.  Three flavours share the
#  same "pick a value per cell based on a boolean condition" contract but
#  differ in where the condition lives and how the branches are supplied:
#
#      cond.then_else(x, y)                  # boolean receiver, 2 values (lazy if an operand is)
#      self.replace_where(cond, b)           # value receiver, 1 replacement (eager)
#      self.conditional(cond, f_then, f_else) # value receiver, 2 callables (per-region)
#
#  `then_else` and `replace_where` evaluate both branches over the full array
#  and pick per cell — fast but requires every branch to be domain-safe over
#  the whole receiver.  `conditional` extracts the two subsets first and
#  applies each callable only to its own region, which is domain-safe by
#  construction (e.g. `x.log` is never evaluated on negative cells).
#
# ----------------------------------------------------------------------------

class CArray

  # @overload then_else(x, y)
  #   Returns a ternary selection on `self` (a boolean CArray),
  #   reading as "if `self` then `x` else `y`". The boolean 2-way
  #   case of {#choose} that additionally propagates `self`'s mask
  #   (`UNDEF` in `self` produces `UNDEF` in the result).
  #   The result's data type is the common type of the two branches; a
  #   branch given as `UNDEF` masks its cells and leaves the type to the
  #   other branch (`cond.then_else(a, UNDEF)` has `a`'s data type).
  #   String branches make the result a {CAString}
  #   (`cond.then_else("yes", "no")`, also with `UNDEF` for one of them).
  #   Branches of one Face (two {CATime} arrays, two {CAString} arrays)
  #   make the result that Face; a {CACategorical} branch gives its labels,
  #   so two categorical branches make an object array.
  #   A Symbol branch, or a String beside a value of another kind, makes
  #   the result an object array.  So does `nil`, a Time or another object
  #   beside numeric or boolean values, `true` or `false` beside numeric
  #   values, and an Integer beyond the 64-bit range beside integer or
  #   boolean values.  A Ruby Array branch is one value of an
  #   object result; beside numeric or boolean values it is refused (make
  #   it a CArray of the type you mean, e.g. `CA_INT32([9, 9, 9])`).
  #   When `self` or a branch is a lazy view, the result is a lazy view
  #   (read-only) that joins the expression around it; `copy` makes an
  #   array of it.  An object result is always computed at once.
  #   @param x [CArray, Numeric, Object] true-branch value(s).
  #   @param y [CArray, Numeric, Object] false-branch value(s).
  #   @return [CArray] new array with the same shape as `self` (a
  #     {CAString} for String branches), or a lazy view (CATriOp) when an
  #     operand is lazy.
  #   @raise [TypeError] when a branch is a Ruby Array beside numeric or
  #     boolean values.
  #   @raise [ArgumentError] when `self` is not a boolean CArray, or when
  #     an array branch's shape does not pair with `self`'s as an
  #     operator's operands would (equal, or size-1 axes of the same ndim;
  #     an object or fixlen result needs `self`'s shape exactly).
  def then_else (x, y)
    # Guard: self must be boolean.  Integer / float receiver would be
    # silently reinterpreted by the indexer setter (`result[self] = ...`)
    # as an index array, producing surprising scatter rather than the
    # intended ternary select.  Fail fast.
    unless self.boolean?
      raise ArgumentError,
            "then_else: receiver must be a boolean CArray (data_type == CA_BOOLEAN), got #{self.data_type}"
    end
    reshaped = [x, y].any? { |v| v.is_a?(CArray) && !v.scalar? && v.shape != shape }
    face = [x, y].find { |v| v.is_a?(CArray) && !v.scalar? && v.face? }
    if face
      refuse_branch_shape(x, y) if reshaped
      refuse_branch_mix(x, y, face)
      return face_then_else(x, y, face)
    end
    dt = CArray.send(:selection_type, [x, y], "then_else")
    return lazy_then_else(x, y, dt) if lazy_then_else?(x, y, dt)
    # A branch shaped unlike the condition goes through the lazy select,
    # which pairs the shapes by the operator rule (equal, or size-1 axes
    # with the same ndim) and refuses the rest.
    if reshaped
      refuse_branch_shape(x, y) if scalar? || dt == CA_OBJECT || dt == CA_FIXLEN
      return lazy_then_else(x, y, dt).copy
    end
    # A CScalar (scalar? CArray) is treated as a scalar value, not as a
    # self-shaped operand: full CArray -> gather/copy, scalar -> broadcast.
    y_full = y.is_a?(CArray) && !y.scalar?
    result =
      if y_full
        y.data_type == dt ? y.copy : y.to_type(dt)
      else
        CArray.new(dt, self.shape).fill(y.is_a?(CArray) ? y[0] : y)
      end
    x_full = x.is_a?(CArray) && !x.scalar?
    result[self] = x_full ? x[self] : x
    # Propagate cond's mask: UNDEF in self -> UNDEF in result.
    if self.has_mask?
      result[self.is_masked] = UNDEF
    end
    CArray.send(:selection_text?, [x, y]) ? CAString.wrap(result) : result
  end

  # A lazy receiver or branch makes the selection a lazy node (CATriOp
  # select), so it joins the expression around it rather than computing
  # it here.  The branches carry the result type: a scalar branch becomes
  # a CScalar of it, UNDEF a masked one.
  private def lazy_then_else? (x, y, dt)
    return false if scalar? || dt == CA_OBJECT || dt == CA_FIXLEN
    [self, x, y].any? { |v| v.is_a?(CArray) && v.lazy_view? }
  end

  # The types the lazy select cannot carry keep the strict form: a full
  # branch must have the condition's shape.
  private def refuse_branch_shape (x, y)
    bad = [x, y].find { |v| v.is_a?(CArray) && !v.scalar? && v.shape != shape }
    raise ArgumentError,
          "then_else: branch shape #{bad.shape.inspect} does not match the condition's #{shape.inspect}"
  end

  # An array branch beside a Face branch must be a Face of the same kind
  # (the same obj_type, so a CARecord subclass and a CARecord of one data
  # class pair, as their store takes): the Face decides what a cell means,
  # so a plain array would be read as its storage (an integer as a time's
  # ticks) and the result would take the class of whichever branch came
  # second.  A scalar branch is a value and goes through the Face's store.
  private def refuse_branch_mix (x, y, face)
    arrays = [x, y].select { |v| v.is_a?(CArray) && !v.scalar? }
    return if arrays.all? { |v| v.face? && v.obj_type == face.obj_type }
    hint = face.is_a?(CAString) ?
      " (CArray.string(a) makes a CAString of an object array of Strings)" : ""
    raise ArgumentError,
          "then_else: cannot mix Face and non-Face arrays, or arrays of " \
          "different Face classes; convert them first to one Face class or to no Face" + hint
  end

  private def lazy_then_else (x, y, dt)
    branch = lambda do |v|
      next v if v.is_a?(CArray) && !v.scalar?
      cell = CScalar.new(dt)
      cell[0] = v.is_a?(CArray) ? v[0] : v
      cell
    end
    CATriOp.__build__(self, branch.(x), branch.(y), CATriOp::OP_SELECT)
  end

  # The two branches of a selection, in a form that holds the cells of both.
  # A Face whose cells differ by more than their values (a time's unit, a
  # fixed string's width) brings them to one here, whichever branch is which.
  private def branches_in_common (x, y)
    [x, y]
  end

  private def face_then_else (x, y, face)
    # A Face branch decides the result: the other branch is written into a
    # copy of it through the Face's own store, so an instant stays an instant.
    # Promoting the two branches to a common data type would compare a Face's
    # surface type with its storage's.  A CAConstString cannot be written, so
    # it selects among its strings and packs them again.
    if face.is_a?(CAConstString)
      sx = x.is_a?(CAConstString) ? x.to_string : x
      sy = y.is_a?(CAConstString) ? y.to_string : y
      return CArray.const_string(then_else(sx, sy), encoding: face.encoding)
    end
    x, y   = face.__send__(:branches_in_common, x, y)
    x_full = x.is_a?(CArray) && !x.scalar?
    y_full = y.is_a?(CArray) && !y.scalar?
    base   = y_full ? y : x
    unless base.__send__(:holds_new_values?)
      # No store to write through (a CACategorical's codes): select among
      # the values themselves.
      result = CArray.object(*shape)
      result[] = y_full ? y.to_type(CA_OBJECT) : y
      result[self] = x_full ? x.to_type(CA_OBJECT)[self] : x
      result[self.is_masked] = UNDEF if self.has_mask?
      return result
    end
    result = base.copy
    if y_full
      result[self] = x_full ? x[self] : x
    else
      result[self.not] = y.is_a?(CArray) ? y[0] : y
    end
    result[self.is_masked] = UNDEF if self.has_mask?
    result
  end

  # @overload replace_where(cond, b)
  #   Returns a copy of `self` with cells where `cond` is true
  #   replaced by `b`. Functional sibling of the destructive
  #   indexer `a[cond] = b`; mask handling matches the indexer.
  #   Preserves `self`'s `data_type` (unlike {#then_else}, which
  #   promotes via `CArray.result_type`).
  #   @param cond [CArray] boolean selector; same shape as `self`
  #     or broadcastable.
  #   @param b [CArray, Numeric, Object] replacement value(s).
  #   @return [CArray] new array.
  #   @raise [ArgumentError] when `cond` is not a boolean CArray.
  def replace_where (cond, b)
    unless cond.is_a?(CArray) && cond.boolean?
      raise ArgumentError,
            "replace_where: cond must be a boolean CArray (data_type == CA_BOOLEAN)"
    end
    result = self.copy
    # A CScalar takes no index: like a number, it is the value for every cell.
    result[cond] = b.is_a?(CArray) && !b.scalar? ? b[cond] : b
    result
  end

  # @overload conditional(cond, then_fn, else_fn, data_type: nil)
  #   Returns per-cell `then_fn.call(self[cond])` where `cond` is
  #   true and `else_fn.call(self[cond.not])` where it is false.
  #   The two callables are applied only to their own subset of
  #   `self`, so a branch that would fail on the other region
  #   (e.g. `->(v) { v.log }` on negative cells) stays safe.
  #
  #   Scalar returns from a callable (e.g. `->(v) { 0 }`) broadcast
  #   to the subset shape. The result `data_type` is the promotion
  #   of the two subset results via `CArray.result_type`, or
  #   `data_type` when given. A String result is a value (not the name
  #   of a data type); when both callables give Strings or {CAString}s
  #   the result is a {CAString}. Masked cells in `cond` propagate to
  #   `UNDEF` in the result.
  #
  #   @param cond [CArray] boolean selector; same shape as `self`.
  #   @param then_fn [#call] callable applied to `self[cond]`.
  #   @param else_fn [#call] callable applied to `self[cond.not]`.
  #   @param data_type [Symbol, Integer, nil] override for the result
  #     data type.
  #   @return [CArray] new array with the same shape as `self`.
  #   @raise [TypeError] when a callable returns a Ruby Array beside
  #     numeric or boolean values (return a CArray of the type you mean).
  #   @raise [ArgumentError] when `cond` is not a same-shape
  #     boolean CArray.
  #   @example
  #     x = CArray.float64(6).span(-2.0..3.0)
  #     x.conditional(x > 0,
  #                   ->(v) { v.log },        # domain-safe: only positive cells
  #                   ->(v) { -v })
  #     # => [2.0, 1.0, -0.0, 0.0, 0.6931..., 1.0986...]
  def conditional (cond, then_fn, else_fn, data_type: nil)
    unless cond.is_a?(CArray) && cond.boolean? && cond.shape == self.shape
      raise ArgumentError,
            "conditional: cond must be a boolean CArray with same shape as self"
    end

    src    = scalar? ? flatten : self   # a CScalar takes no index
    x_then = src[cond]
    x_else = src[cond.not]
    y_then = then_fn.call(x_then)
    y_else = else_fn.call(x_else)
    text = !data_type && CArray.send(:selection_text?, [y_then, y_else])

    # A callable that returns a scalar (e.g. `->(v) { 0 }`) broadcasts
    # to the subset shape; wrap it here so the scatter step below sees a
    # same-length CArray.
    unless y_then.is_a?(CArray)
      y_then = CArray.new(data_type || CArray.send(:selection_type, [y_then], "conditional"), x_then.shape).fill(y_then)
    end
    unless y_else.is_a?(CArray)
      y_else = CArray.new(data_type || CArray.send(:selection_type, [y_else], "conditional"), x_else.shape).fill(y_else)
    end

    dt  = data_type || CArray.send(:selection_type, [y_then, y_else], "conditional")
    out = CArray.new(dt, self.shape)
    out[cond]     = y_then
    out[cond.not] = y_else
    # Propagate cond's mask (mirrors then_else's rule): UNDEF in cond ->
    # UNDEF in out.  Kleene `cond.not` also carries UNDEF at the same
    # positions, so both scatters leave the cell untouched — an explicit
    # fix-up is required.
    out[cond.is_masked] = UNDEF if cond.has_mask?
    text ? CAString.wrap(out) : out
  end

  # @overload select(condlist, choicelist, default: 0, data_type: nil)
  #   Multi-way ternary select: for each cell, picks the value from
  #   the first `choicelist[k]` whose matching `condlist[k]` is true,
  #   falling back to `default` when no condition holds. When several
  #   conditions overlap, the earliest one in `condlist` wins.
  #
  #   All entries in `condlist` must be same-shape boolean CArrays.
  #   Each `choicelist[k]` is either a same-shape CArray or a scalar
  #   broadcast to every cell. The result `data_type` is the promotion
  #   of every choice plus `default` via `CArray.result_type`, or
  #   `data_type` when given. A String choice is a value (not the name of
  #   a data type); when every choice and `default` is a String or a
  #   {CAString}, the result is a {CAString}.
  #
  #   @param condlist [Array<CArray>] boolean selectors.
  #   @param choicelist [Array<CArray, Numeric, Object>] values, one
  #     per condition (same length as `condlist`).
  #   When a choice is a Face the result is that Face (the choices meet as
  #   in {#then_else}), and `default` is UNDEF unless it is given.
  #   @param default [CArray, Numeric, Object] value written where no
  #     condition holds.
  #   @param data_type [Symbol, Integer, nil] override for the result
  #     data type.
  #   @return [CArray] new array with the shape of `condlist[0]`.
  #   @raise [TypeError] when a choice is a Ruby Array beside numeric or
  #     boolean values (make it a CArray of the type you mean).
  #   @raise [ArgumentError] on size mismatch, empty `condlist`, or a
  #     non-boolean / wrong-shape entry in `condlist`.
  #   @example
  #     x = CArray.float64(6).span(-5.0..5.0)
  #     CArray.select([x < 0, x < 2],
  #                   [-x,    x * 10],
  #                   default: 999)
  #     # => [5.0, 3.0, -10.0, 0.0, 10.0, 999.0]
  def self.select (condlist, choicelist, default: (no_default = true; 0), data_type: nil)
    unless condlist.is_a?(Array) && choicelist.is_a?(Array)
      raise ArgumentError, "select: condlist and choicelist must be Arrays"
    end
    if condlist.size != choicelist.size
      raise ArgumentError,
            "select: condlist (#{condlist.size}) and choicelist (#{choicelist.size}) size mismatch"
    end
    if condlist.empty?
      raise ArgumentError, "select: at least one condition required"
    end

    first = condlist.first
    unless first.is_a?(CArray) && first.boolean?
      raise ArgumentError, "select: condlist[0] must be a boolean CArray"
    end
    shape = first.shape

    if data_type.nil?
      face = choicelist.find { |v| v.is_a?(CArray) && !v.scalar? && v.face? }
      if face
        fallback = no_default ? UNDEF : default
        return select_among_faces(condlist, choicelist, fallback, face, shape)
      end
    end

    dt = data_type || selection_type(choicelist + [default], "select")
    # `default` can be either a same-shape CArray (per-cell fallback) or a
    # scalar (broadcast to every cell).
    default_full = default.is_a?(CArray) && !default.scalar?
    out =
      if default_full
        default.data_type == dt ? default.copy : default.to_type(dt)
      else
        CArray.new(dt, shape).fill(default.is_a?(CArray) ? default[0] : default)
      end

    # Iterate from lowest priority to highest (reverse) so the earliest
    # entry in `condlist` ends up on top — matches `np.select`'s
    # first-match semantics.
    (condlist.size - 1).downto(0) do |k|
      c = condlist[k]
      unless c.is_a?(CArray) && c.boolean? && c.shape == shape
        raise ArgumentError,
              "select: condlist[#{k}] must be a same-shape boolean CArray"
      end
      v = choicelist[k]
      out[c] = v.is_a?(CArray) && !v.scalar? ? v[c] : v
    end
    if !data_type && selection_text?(choicelist + [default])
      out = CAString.wrap(out)
    end
    out
  end

  # The data type a selection among `values` writes into: their common type,
  # by the rule an operator promotes its operands by (a scalar takes the
  # type of an array beside it).  UNDEF is a missing value, not a value of
  # some type, so it leaves the type to the others.  A String or Symbol is a
  # value, which CArray.result_type would read as the name of a data type
  # ("int32"), so it makes the result object.
  # select over Face choices.  Each condition is a then_else on the choices
  # below it, so the Faces meet as they do there; a Face that cannot be
  # written selects among its values.
  def self.select_among_faces (condlist, choicelist, fallback, face, shape)
    if face.is_a?(CAConstString)
      choices = choicelist.map { |v| v.is_a?(CAConstString) ? v.to_string : v }
      text    = select(condlist, choices, default: fallback)
      return CArray.const_string(text, encoding: face.encoding)
    end
    unless face.__send__(:holds_new_values?)
      choices = choicelist.map { |v| v.is_a?(CArray) && v.face? ? v.to_type(CA_OBJECT) : v }
      return select(condlist, choices, default: fallback)
    end
    unless face.shape == shape
      raise ArgumentError, "select: choicelist shape #{face.shape} differs from condlist shape #{shape}"
    end
    out = CArray.boolean(*shape).zero.then_else(face, fallback)
    (condlist.size - 1).downto(0) do |k|
      c = condlist[k]
      unless c.is_a?(CArray) && c.boolean? && c.shape == shape
        raise ArgumentError,
              "select: condlist[#{k}] must be a same-shape boolean CArray"
      end
      out = c.then_else(choicelist[k], out)
    end
    out
  end
  private_class_method :select_among_faces

  # A Ruby Array has no data type of its own: it stays one value of an
  # object result, and beside values that give a numeric or boolean type it
  # is refused, as an operator refuses it.
  def self.selection_type (values, name)
    typed = values.reject { |v| v.equal?(UNDEF) }
    if typed.empty? || typed.any? { |v| v.is_a?(String) || v.is_a?(Symbol) }
      return CA_OBJECT
    end
    arrays, others = typed.partition { |v| v.is_a?(Array) }
    dt = others.empty? ? nil : CArray.result_type(*others)
    # true and false are values of a boolean cell only; beside a number
    # they make the result object, as nil or another object does.
    if dt && dt != CA_BOOLEAN && dt != CA_OBJECT &&
       others.any? { |v| v == true || v == false }
      dt = CA_OBJECT
    end
    return dt if arrays.empty?
    return CA_OBJECT if dt == CA_OBJECT || dt == CA_FIXLEN
    beside = dt ? " beside #{CArray.data_type_name(dt)} values" : ""
    refuse_ruby_array(name, "a value to select#{beside}", dt)
  end
  private_class_method :selection_type

  # Whether a selection among `values` gives text: every value that is not
  # UNDEF is a String or a CAString, and there is at least one.  The result
  # is then a CAString rather than an object array of Strings.
  def self.selection_text? (values)
    present = values.reject { |v| v.equal?(UNDEF) }
    !present.empty? && present.all? { |v| v.is_a?(String) || v.is_a?(CAString) }
  end
  private_class_method :selection_text?

end
