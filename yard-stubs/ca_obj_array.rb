# DOCUMENTATION ONLY — DO NOT REQUIRE.
# Stubs for constructor methods defined in ext/ca_obj_array.c.
# See yard-stubs/README.md and yard-stubs/STYLE.md.

class CArray
  # @!group Construction

  # @overload initialize(data_type, shape)
  #   Allocates a CArray of the given `data_type` and `shape`, with
  #   storage left uninitialized (caller is expected to fill it).
  #   @param data_type [Symbol, Integer, Class, String] element type.
  #   @param shape [Array<Integer>] one extent per axis.
  #   @return [self]
  # @overload initialize(data_type, shape, bytes:)
  #   For `data_type == :fixlen`, sets the per-element byte size.
  #   Ignored for numeric types.
  #   @param data_type [Symbol]
  #   @param shape [Array<Integer>]
  #   @param bytes [Integer]
  #   @return [self]
  # @overload initialize(data_type, shape) { value }
  #   With a 0-arity block, calls the block once and broadcasts its
  #   return value into every cell of the new array (scalar-fill fast
  #   path). This is the dominant
  #   `CArray.<type>(n) { value }` idiom.
  #   @yieldreturn [Object] value to broadcast.
  #   @return [self]
  # @overload initialize(data_type, shape) { |*idx| ... }
  #   With an n-arity block, calls the block once per cell with the
  #   multi-dimensional index unpacked (`|i|` for 1-D, `|i, j|` for
  #   2-D, etc.). The block's return value is stored at that cell.
  #   @yieldparam idx [Array<Integer>] per-axis indices.
  #   @yieldreturn [Object]
  #   @return [self]
  #
  #   3.0 breaking: `CArray.new(MyStruct, ...)` no longer accepts a
  #   user class as `data_type`. Use `CARecord.new(MyStruct, *shape)`
  #   or define `class MyArr < CARecord; data_class MyStruct; end`.
  def initialize(*); end

  # @overload initialize_copy(other)
  #   Implements `dup` / `clone` semantics: copies `other`'s
  #   `data_type`, shape, mask, and element data into `self`. Result
  #   is an independent entity.
  #
  #   For views, `dup` / `clone` produce a new view sharing the parent
  #   (Ruby shallow-copy semantics), so they do not copy. Don't use
  #   them to copy a CArray; use {#copy}.
  #   @param other [CArray]
  #   @return [self]
  #   @api private
  def initialize_copy(other); end

  # @!endgroup

  class << self
    # @!group Construction (typed shorthands)
    #
    # `CArray.<type>(*shape)` is a shorthand for
    # `CArray.new(:<type>, shape)`. The shorthands accept the same
    # optional block as `initialize`. Without a shape they raise
    # `ArgumentError`.

    # @overload fixlen(*shape, bytes:) { ... }
    #   Equivalent to `CArray.new(:fixlen, shape, bytes: bytes) { ... }`.
    #   The `bytes:` keyword is required for `:fixlen`, and is 1 or more.
    #   @param shape [Array<Integer>]
    #   @param bytes [Integer]
    #   @return [CArray]
    def fixlen(*shape, bytes: nil); end

    # @overload boolean(*shape) { ... }
    #   Equivalent to `CArray.new(:boolean, shape) { ... }`.
    #   @param shape [Array<Integer>]
    #   @return [CArray]
    def boolean(*shape); end

    # @overload int8(*shape) { ... }
    #   Equivalent to `CArray.new(:int8, shape) { ... }`.
    #   @return [CArray]
    def int8(*shape); end

    # @overload uint8(*shape) { ... }
    #   Equivalent to `CArray.new(:uint8, shape) { ... }`.
    #   @return [CArray]
    def uint8(*shape); end

    # @overload int16(*shape) { ... }
    #   Equivalent to `CArray.new(:int16, shape) { ... }`.
    #   @return [CArray]
    def int16(*shape); end

    # @overload uint16(*shape) { ... }
    #   Equivalent to `CArray.new(:uint16, shape) { ... }`.
    #   @return [CArray]
    def uint16(*shape); end

    # @overload int32(*shape) { ... }
    #   Equivalent to `CArray.new(:int32, shape) { ... }`.
    #   @return [CArray]
    def int32(*shape); end

    # @overload uint32(*shape) { ... }
    #   Equivalent to `CArray.new(:uint32, shape) { ... }`.
    #   @return [CArray]
    def uint32(*shape); end

    # @overload int64(*shape) { ... }
    #   Equivalent to `CArray.new(:int64, shape) { ... }`.
    #   @return [CArray]
    def int64(*shape); end

    # @overload uint64(*shape) { ... }
    #   Equivalent to `CArray.new(:uint64, shape) { ... }`.
    #   @return [CArray]
    def uint64(*shape); end

    # @overload float32(*shape) { ... }
    #   Equivalent to `CArray.new(:float32, shape) { ... }`.
    #   @return [CArray]
    def float32(*shape); end

    # @overload float64(*shape) { ... }
    #   Equivalent to `CArray.new(:float64, shape) { ... }`.
    #   @return [CArray]
    def float64(*shape); end

    # @overload cmplx64(*shape) { ... }
    #   Equivalent to `CArray.new(:cmplx64, shape) { ... }`.
    #   @return [CArray]
    def cmplx64(*shape); end

    # @overload cmplx128(*shape) { ... }
    #   Equivalent to `CArray.new(:cmplx128, shape) { ... }`.
    #   @return [CArray]
    def cmplx128(*shape); end

    # @overload object(*shape) { ... }
    #   Equivalent to `CArray.new(:object, shape) { ... }`.
    #   @return [CArray]
    def object(*shape); end

    # @!endgroup

    # @!group Construction (deprecated C type names)

    # @overload byte(*shape)
    #   @deprecated Use {.uint8}.
    def byte(*shape); end

    # @overload short(*shape)
    #   @deprecated Use {.int16}.
    def short(*shape); end

    # @overload int(*shape)
    #   @deprecated Use {.int32}.
    def int(*shape); end

    # @overload float(*shape)
    #   @deprecated Use {.float32}.
    def float(*shape); end

    # @overload double(*shape)
    #   @deprecated Use {.float64}.
    def double(*shape); end

    # @overload complex(*shape)
    #   @deprecated Use {.cmplx64}.
    def complex(*shape); end

    # @overload dcomplex(*shape)
    #   @deprecated Use {.cmplx128}.
    def dcomplex(*shape); end

    # @!endgroup

    # @!group External memory wrapping

    # @overload wrap(data_type, shape) { target }
    #   Wraps an external memory block as a CAWrap. The block must
    #   return a `target` object that defines `wrap_as_carray(obj)`,
    #   which receives the freshly allocated CAWrap and is
    #   responsible for setting its `ptr` field.
    #
    #   Use this when bridging to a memory source that does not
    #   expose the MemoryView protocol (otherwise prefer
    #   {.wrap_memory_view} / {.from_memory_view}).
    #   @param data_type [Symbol]
    #   @param shape [Array<Integer>]
    #   @yieldreturn [#wrap_as_carray] external buffer holder.
    #   @return [CAWrap]
    def wrap(data_type, shape); end

    # @!endgroup
  end
