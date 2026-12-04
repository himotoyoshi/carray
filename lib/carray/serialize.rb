#  Portable binary serialization ("_CARRAY3" format).
#
#  User-facing spec (C struct / FORTRAN / NumPy readers):
#  docs/topics/Serialization.md.
#
#  Public surface:
#    CArray.save(ca, path_or_io, endian: CArray.endian)
#    CArray.load(path_or_io_or_string)
#    CArray.dump(ca, endian: CArray.endian)   # -> String
#    CArray#marshal_dump / CArray#marshal_load
#
#  Core promise: numeric payload lives at a fixed offset (data_offset,
#  256 in v1.x) as raw contiguous bytes in a single file-wide endian.
#  A C / FORTRAN / Python reader reaches the data with one seek and
#  never parses any Ruby-specific metadata.  CArray-native concepts
#  (attribute Hash, data_class Face schema, mask) ride in a YAML
#  flow-style trailer at the file tail that other languages skip.
#
#  CA_OBJECT (arbitrary Ruby objects) is *not* serialisable by this
#  portable format: CArray.save raises on it.  Object arrays persist
#  through the separate Ruby-only Marshal path (CArray#marshal_dump).
#
# On-disk layout (all header integers in file endian; the byte order is
# self-describing via endian_marker at offset 8):
#
#   0-7      magic            char*8    "_CARRAY3"
#   8-11     endian_marker    uint32    0x01020304 in file endian
#   12       version_major    uint8     1
#   13       version_minor    uint8     0
#   14-15    header_bytes     uint16    256
#   16       has_mask         uint8
#   17       has_trailer      uint8
#   18       data_type_code   uint8     CArray CA_* code
#   19       ndim             uint8
#   20-23    reserved0        uint32    zero (align shape to 8 bytes)
#   24-151   shape            int64*16  front ndim slots valid
#   152-155  element_bytes    uint32
#   156-159  flags            int32     raw ca->flags snapshot (provenance)
#   160-167  elements         uint64
#   168-175  data_offset      uint64    = 256
#   176-183  data_bytes       uint64    = elements*element_bytes
#   184-191  mask_offset      uint64    0 if !has_mask
#   192-199  mask_bytes       uint64    0 if !has_mask
#   200-207  trailer_offset   uint64    0 if !has_trailer
#   208-215  trailer_bytes    uint64    0 if !has_trailer
#   216-223  data_checksum    uint64    reserved (0)
#   224      checksum_algo    uint8     reserved (0=none)
#   225-255  reserved         zero
#
#   256-...    Data     (raw contiguous, file endian ordering)
#   ...        Mask     (raw int8*elements, if has_mask)
#   ...        Trailer  (UTF-8 YAML flow, trailer_bytes long, if present)
#
#  flags is a verbatim snapshot of the source array's internal
#  ca->flags at write time, kept purely as a provenance record of what
#  the array was (scalar / Face / view / read-only / ...).  It is NOT
#  read back on load and carries no reconstruction meaning.

require "stringio"
require "psych"

