# Load-bearing Ruby support that the core depends on at run time.  Unlike
# carray/basics.rb (convenience methods kept eager merely because they are
# frequent), the definitions here are NOT optional: removing or lazy-loading
# them breaks core behaviour.  Keep this file eager-loaded.

class CArray

  # A fast path answers by a different algorithm what a general path also
  # answers.  A development build defines this in C, false when run with
  # CARRAY_GENERAL_PATH=1 so the test suite takes the general paths, and
  # false for a name listed in CARRAY_SHORTCUTS_OFF (see
  # ext/carray_internal.h); a release build has no switch.
  unless respond_to?(:__fast_paths_enabled__)
    def self.__fast_paths_enabled__(name = nil) # :nodoc:
      true
    end
  end

  # True when a development build runs with CARRAY_GENERAL_PATH=2: the
  # kernel iterator then delivers every source through the view's own
  # transfer.  A release build has no switch.
  unless respond_to?(:__iter_by_transfer_only__)
    def self.__iter_by_transfer_only__ # :nodoc:
      false
    end
  end

  # String fallback for the global cast functions CA_INT32(data) etc.  The C
  # dispatcher (ext/carray_cast.c) handles every other input class in C and
  # delegates only String here, because the whitespace / `,` / `;` /
  # `_`->UNDEF parser is far more natural (and maintainable) in Ruby.
  # +type+ arrives as the data_type Symbol.  Required: without it
  # +CA_INT32("1 2 3")+ and friends raise.
  def self.cast_string(type, v)
    if type == CA_OBJECT
      return CScalar.new(CA_OBJECT) { v }
    else
      case v
      when /;/
        v = v.strip.split(/\s*;\s*/).
                         map{|s| s.split(/\s+|\s*,\s*/).map{|x| x=='_' ? UNDEF : x} }
      else
        v = v.strip.split(/\s+|\s*,\s*/).map{|x| x=='_' ? UNDEF : x}
      end
      # The words are text, which a store into a number cell does not take;
      # the object array is read as numbers, as as_type reads text (a
      # boolean cell reads 1 / 0 / true / false).
      words = CArray.new(CA_OBJECT, CArray.guess_array_shape(v)).tap { |a| a[] = v }
      return words.as_type(type).copy
    end
  end
  private_class_method :cast_string

  # A true / false keyword of a Ruby method: true, false or nil (nil reads
  # as false), else ArgumentError naming the method and the keyword, as
  # ca_bool_arg does for a C one.
  def self.bool_arg(value, key, verb)
    return value if value == true || value == false
    return false if value.nil?
    raise ArgumentError, "#{verb}: #{key}: must be true or false (got #{value.inspect})"
  end
  private_class_method :bool_arg

  # The values given to a String array's constructor, each a String, or nil
  # or UNDEF (a masked cell, returned as nil).  Another value raises
  # TypeError, as CArray.string refuses it: a String array is built from
  # Strings, and a number is not taken as its text.
  def self.string_cells(values, holder)
    values.each_with_index.map do |v, i|
      next nil if v.nil? || UNDEF.equal?(v)
      next v if v.is_a?(String)
      raise TypeError, "cell #{i} is of class #{v.class}, not a String " \
                       "(a #{holder} holds Strings; UNDEF masks a cell)"
    end
  end
  private_class_method :string_cells

  # The products value * weight of an integer array and integer (or boolean)
  # weights, in a type that holds every one: int64 (uint64 where both are
  # unsigned), or object where a product may pass that range.  Other
  # operands multiply as they are.  The iterators' weighted sums sum these
  # products, so they answer as CArray#wsum does: an integer total where it
  # is in range.  Returns [products, unsigned] (unsigned: whether the total
  # is uint64 rather than int64), or +nil+ for weights that are not integer.
  # A boolean array weighs its 0/1 cells, as uint8.
  def integer_weighted_products(weights)
    return to_type(CA_UINT8).send(:integer_weighted_products, weights) if boolean? && ! face?
    return nil unless integer? && ! face?
    wint = weights.is_a?(Integer) ||
           (weights.is_a?(CArray) && ! weights.face? && (weights.integer? || weights.boolean?))
    return nil unless wint
    uns = [CA_UINT8, CA_UINT16, CA_UINT32, CA_UINT64]
    unsigned = uns.include?(data_type) &&
               (weights.is_a?(Integer) ? weights >= 0 : (weights.boolean? || uns.include?(weights.data_type)))
    type = unsigned ? CA_UINT64 : CA_INT64
    if bytes == 8 || ! weights.is_a?(CArray) || weights.bytes == 8
      bound = largest_magnitude(self) * largest_magnitude(weights)
      if bound >= (unsigned ? 2**64 : 2**63)
        w = weights.is_a?(CArray) ? weights.to_type(CA_OBJECT) : weights
        return [to_type(CA_OBJECT) * w, unsigned]
      end
    end
    w = weights.is_a?(CArray) ? weights.to_type(type) : weights
    [to_type(type) * w, unsigned]
  end
  private :integer_weighted_products

  # The largest magnitude of the present cells of an Integer or an integer
  # array, as an Integer (0 where none is present).
  private def largest_magnitude(v)
    return v.abs if v.is_a?(Integer)
    lo, hi = v.minmax
    return 0 if lo.equal?(UNDEF)
    [lo, hi].map { |x| x == true ? 1 : x == false ? 0 : x.abs }.max
  end

  # A total over integer_weighted_products: an object one (an Integer or an
  # object array) as int64 / uint64 where every value is in range, else
  # float64, as CArray#wsum answers.
  def self.integer_weighted_total(total, unsigned)
    lo, hi = unsigned ? [0, 2**64 - 1] : [-(2**63), 2**63 - 1]
    unless total.is_a?(CArray)
      return total if ! total.is_a?(Integer) || total.between?(lo, hi)
      return total.to_f
    end
    return total unless total.data_type == CA_OBJECT
    ok = total.to_a.flatten.all? { |x| x.equal?(UNDEF) || x.nil? || x.between?(lo, hi) }
    total.to_type(ok ? (unsigned ? CA_UINT64 : CA_INT64) : CA_FLOAT64)
  end
  private_class_method :integer_weighted_total

  # The data type in which the answers of pieces of one integer sum or prod
  # are put together: an answer is int64 / uint64 for a piece whose total is
  # in range and float64 for one whose total is not, and the whole answer is
  # then float64, as the core's own axis: answer is. Naming the type lets the
  # join take an integer past 2**53, which it otherwise refuses to round.
  # nil where the answers already share a type.
  def self.integer_total_join_type(answers)
    types = answers.map(&:data_type).uniq
    CA_FLOAT64 if types.size > 1 && types.include?(CA_FLOAT64)
  end
  private_class_method :integer_total_join_type

  # CA_OBJECT escape for the weighted-sum kernel (mkkernel object_escape:).
  # The C dispatcher (carray_kernels.c rb_ca_wsum_ki) intercepts CA_OBJECT
  # source and forwards here verbatim, because a per-cell object weighted sum
  # is more naturally (and exactly, for Rational / BigDecimal weights) a
  # +(self * weights).sum+ composition than a dedicated :object kernel branch.
  #
  # +weights+ takes the forms the numeric kernel takes: a scalar (or a
  # one-element CArray), an array of the shape of the reduced axes (taken in
  # ascending axis order), or an array of self.shape.  +opts+ is the trailing
  # options Hash (axis:/keep_axis:/min_count:/fill_value:) forwarded verbatim
  # by the C escape; it goes straight to +sum+.
  def wsum_object(weights, *rest) # :nodoc:
    opts = object_weighted_options(rest, "wsum")
    weights = weights_over_self_shape(weights, opts[:axis], "wsum")
    return (self * weights).sum(**opts)
  end
  private :wsum_object

  # is_close and is_equiv between integers no single integer type holds
  # (an Integer beyond int64 or beside a uint64 array, a signed array beside
  # a uint64 array), computed on Ruby Integers so the difference is exact.
  # +tol+ is a Float, zero, positive or infinite (the C entry checked it).
  def is_close_by_value(other, tol)
    integer_distance(other) <= tol
  end
  private :is_close_by_value

  # |a - b| <= tol * max(|a|, |b|), compared as Rationals.
  def is_equiv_by_value(other, tol)
    d = integer_distance(other)
    return d <= tol if tol.infinite?
    r = tol.to_r
    (d <= to_type(:object).abs * r) | (d <= object_operand(other).abs * r)
  end
  private :is_equiv_by_value

  def integer_distance(other)
    (to_type(:object) - object_operand(other)).abs
  end
  private :integer_distance

  def object_operand(v)
    v.is_a?(CArray) ? v.to_type(:object) : v
  end
  private :object_operand

  # CA_OBJECT escape for the weighted-mean kernel.  Weighted mean is
  # +Σ(w*v) / Σw+ over the cells valid after mask overlay (a masked value OR a
  # masked weight drops the cell from BOTH sums).  The denominator is guarded:
  # an empty / all-masked slab or weights summing to zero yields UNDEF (the
  # object analogue of the numeric kernel's 0/0 -> NaN, since objects have no
  # NaN).  Weight forms and +opts+ as in {#wsum_object}.
  def wmean_object(weights, *rest) # :nodoc:
    opts = object_weighted_options(rest, "wmean")
    axis      = opts[:axis]
    keep_axis = opts[:keep_axis]
    weights = weights_over_self_shape(weights, axis, "wmean")
    prod = self * weights
    wv   = (weights.is_a?(CArray) && !weights.scalar? ? weights : self * 0 + weights).copy
    wv[prod.is_masked] = UNDEF if prod.has_mask?
    nopt = { axis: axis, keep_axis: keep_axis }
    nopt[:min_count] = opts[:min_count] unless opts[:min_count].nil?
    num = prod.sum(**nopt)
    den = wv.sum(axis: axis, keep_axis: keep_axis)
    result =
      if den.is_a?(CArray)               # axis given, or keep_axis
        den = den.copy
        den[den.eq(0)] = UNDEF          # zero / empty denominator -> undetermined
        num.send(:quo_i, den)            # UNDEF propagates cell-wise
      elsif num.equal?(UNDEF) || den.equal?(UNDEF) || den == 0
        UNDEF                            # min_count unmet leaves num UNDEF
      else
        num.respond_to?(:quo) ? num.quo(den) : num / den
      end
    CArray.__fill_undefined_result_cells__(result, opts[:fill_value])
  end
  private :wmean_object

  # The options Hash the generated dispatcher forwards after the weights.
  # Anything else is a second positional argument, which the numeric
  # kernels refuse in the same words.
  def object_weighted_options(rest, name) # :nodoc:
    opts = rest.last.is_a?(Hash) ? rest.pop : {}
    unless rest.empty?
      raise ArgumentError,
            "#{name}: takes no positional arguments (given #{rest.size}); give " \
            "the axis as a keyword, e.g. a.#{name}(axis: 0) or a.#{name}(axis: [0, 1])"
    end
    opts
  end
  private :object_weighted_options

  # The weights of wsum / wmean as a scalar or an array of self.shape.  A
  # CScalar is a scalar; any other array, one with a single element included,
  # is held to the shapes.  An array of the shape of the reduced axes (in ascending axis order) is
  # repeated along the kept axes; any other shape is refused, with the same
  # message as the numeric kernel.
  def weights_over_self_shape(weights, axis, name) # :nodoc:
    if weights.nil?
      raise TypeError, "#{name}: nil is not a weight; give a number, or a CArray of weights"
    end
    unless weights.is_a?(CArray)
      return weights
    end
    if weights.scalar?
      w = weights[0]
      # A masked weight stays a masked scalar, which masks every cell of the
      # product (UNDEF itself is no operand).
      return CScalar.new(CA_OBJECT).tap { |m| m[0] = UNDEF } if UNDEF.equal?(w)
      # A boolean cell reads as true / false; as a weight it is 1 / 0.
      w = (w ? 1 : 0) if weights.data_type == CA_BOOLEAN
      return w
    end
    if weights.shape == self.shape
      return weights
    end
    axes = case axis
           when nil     then (0...self.ndim).to_a
           when Integer then [axis]
           else              axis
           end
    axes = axes.map { |a| ( a < 0 ) ? a + self.ndim : a }.sort
    reduced_shape = axes.map { |a| self.shape[a] }
    unless weights.shape == reduced_shape
      raise ArgumentError,
            "#{name}: weights of shape #{weights.shape.inspect} not accepted " \
            "(expected a scalar, the shape of the reduced axes " \
            "#{reduced_shape.inspect}, or self.shape #{self.shape.inspect})"
    end
    spread = self.shape.each_index.map { |i| axes.include?(i) ? self.shape[i] : 1 }
    return weights.reshape(*spread).broadcast_to(*self.shape)
  end
  private :weights_over_self_shape

  # Define on +mod+ one method per name in +names+, each a `def` that passes
  # its own name and its arguments to the private method +to+:
  #
  #   CArray.send(:define_named_methods, self, [:sum, :min], :fold_reduction)
  #   # def sum(...) = fold_reduction(:sum, ...)
  #
  # A method made by define_method carries no name in its frame, so an error
  # raised inside it cannot name the method the user called; a `def` does.
  # With +super_block+ the method passes its arguments as an Array and a Hash,
  # and a block that calls the method it overrides with the arguments the
  # block is given (`yield(*args, **kw)`).
  #
  # With +template+ (and no +to+) each method is written out from it, for a
  # method on a path where a helper call would cost: __NAME__ is the name and
  # __VALUE__ the value +names+ (a Hash) gives it, inspected.
  NAMED_METHOD = /\A(?:[a-z_]\w*[?!]?|\+|-|\*\*?|\/|%|<=>|==|<=?|>=?|<<|>>|&|\||\^|~|[+-]@)\z/
  private_constant :NAMED_METHOD
  def self.define_named_methods(mod, names, to = nil, super_block: false, template: nil)
    loc = caller_locations(1, 1).first
    names.each do |name, value|
      unless name.to_s.match?(NAMED_METHOD)
        raise ArgumentError, "define_named_methods: #{name.inspect} is not a method name"
      end
      src = if template
              template.gsub("__NAME__", name.to_s).gsub("__VALUE__", value.inspect)
            elsif super_block
              "def #{name}(*args, **kw, &blk)\n" \
              "  #{to}(:#{name}, args, kw) { |*a, **k| super(*a, **k, &blk) }\n" \
              "end\n"
            else
              "def #{name}(...)\n  #{to}(:#{name}, ...)\nend\n"
            end
      mod.class_eval(src, loc.path, loc.lineno)
    end
  end
  private_class_method :define_named_methods

  # CArray.promote_list, its refusal named after the verb that gave it the
  # list (stack, meld, concatenate, ...), not after promote_list.
  #
  # Without data_type:, a 64-bit integer array meets a float64 or cmplx128
  # one in that type, which holds every integer only up to 2**53. The pieces
  # are joined value for value, so an integer past 2**53 would be rounded:
  # that list is refused, as promote_list refuses a pair whose common type
  # changes values (int32 with float32). Smaller integers join as before.
  def self.promote_list_for(verb, list, data_type: nil)
    out = begin
      CArray.promote_list(list, data_type: data_type)
    rescue ArgumentError, TypeError, CArray::DataTypeError => e
      raise unless e.message.start_with?("promote_list: ")
      raise e.class, "#{verb}: #{e.message.delete_prefix("promote_list: ")}"
    end
    refuse_rounded_64bit_integers(verb, list, out) if data_type.nil?
    out
  end
  private_class_method :promote_list_for

  def self.refuse_rounded_64bit_integers(verb, list, out)
    common = out.first&.data_type
    return unless common == CA_FLOAT64 || common == CA_CMPLX128
    list.each do |piece|
      next unless piece.is_a?(CArray)
      next unless piece.data_type == CA_INT64 || piece.data_type == CA_UINT64
      next if piece.count_not_masked == 0
      big = [piece.min.abs, piece.max.abs].max
      next if big <= 2**53
      raise CArray::DataTypeError,
            "#{verb}: #{CArray.data_type_name(piece.data_type)} and " \
            "#{CArray.data_type_name(common)} meet in " \
            "#{CArray.data_type_name(common)}, which does not hold #{big} " \
            "(past 2**53); name the type to join them in (object holds both)"
    end
  end
  private_class_method :refuse_rounded_64bit_integers

end

