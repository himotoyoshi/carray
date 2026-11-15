# DOCUMENTATION ONLY — DO NOT REQUIRE.
# Stubs for CAByteSwap and CArray#swap_bytes / #endian defined in
# ext/ca_obj_byte_swap.c.
# See yard-stubs/README.md and yard-stubs/STYLE.md.

# Byte-order-reversed view of the parent.  Same shape and byte
# width as the parent; each cell exposes the byte-reversed
# interpretation.  For primitive numeric parents `CArray#swap_bytes`
# routes through `CAMonOp` instead, so a CAByteSwap is seen only as
# the storage under a record's `swap_bytes`.
#
# Writes through the view flow back to the parent on detach
# (byte-swap is involutive).
class CAByteSwap < CAView
end

class CArray
  # @!group Views

  # Returns a lazy view of `self` whose cells are byte-swapped
  # versions of the parent cells.  Materialises on attach.
  # Each number is swapped by the width of its type (a complex
  # number swaps its two parts).  A record is swapped member by
  # member.
  #
  # A fixlen cell has no byte order: CArray does not know whether its
  # bytes are one number, several numbers, or text.  So a fixlen array
  # (CAFixlenString and CAConstString included) is returned as it is,
  # as a uint8 or boolean array is left unchanged, and the fixlen
  # members of a record stay as they are.  To swap the bytes of fixlen
  # cells as numbers, give them a type first (`refer` or `as_type`).
  # A Face that knows what its cells hold can define `swap_bytes` for
  # itself; {#endian} uses that definition.
  #
  # For eager copy semantics use `arr.swap_bytes.copy`.  The
  # in-place idiom is `ca[] = ca.swap_bytes`; there is no
  # `swap_bytes!`.
  #
  # @overload swap_bytes
  #   @return [CArray] byte-swapped view of `self`, or `self` for a
  #     fixlen array.
  #   @raise [CArray::DataTypeError] when `self.data_type` is `CA_OBJECT`
  #     (object arrays cannot be byte-swapped).
  def swap_bytes; end

  # Returns a view of `self` in the requested byte order.
  #
  # `byte_order` is one of:
  # - `:preserve` / `:native` — identity, since CArrays are stored
  #   host-endian.
  # - `:big` — identity on big-endian hosts, otherwise a byte-swap
  #   view.
  # - `:little` — identity on little-endian hosts, otherwise a
  #   byte-swap view.
  #
  # The byte-swap view is what {#swap_bytes} returns, so a fixlen array
  # is returned as it is in every byte order.
  #
  # The keyword set matches `BulkMemoryView.from(producer, endian:)`.
  #
  # @overload endian(byte_order)
  #   @param byte_order [Symbol] one of `:preserve`, `:native`,
  #     `:big`, `:little`.
  #   @return [CArray] `self` or a byte-swap view.
  #   @raise [ArgumentError] when `byte_order` is not one of the
  #     accepted symbols.
  def endian(byte_order); end

  # @!endgroup
end
