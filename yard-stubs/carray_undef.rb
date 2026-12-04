# DOCUMENTATION ONLY — DO NOT REQUIRE.
# Stubs for the UNDEF sentinel and CArray::UndefClass defined in
# ext/carray_undef.c. See yard-stubs/README.md and yard-stubs/STYLE.md.

# Singleton class of the {UNDEF} sentinel value.  Not instantiable
# (`CArray::UndefClass.new` is undef'd after the single instance is created
# in `Init_carray_undef`).
#
# The class is private API in practice: read and write the sentinel
# through the top-level `UNDEF` constant rather than touching the
# class directly.
class CArray::UndefClass
  # @overload inspect
  #   Returns the literal string `"UNDEF"`.
  #   @return [String]
  def inspect; end

  # @overload to_s
  #   Returns the literal string `"UNDEF"`.  Display works (so
  #   `puts UNDEF` shows `"UNDEF"`); numeric coercion via {#to_f}
  #   / {#to_i} raises.
  #   @return [String]
  def to_s; end

  # @overload to_f
  #   Raises `TypeError`.  Numeric coercion of UNDEF is rejected so
  #   that accidental arithmetic on a masked sentinel surfaces as an
  #   error rather than silently producing `0.0` / `NaN`.
  #   @raise [TypeError]
  def to_f; end

  # @overload to_i
  #   Raises `TypeError`.  Same rationale as {#to_f}.
  #   @raise [TypeError]
  def to_i; end

  # @overload to_int
  #   Alias of {#to_i}.  Raises `TypeError`.
  #   @raise [TypeError]
  def to_int; end

  # @overload ==(other)
  #   Returns `true` only when `other` is the same UNDEF singleton
  #   (identity comparison).  No coercion or value equality.
  #   @param other [Object]
  #   @return [Boolean]
  def ==(other); end

  # @overload dup
  #   Returns `UNDEF` itself, as `nil.dup` returns `nil`: there is one
  #   `UNDEF`, and a copy of it would not be taken for a masked cell.
  #   `Marshal.load(Marshal.dump(UNDEF))` gives `UNDEF` itself as well,
  #   also inside an Array or a Hash. A YAML document cannot bring the
  #   object back, so `YAML.dump` of `UNDEF` raises `TypeError`.
  #   @return [CArray::UndefClass] `UNDEF`.
  def dup; end

  # @overload clone(freeze: nil)
  #   Returns `UNDEF` itself, as {#dup} does.
  #   @return [CArray::UndefClass] `UNDEF`.
  def clone(freeze: nil); end

  # @!group Serialization hooks

  # @overload _dump(limit)
  #   Returns the empty String Marshal stores for `UNDEF`.  Marshal calls
  #   this; `Marshal.load` returns `UNDEF` itself.
  #   @param limit [Integer] unused.
  #   @return [String]
  def _dump(limit); end

  # @overload _load(string)
  #   Returns `UNDEF`.  Marshal calls this when it reads what {#_dump}
  #   wrote.
  #   @param string [String] unused.
  #   @return [CArray::UndefClass] `UNDEF`.
  def self._load(string); end

  # @overload encode_with(coder)
  #   Refuses to write `UNDEF` as YAML, which could not bring `UNDEF`
  #   itself back.  Psych calls this.
  #   @param coder [Psych::Coder]
  #   @raise [TypeError] always.
  def encode_with(coder); end

  # @!endgroup
end

# Top-level sentinel used by mask-bearing CArray APIs to mean
# "masked / no value here" without choosing a numeric sentinel
# (NaN, `-1`, etc.) that might collide with valid data.
#
# Identity semantics: every reference to `UNDEF` is the same Ruby
# object, pinned against the compacting GC so the C extension can
# safely use raw pointer comparison to detect it.
#
# @example mask a cell during construction
#   a = CArray.int32(3) { |i| (i == 1) ? UNDEF : i * 10 }
#   a.to_a  # => [0, UNDEF, 20]
#
# @example check whether an element is masked
#   a[1] == UNDEF  # => true
UNDEF = CArray::UndefClass.new
