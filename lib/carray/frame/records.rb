# CAFrame record (row-oriented) input (memo §11.2, §11.5).
#
# from_records takes an Array of row Hashes -- the shape JSON.parse yields for
# a JSON array of objects -- and arranges it into columns. Unlike read_csv,
# the cell values are already typed Ruby objects (Float / Integer / DateTime /
# String), so a homogeneous column is built at its native leaf type rather than
# left as strings ("arrange by the value's own type", not string inference --
# §4.2 stays intact: no date-like string is parsed, mixed columns stay object).
#
# An Array-valued cell that is the same length across every record becomes an
# N-D column (§11.5): { "temp" => [min, mean, max] } over N records is one
# (N, 3) column. Ragged or non-numeric arrays fall back to an object column.
#
# Missing keys and explicit nils become UNDEF for numeric columns (mask, not a
# float promotion): an int column with a hole stays int + UNDEF.

class CAFrame
  # Build a frame from an Array of row Hashes. Column set is the union of keys
  # in first-appearance order; keys are stringified, and two keys that
  # stringify to one name (+:temp+ and +"temp"+) raise. +types:+ takes
  # anything +cast+ takes as a map (a name => type map, :infer, or a map with
  # +default:+) and casts the built frame with it, with +on_error:+ as for
  # +cast+.
  def self.from_records(records, types: nil, on_error: :mask)
    unless records.is_a?(Array) && records.all? { |r| r.is_a?(Hash) }
      raise ArgumentError, "from_records expects an Array of Hashes"
    end
    return new if records.empty?

    keys = record_key_union(records)
    if keys.any? { |k| k.to_s.empty? }
      raise ArgumentError, "from_records: a key names a column, and a column name can not be empty"
    end
    refuse_repeated_names(keys.map(&:to_s), "from_records", "the keys name the column",
                          hint: "a String key and a Symbol key spell it both ways; use one spelling")
    n = records.size
    cols = {}
    keys.each do |key|
      values = records.map { |r| r[key] }
      cols[key.to_s] = build_record_column(values, n)
    end

    frame = new(cols)
    frame.__send__(:cast_in_place, types, on_error: on_error, option_name: :types) unless types.nil?
    frame
  end

  # Union of record keys in first-appearance order (original key objects, so a
  # String- or Symbol-keyed set both work; the column name stringifies later).
  def self.record_key_union(records)
    seen = {}
    keys = []
    records.each do |r|
      r.each_key do |k|
        unless seen.key?(k)
          seen[k] = true
          keys << k
        end
      end
    end
    keys
  end
  private_class_method :record_key_union

  # Arrange one column's values (Ruby objects, nil or UNDEF for missing) into
  # a CArray: the one rule a frame types Ruby values by, wherever it takes
  # them (CAFrame.new and df[name]= given an Array, from_records, the values
  # a group's block or Proc gives).  All-Array cells of equal length -> N-D
  # native column; numeric scalars -> native scalar column (missing ->
  # UNDEF); Strings -> a text column (CAString), as read_csv reads text;
  # time and duration elements -> a CATime / CATimedelta column in the finest
  # resolution among them; anything else -> object column.
  def self.build_record_column(values, n)
    values = values.map { |v| UNDEF.equal?(v) ? nil : v }
    present = values.reject(&:nil?)
    return mask_missing(CArray.object(n) { values }) if present.empty?

    if present.all? { |v| v.is_a?(Array) || v.is_a?(CArray) }
      build_nd_column(values, present, n)
    elsif present.all? { |v| v.is_a?(String) }
      CArray.string(values)
    elsif present.all? { |v| v.is_a?(CATime::Element) }
      CArray.time(values)
    elsif present.all? { |v| v.is_a?(CATimedelta::Element) }
      build_duration_column(values, present, n)
    else
      type = numeric_leaf_type(present)
      col = CArray.object(n) { values }
      type ? col.to_type(type) : mask_missing(col)
    end
  end
  private_class_method :build_record_column

  # A CATimedelta column of duration elements, in the finest of their
  # resolutions. Durations that have no common resolution (a month beside a
  # second) stay an object column of the elements.
  def self.build_duration_column(values, present, n)
    unit = begin
      present.map(&:unit).reduce { |a, b| CATime::UnitAlgebra.finer(a, b) }
    rescue ArgumentError
      return mask_missing(CArray.object(n) { values })
    end
    ticks = CArray.int64(n)
    values.each_with_index do |v, i|
      ticks[i] =
        if v.nil? then UNDEF
        elsif v.unit == unit then v.value
        else CA_INT64([v.value]).timedelta(unit: v.unit).to_unit(unit).ticks[0]
        end
    end
    ticks.timedelta(unit: unit)
  end
  private_class_method :build_duration_column

  # A missing cell is UNDEF, not a Ruby nil sitting in a cell.  to_records
  # writes a masked cell as nil, so nil on the way back in is the only
  # spelling a missing cell has; to_type does this conversion for a numeric
  # column, and an object column would otherwise keep the nil as a value --
  # a row with no label coming back as a row labelled nil.  The CSV reader
  # takes the same position (see build_frame in io.rb).
  def self.mask_missing(col)
    col[:eq, nil] = UNDEF
    col
  end
  private_class_method :mask_missing

  # Stack array cells of one shape into an (N, *shape) column via an object
  # fill + to_type (nil rows -> UNDEF, int/float by leaf); a cell may itself
  # be nested, an (N, L, M) column from [[..], [..]] cells.  Cells of
  # different shapes, nesting that is not rectangular, or non-numeric leaves
  # fall back to a 1-D object column of the raw cells.
  def self.build_nd_column(values, present, n)
    shapes = present.map { |v| v.is_a?(CArray) ? v.shape : nested_shape(v) }
    shape = shapes.first
    unless shape && shapes.all? { |x| x == shape }
      return mask_missing(CArray.object(n) { values })
    end

    blank = shape.reverse.inject(nil) { |cell, d| Array.new(d) { cell } }
    # A missing leaf is nil or UNDEF (a masked cell of a CArray cell reads
    # as UNDEF), the same two spellings a scalar cell has.
    nested = values.map { |v| v.nil? ? blank : undef_to_nil(v.is_a?(CArray) ? v.to_a : v) }
    leaves = nested.flatten.compact
    # Cells given as numeric CArrays keep their data type, the one the
    # cells have in common, when that type holds every cell's values;
    # otherwise (int64 beside uint64, a large int64 beside float32), and
    # for Ruby values, the column is typed by its leaves.
    common = if present.all? { |v| v.is_a?(CArray) && !v.face? && v.numeric? }
               CArray.result_type(*present)
             end
    type = if common && present.all? { |v| holds_values?(v, common) }
             common
           elsif leaves.empty?
             nil
           else
             numeric_leaf_type(leaves)
           end
    table = CArray.object(n, *shape) { nested }
    type ? table.to_type(type) : mask_missing(table)
  end
  private_class_method :build_nd_column

  def self.undef_to_nil(v)
    return v.map { |e| undef_to_nil(e) } if v.is_a?(Array)
    UNDEF.equal?(v) ? nil : v
  end
  private_class_method :undef_to_nil

  # The shape of a rectangular nested Array, or nil when it is not
  # rectangular.  A leaf (anything but an Array) has shape [].
  def self.nested_shape(v)
    return [] unless v.is_a?(Array)
    inner = v.map { |e| nested_shape(e) }
    return [v.size] if v.empty?
    return nil unless inner.first && inner.all? { |x| x == inner.first }
    [v.size, *inner.first]
  end
  private_class_method :nested_shape

  # :int64 if every value is an Integer, :float64 for Integers and Floats,
  # :cmplx128 when Complex values join them, otherwise nil (keep object).
  # Other Numerics (Rational, BigDecimal) stay object: a float column would
  # round them, and a Complex one has room for them only as floats too.  So
  # does an Integer an int64 cannot hold, and one past 2**53 beside a Float:
  # it is kept as it is, not refused.
  INT64_RANGE = (-2**63..2**63 - 1)
  private_constant :INT64_RANGE

  # Whether converting the numeric CArray +cell+ to +data_type+ keeps every
  # value (a NaN stays a NaN).
  def self.holds_values?(cell, data_type)
    return true if cell.data_type == data_type
    # coerce: the type CArray.result_type chose for the cells, tried on each
    cell.to_type(data_type).to_a.flatten.zip(cell.to_a.flatten).all? do |a, b|
      a == b || (a.respond_to?(:nan?) && b.respond_to?(:nan?) && a.nan? && b.nan?)
    end
  end
  private_class_method :holds_values?

  def self.numeric_leaf_type(values)
    return nil if values.any? { |v| v.is_a?(Integer) && !INT64_RANGE.cover?(v) }
    return :int64 if values.all? { |v| v.is_a?(Integer) }
    # Beside a float an integer is read as one, which rounds past 2**53.
    return nil if values.any? { |v| v.is_a?(Integer) && v.abs > 2**53 }
    if values.all? { |v| v.is_a?(Integer) || v.is_a?(Float) }
      :float64
    elsif values.all? { |v| v.is_a?(Integer) || v.is_a?(Float) || v.is_a?(Complex) }
      :cmplx128
    end
  end
  private_class_method :numeric_leaf_type
end
