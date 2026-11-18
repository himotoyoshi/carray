# CAFrame column verbs (memo §11.4, §12-A, §13.2).
#
# A verb that changes which columns the frame has, their names or their
# types returns a new frame and leaves this one as it is; a verb that edits
# cells (unmask, mask) edits them in place and returns self. The new frame
# shares the columns it did not replace, so a write to a cell through it
# reaches this frame too: only the table (names, index, column types) is its
# own.

class CAFrame
  # Add (or replace) a column, returning a new frame — the column set changes,
  # so the result is a different table (memo §3.8). The column is shared by
  # reference; the envelope is cheap. Chain or reassign: +df = df.append(...)+.
  #
  # The column goes at the end, or where a column of that name already is.
  # +before:+ / +after:+ name a column to put it next to instead; a column
  # of that name already in the frame is moved there.
  #
  #   df.append("id", ids, before: df.column_names.first)   # leftmost
  def append(name, col, before: nil, after: nil)
    key = column_name_arg(name, "append")
    ca  = coerce_column(col)
    unless before.nil? || after.nil?
      raise ArgumentError, "append: give before: or after:, not both"
    end
    # Checked here: the new frame would take N from whichever witness comes
    # first, and blame the frame's own column for the new one's length.  A
    # column that replaces the only one is held to N too, as df[name] = is;
    # only a frame with no column and no index takes N from the new column.
    if (@columns.any? || @index) && ca.shape[0] != @nrow
      raise ArgumentError,
            "append: column #{key.inspect} has axis-0 length #{ca.shape[0]}, expected #{@nrow}"
    end
    anchor = before.nil? ? after : before
    return rebuild(@columns.merge(key => ca)) if anchor.nil?

    anchor = column_key(anchor, "append")
    unless @columns.key?(anchor)
      raise KeyError, "append: no column #{anchor.inspect} to put #{key.inspect} #{before.nil? ? "after" : "before"}"
    end
    return rebuild(@columns.merge(key => ca)) if anchor == key

    cols = {}
    @columns.each do |k, v|
      next if k == key
      cols[key] = ca if !before.nil? && k == anchor
      cols[k] = v
      cols[key] = ca if !after.nil? && k == anchor
    end
    rebuild(cols)
  end

  # Remove one or more columns, returning a new frame (column set changes,
  # memo §3.8). Column data is untouched and shared with the original. Each
  # argument is a name, a Range of names or a Regexp, as +select+ takes them.
  # At least one is given, and no block: rows are dropped by +filter+.
  def drop(*names, &block)
    refuse_column_verb_block("drop") if block
    raise ArgumentError, "drop requires at least one column name" if names.empty?
    cols = @columns.dup
    names_selected(names, "drop").each do |key|
      refuse_missing_column(key) unless cols.key?(key)
      cols.delete(key)
    end
    rebuild(cols)
  end

  # Rename columns, returning a new frame (column names change, memo §3.8).
  # Column order is preserved (memo §13.2 "column order = insertion order");
  # columns are shared by reference. The new names are given as a Hash of
  # old name => new name, or by a block that receives each column's name and
  # returns its new one. The index has a name too, and is renamed the same
  # way. Names may be exchanged; two columns, or a column and the index, may
  # not end up with one name.
  #
  #   df.rename("temp" => "T")
  #   df.rename { |name| name.upcase }
  #   df.group_by("shop").sum.rename("shop" => "store")   # the index
  def rename(mapping = nil)
    index_name = @index ? @axis_name : nil
    if block_given?
      raise ArgumentError, "rename: give a Hash or a block, not both" unless mapping.nil?
      mapping = (@columns.keys + [index_name].compact).to_h { |name| [name, yield(name)] }
    end
    raise ArgumentError, "rename: give a Hash of old name => new name, or a block" if mapping.nil?
    norm = {}
    mapping.each do |old, new|
      o = column_key(old, "rename")
      n = column_name_arg(new, "rename")
      refuse_missing_column(o, "rename") unless @columns.key?(o) || o == index_name
      norm[o] = n
    end
    names = @columns.keys.map { |k| norm[k] || k }
    names << (norm[index_name] || index_name) if index_name
    CAFrame.__send__(:refuse_repeated_names, names, "rename", "the columns and index would be named")
    rebuilt = {}
    @columns.each { |k, v| rebuilt[norm[k] || k] = v }
    return rebuild(rebuilt) unless index_name && norm.key?(index_name)
    CAFrame.new(rebuilt, axis_name: norm[index_name], index: @index, attrs: @attrs)
  end

  # A new frame with each column replaced by what the block computes from it,
  # the names, the index and the attributes kept; this frame is left as it
  # is. Without names every column is given to the block; names pick the
  # columns as +select+ does (a name, a Range of names, a Regexp), and the
  # others are kept as they are. The block receives the column and its name
  # and returns a CArray (or an Array) of one value per row. A single value,
  # such as a reduction's, is refused: to give every row its column's mean,
  # use +mean(name, keep_rows: true)+.
  #
  #   df.transform { |col| col.round(1) }
  #   df.transform("tmax".."tmin") { |col| (col - col.mean) / col.stddev }
  #   df.transform(/^t/) { |col, name| ... }
  #
  # What the block returns becomes the column as it is: a view stays a view
  # of what it was made from, so a write to a cell reaches it (+copy+ cuts
  # that). A lazy expression is evaluated, as a column holds its values.
  #
  # @param names [Array<String, Range, Regexp>] the columns; default all.
  # @yieldparam col [CArray] a column.
  # @yieldparam name [String] its name.
  # @yieldreturn [CArray, Array] one value per row.
  # @return [CAFrame]
  # @raise [ArgumentError] without a block, or when the block gives a single
  #   value or a column of another length.
  def transform (*names)
    raise ArgumentError, "transform needs a block that computes each column" unless block_given?
    keys = names.empty? ? @columns.keys : names_selected(names, "transform")
    keys.each { |key| refuse_missing_column(key) unless @columns.key?(key) }
    cols = @columns.dup
    computed = keys.map do |key|
      out = yield(@columns[key], key)
      unless out.is_a?(CArray) || out.is_a?(Array)
        raise ArgumentError,
              "transform: the block gave #{out.class} for column #{key.inspect}, not a column; " \
              "return one value per row (to give every row a summary, use " \
              "a reduction with keep_rows: true)"
      end
      # An empty Array on a frame with no rows has no value to type it by,
      # so the column keeps the type it was given as.
      out = out.is_a?(Array) && out.empty? && @nrow == 0 ? @columns[key].copy : coerce_column(out)
      unless out.ndim >= 1 && out.shape[0] == @nrow
        raise ArgumentError,
              "transform: the block gave #{out.ndim >= 1 ? out.shape[0] : "no"} rows for " \
              "column #{key.inspect}; the frame has #{@nrow}"
      end
      [key, out]
    end
    computed.each { |key, out| cols[key] = out }
    return rebuild(cols)
  end

  # Split a text column at +sep+ into the columns named by +into:+,
  # returning a new frame where they take the column's place:
  #
  #   df.split_column("code", "-", into: ["kind", "num"])   # "A-12" -> "A", "12"
  #
  # A cell is split into at most +into.size+ pieces, so the rest of a cell
  # with more separators stays in the last column rather than being dropped,
  # and the columns a cell with fewer separators does not reach are UNDEF. A
  # masked cell is UNDEF in every new column. +sep+ is a String or a Regexp,
  # as String#split takes it; a group in the Regexp would add pieces, so use
  # (?:...). The new columns are CAString, ready for cast.
  #
  # @param name [String] the text column to split.
  # @param sep [String, Regexp] where to split.
  # @param into [Array<String>] the names of the new columns, two or more.
  # @return [CAFrame] a new frame; the other columns are shared.
  # @raise [ArgumentError] when the column is not text or 1-D, +into:+ names
  #   fewer than two columns or one twice, or names a column already there.
  def split_column(name, sep, into:)
    key = column_key(name, "split_column")
    col = @columns.fetch(key) { refuse_missing_column(key) }
    unless string_column?(col) && col.ndim == 1
      raise ArgumentError, "split_column: #{key.inspect} is not a one-dimensional text column"
    end
    unless sep.is_a?(String) || sep.is_a?(Regexp)
      raise ArgumentError, "split_column: sep must be a String or a Regexp (got #{sep.inspect})"
    end
    names = Array(into).map { |n| column_name_arg(n, "split_column") }
    if names.size < 2
      raise ArgumentError,
            "split_column: into: names two or more columns (got #{names.inspect})"
    end
    CAFrame.__send__(:refuse_repeated_names, names, "split_column", "into: names")
    taken = names & (@columns.keys - [key])
    unless taken.empty?
      raise ArgumentError, "split_column: #{taken.inspect} already a column"
    end

    n = names.size
    pieces = Array.new(n) { CArray.object(col.elements) }
    pieces.each { |p| p[] = UNDEF }
    time_text_of(col).to_a.each_with_index do |cell, i|
      next if UNDEF.equal?(cell) || cell.nil?
      unless cell.is_a?(String)
        raise ArgumentError, "split_column: row #{i} of #{key.inspect} holds #{cell.inspect}, which is not text"
      end
      cell.split(sep, n).each_with_index { |part, k| pieces[k][i] = part }
    end
    rebuilt = {}
    @columns.each do |k, v|
      if k == key
        names.each_with_index { |nm, j| rebuilt[nm] = CArray.string(pieces[j]) }
      else
        rebuilt[k] = v
      end
    end
    rebuild(rebuilt)
  end

  # Replace a categorical column by numeric columns, one per category, for a
  # model that takes numbers (see CACategorical#contrast):
  #
  #   df.contrast_columns("weather")              # "weather_cloud", "weather_rain"
  #   df.contrast_columns("weather", base: "rain")
  #   df.contrast_columns("weather", full: true)  # every category kept
  #
  # The new columns take the column's place and are named after it and the
  # label, "weather_cloud"; +into:+ names them instead.  A column that is not
  # a CACategorical is categorized first with its labels in ascending order,
  # so the base -- the first label unless +base:+ says otherwise -- does not
  # depend on the order of the rows.  A masked cell is UNDEF in every new
  # column.
  #
  # @param name [String] the column to expand.
  # @param scheme [Symbol] the coding; only :dummy is defined.
  # @param base [Object] the label whose column is left out.
  # @param full [Boolean] keep every column.
  # @param into [Array<String>, nil] the names of the new columns.
  # @return [CAFrame] a new frame; the other columns are shared.
  # @raise [ArgumentError] when the column is not one-dimensional, +into:+
  #   names a different number of columns or one twice, or a new name is
  #   already a column; and as CACategorical#contrast raises.
  def contrast_columns(name, scheme = :dummy, base: nil, full: false, into: nil)
    full = CArray.send(:bool_arg, full, "full", "contrast_columns")
    key = column_key(name, "contrast_columns")
    col = @columns.fetch(key) { refuse_missing_column(key) }
    unless col.ndim == 1
      raise ArgumentError, "contrast_columns: #{key.inspect} is not a one-dimensional column"
    end
    # The labels are sorted as categorize(sort_labels: true) sorts them;
    # labels of an object column that cannot be put in order are named here.
    if col.object? && !col.is_a?(CACategorical)
      col.unique.to_a.sort do |a, b|
        CArray.__send__(:object_order_cmp, a, b) or
          raise ArgumentError,
                "contrast_columns: #{key.inspect} has the labels #{a.inspect} and " \
                "#{b.inspect}, which cannot be put in order; categorize it with labels: first"
      end
    end
    cat = col.is_a?(CACategorical) ? col : col.categorize(sort_labels: true)
    coded = cat.contrast(scheme, base: base, full: full)
    m = coded.shape[1]
    # The base is found among the labels as contrast finds it.
    dropped = full ? nil : (base.nil? ? 0 : cat.__send__(:label_position, base))
    labels = cat.labels.reject.with_index { |_, i| i == dropped }
    names =
      if into
        Array(into).map { |n| column_name_arg(n, "contrast_columns") }
      else
        labels.map { |label| "#{key}_#{label}" }
      end
    unless names.size == m
      raise ArgumentError,
            "contrast_columns: into: names #{names.size} columns for #{m} (got #{names.inspect})"
    end
    if into
      CAFrame.__send__(:refuse_repeated_names, names, "contrast_columns", "into: names")
    else
      CAFrame.__send__(:refuse_repeated_names, names, "contrast_columns", "column names",
                       hint: "name them with into:")
    end
    taken = names & (@columns.keys - [key])
    unless taken.empty?
      message = "contrast_columns: #{taken.inspect} already a column"
      message += "; name them with into:" unless into
      raise ArgumentError, message
    end

    rebuilt = {}
    @columns.each do |k, v|
      if k == key
        names.each_with_index { |nm, j| rebuilt[nm] = coded[nil, j] }
      else
        rebuilt[k] = v
      end
    end
    rebuild(rebuilt)
  end

  # Stack several columns into one N-D column: the columns side by side in a
  # file -- a value per month, say -- become one column whose trailing axis
  # (or axes, with +shape:+) runs over them.  The columns are given in the
  # frame's order:
  #
  #   df.stack_columns("G02_002".."G02_013", into: "precip")   # 12 columns
  #   df.stack_columns(%w[t_max t_min t_mean], into: "temp")
  #   df.stack_columns(/\Ahour_\d+\z/, into: "temp")
  #   df.stack_columns("G02_015".."G02_050", into: "temp", shape: [12, 3])
  #
  # A Range of names means the columns of this frame from the first name to
  # the last, in the frame's order -- not the names Ruby would count between
  # the two -- and an exclusive Range leaves the last one out.  An Array is
  # taken in its own order, a Regexp in the frame's.  +shape:+ arranges the
  # stacked columns in row-major order (the last axis runs fastest) and must
  # hold exactly that many.  Columns that are themselves N-D keep their axes
  # after the new ones.  +into:+ is the new column's name, a String.
  #
  # The new column is a view of the old ones, so writes reach them; it takes
  # the place of the first of them, and the others leave the frame.  The
  # trailing axes carry no labels: keep what position k means (the months)
  # alongside.  +unstack_column+ goes the other way; +stack_columns+ of the
  # columns it gives, into the same name, gives this column back.
  #
  # @return [CAFrame] a new frame; the other columns are shared.
  def stack_columns(selection, into:, shape: nil)
    names = columns_selected(selection, "stack_columns")
    target = column_name_arg(into, "stack_columns")
    taken = [target] & (@columns.keys - names)
    unless taken.empty?
      raise ArgumentError, "stack_columns: #{target.inspect} is already a column"
    end
    parts = names.map { |n| @columns[n] }
    trailing = parts.first.shape[1..]
    parts.each_with_index do |c, i|
      next if c.shape[1..] == trailing
      raise ArgumentError,
            "stack_columns: #{names[i].inspect} has shape #{c.shape.inspect}, " \
            "#{names.first.inspect} has #{parts.first.shape.inspect}"
    end
    layer = shape ? Array(shape) : [names.size]
    unless layer.all? { |d| d.is_a?(Integer) && d > 0 } && layer.inject(:*) == names.size
      raise ArgumentError,
            "stack_columns: shape: #{layer.inspect} does not hold the #{names.size} columns"
    end
    CAFrame.__send__(:refuse_rounded_pieces, parts, "stack_columns", "column #{names.first.inspect}")
    begin
      col = CArray.stack(parts, axis: 1)
    rescue ArgumentError => e
      raise unless e.message.start_with?("stack: ")
      raise ArgumentError,
            "stack_columns: the columns do not meet as one column " \
            "(#{e.message.delete_prefix("stack: ")}); cast them to one type first"
    end
    col = col.reshape(nrow, *layer, *trailing) if layer.size > 1
    rebuilt = {}
    @columns.each do |k, v|
      if k == names.first
        rebuilt[target] = col
      elsif ! names.include?(k)
        rebuilt[k] = v
      end
    end
    rebuild(rebuilt)
  end

  # Split an N-D column into one column per position on its trailing axes --
  # the other way from +stack_columns+.  The new columns are views of the N-D
  # column, in row-major order, and take its place in the frame.  +into:+
  # names them (as many names as positions); without it they are named
  # after the column and the position, "temp_0", or "temp_6_2" with two
  # axes.  The frame does not remember the names the columns had before
  # +stack_columns+, so pass them as +into:+ to get them back.
  #
  # When +into:+ names as many columns as the first trailing axis is long,
  # the column is split along that axis only, and each new column keeps the
  # axes after it: a (n, 2, 3) column with two names gives two (n, 3)
  # columns.  This undoes +stack_columns+ of columns that were N-D.
  #
  # A column whose trailing axes hold no position has nothing to split into
  # and is refused.
  #
  # @return [CAFrame] a new frame; the other columns are shared.
  def unstack_column(name, into: nil)
    key = column_key(name, "unstack_column")
    col = @columns.fetch(key) { refuse_missing_column(key) }
    if col.ndim < 2
      raise ArgumentError, "unstack_column: #{key.inspect} is one-dimensional; there is nothing to unstack"
    end
    trailing = col.shape[1..]
    count = trailing.inject(:*)
    if count == 0
      raise ArgumentError,
            "unstack_column: #{key.inspect} has shape #{col.shape.inspect}; " \
            "its trailing axes hold no position to split into"
    end
    given = into && Array(into).map { |n| column_name_arg(n, "unstack_column") }
    if given && trailing.size > 1 && given.size == trailing.first
      positions = (0...trailing.first).map { |k| [k] }
      count = trailing.first
    else
      positions = trailing.size == 1 ? (0...count).map { |k| [k] } :
                    trailing.map { |d| (0...d).to_a }.inject { |a, b| a.product(b).map(&:flatten) }
    end
    names = given || positions.map { |pos| "#{key}_#{pos.join('_')}" }
    unless names.size == count
      raise ArgumentError,
            "unstack_column: into: names #{names.size} columns; #{key.inspect} has #{count} positions"
    end
    CAFrame.__send__(:refuse_repeated_names, names, "unstack_column", "into: names")
    taken = names & (@columns.keys - [key])
    unless taken.empty?
      raise ArgumentError, "unstack_column: #{taken.inspect} already a column"
    end
    rebuilt = {}
    @columns.each do |k, v|
      if k == key
        rest = [nil] * (v.ndim - 1 - positions.first.size)
        positions.each_with_index { |pos, j| rebuilt[names[j]] = v[nil, *pos, *rest] }
      else
        rebuilt[k] = v
      end
    end
    rebuild(rebuilt)
  end

  # A column name given as an argument for a column to make: a non-empty
  # String, as the frame's column keys are.
  private def column_name_arg(name, verb)
    column_key(name, verb)
    raise ArgumentError, "#{verb}: a column name can not be empty" if name.empty?
    name
  end

  # The names a column selection picks: a Range of names spans the frame's
  # columns from one to the other, an Array is taken as given, a Regexp
  # matches in the frame's order.
  private def columns_selected(selection, verb)
    keys = @columns.keys
    names = case selection
            when Range
              from, to = selection.begin, selection.end
              unless from.is_a?(String) && to.is_a?(String)
                raise ArgumentError, "#{verb}: a Range of column names takes two names (got #{selection.inspect})"
              end
              i = keys.index(from) or refuse_missing_column(from, verb)
              j = keys.index(to)   or refuse_missing_column(to, verb)
              if j < i
                raise ArgumentError, "#{verb}: #{to.inspect} comes before #{from.inspect} in the frame"
              end
              keys[i..(selection.exclude_end? ? j - 1 : j)]
            when Array
              selection.map { |n| column_key(n, verb) }.each do |n|
                refuse_missing_column(n, verb) unless @columns.key?(n)
              end
            when Regexp
              keys.grep(selection)
            else
              raise ArgumentError,
                    "#{verb}: columns are a Range of names, an Array of names or a Regexp (got #{selection.class})"
            end
    if names.empty?
      raise ArgumentError, "#{verb}: #{selection.inspect} selects no column"
    end
    CAFrame.__send__(:refuse_repeated_names, names, verb)
  end

  # Mask cells of a column that equal +value+ (sentinel -> mask, memo §11.4).
  # In-place on the column (write-through, §4.3): numeric/object columns
  # mask in place; a categorical column's codes are read-only (§13.4) so this
  # raises — recode by rebuilding and rebinding instead.
  def mask(name, value)
    refuse_if_frozen
    self[column_key(name, "mask")][:eq, value] = UNDEF
    self
  end

  # Cast columns to a data type and rebind them (memo §11.4). A text column
  # cast to an integer or float type is read with a decimal grammar ("010" is
  # ten, "0x1F" and "1_000" are not numbers); a cell that does not read, or a
  # value the type cannot hold, becomes UNDEF (parse-mask, §6-2). A text
  # column cast to :time is parsed into a CATime column, in the finest unit
  # its text shows (:D for dates alone, :s with a time of day, :ms / :us /
  # :ns for fractions of a second); parse_time takes a format and a
  # unit. A text column cast to :timedelta reads the text to_csv writes for
  # a duration ("194400s", "3M", "3 @ 10 m") into a CATimedelta column, in
  # the finest unit its cells show. A column cast to :categorical becomes a CACategorical of its
  # values, the labels in the order they first appear (categorize); a text
  # column read by read_csv with types: gets there without a String made per
  # cell. Other targets use to_type.
  # The call shapes are told apart by the fact that column names are always
  # Strings and types always Symbols (§3.7):
  #
  #   cast("temp", :float64)                     # one column (chains)
  #   cast("temp" => :float64, "rh" => :int32)   # name => type map
  #   cast(["temp", "rh"] => :float64)           # names sharing one type
  #   cast(:infer)                               # what infer_types finds
  #   cast(default: :infer, "code" => :int32)    # a default for the rest
  #
  # A map key may be a single name or an Array of names; the value is the
  # target type, or nil to leave the column as it is. The map may be given
  # with or without braces.
  #
  # +default:+ in the map covers the columns the map does not name: :infer
  # casts the ones among them that +infer_types+ finds a type for, and a type
  # casts all of them. A named column takes its own entry, which replaces
  # the default. +:infer+ alone is +{ default: :infer }+.
  #
  #   cast(default: :infer, "id" => nil)         # infer, but leave "id"
  #   cast(default: :float64, "station" => nil)  # every other column to float64
  #
  # A name that is not a column raises KeyError, and a Symbol key other than
  # +:default+ raises TypeError; both before any column is read. Every
  # column is read before any is converted. Returns a new frame holding the
  # converted columns; this frame keeps its own, and the columns not named are
  # shared by the two.
  #
  # +on_error:+ says what to do with a text cell that holds something but
  # does not read as the number type ("x", "1.5" for an integer, "300" for
  # :int8). Blank, nil and masked cells are missing values, not errors, and
  # are UNDEF under every policy.
  #
  #   :mask   the cell becomes UNDEF (default)
  #   :warn   as :mask, plus one warning per column with the count and the
  #           first few cells
  #   :raise  CAFrame::UnreadableColumn naming the column, the row and the
  #           cell; no column is rebound
  #
  # +option_name:+ is for a method that takes the map as one of its own
  # options and hands it to cast, as read_csv does with +types:+. An error
  # about the map then names that option instead of cast, and the map must
  # be a Hash or :infer:
  #
  #   frame.cast(types, on_error: on_error, option_name: :types)
  def cast(...)
    return dup.__send__(:cast_in_place, ...)
  end

  private def cast_in_place(name_or_map = nil, type = nil, on_error: :mask, option_name: nil, **map)
    refuse_if_frozen
    label = option_name ? "#{option_name}:" : "cast"
    # A brace-less map (cast("temp" => :float64, on_error: :warn)) arrives as
    # keywords next to on_error:.
    unless map.empty?
      unless name_or_map.nil?
        # Symbol keys next to a name or a map are a misspelt keyword
        # (on_erorr:), not a second map; :default is a map key.
        if map.keys.all?(Symbol) && !map.key?(:default)
          raise ArgumentError,
                "#{label}: unknown keyword#{map.size > 1 ? 's' : ''}: " \
                "#{map.keys.map(&:inspect).join(', ')} (the keyword is on_error:)"
        end
        raise ArgumentError, "#{label} takes a name and a type, or a map, not both"
      end
      name_or_map = map
    end
    raise ArgumentError, "#{label} needs a column name or a map" if name_or_map.nil?
    unless CAST_ON_ERROR.include?(on_error)
      raise ArgumentError,
            "on_error: must be :mask, :warn or :raise (got #{on_error.inspect})"
    end
    name_or_map = { default: :infer } if name_or_map == :infer && type.nil?
    name_or_map = { default: :string } if name_or_map == :string && type.nil?
    if option_name && !name_or_map.is_a?(Hash)
      raise ArgumentError, "#{label} takes a map of column types, :infer or :string " \
                           "(got #{name_or_map.inspect})"
    end
    types =
      if name_or_map.is_a?(Hash)
        unless type.nil?
          raise ArgumentError, "#{label} takes no positional type argument with a map"
        end
        resolve_cast_map(name_or_map, label)
      else
        resolve_cast_map({ column_key(name_or_map, label) => type }, label)
      end
    # Read every column before rebinding any, so a raise leaves the frame as
    # it was.
    # A conversion keeps what the column is, so the column's attributes
    # come along whatever the target type.
    casted = types.map do |key, t|
      [key, @columns[key].__send__(:carry_attrs, cast_column(key, t, on_error))]
    end
    casted.each { |key, col| @columns[key] = col }
    self
  end
  
  # The name => type pairs a cast map asks for: the named columns with a
  # type, then the columns default: covers. Checks the keys and the names
  # before anything is read.
  private def resolve_cast_map(map, label)
    default = nil
    named = {}
    map.each do |key, t|
      if key == :default
        default = t
      elsif key.is_a?(Symbol)
        CAFrame.__send__(:column_key, key, label, hint: ":default is the only Symbol key")
      else
        Array(key).each { |name| named[column_key(name, label)] = t }
      end
    end
    named.each_key do |name|
      refuse_missing_column(name, label.chomp(":")) unless @columns.key?(name)
    end
    inferred, named = named.partition { |_, t| t == :infer }.map(&:to_h)
    rest = @columns.keys - named.keys - inferred.keys
    types =
      case default
      when nil    then {}
      when :infer then rest.empty? ? {} : select(*rest).infer_types
      else             rest.to_h { |name| [name, default] }
      end
    types.merge!(select(*inferred.keys).infer_types) unless inferred.empty?
    types.merge!(named.compact)
  end
  
  CAST_ON_ERROR = %i[mask warn raise].freeze

  # The targets a text column is read as numbers for.
  CAST_NUMBER_TYPES = %w[int8 int16 int32 int64 uint8 uint16 uint32 uint64
                         float32 float64 cmplx64 cmplx128].freeze
  Ractor.make_shareable(CAST_NUMBER_TYPES)
  private_constant :CAST_ON_ERROR, :CAST_NUMBER_TYPES

  # The types the text columns read as, as a map +cast+ takes:
  # { "temp" => :float64, "count" => :int64, "time" => :time }. A column is
  # listed only when every cell that is not missing reads as one type:
  # :int64 when they are all integers that fit, :float64 when they are all
  # numbers, :boolean when they are all true / false (in any case), :time
  # when they are all year-first dates or times ("2024-01-01",
  # "2024-01-01 12:00:00", "2024-01-01T12:00:00.5Z"). 0 / 1 is :int64: a
  # column of those is read as the integers it could equally be, and
  # cast("name" => :boolean) turns it into a boolean.
  # Blank, nil and masked cells are missing and say nothing; a column with
  # none present is not listed.
  #
  # A number with a leading zero ("007") is a code and keeps its column as
  # text, and so does an integer too long for int64 (an identifier), or one
  # past 2**53 among decimals, which a float would round. A day-first or
  # month-first date ("01/02/2024") is not read as time, since which one it
  # is cannot be told. Only text columns are looked at -- an object column
  # or a string Face (CAString, CAConstString); columns that already have a
  # type are not listed. An object column's cells are read as their text,
  # so Ruby numbers there are typed as that text would be.
  #
  #   df.cast(df.infer_types)                            # what cast(:infer) does
  #   df.cast(df.infer_types.merge("code" => :int32))    # as cast(default: :infer, "code" => :int32)
  def infer_types
    @columns.each_with_object({}) do |(key, col), types|
      next unless string_column?(col)
      type = text_for_decimal_reading(col).__infer_number_type_of_text__
      next if type == :float64 && integer_text_past_float?(col)
      type ||= :boolean if boolean_word_column?(col)
      type ||= :time if first_present_cell_can_be_time_text?(col) && time_text_column?(time_text_of(col))
      types[key] = type if type
    end
  end

  # Whether a cell is an integer a float64 would round. Fewer than 16 digits
  # cannot be, which leaves a const string column's other cells unread.
  private def integer_text_past_float?(col)
    long = col.is_a?(CAConstString) ? col[col.bytesize.ge(16).strip_mask(false)].to_a : time_text_of(col).to_a
    long.any? do |text|
      next text.abs > 2**53 if text.is_a?(Integer)   # an object cell read as its text
      text.is_a?(String) && text.match?(/\A\s*[-+]?\d{16,}\s*\z/) && Integer(text.strip, 10).abs > 2**53
    end
  end

  # Bring every column to one common data type and rebind them (memo §11.4).
  # The frame-level counterpart of +CArray.promote_list+: where +cast+ forces
  # named columns to a type, +promote+ widens the whole table until it has a
  # single type. Returns a new frame; a column that changes type is a fresh
  # one, and one that has the type already is shared with this frame, as
  # +promote+ with no argument leaves it. The index is not a column and is
  # left alone.
  #
  #   df.promote             # the common type CArray.result_type would pick
  #   df.promote(:object)    # force the widest type: anything fits
  #
  # Without an argument the common type is whatever +promote_list+ picks --
  # the same decision +to_ca+ / +CArray.stack+ make internally, so
  # +df.promote+ is exactly "make this frame stackable". Columns that are
  # already uniform (including a uniformly Face-typed frame) are left as they
  # are.
  #
  # With an argument the type must be a widening for every column: promoting
  # is not the place to lose values, so a narrowing target raises and points
  # at +cast+, which is the verb that forces. +:object+ is the widest type
  # and therefore always accepted -- it is the way a frame mixing text,
  # Face-typed and numeric columns becomes a single-type table (and so the
  # way +to_ca+ can hand back a matrix for it).
  def promote(...)
    return dup.__send__(:promote_in_place, ...)
  end

  private def promote_in_place(type = nil)
    refuse_if_frozen
    return self if @columns.empty?
    type.nil? ? promote_to_common : promote_to_type(type)
    self
  end

  # A new frame with a string column parsed into a time column (memo §11.2);
  # this frame keeps the text column.
  # The column must be string-bearing (an object CArray of Strings, or a
  # CAString / CAConstString / CAFixlenString) — this is the "text -> time"
  # mode, distinct from the integer-serial mode of +to_time+.
  #
  # Without +format+ only text written year first is read ("2024-01-01",
  # "2024/1/2 3:04", "2024-01-01T12:00:00.5Z"); a date in another order is
  # not, since whether "01/02/2024" is January or February cannot be told.
  # For those, +format+ is a strptime format, :infer to find the one format
  # the column is written in (see infer_time_format; a cell not in it
  # raises CAFrame::UnreadableColumn, whatever +on_error+ says), or :mixed
  # to guess at each cell (much slower). +unit+ is the storage resolution,
  # by default the finest the text shows -- with a format, the finest field
  # the format writes ("%d/%m/%Y" :D, "%H:%M" :s, "%L" :ms), so a fraction
  # of a second is not cut off. Masked / nil and unparseable cells become
  # UNDEF; +on_error:+ :warn / :raise reports the unparseable ones as +cast+
  # does. Make it the index with +set_index+ afterward.
  # +cast(name => :time)+ is the call without a format.
  #
  #   df.parse_time("time").set_index("time")
  #   df.parse_time("date", "%d/%m/%Y")
  #   df.parse_time("date", :infer)
  def parse_time(...)
    return dup.__send__(:parse_time_in_place, ...)
  end

  private def parse_time_in_place(name, format = nil, unit: nil, on_error: :mask)
    refuse_if_frozen
    unless CAST_ON_ERROR.include?(on_error)
      raise ArgumentError,
            "on_error: must be :mask, :warn or :raise (got #{on_error.inspect})"
    end
    key = column_key(name, "parse_time")
    col = @columns.fetch(key) { refuse_missing_column(key) }
    unless string_column?(col)
      raise ArgumentError,
            "parse_time needs a string column (object / CAString / " \
            "CAConstString / CAFixlenString); #{key.inspect} is #{col.data_type}"
    end
    @columns[key] = col.__send__(:carry_attrs, parse_time_column(key, col, format, unit, on_error))
    self
  end

  # The strptime format parse_time(name, :infer) reads the column with,
  # or nil when the text is written year first and needs none. The first
  # present cell gives the candidates and each later cell drops those it
  # does not fit, until one is left. CAFrame::UnreadableColumn when none fits
  # the first cell or none is left; CAFrame::AmbiguousTimeFormat when more
  # than one is left at the end (as for "01/02/2024" when no cell has a day
  # above 12), whose +formats+ lists them. Write the answer into the code to
  # read the column with a format from then on.
  #
  #   df.infer_time_format("date")   # => "%d/%m/%Y"
  def infer_time_format(name)
    key = column_key(name, "infer_time_format")
    col = @columns.fetch(key) { refuse_missing_column(key) }
    unless string_column?(col)
      raise ArgumentError, "column #{key.inspect} is #{col.data_type}, not text"
    end
    inferred_time_format(key, col)&.first&.format
  end

  # A new frame with an integer column read as time serial counts (memo
  # §11.2); this frame keeps the integer column. This is the "serial -> time" mode: each value is a count of
  # +unit+ resolution since +origin+ (default the Unix epoch, 1970-01-01 UTC).
  # +origin+ takes any time literal (String / Time / Date / element), so a column
  # measured from another origin — a netCDF "hours since 1990-01-01" axis, an
  # Excel serial date (origin "1899-12-30", unit :D) — converts directly.
  #
  # A float column is accepted only when every value is whole (no fractional
  # part); a fractional serial has sub-unit precision that a finer +unit+
  # should carry, so it raises CAFrame::UnreadableColumn rather than
  # silently truncate. Make it the index with +set_index+ afterward.
  #
  # A +CATime::Grid+ given as +unit:+ carries the same (unit, origin) pair as
  # one value, so a netCDF +units+ attribute goes straight in; +origin:+ is
  # then refused, since the grid has its own. It also carries a phase the
  # keyword form cannot: the keyword +origin+ is read on the +unit+ grid, so
  # an origin off that grid ("days since 1980-01-01 12:00") loses its
  # time-of-day, while a grid resolves the finer storage that holds it.
  #
  #   df.to_time("time", unit: :h, origin: "1990-01-01").set_index("time")
  #   df.to_time("time", unit: CATime::Grid.parse("hours since 1990-01-01"))
  #   df.to_time("time", unit: CATime::Grid.parse("days since 1980-01-01 12:00"))
  def to_time(...)
    return dup.__send__(:to_time_in_place, ...)
  end

  private def to_time_in_place(name, unit: :s, origin: nil)
    refuse_if_frozen
    key = column_key(name, "to_time")
    col = @columns.fetch(key) { refuse_missing_column(key) }
    raw = integer_serial_column(col, key)
    if unit.is_a?(CATime::Grid)
      CATime::Grid.resolve(unit, origin, "to_time")
      @columns[key] = col.__send__(:carry_attrs, unit.at(raw))
      return self
    end
    if origin
      raw = raw + CATime::Literal.to_time_array(origin, CATime::Resolution.parse(unit), nil, :raise).ticks[0]
    end
    @columns[key] = col.__send__(:carry_attrs, raw.time(unit: unit))
    self
  end

  # Fill the masked cells of a column, in place (the frame's +unmask+, as
  # +CArray#unmask+ is the array's; +strip_mask+ is the form that returns a
  # new frame).  The value or the method is given as CArray#unmask takes
  # it: a value after the columns, or the method as +method:+.  A positional
  # Symbol is a value, as in CArray#unmask.  The fill is write-through: it
  # edits the live shared column rather than rebinding a filled copy.
  # Returns self so calls chain.
  #
  #   unmask("temp", method: :forward)    # carry the last present value
  #   unmask("temp", method: :backward)   # carry the next present value
  #   unmask("temp", method: :linear)     # linear interpolation; x = this frame's
  #                                       # index when present, else the row position
  #   unmask("temp", 0.0)                 # constant fill
  #
  # :forward / :backward work for any writable column data_type (numeric, time,
  # object, fixlen, …); :linear needs a numeric or time (CATime /
  # CATimedelta) column.  A categorical column's codes are read-only
  # (memo §13.4), so any fill on it raises — rebind a filled copy instead:
  # `df.append(name, df[name].strip_mask(method: :forward))`.
  #
  # Several columns, or every one, are filled the same way: the columns come
  # first, as +select+ takes them, then the value (or +method:+); with no
  # column named, every column that has a masked cell is filled, as
  # +strip_mask+ does. A Hash fills several columns, each with its own value,
  # and +method:+ takes a Hash of methods the same way. Every column is
  # checked before any is filled:
  #
  #   unmask("temp", "wind", method: :forward)
  #   unmask(:numeric, 0)
  #   unmask(method: :forward)                  # every column with a masked cell
  #   unmask("temp" => 0.0, "wind" => 0.0)
  #   unmask(method: { "temp" => :linear, "station" => :forward })
  def unmask(*args, method: nil, **named)
    plan = fill_arguments(args, named, method)
    return self if plan.nil?
    if plan.is_a?(Hash)
      return fill_by_map(plan, "unmask") { |frame, key, how| frame.__send__(:unmask_column, key, how) }
    end
    unmask_column(*plan)
  end

  # How a column is filled by a method (:forward, :backward, :linear), as
  # against by a value, which is any other object, a Symbol included.
  FillMethod = Data.define(:name)
  private_constant :FillMethod

  private def unmask_column (name, how)
    refuse_if_frozen
    key = column_key(name, "unmask")
    refuse_missing_column(key) unless @columns.key?(key)
    col = @columns[key]
    # An N-D column is filled down the rows: each position on its trailing
    # axes is a series of its own.
    along = col.ndim > 1 ? { axis: 0 } : {}
    if how.is_a?(FillMethod)
      case how.name
      when :forward, :backward then col.unmask(method: how.name, **along)
      when :linear then fill_linear_column(key, col)
      end
    else
      fill_constant(key, col, how)
    end
    self
  end

  # A constant fill, in place, naming the column when the value does not go
  # into it, as strip_mask names it.
  private def fill_constant (key, col, value)
    if col.read_only?
      raise "unmask: column #{key.inspect} (#{CArray::Inspector.type_label(col)}) can not modify read-only array"
    end
    col.unmask(value)
  rescue ArgumentError, TypeError, RangeError, FloatDomainError => e
    hint = FILL_METHOD_NAMES.include?(value) ? "; to fill by a method, pass method: #{value.inspect}" : ""
    raise e.exception("unmask: column #{key.inspect} (#{CArray::Inspector.type_label(col)}) " \
                      "cannot take #{value.inspect}: #{e.message}#{hint}")
  end

  FILL_METHOD_NAMES = %i[forward backward linear].freeze
  private_constant :FILL_METHOD_NAMES

  # A frame with the masked cells filled, this frame left as it is: the
  # sibling of +unmask+ that returns a new frame, as CArray#strip_mask is of
  # CArray#unmask. The value or the method is given as CArray#strip_mask
  # takes it, for every column or, with a Hash, column by column:
  #
  #   df.strip_mask(0.0)                                 # every column, one value
  #   df.strip_mask("temp" => Float::NAN, "n" => -1)
  #   df.strip_mask(method: :forward)                    # every column, one method
  #   df.strip_mask(method: { "temp" => :linear, "station" => :forward })
  #
  # A positional Symbol is a value, as in CArray#strip_mask. The methods are
  # :forward and :backward (carry the last or the next present value down the
  # rows; :forward and :backward are the same) and :linear, which interpolates
  # against this frame's index when it has one, as +unmask+ does, and against
  # the row position when it has none. An N-D column is filled down the rows.
  # A cell a method cannot reach (before the first present value, say) stays
  # masked.
  #
  # The forms for every column fill the columns that have a masked cell and
  # leave the others alone, so one value serves a frame whose complete
  # columns could not hold it (NaN beside a complete integer column). A
  # column named in a Hash is filled whatever it holds. A column that cannot
  # take its value is refused, by name, and no frame is returned.
  #
  # The filled columns are new arrays; the others are this frame's own, shared
  # as +select+ shares them. The index is not filled.
  #
  # @return [CAFrame]
  # @raise [KeyError] for a name that is no column.
  # @raise [ArgumentError] for neither or both of a value and method:, or an
  #   unknown method.
  def strip_mask (fill = STRIP_MASK_UNSET, method: nil, **named)
    # df.strip_mask("x" => 0.0) arrives as keywords: the String keys are
    # column names, never an option.
    unless named.empty?
      unless fill.equal?(STRIP_MASK_UNSET)
        raise ArgumentError, "strip_mask: give a fill value or a Hash of them, not both"
      end
      fill = named
    end
    given = !fill.equal?(STRIP_MASK_UNSET)
    if given && method
      raise ArgumentError, "strip_mask: pass either a fill value or method:, not both"
    end
    unless given || method
      raise ArgumentError, "strip_mask: a fill value is required (or method:)"
    end
    how = given ? fill : method
    plan = if how.is_a?(Hash)
             raise ArgumentError, "strip_mask: the Hash names no column" if how.empty?
             keys = column_keys(how.keys, "strip_mask")
             keys.each { |key| refuse_missing_column(key) unless @columns.key?(key) }
             keys.zip(how.values)
           else
             @columns.select { |_, col| col.any_masked? }.keys.map { |key| [key, how] }
           end
    unless given
      plan.each do |_, m|
        next if STRIP_MASK_METHODS.include?(m)
        raise ArgumentError,
              "strip_mask: unknown method #{m.inspect} (:forward | :backward | :linear)"
      end
    end
    cols = @columns.dup
    plan.each do |key, h|
      cols[key] = given ? strip_mask_by_value(key, @columns[key], h)
                        : strip_mask_by_method(key, @columns[key], h)
    end
    return rebuild(cols)
  end

  STRIP_MASK_UNSET = ::Object.new
  Ractor.make_shareable(STRIP_MASK_UNSET)
  private_constant :STRIP_MASK_UNSET

  STRIP_MASK_METHODS = %i[forward backward linear].freeze
  private_constant :STRIP_MASK_METHODS

  private def strip_mask_by_value (key, col, value)
    return col.strip_mask(value)
  rescue ArgumentError, TypeError, RangeError, FloatDomainError => e
    raise e.exception("strip_mask: column #{key.inspect} (#{CArray::Inspector.type_label(col)}) " \
                      "cannot take #{value.inspect}: #{e.message}")
  end

  private def strip_mask_by_method (key, col, method)
    if method == :linear && @index
      out = col.copy
      fill_linear_column(key, out, "strip_mask")
      return out
    end
    begin
      return col.strip_mask(method: method, **(col.ndim > 1 ? { axis: 0 } : {}))
    rescue ArgumentError, TypeError => e
      raise e.exception("strip_mask: column #{key.inspect}: #{e.message}")
    end
  end

  private def linear_call (verb, key)
    return "unmask(#{key.inspect}, method: :linear)" if verb == "unmask"
    return "strip_mask(method: :linear) of column #{key.inspect}"
  end

  # A fill Hash, name => method or value. Each column is filled first on a
  # copy, in a frame holding the copy, by the block (frame, name, how) -- so
  # every check a single fill makes applies -- and the stored columns are
  # written only when every one has passed: a refusal leaves them all as
  # they were. A read-only column is given to the block as it is, to refuse
  # as a single fill does before anything is written.
  # What unmask's arguments ask for: [name, how] for one column, or a Hash of
  # name => how for several (the columns named before the value, or named
  # with method:, or, with none named, every column with a masked cell,
  # +key_names+ left out; nil when there is none). A method is held as a
  # FillMethod, and any other +how+ is a value. +named+ is a Hash of values
  # given as keywords (unmask("temp" => 0.0)).
  private def fill_arguments (args, named, method, key_names = [])
    unless named.empty?
      if !args.empty? || method
        raise ArgumentError, "unmask: give a Hash of values alone, without other columns or method:"
      end
      return named
    end
    if method.is_a?(Hash)
      raise ArgumentError, "unmask: give a Hash of methods alone, without columns" unless args.empty?
      raise ArgumentError, "unmask: the Hash names no column" if method.empty?
      method.each_value { |m| refuse_unknown_fill_method(m, "unmask") }
      return method.transform_values { |m| FillMethod.new(m) }
    end
    if method
      refuse_unknown_fill_method(method, "unmask")
      names, how = args, FillMethod.new(method)
    else
      return args.first if args.size == 1 && args.first.is_a?(Hash)
      if args.empty? || args.first.is_a?(Hash)
        raise ArgumentError,
              "unmask: give the columns and a value, a value alone, method:, or one Hash of values"
      end
      *names, how = args
      if names.empty? && how.is_a?(String)
        raise ArgumentError,
              "unmask: give a value or method: after the column #{how.inspect}; " \
              "a String alone is a column name"
      end
    end
    if names.empty?
      map = @columns.select { |key, col| !key_names.include?(key) && col.any_masked? }
                    .keys.to_h { |key| [key, how] }
      return map.empty? ? nil : map
    end
    return [names.first, how] if names.size == 1 && names.first.is_a?(String)
    return names_selected(names, "unmask").to_h { |key| [key, how] }
  end

  private def refuse_unknown_fill_method (how, verb)
    return if FILL_METHOD_NAMES.include?(how)
    raise ArgumentError, "#{verb}: unknown method #{how.inspect} (:forward | :backward | :linear)"
  end

  private def fill_by_map (map, verb)
    raise ArgumentError, "#{verb}: the Hash names no column" if map.empty?
    refuse_if_frozen
    keys = column_keys(map.keys, verb)
    keys.each { |key| refuse_missing_column(key) unless @columns.key?(key) }
    pairs = keys.zip(map.values)
    pairs.each { |key, how| yield self, key, how if @columns[key].read_only? }
    filled = pairs.map do |key, how|
      next if @columns[key].read_only?
      probe = rebuild(@columns.merge(key => @columns[key].copy))
      yield probe, key, how
      [key, probe[key]]
    end
    filled.compact.each { |key, col| write_filled_cells(@columns[key], col) }
    return self
  end

  # Only the cells a fill gave a value: a view may show one stored cell
  # twice, and writing a copy that stayed masked would mask it again.
  private def write_filled_cells(col, filled)
    return unless col.has_mask?
    target = col.is_masked & filled.is_not_masked
    col[target] = filled[target] if target.any
  end

  private def fill_linear_column(key, col, verb = "unmask")
    # A Face column interpolates through its own linear_fetch (a time
    # column's keeps the Face and its unit), as the core gap fill does.
    unless col.__send__(:interpolable?)
      raise ArgumentError,
            "#{linear_call(verb, key)}: numeric or time column required " \
            "(got #{col.data_type_name})"
    end
    # Without an index coordinate x is the cell position, which is exactly what
    # the core scan already interpolates against -- time columns included.
    if @index.nil?
      return col.unmask(method: :linear, **(col.ndim > 1 ? { axis: 0 } : {}))
    end
    unless @index.numeric? || @index.is_a?(CATime) || @index.is_a?(CATimedelta)
      along = col.ndim > 1 ? ", axis: 0" : ""
      raise ArgumentError,
            "#{linear_call(verb, key)}: the index #{@axis_name.inspect} is " \
            "#{@index.data_type_name}, not numeric or time, so it cannot be the x of " \
            "the interpolation; to interpolate by row position, use " \
            "df[#{key.inspect}].#{verb}(method: :linear#{along})"
    end
    # With the index as x, an N-D column is filled one trailing position at a
    # time; each position is a 1-D view, so the fill writes through to it.
    if col.ndim > 1
      col.shape[1..].map { |d| (0...d).to_a }.inject { |a, b| a.product(b).map { |e| Array(e).flatten } }
         .each { |pos| fill_linear_column(key, col[nil, *Array(pos)], verb) }
      return
    end
    # The same fill as the core, with the index as x.
    write_filled_cells(col, col.send(:linear_fill_along, @index))
  end

  # Text cells are data, not Ruby literals: an object column cast to a
  # number type is read as decimal numbers ("010" is ten, "0x1F" and "1_000"
  # are not numbers). Other targets go through to_type.
  private def cast_column(name, type, on_error)
    key = name.to_s
    col = @columns.fetch(key) { refuse_missing_column(key) }
    return cast_time_column(key, col, on_error) if type == :time
    return cast_timedelta_column(key, col, on_error) if type == :timedelta
    # Text stays text, an object column of Strings becomes a CAString, and
    # anything else is refused as CArray.string refuses it (a number is
    # written as text with #format).
    if type == :string
      return col if col.is_a?(CArray::StringOperationMixin)
      begin
        return CArray.string(col).copy
      rescue CArray::DataTypeError, TypeError => e
        raise e.class, "column #{key.inspect} cannot be cast to :string: #{e.message}"
      end
    end
    if type == :categorical
      return col.is_a?(CACategorical) ? col : col.categorize
    end
    if CArray.data_type_name(type) == "boolean"
      return read_boolean_text(key, col, on_error) if string_column?(col)
      if !col.face? && INTEGER_TYPES.include?(col.data_type)
        return read_boolean_integers(key, col, on_error)
      end
    end
    unless string_column?(col) && CAST_NUMBER_TYPES.include?(CArray.data_type_name(type))
      return col.to_type(type)
    end
    # Text cast to a number -- from an object column or a string Face -- is
    # read the same way, so the decimal grammar and on_error: hold for all.
    text = text_for_decimal_reading(col)
    unreadable = on_error == :mask ? nil : []
    parsed = text.__read_text_as_number__(type, unreadable)
    unless parsed
      # A target the decimal reader does not take (complex) goes through
      # to_type; a cell that held something and came back masked did not read.
      text = time_text_of(col)
      parsed = text.to_type(type)
      if unreadable
        cells = text.flatten.to_a
        masked = parsed.flatten.is_masked.to_a
        unreadable = cells.each_index.select { |i| masked[i] && !missing_text?(cells[i]) }
      end
    end
    if unreadable && !unreadable.empty?
      report_unreadable(key, col, type, unreadable, on_error)
    end
    parsed
  end

  # Text a boolean column is read from: what to_csv writes (0 / 1) and the
  # words other tools write (true / false in any case). Surrounding spaces
  # are ignored; a missing cell is UNDEF; anything else does not read.
  BOOLEAN_TEXT = { "1" => true, "0" => false, "true" => true, "false" => false }.freeze
  private_constant :BOOLEAN_TEXT

  # cast(name => :boolean) on a text column. The distinct texts are judged
  # once each and the answer is spread over the cells, so a column of many
  # rows is not walked in Ruby.
  private def read_boolean_text(key, col, on_error)
    text = time_text_of(col)
    trues, known, bad = [], [], []
    text.unique.to_a.each do |v|
      next if missing_text?(v)
      case BOOLEAN_TEXT[v.to_s.strip.downcase]
      when true  then trues << v; known << v
      when false then known << v
      else            bad << v
      end
    end
    out = text.is_in(trues)
    unknown = text.is_in(known).not
    unknown = unknown.strip_mask(false) if unknown.has_mask?
    if on_error != :mask && !bad.empty?
      addrs = text.is_in(bad)
      addrs = addrs.strip_mask(false) if addrs.has_mask?
      report_unreadable(key, col, :boolean, addrs.flatten.where.to_a, on_error)
    end
    out[unknown] = UNDEF if unknown.any
    out
  end

  # cast(name => :boolean) on an integer column: 0 is false, 1 is true, and
  # any other value does not read (on_error: says what becomes of it).
  private def read_boolean_integers(key, col, on_error)
    bad = col.ne(0) & col.ne(1)
    bad = bad.strip_mask(false) if bad.has_mask?
    out = col.eq(1)
    if bad.any
      report_unreadable(key, col, :boolean, bad.flatten.where.to_a, on_error) unless on_error == :mask
      out[bad] = UNDEF
    end
    out
  end

  # cast(name => :time): year-first text to CATime, in the finest unit the
  # text shows.
  private def cast_time_column(key, col, on_error)
    unless string_column?(col)
      raise ArgumentError,
            "cast: column #{key.inspect} is #{col.data_type}, not text; " \
            "to_time reads a column of serial counts as time"
    end
    parse_time_column(key, col, nil, nil, on_error)
  end

  # cast(name => :timedelta): the text #to_csv writes for a duration -- a
  # signed integer and its unit ("194400s", "3M"), or "<n> @ <count> <unit>"
  # for a unit of several base ticks ("3 @ 10 m") -- to CATimedelta. Cells in
  # different units are brought to the finest of them; a column that mixes
  # calendar units (Y, M) with fixed-length ones has no common unit.
  private def cast_timedelta_column(key, col, on_error)
    return col if col.is_a?(CATimedelta)
    unless string_column?(col)
      raise ArgumentError,
            "cast: column #{key.inspect} is #{col.data_type}, not text; " \
            "#timedelta(unit:) reads a column of counts as durations"
    end
    cells = time_text_of(col).flatten
    present = cells.is_not_masked
    values = Array.new(cells.elements)
    units = Array.new(cells.elements)
    bad = []
    cells.elements.times do |addr|
      next unless present[addr]
      text = cells[addr]
      m = text.is_a?(String) && TIMEDELTA_TEXT.match(text)
      value = m && Integer(m[1], 10)
      count = m && (m[2] ? Integer(m[2], 10) : 1)
      if m && value.bit_length < 64 && count.positive? && count.bit_length < 64
        values[addr] = value
        units[addr] = CATime::Resolution.new(count, m[3].to_sym)
      elsif !text.nil? && !(text.is_a?(String) && text.strip.empty?)
        bad << addr
      end
    end
    report_unreadable(key, col, :timedelta, bad, on_error) unless bad.empty? || on_error == :mask
    distinct = units.compact.uniq
    calendar = distinct.partition { |u| %i[Y M].include?(u.base) }
    unless calendar.all?(&:empty?) || calendar.any?(&:empty?)
      raise ArgumentError,
            "cast: column #{key.inspect} mixes calendar units (Y, M) with " \
            "fixed-length ones (#{distinct.map(&:to_s).join(', ')}); " \
            "they have no common unit"
    end
    unit = distinct.reduce { |a, b| CATime::UnitAlgebra.finer(a, b) } || CATime::Resolution.new(1, :s)
    ticks = CArray.int64(cells.elements)
    ticks[nil] = UNDEF
    distinct.each do |u|
      addrs = units.each_index.select { |i| units[i] == u }
      begin
        scaled = CATime::UnitAlgebra.convert_scale!(CA_INT64(addrs.map { |i| values[i] }), u, unit)
      rescue RangeError
        raise RangeError, "cast: column #{key.inspect} holds durations too long for their finest unit, #{unit}"
      end
      ticks[CA_INT64(addrs)] = scaled
    end
    ticks.reshape(*col.shape).timedelta(unit: unit)
  end

  TIMEDELTA_TEXT = /\A\s*([-+]?\d+)\s*(?:@\s*(\d+)\s+)?(Y|M|W|D|h|ms|us|ns|ps|fs|as|m|s)\s*\z/
  private_constant :TIMEDELTA_TEXT

  # Text to CATime. Without a format only year-first text is read; a
  # strptime format, or :mixed for a guess at each cell, goes through
  # CArray.time. Cells that hold something but do not parse are reported as
  # on_error says.
  private def parse_time_column(key, col, format, unit, on_error)
    case format
    when nil    then read_time_text(key, col, unit, on_error)
    when String
      parse_time_by_format(key, col, format, unit || CATime::Literal.format_unit(format), on_error)
    when :infer then parse_time_inferred(key, col, unit)
    when :mixed
      unit ||= CATime::Literal.unit_shown(time_text_of(col), nil)
      parse_time_by_format(key, col, nil, unit, on_error)
    else
      raise ArgumentError,
            "time format must be a strptime String, :infer or :mixed " \
            "(got #{format.inspect})"
    end
  rescue RangeError => e
    raise unless e.message.include?("does not fit int64 ticks")
    raise RangeError, "column #{key.inspect}: #{e.message}; parse_time takes " \
                      "unit: to read it in a coarser unit (:us spans 292,000 years)"
  end

  # :infer reads the column in the one format its text is written in; a cell
  # that is not in it raises.
  private def parse_time_inferred(key, col, unit)
    f, fields, bad = inferred_time_format(key, col)
    return read_time_text(key, col, unit, :raise) if f.nil?
    unless fields[8].empty?
      cell = col.flatten[fields[8].first]
      raise UnreadableColumn, "column #{key.inspect} holds #{cell.inspect}, not text"
    end
    report_unreadable(key, col, f.format.inspect, [bad], :raise) if bad
    unit ||= case f.kind
             when :date  then :D
             when :clock then :s
             else
               digits = fields[9]
               digits > 6 ? :ns : digits > 3 ? :us : :ms
             end
    res = CATime::Resolution.parse(unit)
    unless CATime::Literal.tick_kind(res)
      return parse_time_by_format(key, col, f.format, unit, :raise)
    end
    CATime::Literal.ticks_from_fields(fields, col, res, f.format, :raise).time(unit: res)
  end

  # [format, fields, address of the first cell not in it] for :infer, or nil
  # when the text is written year first (or no cell is present), which
  # needs no format.
  private def inferred_time_format(key, col)
    text = time_text_of(col)
    first = text.flatten.to_a.find { |cell| !missing_text?(cell) }
    return nil if first.nil?
    unless first.is_a?(String)
      raise UnreadableColumn, "column #{key.inspect} holds #{first.inspect}, not text"
    end
    first = first.strip
    unreadable = []
    begin
      CA_OBJECT([first]).__parse_time_text__(nil, unreadable)
    rescue RangeError
      return nil                   # year first, only too far out for its unit
    end
    return nil if unreadable.empty?
    CATime::Literal.infer_time_format(text, first)
  end

  # The column as an object array of its text. A CAString already holds one,
  # as its parent; other string Faces convert.
  # The column as the decimal readers take it: a CAConstString is read from
  # its buffer, the rest as time_text_of gives them.
  private def text_for_decimal_reading(col)
    col.is_a?(CAConstString) ? col : time_text_of(col)
  end

  private def time_text_of(col)
    return col if col.data_type == CA_OBJECT && !col.face?
    return col.parent if col.is_a?(CAString)
    col.to_type(:object)
  end

  # Year-first text, read in C. A unit the reader does not write itself is
  # reached by reading in the finest unit the text shows and converting.
  # The reader is asked only for a unit of one base tick (:s, :ms, ...), given
  # as a Symbol; any unit spelling (a String, a CATime::Resolution) is
  # normalized first.
  private def read_time_text(key, col, unit, on_error)
    text = time_text_of(col)
    res = unit && CATime::Resolution.parse(unit)
    base = res && res.count == 1 ? res.base : nil
    unreadable = on_error == :mask ? nil : []
    # Read wide: the column is time by the caller's word, so a year past
    # 9999 and a date that stops at the month or the year (what to_csv writes
    # for those) read too.  Trying text as time (infer_types) reads strictly.
    ticks, read_unit = (base && text.__parse_time_text__(base, unreadable, true)) ||
                       text.__parse_time_text__(nil, unreadable, true)
    if unreadable && !unreadable.empty?
      report_unreadable(key, col, :time, unreadable, on_error)
    end
    times = ticks.time(unit: read_unit)
    (res.nil? || read_unit == base) ? times : times.to_unit(res)
  end

  # A strptime format, or nil for :mixed (a guess at each cell). The cells
  # that do not parse are reported as on_error says; blank text is missing.
  private def parse_time_by_format(key, col, format, unit, on_error)
    res = CATime::Resolution.parse(unit)
    text = time_text_of(col)
    fields = format && CATime::Literal.tick_kind(res) &&
             text.__strptime_fields__(format, false)
    if fields
      parsed = CATime::Literal.ticks_from_fields(fields, text, res, format, :mask)
                            .time(unit: res)
      return parsed if on_error == :mask
      cells = text.flatten.to_a
      masked = parsed.flatten
      addrs = (fields[7] + fields[8].select { |i| UNDEF.equal?(masked[i]) })
              .reject { |i| missing_text?(cells[i]) }.sort
    else
      parsed = CArray.time(col, format: format, unit: unit, on_error: :mask)
      return parsed if on_error == :mask
      failed = col.flatten.to_a.zip(parsed.flatten.is_masked.to_a)
      addrs = failed.each_index.select do |i|
        cell, masked = failed[i]
        masked && !missing_text?(cell)
      end
    end
    report_unreadable(key, col, :time, addrs, on_error) unless addrs.empty?
    parsed
  end

  # nil, UNDEF and a blank String are missing values.
  # Every present cell is true or false in some case, and one is present.
  # The first present cell settles most columns, so the distinct words are
  # gathered only when it is one.
  private def boolean_word_column?(col)
    first = nil
    col.each { |v| unless missing_text?(v) then first = v; break end }
    return false unless first && boolean_word?(first)
    words = time_text_of(col).unique.to_a.reject { |v| missing_text?(v) }
    words.all? { |v| boolean_word?(v) }
  end

  private def boolean_word?(cell)
    %w[true false].include?(cell.to_s.strip.downcase)
  end

  private def missing_text?(cell)
    cell.nil? || UNDEF.equal?(cell) || (cell.is_a?(String) && cell.strip.empty?)
  end

  # A column is time text only if every present cell is, so one cell that
  # holds something and does not read settles it without reading the rest.
  # Only a refusal is taken from it: a blank cell says nothing.
  private def first_present_cell_can_be_time_text?(col)
    i = 0
    if col.has_mask?
      present = col.is_not_masked.where
      return true if present.elements == 0
      i = present[0]
    end
    return true if col.elements == 0
    unreadable = []
    time_text_of(col[i..i]).__parse_time_text__(nil, unreadable)
    unreadable.empty?
  rescue RangeError
    true
  end

  # Whether every present cell of a text column is year-first text, and one
  # is present. A time too far out for the unit its text shows is still time
  # text; the cast that follows says it does not fit.
  private def time_text_column?(col)
    unreadable = []
    ticks, = col.__parse_time_text__(nil, unreadable)
    unreadable.empty? && ticks.count_not_masked > 0
  rescue RangeError
    unreadable.empty?              # the reader lists unreadable cells before it raises
  end

  # +addrs+ are flat addresses into +col+; a row holds elements / nrow cells.
  private def report_unreadable(key, col, type, addrs, on_error)
    cells = col.flatten
    per_row = col.elements / col.shape[0]
    describe = ->(addr) { "row #{addr / per_row} #{cells[addr].inspect}" }
    if on_error == :raise
      raise UnreadableColumn,
            "column #{key.inspect}, #{describe[addrs[0]]} cannot be read as #{type}"
    end
    shown = addrs.first(3).map(&describe)
    shown << "..." if addrs.size > 3
    noun, verb = addrs.size == 1 ? %w[cell is] : %w[cells are]
    warn "CAFrame#cast: column #{key.inspect}: #{addrs.size} #{noun} cannot be " \
         "read as #{type} and #{verb} UNDEF (#{shown.join(', ')})"
  end

  # +promote+ with no target: let +promote_list+ decide the common type --
  # the same call +to_ca+ / +CArray.stack+ make -- then materialise each
  # column it had to coerce. +promote_list+ hands a column back untouched
  # when it needs no coercion, so identity says which ones to rebind.
  private def promote_to_common
    cols = @columns.values
    begin
      promoted = CArray.promote_list(cols)
    rescue ArgumentError, TypeError, CArray::DataTypeError => e
      raise ArgumentError,
            "promote: #{e.message.delete_prefix("promote_list: ")} -- " \
            "promote(:object) brings every column to its " \
            "surface values, which any column set can share; a numeric target " \
            "works too when every Face column declares #to_numeric"
    end
    @columns.keys.each_with_index do |key, i|
      coerced = promoted[i]
      next if coerced.equal?(cols[i])
      # coerce: the type promote_list chose
      @columns[key] = cols[i].to_type(coerced.data_type)
    end
  end

  # +promote+ with a target: every column must widen into it.
  private def promote_to_type(type)
    unless type.is_a?(Symbol)
      raise ArgumentError,
            "promote takes a data type Symbol (got #{type.class}); " \
            "class-shaped targets are not promotion destinations"
    end
    # Check every column before rebinding any. A column that would narrow
    # rejects the whole promote, and rejecting part way through would leave the
    # frame promoted in whichever columns happened to come first.
    #
    # A Face column answers for itself: :object is its surface values, a
    # numeric target is whatever it declares in #to_numeric (and a TypeError
    # naming that method when it declares nothing). result_type has nothing
    # to say about a surface it cannot read, so the widening check -- which
    # is about primitive promotion -- applies to plain columns only.
    @columns.each { |key, col| refuse_narrowing(key, col, type) unless col.face? }
    # A column that has the type already stays as it is, as promote leaves it
    # with no target.
    name = CArray.data_type_name(type)
    @columns.each_key do |key|
      col = @columns[key]
      @columns[key] = col.to_type(type) unless !col.face? && col.data_type_name == name
    end
  end

  private def refuse_narrowing(key, col, type)
    common = begin
      CArray.result_type(col, type)
    rescue StandardError => e
      raise ArgumentError,
            "promote: column #{key.inspect} (#{col.data_type}) has no common " \
            "type with #{type.inspect} (#{e.message})"
    end
    return if common == type
    raise ArgumentError,
          "promote widens: column #{key.inspect} (#{col.data_type}) would " \
          "narrow to #{type.inspect} -- cast is the verb that forces a " \
          "lossy change"
  end

  private def string_column?(col)
    col.is_a?(CArray::StringOperationMixin) || col.data_type == :object
  end

  private def integer_serial_column(col, key)
    if INTEGER_TYPES.include?(col.data_type)
      col.to_type(:int64)
    elsif col.data_type == :float32 || col.data_type == :float64
      unless col.floor.eq(col).all
        raise UnreadableColumn,
              "to_time: float column #{key.inspect} has fractional values; " \
              "use a finer unit: or convert to integer counts explicitly"
      end
      col.to_type(:int64)
    else
      raise ArgumentError,
            "to_time needs an integer serial column; #{key.inspect} is #{col.data_type}"
    end
  end
end