class CArray
  class Serializer   # :nodoc:

    # @!visibility private
    MAGIC         = "_CARRAY3"
    Ractor.make_shareable(MAGIC)
    # @!visibility private
    HEADER_BYTES  = 256
    # @!visibility private
    VERSION_MAJOR = 1
    # @!visibility private
    VERSION_MINOR = 0
    # @!visibility private
    ENDIAN_MARKER = 0x01020304

    # Canonical primitive-type notation for the trailer data_class
    # schema.  The .ca format *owns* this mapping: it is the same bare
    # PEP 3118 notation CArray's MemoryView layer emits via
    # ca_mv_format_for, frozen here as the format's own copy so a future
    # MemoryView producer flip does not silently change the on-disk spec.
    # Non-primitive member types (:fixlen / :object / nested class /
    # CArray template / :bitfield) are absent, so SYMBOL_TO_PEP[type] is
    # nil for them, which enforces the flat-primitive-only rule with no extra check
    # (a non-expressible member raises on save).
    PEP_TO_SYMBOL = {
      "?"  => :boolean,
      "b"  => :int8,   "B" => :uint8,
      "h"  => :int16,  "H" => :uint16,
      "i"  => :int32,  "I" => :uint32,
      "q"  => :int64,  "Q" => :uint64,
      "f"  => :float32, "d" => :float64,
      "Zf" => :cmplx64, "Zd" => :cmplx128,
    }.freeze

    # @!visibility private
    SYMBOL_TO_PEP = PEP_TO_SYMBOL.invert.freeze

    # @overload initialize(io)
    #   Allocates a Serializer around `io`. A String is wrapped in a
    #   `StringIO`; anything else is used directly.
    #   @param io [IO, String] destination or source.
    # `verb` names the call in a refusal: CArray.save, CArray.dump, or
    # Marshal.dump, whose payload is this format.
    def initialize(io, verb = "CArray.save")
      @verb = verb
      case io
      when String
        @io = StringIO.new(io)
      else
        @io = io
      end
    end

    # @overload save(ca, endian: CArray.endian)
    #   Writes `ca` to the wrapped IO in the _CARRAY3 portable format.
    #   The data region is raw contiguous bytes; attribute Hash and
    #   data_class schema (if any) ride in a YAML trailer at the tail.
    #   @param ca [CArray] array to write.
    #   @param endian [Symbol, nil] forces the output byte order, `:big`,
    #     `:little` or `:native` (defaults to the host's; a differing value
    #     swaps data + header).
    #   @return [CArray] `ca`.
    #   @raise [ArgumentError] when `ca` is a CA_OBJECT array (use
    #     `Marshal.dump(ca)` instead), or carries a data_class the
    #     v1.0 flat-primitive schema cannot express.
    #   @raise [TypeError] when `ca` is a Face other than a record (save
    #     its storage through the Face's own accessor, such as `#ticks` or
    #     `#codes`, or its values with `Marshal.dump(ca.to_type(:object))`).
    def save(ca, endian: nil)
      write_plan(save_plan(ca, endian: endian))
      return ca
    end

    private

    # Checks `ca` and the options and builds everything save writes, without
    # touching the IO, so a refusal leaves an existing file as it was.
    def save_plan(ca, endian: nil)
      unless ca.is_a?(CArray)
        raise TypeError,
              "#{@verb}: #{ca.class} is not a CArray" +
              (ca.is_a?(CAFrame) ? "; keep a CAFrame with Marshal.dump(frame) or #write_csv" : "")
      end
      if ca.data_type == :object
        raise ArgumentError,
              "#{@verb} cannot serialise a CA_OBJECT array " \
              "(arbitrary Ruby objects have no portable representation); " \
              "use Marshal.dump(ca) for a Ruby-only round-trip"
      end
      # A Face other than a record is refused, as Marshal refuses it: the file
      # would carry its storage without what makes it the Face (a unit, the
      # string buffer, the labels), and load could not put that back.
      if ca.face? && !ca.is_a?(CARecord)
        storage = ca.__send__(:face_storage_method)
        raise TypeError,
              "#{@verb} cannot carry a #{ca.class} yet (its Face would be " \
              "lost); " +
              (storage ? "save its storage, which ##{storage} gives, or " : "") +
              "keep its values with Marshal.dump(ca.to_type(:object))"
      end

      file_endian = case endian
                    when nil, :native then CArray.endian
                    when :big, :little then endian
                    else
                      raise ArgumentError,
                            "endian: must be :big, :little or :native (got #{endian.inspect})"
                    end
      swap        = (file_endian != CArray.endian)

      elements     = ca.elements
      element_bytes = ca.bytes
      data_bytes   = elements * element_bytes
      has_mask     = ca.has_mask?

      # Trailer is present only when there is semantic content: an
      # attribute Hash or a data_class schema.  A plain numeric array
      # writes no trailer (both trailer fields zero), keeping the
      # C / FORTRAN reader path a header + raw data.
      trailer = build_trailer(ca)
      trailer_str = trailer.empty? ? nil : encode_trailer(trailer)

      data_offset    = HEADER_BYTES
      mask_offset    = has_mask ? data_offset + data_bytes : 0
      mask_bytes     = has_mask ? elements : 0
      tail_offset    = has_mask ? mask_offset + mask_bytes : data_offset + data_bytes
      trailer_offset = trailer_str ? tail_offset : 0
      trailer_bytes  = trailer_str ? trailer_str.bytesize : 0

      dim = ca.shape
      dim = dim + Array.new(CArray::RANK_MAX - dim.size, 0)

      header = {
        has_mask:       has_mask ? 1 : 0,
        has_trailer:    trailer_str ? 1 : 0,
        data_type_code: CArray.data_type_code(ca.data_type),
        ndim:           ca.ndim,
        shape:          dim,
        element_bytes:  element_bytes,
        flags:          ca.flags,
        elements:       elements,
        data_offset:    data_offset,
        data_bytes:     data_bytes,
        mask_offset:    mask_offset,
        mask_bytes:     mask_bytes,
        trailer_offset: trailer_offset,
        trailer_bytes:  trailer_bytes,
      }

      data_ca = swap ? to_other_byte_order(ca) : ca
      mask_ca = has_mask ? ca.mask : nil
      return [self.class.pack_header(header, file_endian), data_ca, mask_ca, trailer_str]
    end

    def write_plan(plan)
      header_str, data_ca, mask_ca, trailer_str = plan
      @io.write(header_str)
      data_ca.dump_binary(@io)
      mask_ca.dump_binary(@io) if mask_ca   # int8, endian-neutral
      @io.write(trailer_str) if trailer_str
    end

    public

    # @overload load(data_type: nil)
    #   Reads a _CARRAY3 payload from the wrapped IO and returns the
    #   reconstructed array, re-wrapping it through its recorded
    #   data_class when the trailer carries one.
    #   @param data_type [Symbol, Integer, nil] overrides the element type for a
    #     bare `CA_FIXLEN` payload.
    #   @return [CArray]
    #   @raise [ArgumentError] on a bad magic string, corrupt header, or
    #     unsupported version.
    def load(data_type: nil)
      fixlen_type = data_type
      buf = @io.read(HEADER_BYTES)
      unless buf && buf.bytesize == HEADER_BYTES
        raise ArgumentError, "not a CArray binary data (truncated header)"
      end
      if buf[0, 8] != MAGIC
        raise ArgumentError, "not a CArray binary data (bad magic)"
      end

      # The byte order is self-describing via endian_marker at offset 8:
      # the writer stored 0x01020304 in file order, so the raw bytes are
      # 01 02 03 04 on a big-endian file and 04 03 02 01 on a little-endian
      # one.  The leading byte alone decides; anything else is corrupt.
      case buf[8].ord
      when 0x01 then file_endian = :big
      when 0x04 then file_endian = :little
      else
        raise ArgumentError, "corrupt CArray binary data (endian marker mismatch)"
      end
      h = self.class.unpack_header(buf, file_endian)

      if h[:endian_marker] != ENDIAN_MARKER
        raise ArgumentError, "corrupt CArray binary data (endian marker mismatch)"
      end
      if h[:version_major] != VERSION_MAJOR
        raise ArgumentError, "unsupported CArray binary version #{h[:version_major]}.#{h[:version_minor]}"
      end
      if h[:header_bytes] != HEADER_BYTES
        raise ArgumentError, "unsupported CArray binary header size #{h[:header_bytes]}"
      end
      if h[:data_bytes] != h[:elements] * h[:element_bytes]
        raise ArgumentError, "corrupt CArray binary data (data_bytes cross-check failed)"
      end
      check_header(h)

      swap      = (file_endian != CArray.endian)
      data_type = h[:data_type_code]
      ndim      = h[:ndim]
      dim       = h[:shape][0, ndim]
      bytes     = h[:element_bytes]

      if fixlen_type and data_type == CArray.data_type_code(CA_FIXLEN)
        data_type = fixlen_type
      else
        # The file holds the type number; CArray.new takes its name.
        data_type = CArray.data_type_name(data_type).to_sym
      end

      ca = CArray.new(data_type, dim, :bytes => bytes)
      ca.load_binary(@io)

      mask = nil
      if h[:has_mask] != 0
        mask = CArray.boolean(*dim)
        mask.load_binary(@io)
      end

      if h[:trailer_bytes] > 0
        trailer_raw = @io.read(h[:trailer_bytes])
        unless trailer_raw && trailer_raw.bytesize == h[:trailer_bytes]
          raise ArgumentError, "corrupt CArray binary data (truncated trailer)"
        end
        trailer = decode_trailer(trailer_raw)
        unless trailer.is_a?(Hash)
          raise ArgumentError, "corrupt CArray binary data (trailer is not a mapping)"
        end
        ca = apply_trailer(ca, trailer)
      end

      # Swap once the trailer is applied and before the mask is: a record is
      # swapped member by member, as the writer swapped it, and only its
      # data_class says where the members are.  Swapping the bare fixlen
      # first reversed the whole record.
      ca[] = to_other_byte_order(ca) if swap

      if mask
        ca.mask = 0
        ca.mask[] = mask
      end

      return ca
    end

    private

    # `ca` in the other byte order.  A member declared with `endian:` holds its
    # bytes in that order on every machine and in every file, so it is left as
    # it is; only the members in machine order are swapped.
    def to_other_byte_order(ca)
      swapped = ca.swap_bytes
      declared = ca.respond_to?(:data_class) && ca.data_class &&
                 ca.data_class.fields.select(&:endian)
      return swapped if !declared || declared.empty?
      swapped = swapped.copy
      declared.each { |f| swapped[f.name][] = ca[f.name].value }
      swapped
    end

    # The header fields that describe the same array have to agree, and a
    # source whose size is known has to hold what the header declares --
    # checked before the array is allocated, so a short file cannot make
    # the reader allocate what it declares.
    def check_header(h)
      ndim = h[:ndim]
      unless ndim >= 1 && ndim <= CArray::RANK_MAX
        raise ArgumentError, "corrupt CArray binary data (ndim #{ndim} out of 1..#{CArray::RANK_MAX})"
      end
      dim = h[:shape][0, ndim]
      if dim.any?(&:negative?) || dim.inject(:*) != h[:elements]
        raise ArgumentError, "corrupt CArray binary data (shape #{dim.inspect} does not " \
              "hold #{h[:elements]} elements)"
      end
      fixlen = CArray.data_type_code(CA_FIXLEN)
      if h[:data_type_code] != fixlen &&
         h[:data_type_code] <= CArray.data_type_code(CA_OBJECT) &&
         h[:element_bytes] != CArray.sizeof(h[:data_type_code])
        raise ArgumentError, "corrupt CArray binary data (element_bytes #{h[:element_bytes]} " \
              "for data type #{CArray.data_type_name(h[:data_type_code]) rescue h[:data_type_code]})"
      end
      mask_bytes = (h[:has_mask] != 0) ? h[:elements] : 0
      if h[:mask_bytes] != mask_bytes
        raise ArgumentError, "corrupt CArray binary data (mask_bytes cross-check failed)"
      end
      if @io.respond_to?(:size) && @io.respond_to?(:pos)
        declared = h[:data_bytes] + mask_bytes + h[:trailer_bytes]
        if @io.size - @io.pos < declared
          raise ArgumentError, "corrupt CArray binary data (declares #{declared} bytes after " \
                "the header, the source holds #{@io.size - @io.pos})"
        end
      end
    end

    # Build the trailer mapping (String-keyed) from the array's
    # attributes and data_class.  Returns {} when there is nothing to
    # serialise.
    def build_trailer(ca)
      trailer = {}
      attrs = ca.attrs                 # frozen, merged along parent chain
      trailer["attrs"] = attrs unless attrs.empty?
      if ca.has_data_class? and ca.data_class
        trailer["data_class"] = build_data_class_schema(ca.data_class)
      end
      trailer
    end

    # Layer 1 (always) + Layer 2 `name` (when the class is named).
    # ruby_marshal_b64 (full-identity round-trip of anonymous / dynamic
    # classes) is deferred past v1.0 — anonymous classes round-trip via
    # Layer 1 synthesis on load (duck-typed, identity not preserved),
    # matching the "data_class identity out of scope for 3.0" pin.
    def build_data_class_schema(klass)
      members = klass.fields.map do |f|
        if f.bitfield?
          raise ArgumentError,
                "#{@verb} cannot serialise data_class #{klass.inspect}: " \
                "member #{f.name.inspect} is a bitfield, which the portable " \
                "format does not describe; Marshal.dump(ca) carries it when " \
                "the struct is named (assigned to a constant)"
        end
        pep = SYMBOL_TO_PEP[f.type]
        unless pep
          raise ArgumentError,
                "#{@verb} cannot serialise data_class #{klass.inspect}: " \
                "member #{f.name.inspect} has type #{f.type.inspect} " \
                "(a nested struct, a template or a fixlen member), which the " \
                "portable format does not describe; Marshal.dump(ca) carries " \
                "it when the struct is named (assigned to a constant)"
        end
        m = { "name" => f.name, "type" => pep, "offset" => f.offset, "bytes" => f.bytes }
        m["endian"] = f.endian.to_s if f.endian
        m
      end

      schema = {
        "kind"         => (klass < CAUnion ? "union" : "struct"),
        "record_bytes" => klass::DATA_SIZE,
        "members"      => members,
      }
      schema["name"] = klass.name if klass.name
      schema["order_by"] = klass.order_by.map(&:to_s) if klass.order_by
      schema
    end

    # Reconstruct attribute Hash + data_class wrapping from a parsed
    # trailer.  Returns the (possibly re-wrapped) array.
    def apply_trailer(ca, trailer)
      if trailer.key?("data_class")
        ca = wrap_data_class(ca, trailer["data_class"])
      end
      if trailer.key?("attrs")
        attrs = trailer["attrs"]
        if attrs.is_a?(Hash) and not attrs.empty?
          ca.set_attrs(attrs)
        end
      end
      ca
    end

    # Load fall-through: prefer the named Ruby class (const_get), else
    # synthesise an anonymous struct from the Layer 1 members[], else
    # leave the raw CA_FIXLEN array untouched.
    def wrap_data_class(ca, schema)
      members = schema.is_a?(Hash) ? schema["members"] : nil
      unless schema.is_a?(Hash) &&
             (members.nil? || members.is_a?(Array) && members.all?(Hash))
        raise ArgumentError, "corrupt CArray binary data (data_class schema is not a " \
              "mapping with a list of member mappings)"
      end
      name = schema["name"]
      if name
        begin
          klass = Kernel.const_get(name)
        rescue NameError
          klass = nil
        end
        if klass and CArray.data_class?(klass)
          return CARecord.wrap(ca, klass)
        end
      end

      members = schema["members"]
      if members.is_a?(Array) and not members.empty?
        klass = synthesize_data_class(schema)
        return CARecord.wrap(ca, klass)
      end

      ca
    end

    # Build a runtime-defined CArray.struct / .union that reproduces the
    # exact byte layout described by the Layer 1 schema (explicit offsets
    # + total size so trailing padding is preserved).
    def synthesize_data_class(schema)
      members      = schema["members"]
      record_bytes = schema["record_bytes"]
      builder      = (schema["kind"] == "union") ? CArray.method(:union) : CArray.method(:struct)
      order_by     = schema["order_by"]
      names        = members.map { |m| m["name"].to_s }
      if order_by && !(order_by.is_a?(Array) && order_by.all? { |n| names.include?(n.to_s) })
        raise ArgumentError, "corrupt CArray binary data (order_by #{order_by.inspect} " \
              "names a member the data_class does not have)"
      end
      opts = { :pack => 1, :size => record_bytes }
      opts[:order_by] = order_by.map(&:to_sym) if order_by
      builder.call(**opts) do
        members.each do |m|
          sym = PEP_TO_SYMBOL[m["type"]]
          unless sym
            raise ArgumentError, "unknown data_class member type #{m["type"].inspect} in CArray binary data"
          end
          opt = { :offset => m["offset"] }
          if m.key?("endian")
            endian = %w[big little native preserve].find { |e| e == m["endian"] }
            unless endian
              raise ArgumentError, "unknown data_class member endian #{m["endian"].inspect} in CArray binary data"
            end
            opt[:endian] = endian.to_sym
          end
          member sym, m["name"], opt
        end
      end
    end

    # YAML flow-style emission.  Reads like a JSON one-liner but with
    # native non-finite Float literals (.inf / .nan).
    def encode_trailer(trailer)
      visitor = Psych::Visitors::YAMLTree.create
      visitor << trailer
      ast = visitor.tree
      ast.grep(Psych::Nodes::Mapping).each  { |n| n.style = Psych::Nodes::Mapping::FLOW }
      ast.grep(Psych::Nodes::Sequence).each { |n| n.style = Psych::Nodes::Sequence::FLOW }
      # line_width: -1 disables the emitter's line folding so the flow
      # trailer stays a single line regardless of length.
      ast.yaml(nil, :line_width => -1).sub(/\A---\s*/, "").strip.b
    end

    # safe_load is the matching check on the read side: it restores the
    # JSON-compatible value set + non-finite Floats and refuses any
    # `!ruby/object:` tag, so a hostile trailer cannot execute code.
    def decode_trailer(raw)
      Psych.safe_load(raw, :permitted_classes => [], :aliases => false) || {}
    rescue Psych::Exception => e
      # A tag, an alias or text that is not YAML: the file is not one
      # this format writes, which is what a caller rescues ArgumentError for.
      raise ArgumentError,
            "corrupt CArray binary data (trailer cannot be read: #{e.message})"
    end

    class << self

      # Pack a header field Hash into a HEADER_BYTES buffer, integers in
      # `file_endian` byte order.
      def pack_header(h, file_endian)
        e     = (file_endian == :little) ? "<" : ">"
        shape = h[:shape]
        body = [
          MAGIC,               # a8   0
          ENDIAN_MARKER,       # L    8
          VERSION_MAJOR,       # C    12
          VERSION_MINOR,       # C    13
          HEADER_BYTES,        # S    14
          h[:has_mask],        # C    16
          h[:has_trailer],     # C    17
          h[:data_type_code],  # C    18
          h[:ndim],            # C    19
          0,                   # L    20  reserved0
          *shape,              # q16  24
          h[:element_bytes],   # L    152
          h[:flags],           # l    156
          h[:elements],        # Q    160
          h[:data_offset],     # Q    168
          h[:data_bytes],      # Q    176
          h[:mask_offset],     # Q    184
          h[:mask_bytes],      # Q    192
          h[:trailer_offset],  # Q    200
          h[:trailer_bytes],   # Q    208
          0,                   # Q    216  data_checksum
          0,                   # C    224  checksum_algo
        ].pack("a8L#{e}CCS#{e}CCCCL#{e}q#{e}16L#{e}l#{e}Q#{e}Q#{e}Q#{e}Q#{e}Q#{e}Q#{e}Q#{e}Q#{e}C")
        body.ljust(HEADER_BYTES, "\x00")
      end

      # Parse a HEADER_BYTES buffer (integers in `file_endian`) into a
      # field Hash.  Byte-slice unpack mirrors the C struct offsets.
      def unpack_header(buf, file_endian)
        e = (file_endian == :little) ? "<" : ">"
        {
          endian_marker:  buf[8, 4].unpack1("L#{e}"),
          version_major:  buf[12].ord,
          version_minor:  buf[13].ord,
          header_bytes:   buf[14, 2].unpack1("S#{e}"),
          has_mask:       buf[16].ord,
          has_trailer:    buf[17].ord,
          data_type_code: buf[18].ord,
          ndim:           buf[19].ord,
          shape:          buf[24, 128].unpack("q#{e}16"),
          element_bytes:  buf[152, 4].unpack1("L#{e}"),
          flags:          buf[156, 4].unpack1("l#{e}"),
          elements:       buf[160, 8].unpack1("Q#{e}"),
          data_offset:    buf[168, 8].unpack1("Q#{e}"),
          data_bytes:     buf[176, 8].unpack1("Q#{e}"),
          mask_offset:    buf[184, 8].unpack1("Q#{e}"),
          mask_bytes:     buf[192, 8].unpack1("Q#{e}"),
          trailer_offset: buf[200, 8].unpack1("Q#{e}"),
          trailer_bytes:  buf[208, 8].unpack1("Q#{e}"),
          data_checksum:  buf[216, 8].unpack1("Q#{e}"),
          checksum_algo:  buf[224].ord,
        }
      end

    end

  end
  # Loading this file defines the constant again, which drops the
  # private_constant set beside the autoload.
  private_constant :Serializer
