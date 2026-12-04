#  CAStruct::Builder -- the DSL backend behind CArray.struct { ... } and
#  CArray.union { ... }.  Autoloaded from lib/carray/struct.rb on first
#  reference to CAStruct::Builder, so applications that only consume
#  pre-defined struct classes never load the Builder.

# ---------------------------------------------------------------------
#
# Struct Builder Class
#
# ---------------------------------------------------------------------

class CAStruct::Builder  # :nodoc:

  class Member # :nodoc:

    def initialize(name, type, opt={})
      @name, @type, @opt = name, type, opt
      if @type == :bitfield
        # Bit members carry their own offset/length math via the
        # Builder's bit() method; the standard byte cursor in
        # member() does not advance for them.  Setting byte_length=0
        # keeps any defensive byte-loop arithmetic harmless.
        @bytes       = 0
        @byte_length = 0
      elsif @type.kind_of?(CArray)
        @type = @type.copy
        @byte_length = @type.bytes * @type.elements
        @bytes  = 0
      else
        data_type, @bytes = CArray.guess_type_and_bytes(@type, @opt[:bytes])
        if data_type == CA_OBJECT
          raise CAStruct::DefinitionError,
                "CA_OBJECT cannot be a member of struct or union"
        end
        @byte_length = @bytes
      end
      @offset = @opt[:offset]
    end

    attr_reader :name, :type, :offset, :bytes, :byte_length, :opt

  end

  # Build the DISPATCH_TABLE for a finalized MEMBER_TABLE.
  # Returns `{ name => [reader_proc, writer_proc] }` where each Proc
  # closes over the per-member offset / opts.  Called once, at the
  # bottom of `define`.  Public so it can be tested in isolation.
  #
  # `data_size` is the struct's DATA_SIZE; needed up front so we can
  # bounds-check bit-field projections at definition time rather than
  # at first access.
  def self.build_dispatch_table(member_table, data_size)
    dispatch = {}
    member_table.each do |name, entry|
      offset, type, opts = *entry
      case
      when type == :bitfield
        dispatch[name] = build_bitfield_dispatcher(name, opts, data_size)
      when type.is_a?(Class)
        dispatch[name] = build_nested_struct_dispatcher(offset, type)
      when type.is_a?(CArray)
        dispatch[name] = build_carray_template_dispatcher(offset, type)
      else
        dispatch[name] = build_primitive_dispatcher(offset, type, opts)
      end
    end
    dispatch
  end

  # CIFY: build the FAST_PRIMITIVES table consumed by the C-native
  # CAStruct#[] / #[]=.  Includes the members the C path can handle
  # without allocating any CAField / CABitfield / CAByteSwap view:
  #
  #   - Plain primitives (int8..uint64, float32/64) without `endian:`
  #   - Bit-fields: word load + shift + mask in C
  #   - Endian-tagged primitives: __builtin_bswap in C, but
  #     only when the requested endian differs from the host -- when
  #     they match, the member is folded into the primitive path with
  #     no swap at all.
  #
  # Bit-fields whose spanning power-of-2 word reaches past
  # `data_size` cannot be fast-pathed (CABitfield's existing guard
  # also rejects them); they fall through to DISPATCH_TABLE so the
  # Ruby Proc can produce a clear DefinitionError-style failure.
  #
  # Nested-struct / CArray-template / fixlen / cmplx / object stay
  # absent; for them the C path falls back to DISPATCH_TABLE's Proc.
  #
  # Entry shape: `name => [kind, ...args]` (frozen Array).
  #
  #   FAST_KIND_PRIMITIVE = 0
  #     [0, offset, ca_type_code]
  #   FAST_KIND_BITFIELD = 1
  #     [1, start_byte, view_bytes, bit_in_word, bits]
  #   FAST_KIND_ENDIAN = 2
  #     [2, offset, ca_type_code]
  #
  # Kind tags are kept in sync with FAST_KIND_* in
  # ext/carray_struct.c.
  FAST_KIND_PRIMITIVE = 0
  # @!visibility private
  FAST_KIND_BITFIELD  = 1
  # @!visibility private
  FAST_KIND_ENDIAN    = 2

  # @!visibility private
  private_class_method def self.build_fast_primitives(member_table, data_size = nil)
    fast = {}
    host_endian = CArray.endian
    member_table.each do |name, entry|
      offset, type, opts = *entry
      case
      when type == :bitfield
        fast_entry = build_fast_bitfield_entry(opts, data_size)
        fast[name] = fast_entry if fast_entry
      when type.is_a?(Class)
        # nested struct — DISPATCH_TABLE
      when type.is_a?(CArray)
        # CArray template — DISPATCH_TABLE
      else
        type_code = FAST_PRIMITIVE_TYPE_CODES[type]
        next unless type_code
        endian = opts && opts[:endian]
        if endian && endian_needs_swap?(endian, host_endian) &&
           ENDIAN_FAST_TYPE_CODES.include?(type_code)
          fast[name] = [FAST_KIND_ENDIAN, offset, type_code].freeze
        else
          fast[name] = [FAST_KIND_PRIMITIVE, offset, type_code].freeze
        end
      end
    end
    fast
  end

  # Bit-field FAST entry, mirroring build_bitfield_dispatcher's
  # geometry calculation but emitting the C-friendly tuple
  # [FAST_KIND_BITFIELD, start_byte, view_bytes, bit_in_word, bits].
  # Returns nil if the field can't be fast-pathed (e.g. its spanning
  # word reaches past DATA_SIZE -- the existing build_bitfield_dispatcher
  # raises in that case at definition time; here we just bow out and
  # let DISPATCH_TABLE raise).
  private_class_method def self.build_fast_bitfield_entry(opts, data_size)
    bits       = opts[:bits]
    bit_offset = opts[:bit_offset]
    start_byte = bit_offset / 8
    bit_in_word = bit_offset % 8
    span       = (bit_offset + bits + 7) / 8 - start_byte
    view_bytes = case
                 when span <= 1 then 1
                 when span <= 2 then 2
                 when span <= 4 then 4
                 else                8
                 end
    return nil if data_size && start_byte + view_bytes > data_size
    [FAST_KIND_BITFIELD, start_byte, view_bytes, bit_in_word, bits].freeze
  end

  # True iff a member tagged with the given `endian:` keyword needs
  # an actual byte swap on the current host.  Matches CArray#endian's
  # short-circuit logic: :preserve and :native are always identity;
  # :big / :little are identity when the host already matches.
  private_class_method def self.endian_needs_swap?(endian_sym, host_endian)
    case endian_sym
    when :preserve, :native then false
    when :big, :little then host_endian != endian_sym
    else false   # unknown sym — be conservative, defer to DISPATCH_TABLE
    end
  end

  # Symbol → CA_* integer constant for the primitive numeric types
  # the C fast path handles directly.  Anything missing here routes
  # through DISPATCH_TABLE (slower but correct).
  # These values are consumed by the C-side FAST_PRIMITIVES dispatcher
  # (ext/carray_struct.c) which expects raw int8_t data_type codes via
  # NUM2INT.  CA_* are Symbols, so we eagerly convert to Integer codes
  # here at definition time.
  FAST_PRIMITIVE_TYPE_CODES = {
    :boolean => CArray.data_type_code(CA_BOOLEAN),
    :int8    => CArray.data_type_code(CA_INT8),
    :uint8   => CArray.data_type_code(CA_UINT8),
    :int16   => CArray.data_type_code(CA_INT16),
    :uint16  => CArray.data_type_code(CA_UINT16),
    :int32   => CArray.data_type_code(CA_INT32),
    :uint32  => CArray.data_type_code(CA_UINT32),
    :int64   => CArray.data_type_code(CA_INT64),
    :uint64  => CArray.data_type_code(CA_UINT64),
    :float32 => CArray.data_type_code(CA_FLOAT32),
    :float64 => CArray.data_type_code(CA_FLOAT64),
  }.freeze

  # ca_type_code → eligible for the endian-swapped fast path.  1-byte
  # types are excluded because byte-swap is a no-op (they go through
  # the plain primitive path).  Complex types are excluded too;
  # their per-component swap matches CAByteSwap behaviour and stays
  # on the DISPATCH_TABLE Proc.  Values are Integer codes (same
  # rationale as FAST_PRIMITIVE_TYPE_CODES above).
  ENDIAN_FAST_TYPE_CODES = FAST_PRIMITIVE_TYPE_CODES.values_at(
    :int16, :uint16, :int32, :uint32, :int64, :uint64,
    :float32, :float64,
  ).freeze

  # -- per-kind dispatcher builders -------------------------------------

  private_class_method def self.build_bitfield_dispatcher(name, opts, data_size)
    bits       = opts[:bits]
    bit_offset = opts[:bit_offset]
    start_byte = bit_offset / 8
    bit_in_byte = bit_offset % 8
    span       = (bit_offset + bits + 7) / 8 - start_byte
    view_bytes = case
                 when span <= 1 then 1
                 when span <= 2 then 2
                 when span <= 4 then 4
                 else                8
                 end
    if start_byte + view_bytes > data_size
      raise CAStruct::DefinitionError,
            "bit member #{name.inspect} (bit_offset=#{bit_offset}, " \
            "bits=#{bits}) needs a #{view_bytes}-byte view starting " \
            "at byte #{start_byte}, but the record is only " \
            "#{data_size} bytes — deferred to A.3+ (multi-byte bit " \
            "members spanning unaligned record tails)"
    end
    vtype = {1 => :uint8, 2 => :uint16, 4 => :uint32, 8 => :uint64}[view_bytes]
    range = bit_in_byte..(bit_in_byte + bits - 1)
    # The word is read little-endian on every host: bits are numbered
    # byte by byte from the record's start, as the layout places them.
    reader = ->(data) {
      data.field(start_byte, vtype).endian(:little).bitfield(range)[0]
    }
    writer = ->(data, val) {
      data.field(start_byte, vtype).endian(:little).bitfield(range)[0] = val
    }
    [reader, writer].freeze
  end

  # @!visibility private
  # A nested member reads as an element of the nested struct over the
  # parent's own bytes (a field view), so writing to it writes to the
  # parent, as writing to an array member does.  A frozen parent gives a
  # frozen nested element.
  private_class_method def self.build_nested_struct_dispatcher(offset, nested_class)
    reader = ->(data) {
      element = nested_class.allocate
      element.instance_variable_set(:@data, data.field(offset, nested_class).send(:face_storage))
      element.freeze if data.frozen?
      element
    }
    writer = ->(data, val) { data.field(offset, nested_class)[0] = val }
    [reader, writer].freeze
  end

  # @!visibility private
  private_class_method def self.build_carray_template_dispatcher(offset, template)
    reader = ->(data) { data.field(offset, template)[0, false] }
    writer = ->(data, val) { data.field(offset, template)[0, false] = val }
    [reader, writer].freeze
  end

  # @!visibility private
  private_class_method def self.build_primitive_dispatcher(offset, type, opts)
    # Specialise the reader/writer to the smallest amount of work
    # this particular member needs: no opts → 2-arg field; opts with
    # only :bytes → 3-arg field; opts with :endian → 3-arg field +
    # endian view chain.
    endian = opts && opts[:endian]
    if opts.nil?
      reader = ->(data) { data.field(offset, type)[0] }
      writer = ->(data, val) { data.field(offset, type)[0] = val }
    elsif endian.nil?
      reader = ->(data) { data.field(offset, type, opts)[0] }
      writer = ->(data, val) { data.field(offset, type, opts)[0] = val }
    else
      # CArray#field only accepts `bytes:`; the endian swap is applied by
      # the chained #endian view, not by field.  Strip :endian from the
      # hash handed to field so it is not rejected.
      field_opts = opts.reject { |k, _| k == :endian }
      if field_opts.empty?
        reader = ->(data) { data.field(offset, type).endian(endian)[0] }
        writer = ->(data, val) { data.field(offset, type).endian(endian)[0] = val }
      else
        reader = ->(data) { data.field(offset, type, field_opts).endian(endian)[0] }
        writer = ->(data, val) {
          data.field(offset, type, field_opts).endian(endian)[0] = val
        }
      end
    end
    [reader, writer].freeze
  end

  # @!visibility private
  # Shared with every Ractor when it can be.  A member whose type is an
  # array template holds a CArray, which cannot be shared, and its struct
  # is then used in the main Ractor only.
  private_class_method def self.shareable(object)
    Ractor.make_shareable(object)
  rescue Ractor::Error
    object.freeze
  end

  # The alignment of each member type, as the C compiler lays it out
  # (data type Symbol => bytes), and of a pointer.
  ALIGN_TABLE = Ractor.make_shareable(
    CArray.const_get(:STRUCT_ALIGNMENT).reject { |type, _| type == :voidp })
  ALIGN_VOIDP = CArray.const_get(:STRUCT_ALIGNMENT)[:voidp]
  private_constant :ALIGN_TABLE, :ALIGN_VOIDP

  # Raises ArgumentError when `opt` names a key outside `allowed`.  The
  # options are read one key at a time, so a misspelt key would otherwise
  # be ignored and the layout would change without a word.
  private_class_method def self.check_keys!(opt, allowed, where)
    unknown = opt.keys - allowed
    return if unknown.empty?
    raise ArgumentError, "#{where}: unknown keyword#{unknown.size > 1 ? "s" : ""}: " +
                         unknown.map(&:inspect).join(", ")
  end

  BUILDER_KEYS = [:pack, :size, :order_by].freeze
  MEMBER_KEYS  = [:offset, :bytes, :endian].freeze
  NESTED_KEYS  = (BUILDER_KEYS + [:type, :offset]).freeze

  def initialize(type, opt = {})
    CAStruct::Builder.send(:check_keys!, opt, BUILDER_KEYS, type.to_s)
    # pack: 1 places each member right after the previous one; nil aligns
    # each member to its type. A packing bound other than 1 is not
    # implemented, so it is refused rather than read as 1.
    unless opt[:pack].nil? or opt[:pack].equal?(1)
      raise CAStruct::DefinitionError,
            "invalid :pack value #{opt[:pack].inspect} (expected nil or 1)"
    end
    @type       = type       ### :struct or :union
    @align      = opt[:pack] ### nil aligns each member, 1 packs them
    @members    = []         ### array of CArray::Struct::Builder::Member
    @offset     = 0          ### offset of each member and size of struct
    @extent     = 0          ### furthest byte any member reaches
    @align_max  = 1          ### maximum of alignment among members
    @size       = opt[:size] ### user defined struct size
    @bit_offset = 0          ### 0..7, sub-byte position for bitfield accumulator
    @order_by   = opt[:order_by] ### member names the records are ordered by
  end

  # The `order_by:` members, as member names.  Each has to be a member of
  # this struct that holds one ordered value: not a nested record, an array
  # member or a complex number.
  def order_keys(table)
    keys = Array(@order_by).map(&:to_s)
    if keys.empty?
      raise CAStruct::DefinitionError, "order_by: names no member"
    end
    keys.each do |key|
      unless table.key?(key)
        raise CAStruct::DefinitionError, "order_by: #{key.inspect} is not a member"
      end
      type = table[key][1]
      if type.is_a?(Class) && type <= CAStruct
        raise CAStruct::DefinitionError,
              "order_by: #{key.inspect} is a nested record; order by its members instead"
      end
      if type.is_a?(CArray)
        raise CAStruct::DefinitionError,
              "order_by: #{key.inspect} is an array member, which has no order"
      end
      if [:cmplx64, :cmplx128].include?(type)
        raise CAStruct::DefinitionError,
              "order_by: #{key.inspect} is complex, which has no order"
      end
    end
    keys.freeze
  end
  private :order_keys

  # Round up the byte cursor if the bitfield accumulator is mid-byte.
  # Called before placing a non-bit member so the byte member starts
  # on a clean byte boundary (and after the body is fully built so
  # DATA_SIZE includes the trailing bits' byte).
  def flush_bit_offset
    if @bit_offset > 0
      @offset += 1
      @bit_offset = 0
    end
  end
  private :flush_bit_offset

  # Runs the definition block and returns the struct class it describes.
  private def define(&block)
    # ---
    case block.arity
    when 1
      block.call(self)      ### struct/union definition block
    when -1, 0
      instance_exec(&block) ### struct/union definition block
    else
      raise CAStruct::DefinitionError,
            "invalid # of block parameters (expected 0 or 1)"
    end
    # Flush any trailing bit accumulator so DATA_SIZE includes the
    # final byte that carries the last bit member's tail.
    flush_bit_offset
    # ---
    # Detect duplicate member names before doing anything else.  A
    # duplicate would silently overwrite MEMBER_TABLE entries and
    # produce a struct whose MEMBERS list contains the same name
    # twice, which downstream code (MEMBERS.map { ... }, define_method
    # loop, .spec) cannot recover from cleanly.
    seen = {}
    dups = []
    @members.each do |mem|
      if seen[mem.name]
        dups << mem.name
      else
        seen[mem.name] = true
      end
    end
    unless dups.empty?
      raise CAStruct::DefinitionError,
            format("duplicate member name(s): %s",
                   dups.uniq.map(&:inspect).join(", "))
    end
    # ---
    case @type
    when :struct
      klass = Class.new(CAStruct)
    when :union
      klass = Class.new(CAUnion)
    end
    # ---
    # A member placed by an explicit offset can end before an earlier one
    # does, so the body runs to the furthest member, not the last one.
    @offset = @extent if @extent > @offset
    if @align.nil?
      @offset = alignment(@offset, :align_max)
    end
    if @size
      if @size < @offset
        raise CAStruct::DefinitionError,
              format("declared :size (%d) is smaller than packed body (%d)",
                     @size, @offset)
      end
      @offset = @size
    end
    klass.const_set(:DATA_SIZE, @offset)   ### required element as data class
    # ---
    table = Hash.new
    names = []
    @members.each do |mem|
      name   = mem.name
      type   = mem.type
      offset = mem.offset
      bytes  = mem.bytes
      if type == :bitfield
        # Bit members carry their addressing info (bits + bit_offset)
        # in opts; CAStruct#[] / #[]= dispatches on this type and
        # routes to @data.bitfield(bit_offset, bits).
        table[name] = [offset, :bitfield,
                       { :bits       => mem.opt[:bits],
                         :bit_offset => mem.opt[:bit_offset] }]
      elsif bytes
        ent = {:bytes => bytes}
        ent[:endian] = mem.opt[:endian] if mem.opt[:endian]
        table[name] = [offset, type, ent]
      elsif mem.opt[:endian]
        table[name] = [offset, type, {:endian => mem.opt[:endian]}]
      else
        table[name] = [offset, type]
      end
      names.push(name)
    end
    table.freeze
    names.freeze
    klass.const_set(:MEMBER_TABLE, self.class.send(:shareable, table))   ### required element as data class
    klass.const_set(:MEMBERS, self.class.send(:shareable, names))
    klass.const_set(:ORDER_BY, self.class.send(:shareable, order_keys(table))) if @order_by
    # ---
    # Step 3 dispatch table: precompute a per-member [reader, writer]
    # Proc pair so `record[name]` is one Hash lookup + one Proc call,
    # with no `case type` reclassification on each access.  All bounds
    # checks and view-shape decisions happen here, once, at class
    # definition time.
    klass.const_set(:DISPATCH_TABLE,
                    self.class.send(:shareable, self.class.build_dispatch_table(table, @offset)))
    # Also precompute FAST_PRIMITIVES, the subset of members that the
    # C-side `[]` / `[]=` can handle without
    # allocating a CAField view.  Entries are `[offset, type_code]`;
    # the C reader does a typed memcpy + INT2FIX/DBL2NUM/... directly
    # on @data.ptr + offset.  Bit / endian / nested / template / fixlen
    # members are absent here -- they stay on the DISPATCH_TABLE Proc
    # path.
    klass.const_set(:FAST_PRIMITIVES,
                    self.class.send(:build_fast_primitives, table, @offset).freeze)
    # ---
    # An accessor for each member, unless the name is already a method of
    # the element (hash, size, class, initialize, ...): the accessor would
    # replace it.  Such a member is read as s["name"] only, as a record
    # array's members always are.
    klass.module_eval {
      taken = ->(m) { method_defined?(m) || private_method_defined?(m) }
      names.each do |name|
        Ractor.make_shareable(name)   # the accessors below capture it
        unless taken.(name)
          define_method(name, &Ractor.make_shareable(proc {
            return self[name]
          }))
        end
        unless taken.("#{name}=")
          define_method("#{name}=", &Ractor.make_shareable(proc { |val|
            return self[name] = val
          }))
        end
      end
    }
    # ---
    return klass
  end

  private

  def alignment(addr, data_type, opt={})
    # ALIGN_TABLE keys are data type Symbols.  Dispatch on
    # Symbol directly; the Integer path (= raw data_type code) maps via the
    # canonical Symbol name.
    case data_type
    when :align_max
      align = @align_max
    when Symbol
      align = ALIGN_TABLE[data_type]
      unless align
        data_type, bytes = CArray.guess_type_and_bytes(data_type, opt[:bytes])
        return alignment(addr, data_type, :bytes=>bytes)
      end
    when Integer
      align = ALIGN_TABLE[CArray.data_type_name(data_type).to_sym]
    when CArray, Class
      align = ALIGN_VOIDP
    else
      data_type, bytes = CArray.guess_type_and_bytes(data_type, opt[:bytes])
      return alignment(addr, data_type, :bytes=>bytes)
    end
    if align > @align_max
      @align_max = align
    end
    if ( d = addr % align ) != 0
      addr += (align - d)
    end
    return addr
  end

  def pack(addr, align, opt={})
    if addr < 0
      raise CAStruct::DefinitionError, format("negative member offset: %d", addr)
    end
    if ( addr % align ) != 0
      raise CAStruct::DefinitionError,
            format("invalid offset for packing: %d not aligned to %d", addr, align)
    end
    return addr
  end

  public

  # @overload member(data_type, id = nil, opt = {})
  #   Declares a member with the given storage `data_type`. Used
  #   internally by the typed DSL methods (`int32`, `float64`, ...);
  #   call directly to place a custom template or nested type.
  #   @param data_type [Object] data type (Symbol, Integer, CArray
  #     template, or nested struct class).
  #   @param id [Symbol, String, nil] member name; auto-generated
  #     when `nil`.
  #   @param opt [Hash] member options (`:offset`, `:bytes`, `:endian`, ...).
  #   @return [Member]
  def member(data_type, id = nil, opt = {})
    CAStruct::Builder.send(:check_keys!, opt, MEMBER_KEYS, "member")
    opt = opt.clone
    # If a bit member sequence was in flight, round up to a clean byte
    # boundary before placing this byte-typed member.
    flush_bit_offset
    if id
      id = id.to_s
    else
      id = "#{@members.size}"
    end
    case @type
    when :struct                           ### struct
      case @align
      when nil                             ### -- aligned
        if opt[:offset]
          raise CAStruct::DefinitionError,
                "offset: places a member only in a packed struct (pass pack:)"
        end
        @offset = alignment(@offset, data_type, opt)
        opt[:offset] = @offset
      else                                 ### -- packed
        if opt[:offset]                    ### ---- explicit offset
          @offset = pack(opt[:offset], @align, opt)
        else
          opt[:offset] = @offset           ### ---- auto offset
        end
      end
      mem = Member.new(id, data_type, opt)
      @members.push(mem)
      @offset += mem.byte_length
      @extent = @offset if @offset > @extent
    when :union                            ### union
      if opt[:offset] && opt[:offset] != 0
        raise CAStruct::DefinitionError,
              "a union member is always at offset 0 (got offset: #{opt[:offset]})"
      end
      alignment(0, data_type, opt)
      opt[:offset] = 0
      mem = Member.new(id, data_type, opt)
      @members.push(mem)
      if mem.byte_length > @offset
        @offset = mem.byte_length
      end
    end
  end

  # @overload struct(*names, &block)
  #   Declares a nested struct member. With a block, defines an
  #   inline nested struct; otherwise requires `type:` naming an
  #   existing {CAStruct} subclass.
  #   @param names [Array<Symbol>] member names.
  #   @return [Class] the nested struct class.
  #   @raise [CAStruct::DefinitionError] when neither a block nor
  #     `type:` is provided.
  def struct(*args, &block)
    opt = args.last.is_a?(Hash) ? args.pop : {}
    CAStruct::Builder.send(:check_keys!, opt, NESTED_KEYS, "struct")
    if block
      inner = {:pack => @align}.update(opt.slice(*BUILDER_KEYS))
      st = self.class.new(:struct, inner).send(:define, &block)
    elsif opt[:type] and opt[:type] <= CAStruct
      st = opt[:type]
    else
      raise CAStruct::DefinitionError,
            "no type given for nested struct member (pass a block or :type)"
    end
    place = opt.key?(:offset) ? {:offset => opt[:offset]} : {}
    args.each do |arg|
      member(st, arg, place)
    end
    return st
  end

  # @overload union(*names, &block)
  #   Declares a nested union member. With a block, defines an
  #   inline nested union; otherwise requires `type:` naming an
  #   existing {CAUnion} subclass.
  #   @param names [Array<Symbol>] member names.
  #   @return [Class] the nested union class.
  #   @raise [CAStruct::DefinitionError] when neither a block nor
  #     `type:` is provided.
  def union(*args, &block)
    opt = args.last.is_a?(Hash) ? args.pop : {}
    CAStruct::Builder.send(:check_keys!, opt, NESTED_KEYS, "union")
    if block
      inner = {:pack => @align}.update(opt.slice(*BUILDER_KEYS))
      st = self.class.new(:union, inner).send(:define, &block)
    elsif opt[:type] and opt[:type] <= CAStruct
      st = opt[:type]
    else
      raise CAStruct::DefinitionError,
            "no type given for nested union member (pass a block or :type)"
    end
    place = opt.key?(:offset) ? {:offset => opt[:offset]} : {}
    args.each do |arg|
      member(st, arg, place)
    end
    return st
  end

  # @overload array(*names, type:)
  #   Declares one or more members holding a CArray template.
  #   @param names [Array<Symbol>] member names.
  #   @return [void]
  #   @raise [CAStruct::DefinitionError] when `type:` is not a
  #     CArray template.
  def array(*args)
    opt = args.last.is_a?(Hash) ? args.pop : {}
    CAStruct::Builder.send(:check_keys!, opt, [:type, :offset], "array")
    if not opt[:type] or not opt[:type].kind_of?(CArray)
      raise CAStruct::DefinitionError,
            "no :type given for array member (expected a CArray template)"
    end
    place = opt.key?(:offset) ? {:offset => opt[:offset]} : {}
    args.each do |arg|
      member(opt[:type], arg, place)
    end
  end

  # @overload bit(name, bits:)
  #   Declares a bitfield member. Bits accumulate within the
  #   current byte; when a byte member follows, the cursor rounds
  #   up to the next byte boundary. Only supported in `:struct`
  #   (not `:union`) and always requires a name.  A member of more
  #   than one bit keeps the low `bits` bits of an Integer written to
  #   it (300 into 3 bits is 4), through an element or the member's
  #   column alike; a one-bit member is boolean.
  #   @param name [Symbol, String] member name.
  #   @param bits [Integer] bit width in `1..64`.
  #   @return [void]
  #   @raise [CAStruct::DefinitionError] on `:union` context, a
  #     missing name, or an invalid `bits` value.
  def bit(name, bits:)
    if @type == :union
      raise CAStruct::DefinitionError,
            "bit members in :union are not supported"
    end
    if name.nil?
      raise CAStruct::DefinitionError,
            "bit member must have a name (no anonymous bit padding)"
    end
    unless bits.is_a?(Integer) && bits >= 1 && bits <= 64
      raise CAStruct::DefinitionError,
            "bit member requires bits: as an Integer in 1..64 (got #{bits.inspect})"
    end
    total_bit_offset = @offset * 8 + @bit_offset
    # A bit member is read from one word of up to 8 bytes starting at the
    # byte it begins in, so it may not reach past the 64th bit of that word.
    if (total_bit_offset % 8) + bits > 64
      raise CAStruct::DefinitionError,
            "bit member #{name.to_s.inspect} (bits: #{bits}) starts at bit " \
            "#{total_bit_offset % 8} of a byte and would span more than 8 bytes"
    end
    mem = Member.new(name.to_s, :bitfield,
                     {:bits       => bits,
                      :bit_offset => total_bit_offset,
                      :offset     => @offset})
    @members.push(mem)
    @bit_offset += bits
    while @bit_offset >= 8
      @offset += 1
      @bit_offset -= 8
    end
    if @align_max < 1
      @align_max = 1
    end
  end

  # @!visibility private
  VALID_ENDIAN = [:preserve, :native, :big, :little].freeze

  # Validate the `endian:` option on a typed-member declaration.
  # `allow` is false for non-numeric types (e.g. fixlen) where a
  # byte-swap view would mangle the value.
  private_class_method def self.validate_endian!(opt, typename, allow)
    return unless opt.key?(:endian)
    unless allow
      raise CAStruct::DefinitionError,
            "endian: is not supported for #{typename} members"
    end
    unless VALID_ENDIAN.include?(opt[:endian])
      raise CAStruct::DefinitionError,
            "endian: must be one of #{VALID_ENDIAN.inspect} " \
            "(got #{opt[:endian].inspect})"
    end
  end

  # @!group Members by type

  # @!method boolean(*names, offset: nil, endian: nil)
  #   Declares one `:boolean` member for each name, in order.
  #   @param names [Array<Symbol, String, nil>] member names; `nil`
  #     declares an unnamed member, which serves as padding.
  #   @param offset [Integer, nil] byte offset of the member in a packed
  #     struct (`pack:`), in place of the next position.
  #   @param endian [Symbol, nil] byte order of the stored value:
  #     `:preserve`, `:native`, `:big` or `:little`.
  #   @return [void]
  #   @raise [CAStruct::DefinitionError] when no name is given, or when
  #     `offset:` is given in a struct that is not packed.
  #   @raise [ArgumentError] on an unknown keyword.

  # @!method int8(*names, offset: nil, endian: nil)
  #   Declares one `:int8` member for each name, in order.
  #   @param names [Array<Symbol, String, nil>] member names; `nil`
  #     declares an unnamed member, which serves as padding.
  #   @param offset [Integer, nil] byte offset of the member in a packed
  #     struct (`pack:`), in place of the next position.
  #   @param endian [Symbol, nil] byte order of the stored value:
  #     `:preserve`, `:native`, `:big` or `:little`.
  #   @return [void]
  #   @raise [CAStruct::DefinitionError] when no name is given, or when
  #     `offset:` is given in a struct that is not packed.
  #   @raise [ArgumentError] on an unknown keyword.

  # @!method uint8(*names, offset: nil, endian: nil)
  #   Declares one `:uint8` member for each name, in order.
  #   @param names [Array<Symbol, String, nil>] member names; `nil`
  #     declares an unnamed member, which serves as padding.
  #   @param offset [Integer, nil] byte offset of the member in a packed
  #     struct (`pack:`), in place of the next position.
  #   @param endian [Symbol, nil] byte order of the stored value:
  #     `:preserve`, `:native`, `:big` or `:little`.
  #   @return [void]
  #   @raise [CAStruct::DefinitionError] when no name is given, or when
  #     `offset:` is given in a struct that is not packed.
  #   @raise [ArgumentError] on an unknown keyword.

  # @!method int16(*names, offset: nil, endian: nil)
  #   Declares one `:int16` member for each name, in order.
  #   @param names [Array<Symbol, String, nil>] member names; `nil`
  #     declares an unnamed member, which serves as padding.
  #   @param offset [Integer, nil] byte offset of the member in a packed
  #     struct (`pack:`), in place of the next position.
  #   @param endian [Symbol, nil] byte order of the stored value:
  #     `:preserve`, `:native`, `:big` or `:little`.
  #   @return [void]
  #   @raise [CAStruct::DefinitionError] when no name is given, or when
  #     `offset:` is given in a struct that is not packed.
  #   @raise [ArgumentError] on an unknown keyword.

  # @!method uint16(*names, offset: nil, endian: nil)
  #   Declares one `:uint16` member for each name, in order.
  #   @param names [Array<Symbol, String, nil>] member names; `nil`
  #     declares an unnamed member, which serves as padding.
  #   @param offset [Integer, nil] byte offset of the member in a packed
  #     struct (`pack:`), in place of the next position.
  #   @param endian [Symbol, nil] byte order of the stored value:
  #     `:preserve`, `:native`, `:big` or `:little`.
  #   @return [void]
  #   @raise [CAStruct::DefinitionError] when no name is given, or when
  #     `offset:` is given in a struct that is not packed.
  #   @raise [ArgumentError] on an unknown keyword.

  # @!method int32(*names, offset: nil, endian: nil)
  #   Declares one `:int32` member for each name, in order.
  #   @param names [Array<Symbol, String, nil>] member names; `nil`
  #     declares an unnamed member, which serves as padding.
  #   @param offset [Integer, nil] byte offset of the member in a packed
  #     struct (`pack:`), in place of the next position.
  #   @param endian [Symbol, nil] byte order of the stored value:
  #     `:preserve`, `:native`, `:big` or `:little`.
  #   @return [void]
  #   @raise [CAStruct::DefinitionError] when no name is given, or when
  #     `offset:` is given in a struct that is not packed.
  #   @raise [ArgumentError] on an unknown keyword.

  # @!method uint32(*names, offset: nil, endian: nil)
  #   Declares one `:uint32` member for each name, in order.
  #   @param names [Array<Symbol, String, nil>] member names; `nil`
  #     declares an unnamed member, which serves as padding.
  #   @param offset [Integer, nil] byte offset of the member in a packed
  #     struct (`pack:`), in place of the next position.
  #   @param endian [Symbol, nil] byte order of the stored value:
  #     `:preserve`, `:native`, `:big` or `:little`.
  #   @return [void]
  #   @raise [CAStruct::DefinitionError] when no name is given, or when
  #     `offset:` is given in a struct that is not packed.
  #   @raise [ArgumentError] on an unknown keyword.

  # @!method int64(*names, offset: nil, endian: nil)
  #   Declares one `:int64` member for each name, in order.
  #   @param names [Array<Symbol, String, nil>] member names; `nil`
  #     declares an unnamed member, which serves as padding.
  #   @param offset [Integer, nil] byte offset of the member in a packed
  #     struct (`pack:`), in place of the next position.
  #   @param endian [Symbol, nil] byte order of the stored value:
  #     `:preserve`, `:native`, `:big` or `:little`.
  #   @return [void]
  #   @raise [CAStruct::DefinitionError] when no name is given, or when
  #     `offset:` is given in a struct that is not packed.
  #   @raise [ArgumentError] on an unknown keyword.

  # @!method uint64(*names, offset: nil, endian: nil)
  #   Declares one `:uint64` member for each name, in order.
  #   @param names [Array<Symbol, String, nil>] member names; `nil`
  #     declares an unnamed member, which serves as padding.
  #   @param offset [Integer, nil] byte offset of the member in a packed
  #     struct (`pack:`), in place of the next position.
  #   @param endian [Symbol, nil] byte order of the stored value:
  #     `:preserve`, `:native`, `:big` or `:little`.
  #   @return [void]
  #   @raise [CAStruct::DefinitionError] when no name is given, or when
  #     `offset:` is given in a struct that is not packed.
  #   @raise [ArgumentError] on an unknown keyword.

  # @!method float32(*names, offset: nil, endian: nil)
  #   Declares one `:float32` member for each name, in order.
  #   @param names [Array<Symbol, String, nil>] member names; `nil`
  #     declares an unnamed member, which serves as padding.
  #   @param offset [Integer, nil] byte offset of the member in a packed
  #     struct (`pack:`), in place of the next position.
  #   @param endian [Symbol, nil] byte order of the stored value:
  #     `:preserve`, `:native`, `:big` or `:little`.
  #   @return [void]
  #   @raise [CAStruct::DefinitionError] when no name is given, or when
  #     `offset:` is given in a struct that is not packed.
  #   @raise [ArgumentError] on an unknown keyword.

  # @!method float64(*names, offset: nil, endian: nil)
  #   Declares one `:float64` member for each name, in order.
  #   @param names [Array<Symbol, String, nil>] member names; `nil`
  #     declares an unnamed member, which serves as padding.
  #   @param offset [Integer, nil] byte offset of the member in a packed
  #     struct (`pack:`), in place of the next position.
  #   @param endian [Symbol, nil] byte order of the stored value:
  #     `:preserve`, `:native`, `:big` or `:little`.
  #   @return [void]
  #   @raise [CAStruct::DefinitionError] when no name is given, or when
  #     `offset:` is given in a struct that is not packed.
  #   @raise [ArgumentError] on an unknown keyword.

  # @!method cmplx64(*names, offset: nil, endian: nil)
  #   Declares one `:cmplx64` member for each name, in order.
  #   @param names [Array<Symbol, String, nil>] member names; `nil`
  #     declares an unnamed member, which serves as padding.
  #   @param offset [Integer, nil] byte offset of the member in a packed
  #     struct (`pack:`), in place of the next position.
  #   @param endian [Symbol, nil] byte order of the stored value:
  #     `:preserve`, `:native`, `:big` or `:little`.
  #   @return [void]
  #   @raise [CAStruct::DefinitionError] when no name is given, or when
  #     `offset:` is given in a struct that is not packed.
  #   @raise [ArgumentError] on an unknown keyword.

  # @!method cmplx128(*names, offset: nil, endian: nil)
  #   Declares one `:cmplx128` member for each name, in order.
  #   @param names [Array<Symbol, String, nil>] member names; `nil`
  #     declares an unnamed member, which serves as padding.
  #   @param offset [Integer, nil] byte offset of the member in a packed
  #     struct (`pack:`), in place of the next position.
  #   @param endian [Symbol, nil] byte order of the stored value:
  #     `:preserve`, `:native`, `:big` or `:little`.
  #   @return [void]
  #   @raise [CAStruct::DefinitionError] when no name is given, or when
  #     `offset:` is given in a struct that is not packed.
  #   @raise [ArgumentError] on an unknown keyword.

  # @!method fixlen(*names, bytes:, offset: nil)
  #   Declares one fixed-length byte-string member of `bytes` bytes for
  #   each name, in order.
  #   @param names [Array<Symbol, String, nil>] member names; `nil`
  #     declares an unnamed member, which serves as padding.
  #   @param bytes [Integer] length of the member in bytes.
  #   @param offset [Integer, nil] byte offset of the member in a packed
  #     struct (`pack:`), in place of the next position.
  #   @return [void]
  #   @raise [CAStruct::DefinitionError] when no name is given, or when
  #     `offset:` is given in a struct that is not packed.
  #   @raise [ArgumentError] on an unknown keyword.

  # @!endgroup

  [
   ["fixlen",   false],
   ["boolean",  true],
   ["int8",     true],
   ["uint8",    true],
   ["int16",    true],
   ["uint16",   true],
   ["int32",    true],
   ["uint32",   true],
   ["int64",    true],
   ["uint64",   true],
   ["float32",  true],
   ["float64",  true],
   ["cmplx64",  true],
   ["cmplx128", true],
  ].each do |typename, allow_endian|
    class_eval %{
      def #{typename}(*args)
        opt = args.last.is_a?(Hash) ? args.pop : {}
        if args.empty?
          raise CAStruct::DefinitionError,
                "#{typename} requires at least one member name " \
                "(use nil for anonymous padding)"
        end
        CAStruct::Builder.send(:check_keys!, opt, MEMBER_KEYS, "#{typename}")
        CAStruct::Builder.send(:validate_endian!, opt, "#{typename}", #{allow_endian})
        args.each do |arg|
          member(:#{typename}, arg, opt)
        end
      end
    }
  end

  private_constant :FAST_KIND_PRIMITIVE, :FAST_KIND_BITFIELD, :FAST_KIND_ENDIAN,
                   :BUILDER_KEYS, :MEMBER_KEYS, :NESTED_KEYS, :VALID_ENDIAN

end
