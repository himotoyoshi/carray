# CAFrame row iteration and matrix conversion (memo §11.9, §11.11).

class CAFrame
  # Iterate rows as Ruby Hashes (memo §11.11). This is an escape path — the
  # primary idiom is column-vectorized work (§4.3); each_row is for touching
  # heterogeneous / Face-carrying rows now and then, not hot loops. Without a
  # block, returns an Enumerator.
  def each_row
    return enum_for(:each_row) unless block_given?
    nrow.times { |i| yield row(i) }
    self
  end

  # Export rows as an Array of plain Ruby Hashes (memo §11.11) — the inverse of
  # +from_records+ and the shape +JSON.generate+ wants. Each row is one Hash of
  # column name => value; a scalar cell is a Ruby value, an N-D cell is a Ruby
  # Array, and a masked cell (UNDEF) is +nil+. Normalizing UNDEF -> nil and
  # CArray -> Array (unlike +each_row+, which yields the raw view with UNDEF /
  # CArray slices) makes the result JSON-serializable and lets
  # +from_records(df.to_records)+ give back the column names, the values and
  # the mask. The rest is not in a record: +from_records+ rebuilds each type
  # from the values (an int32 comes back int64, a time column as an object
  # column of its elements), the index comes back as an ordinary first
  # column, and a frame with no rows gives +[]+, which has no column names.
  def to_records
    each_row.map { |row| row.transform_values { |v| record_value(v) } }
  end

  # The rows as an Array of Arrays, one value per column in column order --
  # the table as plain Ruby data, for a library that takes rows (anything
  # that calls +to_a+ on what it is given). A cell is what the column's own
  # +to_a+ gives: a masked cell is +UNDEF+, a time column's cell its element,
  # and an N-D column's cell an Array. The index is a row label, not a value,
  # and is left out; +reset_index+ first to have it as the first column.
  #
  # Masked cells are not turned into anything: decide what they should be
  # before handing the rows over, with +strip_mask+ or +drop_masked+.
  #
  #   df.drop_masked.to_a
  #   df.strip_mask("temp" => Float::NAN).to_a
  #
  # @return [Array<Array>]
  def to_a
    return Array.new(@nrow) { [] } if @columns.empty?
    return @columns.values.map(&:to_a).transpose
  end

  # Hand the frame over as a CArray with the minimum work (memo §11.9): a
  # 2-D **view** of shape (nrow, ncol), one per column in column
  # order (§12-C). Nothing is materialised — the result is a +CAStack+ over
  # the stored columns, so reads gather from them and writes flow back
  # (§3.6). Call +copy+ on it for an independent, owned matrix; +CArray.tabulate+
  # is the eager sibling that builds one directly.
  #
  # Only same-shape scalar (1-D) columns qualify. An N-D column has no single
  # matrix form and raises — take it per column with +df["name"]+. A mixed
  # data type set is promoted to a common type (+result_type+, §12-F) through
  # lazy cast lanes, so the promotion costs no buffer either.
  #
  # +writable: true+ demands a result whose writes reach this frame's own
  # columns (the 3.0 +to_ca+ contract). That holds only when every column
  # enters the stack unchanged, so it is refused when a column is read-only
  # or when the common type promotes it: the promoted column is stacked
  # through a cast lane, and a write there is no longer the value the caller
  # handed over. Cast the frame first (+df.cast+) when the promoted matrix is
  # what should be written to.
  def to_ca(writable: false)
    writable = CArray.send(:bool_arg, writable, "writable", "to_ca")
    cols = @columns.values
    raise ArgumentError, "frame has no columns to stack into a matrix" if cols.empty?
    nd = @columns.find { |_, c| c.ndim != 1 }
    if nd
      raise ArgumentError,
            "to_ca needs all-scalar (1-D) columns; #{nd.first.inspect} is " \
            "#{nd.last.ndim}-D — take it per column with df[name]"
    end
    refuse_unshared_columns(cols) if writable
    begin
      CArray.stack(cols, axis: 1)
    rescue ArgumentError, TypeError, CArray::DataTypeError => e
      # The columns have no common type (a text or Face column beside a
      # numeric one). Point at the frame-level verb that gives them one.
      raise e.class,
            "#{e.message} -- df.promote(:object) brings every column to its " \
            "surface values, and that frame stacks"
    end
  end

  # The +writable: true+ half of +to_ca+: raise unless the stack's parents are
  # the stored columns themselves. +promote_list+ hands back each column
  # untouched when no coercion is needed, so identity is the exact test for
  # "this column is shared, not re-expressed".
  private def refuse_unshared_columns(cols)
    ro = @columns.find { |_, c| c.read_only? }
    if ro
      raise "CAFrame#to_ca cannot satisfy `writable: true': column " \
            "#{ro.first.inspect} is read-only"
    end
    promoted = CArray.promote_list(cols)
    recast = @columns.keys.zip(cols, promoted).find { |_, col, p| !p.equal?(col) }
    if recast
      raise "CAFrame#to_ca cannot satisfy `writable: true': column " \
            "#{recast[0].inspect} (#{recast[1].data_type}) is promoted to " \
            "#{recast[2].data_type} for the common type, so it is stacked " \
            "through a cast lane; cast the frame first (df.cast) or take the " \
            "column with df[name]"
    end
  end

  private def record_value(v)
    if UNDEF.equal?(v)
      nil
    elsif v.is_a?(CArray)
      record_value(v.to_a)
    elsif v.is_a?(Array)
      v.map { |e| record_value(e) }
    else
      v
    end
  end