end

class CArray

  # The Marshal payload of `ca` ({#marshal_dump}, and the _dump of a view,
  # a wrap, a source, a scalar and a mask).
  def self.marshal_payload(ca)
    target = (ca.class != CArray and ca.class != CScalar) ? ca.copy : ca
    if target.data_type == :object
      return ["object",
              target.shape,
              target.value.to_a,
              (target.has_mask? ? target.mask.to_a : nil),
              target.attrs.to_h]
    else
      io = StringIO.new("".b)
      Serializer.new(io, "Marshal.dump").save(target)
      return ["portable", io.string]
    end
  end
  private_class_method :marshal_payload

  # The array a {#marshal_dump} payload describes.
  def self.array_from_marshal_payload(data)
    tag, *rest = data
    case tag
    when "object"
      shape, values, mask, attrs = rest
      # The shape is only a claim until the cells are seen to fill it, and
      # a damaged one can ask for more memory than the machine has.
      unless marshal_cells_fill_shape?(values, shape) &&
             (mask.nil? || marshal_cells_fill_shape?(mask, shape))
        raise ArgumentError, "corrupt CArray Marshal payload (the cells do not fill shape #{shape.inspect})"
      end
      ca = CArray.object(*shape)
      ca[] = values
      if mask
        ca.mask = 0
        ca.mask[] = mask
      end
      ca.set_attrs(attrs) if attrs && !attrs.empty?
      ca
    when "portable"
      CArray.load(StringIO.new(rest[0]))
    when "record"
      data_class, storage, attrs = rest
      ca = CARecord.wrap(array_from_marshal_payload(storage), data_class)
      ca.set_attrs(attrs) if attrs && !attrs.empty?
      ca
    else
      raise TypeError, "unrecognised CArray Marshal payload"
    end
  end
  private_class_method :array_from_marshal_payload

  # Whether `cells`, nested as #to_a nests them, has the extent of every axis
  # of `shape`.  A cell may itself hold an Array, so only shape.size levels
  # are counted.
  def self.marshal_cells_fill_shape?(cells, shape)
    return false unless shape.is_a?(Array) && !shape.empty? &&
                        shape.all? { |extent| extent.is_a?(Integer) && extent >= 0 }
    level = [cells]
    shape.each do |extent|
      return false unless level.all? { |row| row.is_a?(Array) && row.size == extent }
      level = level.flat_map { |row| row }
      return true if level.empty?
    end
    true
  end
  private_class_method :marshal_cells_fill_shape?

