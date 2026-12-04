# DOCUMENTATION ONLY — DO NOT REQUIRE.
# Stubs for class hierarchy and constants declared in
# ext/ruby_carray.c. See yard-stubs/README.md and yard-stubs/STYLE.md.

# Multi-dimensional numeric array.
#
# See `docs/Tutorial.md` for a guided tour, the per-topic guides under
# `docs/guides/`, and the method index below for the full reference.
class CArray < Object
  # Library semantic version, e.g. `"3.0.0.dev"`.
  VERSION = ""

  # The version as one Integer, `major * 10000 + minor * 100 + teeny`
  # (`30011` for 3.0.11), for a comparison in an `extconf.rb`.
  VERSION_CODE = 0

  # The first number of {VERSION}.
  VERSION_MAJOR = 0

  # The second number of {VERSION}.
  VERSION_MINOR = 0

  # The third number of {VERSION}.
  VERSION_TEENY = 0

  # The date of the version, as `"YYYY/MM/DD"`.
  VERSION_DATE = ""

  # The compiler flags the arithmetic of this build was compiled with,
  # as one String.
  BUILD_FLAGS = ""

  # The largest `ndim` an array can have.
  RANK_MAX = nil

  # `true` when the build links `<complex.h>`; `false` otherwise.
  # Complex array types (`:cmplx64`, `:cmplx128`) require this to be
  # `true`.
  HAVE_COMPLEX = nil

  # Raised when a method is invoked on a CArray whose `data_type` is
  # incompatible with the operation (e.g. binary I/O on `:object`,
  # quickselect on `:fixlen`).
  class DataTypeError < StandardError
  end
end

# Untyped external-memory wrapper. Created via
# {CArray.wrap_memory_view} for zero-copy interop with NumPy / Numo /
# Arrow.
class CAWrap < CArray
end

# A scalar: one value with a CArray data type. It operates with an array
# of any shape, and can be assigned to any selection, as a single value.
# It is not an array of one element: `CA_INT32(3) + a` works for any `a`,
# while `CA_INT32([3]) + a` follows the shape rules of two arrays.
class CScalar < CArray
end

# Base class of all virtual (view) CArrays. Has a `parent` and an
# `attach` lifecycle; `entity? == false`.
class CAView < CArray
end

# General strided view. Common base for views expressible as
# `parent.ptr + base_offset + Σ idx[k] * strides[k]`.
class CAStride < CAView
end

# `CArray#reshape` / `CArray#flatten` view. Also used for type or
# byte-size reinterpretation.
class CARefer < CAStride
end

# Rectangular slice / sub-array view (`a[r1, r2, ...]`).
class CABlock < CAStride
end

# Member-of-fixlen view (`a.field(offset, type)`).
class CAField < CAStride
end

# Boolean / fancy-index gather view.
class CASelect < CAView
end

# Per-element Ruby callback bridge view.
class CAObject < CAView
end

# Repeat-broadcast view (`a.repeat(n0, n1, ...)`).
class CARepeat < CAStride
end

# Ragged concatenation view (`CArray.meld(*arrays, axis:)`). Welds
# K parents along one of their existing axes with (potentially) uneven
# segment lengths. Prefix-sum table {#seg_offsets} keeps segment
# boundaries explicit so segment resolution stays per-segment rather
# than per-cell.  Ruby entry: {CArray.meld} / {CArray#meld}
# (`lib/carray/stack.rb`).
#
# See `docs/objects/CAMeld.md` for the user-facing overview.
class CAMeld < CAView
  # Returns the number of parent arrays welded by `self`.
  # @return [Integer]
  def n_parents; end

  # Returns the parent arrays welded by `self`. The Array holds
  # references to the constructor's inputs; identity is preserved.
  # @return [Array<CArray>]
  def parents; end

  # Returns the axis along which the parents are welded (the
  # ragged axis). Non-meld axes have uniform length across parents.
  # @return [Integer] in `[0, ndim)`.
  def meld_axis; end

  # Returns the prefix-sum offsets along {#meld_axis}. Length
  # `n_parents + 1`; `seg_offsets[k]` is the starting position of
  # parent `k` in the view, and `seg_offsets[n_parents]` equals
  # `shape[meld_axis]`.
  # @return [Array<Integer>]
  # @example
  #   a = CArray.int32(3, 4) { 0 }
  #   b = CArray.int32(5, 4) { 0 }
  #   c = CArray.int32(1, 4) { 0 }
  #   CArray.meld(a, b, c, axis: 0).seg_offsets   # => [0, 3, 8, 9]
  def seg_offsets; end
end

# View of the cells picked on each axis by a list of positions or a
# Range (`a.grid(...)`, and `a[positions, nil]`).  A masked position
# selects nothing and reads as masked.
class CAGrid < CAView
end

# View of the cells picked on each axis by a boolean array or a Range
# (`a[mask, nil]`).
class CASelectAxis < CAView
end

# View of the cells of its parent in another order, given by a list of
# addresses.  The sorting methods return it (`a.sort`).
class CARemap < CAView
end

# View that reads a block of parent elements as one element.  The
# library builds it for the mask of a reinterpreting view; no method
# returns it to a caller.
class CAReduce < CAView
end

# Base class of the views that give an array a meaning besides its
# storage type, the Faces: {CATime}, {CATimedelta}, {CARecord} and
# the string arrays.
class CAFace < CAView
end

# Base class of an array whose memory another library owns, written in
# a C extension.  It defines no method of its own.
class CASource < CArray
end

# Lazy node of an operation on three arrays (`a.lazy.fma(b, c)`,
# `a.lazy.clip(lo, hi)`), computed when it is read.
class CATriOp < CAView
end

# Lazy node of a comparison of two arrays (`a.lazy < b`), boolean,
# computed when it is read.
class CABinCmp < CAView
end

# Lazy node of a test on one array (`a.lazy.is_nan`), boolean, computed
# when it is read.
class CAMonCmp < CAView
end

# Namespace for CArray utility module functions.
module CA
end

# --- Top-level constants (defined on Object in ext/ruby_carray.c) ---

# @!group Data type symbols
#
# Each constant is a `Symbol` matching the canonical `data_type`
# name.

# `:fixlen` — fixed-length opaque byte blob; element byte size set
# per array.
CA_FIXLEN = :fixlen
# `:boolean` — 8-bit boolean.
CA_BOOLEAN = :boolean
# `:int8` — signed 8-bit integer.
CA_INT8 = :int8
# `:uint8` — unsigned 8-bit integer.
CA_UINT8 = :uint8
# `:int16` — signed 16-bit integer.
CA_INT16 = :int16
# `:uint16` — unsigned 16-bit integer.
CA_UINT16 = :uint16
# `:int32` — signed 32-bit integer.
CA_INT32 = :int32
# `:uint32` — unsigned 32-bit integer.
CA_UINT32 = :uint32
# `:int64` — signed 64-bit integer.
CA_INT64 = :int64
# `:uint64` — unsigned 64-bit integer.
CA_UINT64 = :uint64
# `:float32` — IEEE-754 single-precision float.
CA_FLOAT32 = :float32
# `:float64` — IEEE-754 double-precision float.
CA_FLOAT64 = :float64
# `:cmplx64` — single-precision complex (two `float32` packed).
CA_CMPLX64 = :cmplx64
# `:cmplx128` — double-precision complex.
CA_CMPLX128 = :cmplx128
# `:object` — boxed Ruby object slot.
CA_OBJECT = :object

# Platform-native size type alias; resolves to `:int64` on 64-bit
# builds and `:int32` on 32-bit builds.
CA_SIZE = :int64

# @!endgroup