end

class CArray
  # @overload to_frame(*names, axis: -1)
  #   Shows this array as a table: a CAFrame whose rows run along axis 0 and
  #   whose columns are the positions along `axis`. Column `j` is the view of
  #   `self` with `j` at `axis` and every other axis whole, so its shape is
  #   `self`'s shape without `axis`. A 2-D array gives 1-D columns, an array
  #   of more dimensions gives N-D columns:
  #
  #   ```
  #   a = CArray.float64(3, 2).seq!
  #   df = a.to_frame("x", "y")
  #   df["y"]          # => a[nil, 1], shape [3]
  #
  #   img = CArray.uint8(480, 640, 3)
  #   img.to_frame("r", "g", "b")["r"].shape   # => [480, 640]
  #   ```
  #
  #   Nothing is copied: each column is a view, so writes through the frame
  #   reach `self` and writes to `self` show in the frame, values and mask
  #   alike. Use `copy` on the frame for an independent one.
  #
  #   Without names the columns are called `"c0"`, `"c1"`, ... A 1-D array
  #   has no axis to take columns from; give it one with `a[nil, :_]`.
  #
  #   @param names [Array<String>] column names, one per position along `axis`.
  #   @param axis [Integer] the axis the columns are taken along; it cannot
  #     be axis 0, which holds the rows.
  #   @return [CAFrame]
  #   @raise [TypeError] when a name is not a String or `axis` is not an
  #     Integer.
  #   @raise [ArgumentError] when `axis` is out of range or is the row axis,
  #     when the number of names differs from the length of `axis`, or when
  #     a name repeats.
  def to_frame (*names, axis: -1)
    axis = -1 if axis.nil?
    if ndim < 2
      raise ArgumentError,
            "to_frame: a #{ndim}-D array has no axis to take columns from " \
            "besides the row axis (axis 0); give it one with a[nil, :_]"
    end
    ax = normalize_axis(axis, "to_frame")
    if ax == 0
      raise ArgumentError,
            "to_frame: axis #{axis} is the row axis (axis 0); columns are " \
            "taken along another axis"
    end
    ncol = shape[ax]
    if names.empty?
      names = Array.new(ncol) { |j| "c#{j}" }
    else
      names.each { |name| CAFrame.__send__(:column_key, name, "to_frame") }
      raise ArgumentError, "to_frame: a column name can not be empty" if names.include?("")
      unless names.size == ncol
        raise ArgumentError,
              "to_frame: #{names.size} names for #{ncol} columns " \
              "(axis #{axis} has length #{ncol})"
      end
      CAFrame.__send__(:refuse_repeated_names, names, "to_frame")
    end
    index = Array.new(ndim, nil)
    columns = {}
    names.each_with_index do |name, j|
      index[ax] = j
      columns[name] = self[*index]
    end
    CAFrame.new(columns)
  end
end