end

# Marshal of a view, a mask, a wrap, a source and a scalar: the
# {CArray#marshal_dump} payload, loaded back by the class method rather than
# into an empty instance.  A view, a wrap, a source and a mask come back as
# a plain array (a copy owns its memory, as #copy gives); a scalar comes
# back a scalar.  Marshal writes the class name of what it dumps, and a
# later version loads it by that name, so a class here that is renamed
# keeps its old name as a constant that answers _load.
[CAView, CAWrap, CASource, CScalar, CArray::Mask, CAObject::Mask].each do |klass|
  klass.class_eval do
    # Marshal writes the instance variables of an object that has _dump
    # after the String it returns, unless the String has instance
    # variables of its own.  A view keeps its parent in one, so a view of
    # a large array would carry the whole parent, and a parent holding the
    # view in a cell would be an object cycle.  The String is given one of
    # its own, which _load ignores.
    private def dump_payload
      Marshal.dump(CArray.send(:marshal_payload, self))
             .tap { |s| s.instance_variable_set(:@carray_payload, true) }
    end

    # A Face other than a record is refused: the payload would carry its
    # storage without what makes it the Face (a unit, labels), and load
    # could not put that back.
    # @return [String]
    private def _dump(_level)
      if face?
        storage = face_storage_method
        raise TypeError,
              "Marshal cannot carry a #{self.class} yet (its Face would be lost); " \
              "dump its values with to_type(:object)" +
              (storage ? ", or its storage, which ##{storage} gives" : "")
      end
      return dump_payload unless data_type == CA_OBJECT
      # An object view dumps its cells by a nested Marshal.dump, which does
      # not know the objects the outer dump has written.  A cell holding the
      # view again (directly or through other views) would dump it without
      # end, so dumping the same view from inside its own dump is refused,
      # as reading such a cell is.
      refuse_reentry("Marshal.dump") { dump_payload }
    end
  end
