# Pack / unpack an integer CArray to and from a packed-bit byte string,
# +nb+ bits per element.

class CArray

  # @overload to_bit_string(nb)
  #   Returns a packed-bit byte string built from `self`, using `nb`
  #   bits per element.
  #   @param nb [Integer] bits per element.
  #   @return [String] byte string of length `ceil(nb * elements / 8)`.
  def to_bit_string (nb)
    hex = CArray.uint8(((nb*elements)/8.0).ceil)
    hex.bitarray[nil].paste([0], self.bitarray[false, (nb-1)..0].flatten)
    hex.bitarray[] = hex.bitarray[nil, -1..0]
    return hex.dump_binary
  end

  # @overload from_bit_string(bstr, nb, data_type: :int32, shape: nil)
  #   Returns a new CArray built by unpacking `bstr` as a packed-bit
  #   byte string with `nb` bits per element, the inverse of
  #   {#to_bit_string}.
  #   @param bstr [String] packed byte string.
  #   @param nb [Integer] bits per element.
  #   @param data_type [Symbol] result `data_type`.
  #   @param shape [Array<Integer>, nil] result shape. When `nil` the
  #     result is 1-D with `floor(bstr.bytesize * 8 / nb)` elements, so the
  #     padding bits of the last byte also become elements; pass `shape:`
  #     to get back exactly the elements that were packed.
  #   @return [CArray]
  def self.from_bit_string (bstr, nb, data_type: :int32, shape: nil)
    shape ||= [((bstr.bytesize*8)/nb.to_f).floor]
    obj = CArray.new(data_type, shape)
    hex = CArray.uint8(bstr.bytesize).load_binary(bstr)
    hex.bitarray[] = hex.bitarray[nil, -1..0]
    bits = hex.bitarray.flatten
    obj.bitarray[false, (nb-1)..0][nil].paste([0], bits)
    return obj
  end

  # @overload pack_bits
  #   Packs a 1-D boolean / 0-1 uint8 CArray of length `n` into a uint8
  #   CArray of `ceil(n / 8)` bytes, LSB-first within each byte. Exact
  #   inverse of the `.bitarray` view's unpack direction: for any packed
  #   uint8 array `p`, `p.bitarray.reshape(-1)[0...p.elements * 8].pack_bits`
  #   round-trips to `p`. Tail bits of the last byte (when `n` is not a
  #   multiple of 8) are zero-filled. The byte order matches the packed-bit
  #   convention used by Apache Arrow validity bitmaps and PEP 3118 `?` /
  #   `_Bool` at the bit level.
  #   A masked cell has no bit to pack, so a receiver with masked cells is
  #   refused; pack the mask separately with {#validity_bits}.
  #   @return [CArray] uint8 CArray of shape `[ceil(n / 8)]`.
  #   @raise [ArgumentError] when the receiver is not 1-D, its `data_type`
  #     is not one of `CA_BOOLEAN` / `CA_UINT8` / `CA_INT8`, or it has
  #     masked cells.
  def pack_bits
    unless data_type == CA_BOOLEAN || data_type == CA_UINT8 || data_type == CA_INT8
      raise ArgumentError,
        "pack_bits: expected CA_BOOLEAN / CA_UINT8 / CA_INT8 (got #{data_type_name})"
    end
    raise ArgumentError, "pack_bits: 1-D CArray expected (got ndim #{ndim})" unless ndim == 1
    n = elements
    n_bytes = (n + 7) / 8
    packed = CArray.uint8(n_bytes) { 0 }
    return packed if n == 0
    source = self
    if has_mask?
      if count_masked > 0
        raise ArgumentError,
          "pack_bits: masked cells have no bit to pack; pack the mask with validity_bits"
      end
      source = value
    end
    packed.bitarray.reshape(-1)[0..n-1] = source
    packed
  end

  # @overload validity_bits
  #   Returns a packed uint8 CArray where bit `i` is 1 iff cell `i` of the
  #   receiver is *not* masked (LSB-first, length `ceil(elements / 8)`).
  #   Returns `nil` when the receiver has no mask; consumers such as Arrow
  #   treat a missing bitmap as "all valid", so `nil` is the correct
  #   omission-signalling value.
  #   Equivalent to `is_not_masked.pack_bits` when a mask is present.
  #   @return [CArray, nil] uint8 CArray of shape `[ceil(elements / 8)]`,
  #     or `nil` when no mask is set.
  def validity_bits
    return nil unless has_mask?
    is_not_masked.reshape(-1).pack_bits
  end

end