end

class CScalar
  # @!group Construction

  # @overload initialize(data_type)
  #   Allocates a CScalar of the given `data_type`: one cell on one axis
  #   (`ndim` 1, `shape` `[1]`).
  #   @param data_type [Symbol, Integer, Class, String]
  #   @return [self]
  # @overload initialize(data_type, bytes:)
  #   For `data_type == :fixlen`, sets the per-element byte size.
  #   @param data_type [Symbol]
  #   @param bytes [Integer]
  #   @return [self]
  # @overload initialize(data_type) { |scalar| ... }
  #   Yields the freshly allocated scalar; the block's return value
  #   is stored at the cell unless it is `scalar` itself.
  #   @yieldparam scalar [CScalar]
  #   @yieldreturn [Object]
  #   @return [self]
  def initialize(*); end

  # @overload initialize_copy(other)
  #   Copies `other`'s `data_type` and stored value into `self`.
  #   @param other [CScalar]
  #   @return [self]
  #   @api private
  def initialize_copy(other); end

  # @!endgroup

  # @!group Indexing and slicing

  # @overload []
  # @overload [](0)
  #   Reads the scalar's value.  A CScalar is one cell and takes no index:
  #   `s[]` and `s[0]` both name that cell, and any other index (another
  #   integer, a range, `nil`, an index array, a symbol) is refused.  A view
  #   of the scalar, such as `s.refer(s.data_type, [1])`, takes the usual
  #   indexes.
  #   @return [Object] the value, or `UNDEF` if it is masked.
  #   @raise [ArgumentError] when any other index is given.
  def [](*index); end

  # @overload []=(value)
  # @overload []=(0, value)
  #   Writes the scalar's value.  `s[] = v` and `s[0] = v` both write it;
  #   any other index is refused.
  #   @param value [Object] the value, or `UNDEF` to mask the cell.
  #   @return [Object] value
  #   @raise [ArgumentError] when any other index is given.
  def []=(*index_and_value); end

  # @!endgroup

  class << self
    # @!group Construction (typed shorthands)

    # @overload fixlen(bytes:) { ... }
    #   Equivalent to `CScalar.new(:fixlen, bytes: bytes) { ... }`.
    #   @param bytes [Integer]
    #   @return [CScalar]
    def fixlen(bytes:); end

    # @overload boolean { ... }
    #   Equivalent to `CScalar.new(:boolean) { ... }`.
    #   @return [CScalar]
    def boolean; end

    # @overload int8 { ... }
    #   Equivalent to `CScalar.new(:int8) { ... }`.
    #   @return [CScalar]
    def int8; end

    # @overload uint8 { ... }
    #   Equivalent to `CScalar.new(:uint8) { ... }`.
    #   @return [CScalar]
    def uint8; end

    # @overload int16 { ... }
    #   Equivalent to `CScalar.new(:int16) { ... }`.
    #   @return [CScalar]
    def int16; end

    # @overload uint16 { ... }
    #   Equivalent to `CScalar.new(:uint16) { ... }`.
    #   @return [CScalar]
    def uint16; end

    # @overload int32 { ... }
    #   Equivalent to `CScalar.new(:int32) { ... }`.
    #   @return [CScalar]
    def int32; end

    # @overload uint32 { ... }
    #   Equivalent to `CScalar.new(:uint32) { ... }`.
    #   @return [CScalar]
    def uint32; end

    # @overload int64 { ... }
    #   Equivalent to `CScalar.new(:int64) { ... }`.
    #   @return [CScalar]
    def int64; end

    # @overload uint64 { ... }
    #   Equivalent to `CScalar.new(:uint64) { ... }`.
    #   @return [CScalar]
    def uint64; end

    # @overload float32 { ... }
    #   Equivalent to `CScalar.new(:float32) { ... }`.
    #   @return [CScalar]
    def float32; end

    # @overload float64 { ... }
    #   Equivalent to `CScalar.new(:float64) { ... }`.
    #   @return [CScalar]
    def float64; end

    # @overload cmplx64 { ... }
    #   Equivalent to `CScalar.new(:cmplx64) { ... }`.
    #   @return [CScalar]
    def cmplx64; end

    # @overload cmplx128 { ... }
    #   Equivalent to `CScalar.new(:cmplx128) { ... }`.
    #   @return [CScalar]
    def cmplx128; end

    # @overload object { ... }
    #   Equivalent to `CScalar.new(:object) { ... }`.
    #   @return [CScalar]
    def object; end

    # @!endgroup

    # @!group Construction (deprecated C type names)

    # @overload byte
    #   @deprecated Use {.uint8}.
    def byte; end

    # @overload short
    #   @deprecated Use {.int16}.
    def short; end

    # @overload int
    #   @deprecated Use {.int32}.
    def int; end

    # @overload float
    #   @deprecated Use {.float32}.
    def float; end

    # @overload double
    #   @deprecated Use {.float64}.
    def double; end

    # @overload complex
    #   @deprecated Use {.cmplx64}.
    def complex; end

    # @overload dcomplex
    #   @deprecated Use {.cmplx128}.
    def dcomplex; end

    # @!endgroup
  end
end