end

[CAView, CASource, CArray::Mask, CAObject::Mask].each do |klass|
  # @return [CArray] the plain array a {#_dump} string describes.
  # Defined with def, not define_singleton_method: a block's method keeps
  # the block's self and cannot be called from another Ractor.
  klass.singleton_class.class_eval do
    private def _load(str)
      CArray.send(:array_from_marshal_payload, Marshal.load(str))
    end
  end
end

class CAWrap
  # A wrap borrows its memory, which Marshal cannot carry to another
  # process: {#_dump} above writes its values, and the load gives a plain
  # array that owns a copy of them, as it does for a view of the wrap.
  private_class_method def self._load(str)
    CArray.send(:array_from_marshal_payload, Marshal.load(str))
  end
end

class CScalar
  # @return [CScalar] the scalar a {#_dump} string describes.
  private_class_method def self._load(str)
    a = CArray.send(:array_from_marshal_payload, Marshal.load(str))
    s = CScalar.new(a.data_type, bytes: a.bytes)
    s[0] = a[0]
    s
  end
end

class CArray

  # @overload save(ca, output, **opt)
  #   Writes `ca` to `output` in the _CARRAY3 portable format. A
  #   String `output` is opened as a binary file; anything else is
  #   treated as an IO-like object.
  #   @param ca [CArray] array to write.
  #   @param output [String, IO] destination path or IO.
  #   @param opt [Hash] serializer options (`:endian`).
  #   @return [CArray] `ca`.
  def self.save(ca, output, **opt)
    case output
    when String
      # Refuse before opening: opening for writing empties an existing file.
      plan = Serializer.new(nil).__send__(:save_plan, ca, **opt)
      open(output, "wb:ASCII-8BIT") { |io|
        Serializer.new(io).__send__(:write_plan, plan)
      }
      return ca
    else
      return Serializer.new(output).save(ca, **opt)
    end
  end

  # @overload load(input, **opt)
  #   Reads a _CARRAY3 payload from `input`. A String starting with
  #   the CArray magic is decoded in place; other Strings are treated
  #   as file paths; anything else is used as IO.
  #   @param input [String, IO] source path, in-memory payload, or IO.
  #   @param opt [Hash] loader options (`:data_type`).
  #   @return [CArray]
  def self.load(input, **opt)
    case input
    when String
      if input.bytesize >= Serializer::HEADER_BYTES and
         input.byteslice(0, 8) == Serializer::MAGIC
        io = StringIO.new(input)
        return Serializer.new(io).load(**opt)
      else
        open(input, "rb:ASCII-8BIT") { |io|
          return Serializer.new(io).load(**opt)
        }
      end
    else
      return Serializer.new(input).load(**opt)
    end
  end

  # @overload dump(ca, **opt)
  #   Returns `ca` serialized to a String in the _CARRAY3 format.
  #   @param ca [CArray] array to serialize.
  #   @param opt [Hash] serializer options (`:endian`).
  #   @return [String]
  def self.dump(ca, **opt)
    io = StringIO.new("".b)
    Serializer.new(io, "CArray.dump").save(ca, **opt)
    return io.string
  end

  # for Marshal
  #
  # Decision 4: the Marshal path and the portable format are
  # separated.  A CA_OBJECT array Marshal-dumps its element VALUEs
  # directly (Ruby-only, no portability promise); every other array
  # reuses the portable format as a numeric container.  So
  # Marshal.dump works for object arrays even though CArray.save
  # refuses them.

  # @overload marshal_dump
  #   Returns the Marshal payload for `self`. Virtual / wrapped
  #   arrays are copied first so the payload always describes an
  #   owning array.
  #   @return [Array]
  private def marshal_dump()
    return CArray.send(:marshal_payload, self)
  end

  # @overload marshal_load(data)
  #   Reconstitutes `self` from a Marshal payload produced by
  #   {#marshal_dump}.
  #   @param data [Array] Marshal payload.
  #   @return [void]
  private def marshal_load(data)
    source = CArray.send(:array_from_marshal_payload, data)
    initialize_copy(source)
    attrs = source.attrs
    set_attrs(attrs) unless attrs.empty?
  end

end

class CARecord

  # A record array keeps marshal_dump: it round-trips with its class.  A
  # named struct is written by name with the record bytes, so every kind of
  # member (nested, fixlen, bit, array) travels.  An anonymous struct has no
  # name to write: it goes through the binary format, whose schema
  # describes flat numeric members only.
  private def marshal_dump
    return CArray.send(:marshal_payload, self) unless data_class.name
    ["record", data_class,
     CArray.send(:marshal_payload, copy.parent), attrs.to_h]
  end

end
