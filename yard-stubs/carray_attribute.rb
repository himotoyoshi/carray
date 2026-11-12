# DOCUMENTATION ONLY — DO NOT REQUIRE.
# Stubs for methods defined in ext/carray_attribute.c.
# See yard-stubs/README.md and yard-stubs/STYLE.md.

class CArray
  # @!group Attributes

  # @overload obj_type
  #   Returns the integer that tells the C code what kind of array
  #   `self` is (the `CA_OBJ_*` value of the C API).  Ruby code asks
  #   `self.class` instead.
  #   @return [Integer]
  def obj_type; end

  # @!group Type inquiry

  # @overload data_type
  #   Returns the data type of each element as a Symbol (e.g. `:int32`,
  #   `:float64`).
  #   @return [Symbol]
  def data_type; end

  # @overload data_type_name
  #   Returns the String name of `data_type` (e.g. `"int32"`,
  #   `"fixlen"`).
  #   @return [String]
  def data_type_name; end

  # @!group Attributes

  # @overload ndim
  #   Returns the number of dimensions of `self`.
  #   @return [Integer]
  def ndim; end

  # @overload bytes
  #   Returns the byte size of one element. Equals
  #   `CArray.sizeof(data_type)` for numeric types; for fixed-length
  #   types this method is the only way to obtain the size.
  #   @return [Integer]
  def bytes; end

  # @overload flags
  #   Returns the raw internal flag bitset (`ca->flags`) as an Integer.
  #   The bits record structural facts about the array (scalar, Face,
  #   view, read-only, …). This is a low-level provenance value with no
  #   stable public meaning; it is exposed mainly so the `_CARRAY3`
  #   serializer can snapshot it into a saved file's header.
  #   @return [Integer]
  def flags; end

  # @overload elements
  #   Returns the total number of elements (product of `shape`).
  #   @return [Integer]
  def elements; end

  # @overload size
  #   Alias of {#elements}.
  #   @return [Integer]
  def size; end

  # @overload length
  #   @deprecated Use {#elements} or {#size}.
  #   @return [Integer]
  def length; end

  # @overload shape
  #   Returns a freshly allocated Array containing the dimensional
  #   shape of `self` (e.g. `[2, 3]` for a 2×3 array).
  #
  #   This is the recommended accessor. {#dim} is a legacy alias.
  #   @return [Array<Integer>]
  #   @example
  #     CArray.float64(2, 3).shape  # => [2, 3]
  def shape; end

  # @overload dim
  #   @deprecated Use {#shape}.
  #   @return [Array<Integer>]
  def dim; end

  # @overload dim0
  #   @deprecated Use `shape[0]`. Removed in 3.1.0.
  #   Returns `shape[0]`.
  #   @return [Integer]
  def dim0; end

  # @overload dim1
  #   @deprecated Use `shape[1]`. Removed in 3.1.0.
  #   Returns `shape[1]`, or `nil` if `ndim < 2`.
  #   @return [Integer, nil]
  def dim1; end

  # @overload dim2
  #   @deprecated Use `shape[2]`. Removed in 3.1.0.
  #   Returns `shape[2]`, or `nil` if `ndim < 3`.
  #   @return [Integer, nil]
  def dim2; end

  # @overload dim3
  #   @deprecated Use `shape[3]`. Removed in 3.1.0.
  #   Returns `shape[3]`, or `nil` if `ndim < 4`.
  #   @return [Integer, nil]
  def dim3; end

  # @overload parent
  #   Returns the parent CArray of `self`, or `nil` if `self` has no
  #   parent (i.e. is an entity). For a Face (CATime, CARecord, ...,
  #   and a Face written in Ruby with `face: true`) it is a read-only
  #   view of the storage; a Face whose storage may be written names a
  #   method for it (`CATime#ticks`).
  #
  #   A view that reads several arrays (a stack, a meld, a lazy
  #   expression of two or three operands) returns the first of them
  #   here and all of them from `parents`.
  #   @return [CArray, nil]
  def parent; end

  # @overload root_array
  #   Returns the array at the end of the chain of single parents that
  #   starts at `self`: an entity, or a view that reads several arrays (a
  #   stack, a meld, a lazy expression of two or three operands).  Such a
  #   view ends the chain, and its `parents` lead on to each of the arrays
  #   it reads.  Returns `self` if `self` is an entity or such a view.
  #   @return [CArray]
  def root_array; end

  # @overload ancestors
  #   Returns the list of arrays in the chain of single parents, ordered
  #   from the root (see {#root_array}) to `self`.
  #   @return [Array<CArray>]
  def ancestors; end

  # @!group Type inquiry

  # @overload data_class
  #   Returns the `data_class` of `self` if it is a Face that carries
  #   one (e.g. `CARecord`). Returns `nil` for non-Face arrays.
  #   @return [Class, nil]
  def data_class; end

  # @overload data_class=(klass)
  #   Always raises. `data_class` now lives on the Face tail
  #   (`CARecord`); use `CARecord.new(klass, *shape)` or
  #   `CARecord.wrap(entity, klass)` instead.
  #   @param klass [Class] unused.
  #   @return [void]
  #   @raise [ArgumentError] always.
  def data_class=(klass); end

  # @!endgroup

  # @!group State inquiry

  # @overload scalar?
  #   Returns `true` if `self` is a {CScalar}.
  #   @return [Boolean]
  def scalar?; end

  # @overload entity?
  #   Returns `true` if `self` is an entity: an array whose `ptr`
  #   always holds its memory.  The memory may be its own or, for a
  #   {CAWrap}, memory owned elsewhere.  The opposite of {#view?}.
  #   @return [Boolean]
  def entity?; end

  # @overload view?
  #   Returns `true` if `self` is a view: an array that holds no
  #   memory of its own and takes its values from a parent or from a
  #   computation.  The opposite of {#entity?}.
  #   @return [Boolean]
  def view?; end

  # @overload attached?
  #   Returns `true` if `self` is currently attached
  #   (`ptr != NULL`).
  #   @return [Boolean]
  def attached?; end

  # @overload empty?
  #   Returns `true` if `self` has zero elements.
  #   @return [Boolean]
  def empty?; end

  # @overload read_only?
  #   Returns `true` if `self` is read-only.
  #   @return [Boolean]
  def read_only?; end

  # @overload mask_array?
  #   Returns `true` if `self` is itself a mask array. (Not the same
  #   as "a masked array"; for that see {#has_mask?}.)
  #   @return [Boolean]
  def mask_array?; end

  # @overload value_array?
  #   Returns `true` if `self` is a value array (the `.value` view of
  #   a masked array).
  #   @return [Boolean]
  def value_array?; end

  # @!group Type inquiry

  # @overload face?
  #   Returns `true` if `self` is a Face view (`CA_FLAG_IS_FACE`
  #   set).
  #   @return [Boolean]
  def face?; end

  # @overload has_data_class?
  #   Returns `true` if `self` carries a `data_class` (i.e. is a Face
  #   such as `CARecord`).
  #   @return [Boolean]
  def has_data_class?; end

  # @overload fixlen?
  #   Returns `true` if `self` is a fixed-length type array.
  #   @return [Boolean]
  def fixlen?; end

  # @overload boolean?
  #   Returns `true` if `self` is a boolean type array.
  #   @return [Boolean]
  def boolean?; end

  # @overload numeric?
  #   Returns `true` if `self` is a numeric type array (any integer,
  #   float, or complex type).
  #   @return [Boolean]
  def numeric?; end

  # @overload integer?
  #   Returns `true` if `self` is an integer type array (signed or
  #   unsigned, any width).
  #   @return [Boolean]
  def integer?; end

  # @overload float?
  #   Returns `true` if `self` is a floating-point type array.
  #   @return [Boolean]
  def float?; end

  # @overload complex?
  #   Returns `true` if `self` is a complex type array.
  #   @return [Boolean]
  def complex?; end

  # @overload object?
  #   Returns `true` if `self` is an object type array
  #   (`data_type == :object`).
  #   @return [Boolean]
  def object?; end

  # @!endgroup
end
