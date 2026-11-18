# CAFrame CSV input/output (memo §11.2, §6-2).

require "carray/frame/csv_parser"
require "carray/inspect"   # CArray::Inspector.face_label, for the column list

class CAFrame
  # Read a CSV into a frame. The header row supplies column names (Strings,
  # §3.7); every column is built raw as a CAString of the cell strings, all
  # over one object array (§4.2). Casting is a separate step: +types:+ takes
  # anything +cast+ takes as a map -- { "temp" => :float64 }, :infer, or a
  # map with +default:+ -- and casts the frame with it on load, which is the
  # same as calling +cast+ afterwards. The default is :infer, which gives
  # each column the type all of its cells read as (see +infer_types+);
  # +types: :string+ leaves every column text. A Hash names the types of some
  # columns and infers the rest, unless its +default:+ says otherwise
  # (+default: :string+ keeps the rest text); +nil+ for a column keeps it
  # text. Broken cells become UNDEF automatically (parse-mask, §6-2).
  #
  #   CAFrame.read_csv("obs.csv")                    # types inferred
  #   CAFrame.read_csv("obs.csv", types: :string)      # every column text
  #   CAFrame.read_csv("obs.csv", types: { "code" => :int32, "id" => nil })
  #   CAFrame.read_csv("obs.csv", types: { default: :string, "temp" => :float64 })
  #   CAFrame.read_csv("obs.csv", types: { default: :infer, "code" => :int32, "id" => nil })
  #   CAFrame.read_csv("obs.csv", types: { default: :float64, "station" => nil })
  #   CAFrame.read_csv("obs.csv", types: { "station" => :categorical })
  #
  # +source+ is a path, or an open IO -- anything answering +gets+:
  #
  #   CAFrame.read_csv("obs.csv")                    # a path
  #   File.open("obs.csv") { |io| CAFrame.read_csv(io) }
  #   CAFrame.read_csv($stdin)
  #
  # A String is always read as a path, never as CSV text: guessing between the
  # two by looking for a newline is the kind of guess that is right until it is
  # not. CSV text already in hand goes to +from_csv+, which takes the same
  # options. An IO is read from where it is and left open -- the caller opened
  # it and closes it.
  #
  # Parsing uses the built-in fast tokenizer (CSVParser). Options:
  #   sep:      field separator (default ",")
  #   quote:    quote character (default '"')
  #   strip:    trim spaces from unquoted fields (default false, RFC spacing)
  #   +encoding+: open-mode encoding for a path (default "bom|utf-8", strips a
  #             BOM). It has nothing to open when +source+ is an IO, so there
  #             the IO's own encoding governs and a BOM is the caller's. To
  #             read a file in another encoding, name it and the one to
  #             transcode to: "CP932:UTF-8" for a CSV written by Excel in
  #             Japanese.
  #   parser:   a callable source -> [headers, rows] to inject another parser
  #             (e.g. the stdlib +csv+, or a typed-table source); when given,
  #             sep/quote/strip/encoding and any block are that parser's concern,
  #             and header:/data:/column_names:/columns:/attrs: are refused.
  #   on_error: what a +types:+ cast does with a cell that does not read
  #             (:mask default, :warn, :raise); see +cast+.
  #
  # Where the header and the data are is given by the index of the line,
  # from 0, as in File.readlines (an error names the line from 1, as an
  # editor numbers it):
  #   header:   the line of the column names (default 0), or false for none
  #   data:     the first line of the data (default the line after the
  #             header), or a Range of lines; a record that starts in it is
  #             read whole
  #   column_names: the names, for a file with none or to replace them; the
  #             header then defaults to none
  #   columns:  the columns to read, by name or by index from 0 (Integers
  #             and Ranges), in the order the frame has them; the others are
  #             read past without a String made for their fields. Without a
  #             header the columns are named c0, c1, ..., and those names
  #             select too. A Hash selects by its keys and names the columns
  #             with its values: { 2 => "code", "c7" => "area" }; types: and
  #             missing: then use the new names
  #   attrs:    attribute keys for the lines right below the header, one
  #             key per line: field j of a line becomes that attribute of
  #             column j (an empty field gives none). The data then starts
  #             below them. What to_csv(attrs:) writes, it reads back. The
  #             fields are read as the data fields are, so strip: trims them
  #             too
  #
  #   CAFrame.read_csv("obs.csv", header: 2)            # a title above
  #   CAFrame.read_csv("obs.csv", header: 0, data: 3)   # units on lines 1-2
  #   CAFrame.read_csv("big.csv", data: 1..100)         # the first 100 lines
  #   CAFrame.read_csv("raw.csv", column_names: %w[date temp rh])
  #   CAFrame.read_csv("wide.csv", columns: %w[date temp])
  #   CAFrame.read_csv("raw.csv", header: false, columns: { 0 => "date", 3 => "temp" })
  #   CAFrame.read_csv("obs.csv", attrs: [:units])      # units on line 1
  #
  # A block, given the reader, reads in any other order with +skip+ /
  # +header+ / +header(name)+ / +column_names+ / +columns+ / +data+ (see
  # CSVReader):
  #
  #   CAFrame.read_csv("obs.csv") { |r| r.skip 2; r.header; r.skip 1; r.data }
  #
  # A missing field -- an unquoted empty one, or a cell a short row never
  # reached -- is UNDEF in the frame, whether or not the column is cast by
  # +types:+. A quoted empty field ("") is the empty string, which is a value.
  # So the mask +to_csv+ writes comes back as a mask. A blank value (a quoted
  # "", or spaces kept by strip: false) is no number, truth value or time, so
  # a column holding one is not inferred and stays text; name its type in
  # +types:+ to read it as numbers with the blank cells UNDEF.
  #
  # Files that spell "missing" some other way say so with +missing:+. A field
  # whose text is one of the given tokens is UNDEF too, before +types:+
  # casts, so a -999 sentinel never reaches the column as a number:
  #
  #   CAFrame.read_csv("obs.csv", missing: ["-999", "///"])        # every column
  #   CAFrame.read_csv("obs.csv", missing: { "temp" => "-999" })   # one column
  #   CAFrame.read_csv("obs.csv", missing: { default: "-999", "id" => [] })
  #
  # Tokens are Strings and are compared with the field's text as read (after
  # +strip:+, quoted or not), so "-999" does not match "-999.0". In a Hash,
  # +:default+ gives the tokens for every column and a column name gives that
  # column's own, which replace the default ([] or "" for none); without
  # +:default+ the columns it does not name keep only the empty field. As in
  # +to_csv+, "" means the empty field, so a quoted "" is still a value.
  #
  # With +types: :string+, the columns are handed to the frame as CABlock views
  # over one backing object array (§3.6 view-by-default). Otherwise, the
  # body is read without making a String per cell: a column cast to a number
  # is read from the text directly, and a column left as text becomes its own
  # CAString. Casting a column materializes it, and +copy+ gives an
  # independent frame.
  def self.read_csv(source, types: :infer, on_error: :mask, missing: nil,
                    header: nil, data: nil, column_names: nil, columns: nil,
                    attrs: nil, sep: ",", quote: '"', strip: false,
                    encoding: "bom|utf-8", parser: nil, &block)
    layout = { header: header, data: data, column_names: column_names,
               columns: columns, attrs: attrs }.compact
    if block && !layout.empty?
      raise ArgumentError, "read_csv: give #{layout.keys.map { |k| "#{k}:" }.join(', ')} " \
                           "or a reading block, not both"
    end
    # The parser reads the header, the data and the columns itself.
    if parser && !layout.empty?
      raise ArgumentError, "read_csv: give #{layout.keys.map { |k| "#{k}:" }.join(', ')} " \
                           "or parser:, not both"
    end
    if block && block.arity != 1
      raise ArgumentError, "read_csv: the reading block takes the reader as its " \
                           "parameter, as in read_csv(path) { |r| r.skip 2; r.header; r.data }"
    end
    # A String is a path, always. One with a line break in it that names no
    # file is likely CSV text; the missing file says how to give text.
    if source.is_a?(String) && source.include?("\n") && !File.exist?(source)
      raise Errno::ENOENT, "#{source.inspect}; a String is a path, so to read CSV text " \
                           "give it to from_csv(text)"
    end
    missing = missing_tokens(missing) if missing
    types = csv_types(types)
    # With types:, the body is read into CAConstString columns, so a column
    # cast to a number never becomes Strings; the text columns left over
    # become CAString below. With types: :string every column stays text, so the
    # body goes straight to Strings. missing: masks text in place, which
    # wants the Strings first, so it takes that path too.
    read_text_as_const_string = !types.nil? && missing.nil?
    names, rows, column_attrs =
      if parser
        parser.call(source)
      elsif source.respond_to?(:gets)
        with_encoding_hint("open the IO in the file's encoding, as in " \
                           "File.open(path, \"r:<file encoding>:UTF-8\")") do
          parse_csv_io(source, sep: sep, quote: quote, strip: strip, layout: layout,
                   read_text_as_const_string: read_text_as_const_string, &block)
        end
      else
        with_encoding_hint("it was opened as #{encoding.inspect}; pass the " \
                           "file's encoding, as in " \
                           "encoding: \"<file encoding>:UTF-8\"") do
          File.open(source, "r:#{encoding}") do |io|
            parse_csv_io(io, sep: sep, quote: quote, strip: strip, layout: layout,
                     read_text_as_const_string: read_text_as_const_string, &block)
          end
        end
      end

    frame = build_frame(names, rows)
    mask_missing_tokens(frame, missing) if missing
    types = keep_blank_valued_columns_text(frame, types) unless types.nil?
    frame.__send__(:cast_in_place, types, on_error: on_error, option_name: :types) unless types.nil?
    convert_const_string_columns_to_castring(frame)
    column_attrs&.each_with_index do |attrs, j|
      frame[frame.column_names[j]].set_attrs(attrs) unless attrs.empty?
    end
    frame
  end

  # Read CSV text already in hand into a frame -- the String is the CSV, not
  # a path. The options and the reading block are +read_csv+'s; +encoding:+
  # has nothing to open and is refused, the text being in its String's
  # encoding. Binary text (bytes with no encoding, as File.binread and many
  # HTTP bodies give) is read as UTF-8, and refused when it is not UTF-8.
  # A BOM at the start of the text is skipped, as +read_csv+ skips one at
  # the start of a file.
  #
  #   CAFrame.from_csv("date,temp\n2026-01-01,1.5\n")
  #   CAFrame.from_csv(response.body, types: :string)
  #   CAFrame.from_csv(df.to_csv)                    # the round trip
  def self.from_csv(text, **opts, &block)
    unless text.is_a?(String)
      raise TypeError, "from_csv takes CSV text as a String (got #{text.class}); " \
                       "read a path or an IO with read_csv"
    end
    if opts.key?(:encoding)
      raise ArgumentError, "from_csv: encoding: is the open mode of a path; " \
                           "text in hand is read in its String's encoding"
    end
    if text.encoding == Encoding::BINARY
      text = text.dup.force_encoding(Encoding::UTF_8)
      unless text.valid_encoding?
        raise ArgumentError, "from_csv: the text is bytes with no encoding (ASCII-8BIT) " \
                             "and is not UTF-8; give it its encoding with force_encoding"
      end
    end
    if text.encoding == Encoding::UTF_8
      text = text.delete_prefix("\uFEFF")
    end
    read_csv(StringIO.new(text), **opts, &block)
  end

  # read_csv's types: as the cast map it stands for: inference unless said
  # otherwise. :string reads every column as text (no cast); a Hash without
  # default: infers the columns it does not name, default: :string keeps
  # them text, and :string (or nil) for a column keeps that one text.
  def self.csv_types(types)
    return nil if types == :string
    return types unless types.is_a?(Hash)
    return { default: :infer }.merge(types) unless types.key?(:default)
    return types
  end
  private_class_method :csv_types

  # The reader masks the fields that are missing (an unquoted empty field, a
  # cell a short row never reaches), so a blank cell it leaves present was
  # written as a value: a quoted "", or spaces kept by strip: false. Such a
  # cell is no number, truth value or time, so a column holding one is kept
  # as text rather than inferred, where a blank cell would count as missing.
  def self.keep_blank_valued_columns_text(frame, types)
    map = types == :infer ? { default: :infer } : types
    return types unless map.is_a?(Hash)
    frame.column_names.each do |name|
      given = map.keys.find { |k| k == name || k == name.to_sym || (k.is_a?(Array) && k.include?(name)) }
      next unless (given ? map[given] : map[:default]) == :infer
      map = map.merge(name => :string) if blank_value_in?(frame[name])
    end
    return map
  end

  BLANK_LEADS = [" ", "\t", "\n", "\v", "\f", "\r", "\0"].freeze
  Ractor.make_shareable(BLANK_LEADS)
  private_constant :BLANK_LEADS

  # Whether a text column holds a present cell of nothing but whitespace. A
  # CAConstString is narrowed in C to the cells that are empty or start with
  # whitespace, and only those are read as Strings.
  def self.blank_value_in?(col)
    if col.is_a?(CAConstString)
      lead = col.bytesize.eq(0)
      BLANK_LEADS.each { |c| lead = lead.or(col.start_with?(c)) }
      addrs = lead.strip_mask(false).where
      return addrs.to_a.any? { |i| col[i].strip.empty? }
    end
    return false unless col.is_a?(CAString) || (col.data_type == CA_OBJECT && !col.face?)
    col.each { |v| return true if v.is_a?(String) && v.strip.empty? }
    return false
  end
  private_class_method :keep_blank_valued_columns_text, :blank_value_in?

  # A text column read_csv reads is a CAString, whichever way the body was
  # read: the string operations (strip!, gsub!, ...) write through to it.
  def self.convert_const_string_columns_to_castring(frame)
    frame.column_names.each do |name|
      col = frame[name]
      next unless col.is_a?(CAConstString)
      frame[name] = col.to_string
    end
  end
  private_class_method :convert_const_string_columns_to_castring

  # Split a +missing:+ argument, as read_csv and to_csv both take it, into the
  # setting for every column and a Hash of per-column settings that replace
  # it. A Hash says :default for every column and a column name for one;
  # column names are Strings, so the Symbol cannot collide with one. A
  # setting that is not a Hash is the default.
  def self.split_missing(missing, verb)
    return [missing, {}] unless missing.is_a?(Hash)
    default = nil
    per_column = {}
    missing.each do |key, value|
      case key
      when :default then default = value
      else
        per_column[CAFrame.__send__(:column_key, key, verb, "missing: a column name",
                                    hint: ":default is the only Symbol key")] = value
      end
    end
    [default, per_column]
  end

  # The read side of missing:, checked before the file is read: each setting
  # becomes an Array of token Strings.
  def self.missing_tokens(missing)
    default, per_column = split_missing(missing, "read_csv")
    tokens = lambda do |value|
      list = Array(value)
      bad = list.reject { |t| t.is_a?(String) }
      unless bad.empty?
        raise ArgumentError,
              "missing: tokens are matched against a field's text, so give them " \
              "as Strings (#{bad.map { |t| t.to_s.inspect }.join(', ')}, not " \
              "#{bad.map(&:inspect).join(', ')})"
      end
      # "" is the empty field, which is missing already; as on the write side
      # it adds nothing, so a quoted "" stays the empty string.
      list.reject(&:empty?)
    end
    [tokens.(default), per_column.transform_values(&tokens)]
  end

  def self.mask_missing_tokens(frame, missing)
    default, per_column = missing
    per_column.each_key { |name| frame[name] }    # KeyError for a name the file lacks
    frame.column_names.each do |name|
      col = frame[name]
      per_column.fetch(name, default).each { |t| col[:eq, t] = UNDEF }
    end
  end

  # The attribute keys an +attrs:+ argument names, as Strings: an Array of
  # Symbols or Strings, none twice.
  def self.csv_attr_keys(attrs, verb)
    unless attrs.is_a?(Array)
      raise TypeError, "#{verb}: attrs: takes an Array of attribute keys " \
                       "(got #{attrs.inspect})"
    end
    keys = attrs.map do |key|
      unless key.is_a?(Symbol) || key.is_a?(String)
        raise TypeError, "#{verb}: attrs: an attribute key is a Symbol or String " \
                         "(got #{key.inspect})"
      end
      key.to_s
    end
    # names-check: attribute keys, not column names
    dup = keys.tally.find { |_, n| n > 1 }
    raise ArgumentError, "#{verb}: attrs: names #{dup.first.inspect} twice" if dup
    keys
  end

  private_class_method :split_missing, :missing_tokens, :mask_missing_tokens,
                       :csv_attr_keys

  # Drive the reading-control DSL over one open IO and hand back
  # [names, rows, column_attrs]. Shared by the path and the IO source, so the
  # two cannot come to read a file differently.
  def self.parse_csv_io (io, sep:, quote:, strip:, layout:, read_text_as_const_string: false, &block)
    strip = CArray.send(:bool_arg, strip, "strip", "from_csv")
    read_text_as_const_string = CArray.send(:bool_arg, read_text_as_const_string, "read_text_as_const_string", "from_csv")
    reader = CSVReader.new(io, sep: sep, quote: quote, strip: strip,
                           read_text_as_const_string: read_text_as_const_string)
    reader.reporting do
      block ? block.call(reader) : reader.layout(**layout)
    end
    names, rows = reader.result
    [names, rows, reader.column_attrs(reader.file_ncol)]
  end

  private_class_method :parse_csv_io

  # Re-raise a failure to decode the input with a line saying how to name the
  # file's encoding. The error and its class are kept; only the message grows.
  # Which encoding the file is in cannot be told from its bytes, so the hint
  # names the option, not a value.
  def self.with_encoding_hint(hint)
    yield
  rescue Encoding::InvalidByteSequenceError, Encoding::UndefinedConversionError,
         Encoding::CompatibilityError, ArgumentError => e
    raise if e.is_a?(ArgumentError) && !e.message.include?("invalid byte sequence")
    if e.is_a?(Encoding::CompatibilityError)
      # The text decoded; the separator or quote is in another encoding.
      raise e.class, "#{e.message} -- sep: and quote: are matched against the " \
                     "text as read, so read the file transcoded to UTF-8, as in " \
                     "encoding: \"<file encoding>:UTF-8\"", e.backtrace
    end
    raise e.class, "#{e.message} -- the CSV is not in the encoding it was " \
                   "read as: #{hint}", e.backtrace
  end

  private_class_method :with_encoding_hint

  # Write the frame as CSV. CSV is a flat table of scalar cells, so this is the
  # text form of the same all-scalar subset +to_ca+ requires (§11.9): every
  # column must be 1-D. Unlike +to_ca+ it does not promote to a common data type --
  # each column is formatted to text independently, so mixed data types (numbers,
  # strings, datetime / categorical Faces) sit side by side. An N-D column has
  # no flat CSV cell and raises; export it per column, or use +to_records+ +
  # JSON for the structured shape (memo §11.9, the N-D escape).
  #
  # +target+ is a path, or an open IO -- anything answering +write+, which is
  # written to where it is and left open. Returns self; +to_csv+ gives the
  # same text as a String. The index (if any) is written as the first column
  # under +axis_name+ unless +index: false+. A masked cell (UNDEF) becomes an
  # empty field, which +read_csv+ reads back as UNDEF (parse-mask, §6-2) -- so mask round-trips. A
  # genuine empty string is written quoted (+""+) to stay distinct from missing,
  # matching the tokenizer's own unquoted-empty vs quoted-empty distinction.
  #
  #   df.write_csv("out.csv")
  #   df.write_csv($stdout)
  #
  # Options: +sep+ / +quote+ mirror +read_csv+; +header+ writes the name row
  # (default true); +index+ writes the index column (default true);
  # +encoding+ transcodes the text before it is written (default
  # nil leaves it as built, UTF-8). A character the encoding cannot hold
  # raises Encoding::UndefinedConversionError rather than being dropped. A
  # String cell in another encoding is transcoded to UTF-8; one with bytes
  # that are not valid in it, or with no encoding (ASCII-8BIT), raises. Each
  # names the row and the column of the cell.
  #
  #   df.write_csv("out.csv", encoding: "CP932")   # for Excel in Japanese
  #
  # +missing:+ writes a masked cell as that String instead of an empty field,
  # for a reader that expects a sentinel; +read_csv(missing:)+ with the same
  # String reads it back as UNDEF. A Hash sets it per column the way
  # +read_csv+ does: +:default+ for every column, and a column name (or the
  # index's axis name) for one, replacing the default; "" is the empty field.
  # A cell whose value would be written as the same text raises, since the
  # file could not tell the two apart.
  #
  #   df.write_csv("out.csv", missing: "-999")
  #   df.write_csv("out.csv", missing: { default: "-999", "comment" => "" })
  #
  # +attrs:+ writes, below the name row, one line per attribute key given,
  # in that order: field j is +attr(key)+ of column j (the index's for the
  # index column). A column without the attribute gets an empty field, an
  # empty String a quoted "", and a number its +to_s+.
  # +read_csv(attrs:)+ with the same keys reads them back, as Strings.
  #
  #   df.write_csv("out.csv", attrs: [:units, :long_name])
  #
  # +precision:+ writes each float cell rounded to that many decimal places,
  # still as a float (precision: 0 writes 3.0), and each part of a complex
  # cell likewise; NaN and infinities are written as they are, and a value
  # that rounds to zero keeps its sign (-0.4 at 0 places is -0.0). Without
  # it a float is written in full, so that read_csv reads back the same
  # value.
  #
  #   df.write_csv("out.csv", precision: 2)
  def write_csv(target, **opts)
    out = to_csv(**opts)
    if target.respond_to?(:write)
      target.write(out)
    else
      File.binwrite(target, out)
    end
    self
  end

  # The frame as CSV text: what +write_csv+ writes, as a String, with the same
  # options. +from_csv+ reads it back.
  #
  #   csv = df.to_csv
  #   csv = df.to_csv(sep: "\t", index: false)
  def to_csv(sep: ",", quote: '"', header: true, index: true,
             encoding: nil, missing: nil, attrs: [], precision: nil)
    header = CArray.send(:bool_arg, header, "header", "to_csv")
    index = CArray.send(:bool_arg, index, "index", "to_csv")
    unless precision.nil? || (precision.is_a?(Integer) && precision >= 0)
      raise ArgumentError, "to_csv: precision: is a number of decimal places, 0 or more (got #{precision.inspect})"
    end
    CSVParser::Tokenizer.check_delimiters(sep, quote)
    default, per_column = CAFrame.send(:split_missing, missing, "to_csv")
    [default, *per_column.values].each do |text|
      next if text.nil? || text.is_a?(String)
      raise ArgumentError, "to_csv: missing: is the String written for a masked " \
                           "cell (got #{text.inspect})"
    end
    attr_keys = attrs.nil? ? [] : CAFrame.send(:csv_attr_keys, attrs, "to_csv")
    if !header && !attr_keys.empty?
      raise ArgumentError, "to_csv: attrs: writes lines below the name row, " \
                           "so it needs header: true"
    end
    nd = @columns.find { |_, c| c.ndim != 1 }
    if nd
      raise ArgumentError,
            "to_csv needs all-scalar (1-D) columns; #{nd.first.inspect} is " \
            "#{nd.last.ndim}-D — export it per column or via to_records + JSON"
    end
    # A record cell has no text form that reads back; its members do.
    rec = @columns.find { |_, c| c.is_a?(CARecord) }
    if rec
      name, col = rec
      member = col.members.first
      raise ArgumentError,
            "to_csv cannot write the record column #{name.inspect}; write its " \
            "members as columns, e.g. df[#{"#{name}_#{member}".inspect}] = " \
            "df[#{name.inspect}][#{member.inspect}]"
    end

    names     = []
    formatted = []
    written   = []
    if index && @index
      names     << @axis_name
      formatted << format_csv_column(@index, precision)
      written   << @index
    end
    @columns.each do |name, col|
      names     << name
      formatted << format_csv_column(col, precision)
      written   << col
    end
    # A line with no fields reads back as a blank line, which a reader passes
    # over, so the rows would be lost.
    if names.empty? && @nrow > 0
      raise ArgumentError,
            "to_csv: the frame has #{@nrow} rows but no field to write " \
            "(no columns#{@index ? ', and index: false' : ''})"
    end
    attr_rows = attr_keys.map do |key|
      written.each_with_index.map { |col, j| csv_attr_text(col, key, names[j]) }
    end
    unknown = per_column.keys - names
    raise KeyError, "to_csv: missing: names no column #{unknown.first.inspect}" unless unknown.empty?
    formatted.each_with_index do |fcol, j|
      token = per_column.fetch(names[j], default)
      next if token.nil? || token.empty?        # the empty field, as without missing:
      # A cell in another encoding is the token too once transcoded.
      i = fcol.index(token) || fcol.index do |text|
        text && text.encoding != token.encoding &&
          text.encode(token.encoding, invalid: :replace, undef: :replace) == token
      end
      if i
        raise ArgumentError,
              "to_csv: row #{i} of #{names[j].inspect} is written as " \
              "#{token.inspect}, the text given for a masked cell"
      end
      fcol.map! { |text| text.nil? ? token : text }
    end

    out = begin
      csv_text(names, attr_rows, formatted, header, sep, quote)
    rescue Encoding::CompatibilityError
      nil
    end
    # A cell in another encoding, or with bytes that are not text, is found
    # and named here, after the text was built in one pass, so a frame of
    # UTF-8 text pays nothing for the check.
    unless out && out.encoding == Encoding::UTF_8 && out.valid_encoding?
      names = names.each_with_index.map { |t, j| csv_text_in_utf8(t, "the name of column #{j}") }
      attr_rows = attr_rows.each_with_index.map do |row, k|
        row.each_with_index.map do |t, j|
          csv_text_in_utf8(t, "attribute #{attr_keys[k].inspect} of #{names[j].inspect}")
        end
      end
      formatted = formatted.each_with_index.map do |fcol, j|
        fcol.each_with_index.map { |t, i| csv_text_in_utf8(t, "row #{i} of #{names[j].inspect}") }
      end
      out = csv_text(names, attr_rows, formatted, header, sep, quote)
    end

    if encoding
      out = begin
        out.encode(encoding)
      rescue Encoding::UndefinedConversionError => e
        raise csv_unwritable_cell(names, attr_keys, attr_rows, formatted, encoding) || e
      end
    end

    out
  end

  # Render the frame as an aligned text table for reading:
  #
  #   puts df.to_table
  #
  #   time        temp  station
  #   ----------  ----  -------
  #   2026-01-01   1.5  Tokyo
  #   2026-01-02     _  Osaka
  #
  # This is the display counterpart of +to_csv+ and shares none of its
  # constraints: it is text meant to be looked at, not read back. Numeric
  # columns are right-aligned, everything else left-aligned; a masked cell
  # shows as +_+, the same marker CArray's own inspect uses. An N-D column
  # (which +to_csv+ rejects, having no flat cell) shows each row's slice as
  # an Array literal.
  #
  # Float cells are rounded to +precision+ decimal places for display only
  # (default 6); +precision: nil+ prints them at full precision, which is
  # faithful but lets one long value set the column width.
  #
  # Long frames are truncated in the middle: +rows+ caps how many rows are
  # printed (default 20, split evenly around an ellipsis row), and
  # +rows: nil+ prints every row. +index: false+ drops the index column.
  # +precision:+ and +rows:+ are an Integer, 0 or more, or nil; another
  # value raises ArgumentError.
  def to_table(rows: 20, index: true, precision: 6)
    index = CArray.send(:bool_arg, index, "index", "to_table")
    unless precision.nil? || (precision.is_a?(Integer) && precision >= 0)
      raise ArgumentError, "to_table: precision: is a number of decimal places, 0 or more (got #{precision.inspect})"
    end
    unless rows.nil? || (rows.is_a?(Integer) && rows >= 0)
      raise ArgumentError, "to_table: rows: is a number of rows, 0 or more (got #{rows.inspect})"
    end
    head = rows && (rows + 1) / 2
    render_table(head: head, tail: rows && rows - head,
                 index: index, precision: precision, footer: true)
  end

  # +to_s+ is the whole frame, +inspect+ the middle-elided one -- so +puts df+
  # dumps everything and +p df+ stays a screenful. +inspect+ leads with the
  # same summary line it always had (nrow, column data types, index), so the
  # table under it needs no row-count footer.
  def to_s
    to_table(rows: nil)
  end

  # The summary line (nrow, column data types, index) followed by the
  # middle-elided table.
  # @return [String]
  def inspect
    parts = @columns.map do |k, v|
      type = CArray::Inspector.type_label(v)
      "#{k}:#{type}#{v.ndim > 1 ? v.shape[1..].inspect : ''}"
    end
    idx = @index ? " index=#{@axis_name.inspect}" : ""
    head = "#<CAFrame nrow=#{@nrow} columns=[#{parts.join(', ')}]#{idx}>"
    # The table counts the index as a column, so a frame whose only data is its
    # index has one to show.  Gate on the same thing render_table does.
    return head if @columns.empty? && @index.nil?
    head + "\n" + render_table(head: 8, tail: 2, index: true, precision: 6,
                               footer: false)
  end

  private def render_table(head:, tail:, index:, precision:, footer:)
    names   = []
    columns = []
    aligns  = []

    if index && @index
      names   << @axis_name
      columns << @index
      aligns  << (@index.numeric? ? :right : :left)
    end
    @columns.each do |name, col|
      names   << name
      columns << col
      aligns  << (col.ndim == 1 && col.numeric? ? :right : :left)
    end
    return "" if names.empty?

    positions = table_row_positions(head, tail)
    body = positions.map do |i|
      if i.nil?
        Array.new(columns.size, ":") # vertical ellipsis for the elided middle
      else
        columns.map { |col| format_table_cell(col, i, precision) }
      end
    end

    widths = names.each_with_index.map do |name, j|
      [display_width(name), *body.map { |cells| display_width(cells[j]) }].max
    end

    out = +""
    out << table_row(names, widths, aligns) << "\n"
    out << table_row(widths.map { |w| "-" * w }, widths, aligns) << "\n"
    body.each { |cells| out << table_row(cells, widths, aligns) << "\n" }
    if footer && positions.size - positions.count(nil) < @nrow
      out << "(#{plural(@nrow, 'row')}, #{plural(@columns.size, 'column')})\n"
    end
    out
  end

  # Row indices to print, with nil marking the elided middle. A nil head means
  # no cap; a frame that already fits in head + tail is listed whole.
  private def table_row_positions(head, tail)
    return (0...@nrow).to_a if head.nil? || @nrow <= head + tail
    (0...head).to_a + [nil] + ((@nrow - tail)...@nrow).to_a
  end

  private def table_row(cells, widths, aligns)
    line = cells.each_with_index.map do |text, j|
      pad = " " * (widths[j] - display_width(text))
      aligns[j] == :right ? pad + text : text + pad
    end.join("  ")
    line.rstrip
  end

  # Column widths are counted in terminal cells, not characters: a CJK
  # ideograph, kana, or full-width form occupies two cells, so counting
  # characters would leave every column holding such a name ragged. The
  # ranges below are the East Asian Wide / Fullwidth blocks; a combining
  # mark takes no cell of its own.
  WIDE_CHAR_RANGES = [
    0x1100..0x115F, 0x2E80..0x303E, 0x3041..0x33FF, 0x3400..0x4DBF,
    0x4E00..0x9FFF, 0xA000..0xA4CF, 0xA960..0xA97F, 0xAC00..0xD7A3,
    0xF900..0xFAFF, 0xFE10..0xFE19, 0xFE30..0xFE6F, 0xFF00..0xFF60,
    0xFFE0..0xFFE6, 0x1F300..0x1F64F, 0x1F900..0x1F9FF, 0x20000..0x3FFFD,
  ].freeze
  Ractor.make_shareable(WIDE_CHAR_RANGES)
  private_constant :WIDE_CHAR_RANGES

  COMBINING_RANGES = [0x0300..0x036F, 0x1AB0..0x1AFF, 0x20D0..0x20F0].freeze
  Ractor.make_shareable(COMBINING_RANGES)
  private_constant :COMBINING_RANGES

  private def display_width(text)
    text.each_char.sum do |ch|
      cp = ch.ord
      if COMBINING_RANGES.any? { |r| r.cover?(cp) }
        0
      elsif WIDE_CHAR_RANGES.any? { |r| r.cover?(cp) }
        2
      else
        1
      end
    end
  end

  private def plural(n, noun)
    "#{n} #{noun}#{n == 1 ? '' : 's'}"
  end

  # Render one N-D cell as a bracketed list.  Each element is shown as a
  # scalar cell of its kind would be -- floats rounded to +precision+, a
  # masked element as the table's missing marker -- except that a String
  # keeps its quotes, so the list stays readable when one holds a comma.
  private def format_nested_cell(v, precision)
    case v
    when Array  then "[" + v.map { |x| format_nested_cell(x, precision) }.join(", ") + "]"
    when String then v.inspect
    else format_scalar_cell(v, precision)
    end
  end

  private def format_table_cell(col, i, precision)
    e = elem_at(col, i)
    if e.is_a?(CArray)
      # An N-D cell renders its elements, and a masked element among them
      # takes the same marker a masked scalar does -- UNDEF's own inspect
      # would put a second spelling of "missing" in the same table.
      format_nested_cell(e.to_a, precision)
    else
      format_scalar_cell(e, precision)
    end
  end

  private def format_scalar_cell(e, precision)
    if UNDEF.equal?(e) || e.nil?
      "_"
    elsif e.is_a?(Float) && precision
      # Display rounding only: a full-precision float (141.67833333333334)
      # sets the column width for every other row and makes the table hard
      # to read. precision: nil prints the value as Ruby renders it.
      e.round(precision).to_s
    elsif e.is_a?(String)
      e
    elsif e.respond_to?(:iso8601)
      e.iso8601
    else
      e.to_s
    end
  end

  private def format_csv_column(col, precision = nil)
    # A float32 value goes out as its own shortest decimal ("0.1"), which
    # read_csv reads back as the same value, not as the double it widens
    # to ("0.10000000149011612"); cmplx64 has that in each part.
    if !col.face? && (col.data_type == CA_FLOAT32 || col.data_type == CA_CMPLX64)
      col = col.__widen_keeping_shortest_decimal__
    end
    # A boolean goes out as 0 / 1, as it does in every other serialization;
    # read_csv reads it back with types: { name => :boolean }.
    col = col.to_type(:uint8) if !col.face? && col.data_type == CA_BOOLEAN
    col.to_a.map do |e|
      if UNDEF.equal?(e) || e.nil?
        nil
      elsif e.is_a?(String)
        e
      elsif e.respond_to?(:iso8601)
        e.iso8601
      elsif precision && e.is_a?(Float)
        # Still a float, so precision: 0 writes 3.0 and the column reads
        # back as floats.
        csv_rounded(e, precision).to_s
      elsif precision && e.is_a?(Complex) && (e.real.is_a?(Float) || e.imaginary.is_a?(Float))
        Complex(*[e.real, e.imaginary].map { |x| x.is_a?(Float) ? csv_rounded(x, precision) : x }).to_s
      else
        e.to_s
      end
    end
  end

  # A float rounded to +precision+ places, as a Float. A zero keeps the sign
  # of the value it came from at every precision: Float#round gives an
  # Integer at 0 places, which has no -0, where it gives -0.0 at 1 or more.
  private def csv_rounded(x, precision)
    return x unless x.finite?
    r = x.round(precision).to_f
    r = -0.0 if r == 0 && (x < 0 || (x == 0 && (1.0 / x) < 0))
    r
  end

  private def csv_text(names, attr_rows, formatted, header, sep, quote)
    out = +""
    if header
      out << names.map { |t| quote_csv_field(t, sep, quote) }.join(sep) << "\n"
    end
    attr_rows.each do |row|
      out << row.map { |t| quote_csv_field(t, sep, quote) }.join(sep) << "\n"
    end
    @nrow.times do |i|
      out << formatted.map { |fcol| quote_csv_field(fcol[i], sep, quote) }.join(sep) << "\n"
    end
    out
  end

  # The field +to_csv(attrs:)+ writes for attribute +key+ of +col+: nil for
  # none (the empty field), the String itself, or a scalar's to_s.
  private def csv_attr_text(col, key, name)
    value = col.attr(key)
    case value
    when nil, String then value
    when Array, Hash
      raise ArgumentError, "to_csv: attribute #{key.inspect} of #{name.inspect} is " \
                           "#{value.class}, which a CSV field cannot hold"
    else value.to_s
    end
  end

  # The text of a cell as UTF-8, the encoding the CSV is built in: text in
  # another encoding is transcoded; bytes that are not valid in their
  # encoding, or have none (ASCII-8BIT), raise naming the cell.
  private def csv_text_in_utf8(text, where)
    return text if text.nil?
    enc = text.encoding
    unless text.valid_encoding?
      raise Encoding::InvalidByteSequenceError,
            "to_csv: #{where} (#{csv_excerpt(text)}) is not valid #{enc}"
    end
    return text if enc == Encoding::UTF_8 || (enc.ascii_compatible? && text.ascii_only?)
    if enc == Encoding::BINARY
      raise Encoding::CompatibilityError,
            "to_csv: #{where} (#{csv_excerpt(text)}) is bytes with no encoding " \
            "(ASCII-8BIT); give it one with force_encoding"
    end
    text.encode(Encoding::UTF_8)
  rescue Encoding::UndefinedConversionError
    raise Encoding::UndefinedConversionError,
          "to_csv: #{where} (#{csv_excerpt(text)}) has a character with no UTF-8 form in #{enc}"
  end

  # The start of a cell's text, quoted, for an error. Text is shown as it
  # is, whatever the locale (inspect would escape it where the locale is not
  # UTF-8); control characters and bytes that are not text are escaped.
  private def csv_excerpt(text)
    head = text[0, 20]
    return head.dump unless head.valid_encoding? && head.encoding != Encoding::BINARY
    head = head.encode(Encoding::UTF_8)
    '"' + head.gsub(/[\x00-\x1f\x7f"\\]/) { |c| c.dump[1..-2] } + '"'
  rescue EncodingError
    text[0, 20].dump
  end

  # The error for the first cell (or name) +encoding+ cannot hold, or nil.
  private def csv_unwritable_cell(names, attr_keys, attr_rows, formatted, encoding)
    cells = names.each_with_index.map { |t, j| [t, "the name of column #{j}"] }
    attr_rows.each_with_index do |row, k|
      row.each_with_index do |t, j|
        cells << [t, "attribute #{attr_keys[k].inspect} of #{names[j].inspect}"] if t
      end
    end
    formatted.each_with_index do |fcol, j|
      fcol.each_with_index { |t, i| cells << [t, "row #{i} of #{names[j].inspect}"] if t }
    end
    cells.each do |text, where|
      text.encode(encoding)
    rescue Encoding::UndefinedConversionError => e
      return Encoding::UndefinedConversionError.new(
        "to_csv: #{where} (#{csv_excerpt(text)}): #{csv_excerpt(e.error_char)} (U+#{format("%04X", e.error_char.ord)}) cannot be written in #{encoding}")
    end
    nil
  end

  private def quote_csv_field(text, sep, quote)
    return "" if text.nil?
    # With a separator longer than one character, a value can end in part of
    # it ("a:" before "::"), and the reader would find the separator inside
    # the value; such a value is quoted too.  A value of spaces and tabs is
    # quoted so that it is neither a blank line the reader skips (a header of
    # one column) nor a field strip: empties.
    if text.empty? || text.include?(sep) || text.include?(quote) ||
       text.include?("\n") || text.include?("\r") || text.each_byte.all? { |b| b == 0x20 || b == 0x09 } ||
       (sep.size > 1 && (text + sep).index(sep) != text.size)
      quote + text.gsub(quote) { quote * 2 } + quote
    else
      text
    end
  end

  # Build a frame from parsed [names, rows]. When names is nil (headerless and
  # no column_names) positional names "c0".."cN" are generated from the widest
  # row. Rows are squared off to the column count (short rows padded with nil,
  # over-long rows raise), one 2-D object array is bulk-filled, and each column
  # is a view into it (§3.6).
  def self.build_frame(names, rows)
    ncol  = if names then names.size
            elsif rows.is_a?(CArray) then rows.shape[1]
            else rows.map(&:size).max || 0
            end
    names ||= Array.new(ncol) { |j| "c#{j}" }
    # A frame holds one column per name, so a repeated one would keep only
    # the last of its columns.
    CAFrame.__send__(:refuse_repeated_names, names, "read_csv", "the header row names",
                     hint: "pass header: false for the default column names " \
                           "(c0, c1, ...), or name the columns with column_names:")

    cols = {}
    # Columns the C reader built as CAConstStrings over the text, for
    # cast to read without a String per cell.
    if rows.is_a?(CSVReader::ConstStringColumns)
      names.zip(rows.columns) { |name, col| cols[name] = col }
      return new(cols)
    end
    # A table the C reader built: one row per record, missing cells masked.
    table = rows if rows.is_a?(CArray) && rows.elements > 0
    if table.nil? && (rows.is_a?(CArray) || rows.empty?)
      names.each { |name| cols[name] = CArray.string(CArray.object(0)) }
      return new(cols)
    end
    table ||= table_of_rows(rows, ncol)
    # Each column is a CAString over its view of the table: the text, with
    # the string operations (strip!, gsub, extract, ...) at hand, writing
    # through to the same cells.
    names.each_with_index { |name, j| cols[name] = CArray.string(table[nil, j]) }
    new(cols)
  end
  private_class_method :build_frame

  def self.table_of_rows(rows, ncol)
    # A missing field is UNDEF, not a Ruby nil sitting in a cell.  The
    # tokenizer says missing with nil (an unquoted empty field; a quoted
    # one is the empty string and stays a value), and an object array will
    # hold that nil quite happily -- so a column read without `types:` used
    # to carry nil where the same column read with one carried UNDEF, and
    # the mask a to_csv had written did not survive the trip back.  A row
    # holding a nil gets UNDEF in its place before the table is built (an
    # UNDEF in the rows becomes a masked cell), so a row with nothing
    # missing costs no pass over its cells.  Short rows are padded, and a
    # row with a nil is changed, on a copy: the rows may be a parser:
    # callable's own arrays.
    rows = rows.each_with_index.map do |r, i|
      if r.size > ncol
        raise ArgumentError,
              "row #{i + 1} has #{r.size} fields, expected #{ncol}"
      end
      r = r + Array.new(ncol - r.size) if r.size < ncol
      # compact tests for nil without calling == on every cell, as
      # include?(nil) would.
      r = r.map { |cell| cell.nil? ? UNDEF : cell } if r.compact.size < ncol
      r
    end
    CArray.object(rows.size, ncol) { rows }
  end
  private_class_method :table_of_rows
end
