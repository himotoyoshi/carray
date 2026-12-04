# Reading and writing CSV (`CAFrame.read_csv` / `write_csv`)

`CAFrame.read_csv` reads a CSV file into a [`CAFrame`](CAFrame.md), and `write_csv` writes a frame as CSV. `CAFrame.from_csv` and `to_csv` do the same with CSV text held in a String. This document describes them and the options that control them.

## Reading CSV (`CAFrame.read_csv`)

`read_csv` reads a CSV from a path, or from an open IO — anything answering `gets`. `from_csv` reads CSV text already in memory, so it does not have to go to a temporary file first. The two take the same options:

```ruby
CAFrame.read_csv("obs.csv")                      # a path
File.open("obs.csv") { |io| CAFrame.read_csv(io) }
CAFrame.from_csv(body)                           # text already in hand
```

`read_csv` reads a String as a **path**, never as CSV text, and `from_csv` reads it as CSV text, never as a path. Guessing between the two by looking for a newline is the kind of guess that is right until it is not, so the name of the method says which one you meant. An IO is read from wherever it is and left open — the caller opened it, so the caller closes it. One reader drives both forms, so a path and the same bytes in memory cannot come to be read differently; `encoding:` is the exception, since it is an open mode and an IO is already open (there the IO's own encoding governs, and a BOM is the caller's).

The header row supplies column names (Strings). Each column is given the type every one of its present cells can be read as (the rules are below), and stays **a `CAString` of the cell strings** otherwise. Pass `types:` to name the types of some columns on the way in (the rest are still inferred), `types: :string` to read every column raw as text, or call [`cast`](CAFrame.md#changing-a-columns-type) later. Cells that fail to parse become `UNDEF` automatically (**parse-mask**):

```ruby
df = CAFrame.read_csv("obs.csv", types: :string)
df["temp"].class          # => CAString   (raw strings)
df["temp"].data_type      # => :object

df = CAFrame.read_csv("obs.csv", types: { "temp" => :float64, "rh" => :int32 })
df["temp"].data_type      # => :float64
# an empty cell or "xx" in the temp column -> UNDEF

CAFrame.read_csv("obs.csv", types: { "rh" => :int32 }, on_error: :warn)
# "xx" is still UNDEF, and a warning names the column and the cells
```

Number types are read as decimal numbers (`"010"` is ten), and `on_error:` (`:mask` / `:warn` / `:raise`) works as it does for [`cast`](CAFrame.md#changing-a-columns-type).

**Cleaning text.** Because a text column is a `CAString`, the string operations are on the column itself, and the in-place ones write to the frame — there is no need to take the cells out to a Ruby Array and put them back:

```ruby
df["station"].strip!                         # trim every cell, in place
df["code"].gsub!("-", "")
df["num"] = df["code"].extract(/(\d+)/, '\1') # a new text column
df = df.cast("num", :int32)                  # then read it as numbers
```

`extract(regexp, replace)` replaces each cell's match as `String#sub` does, so `'\1'` is the part the first group captured. It masks a cell its pattern does not match, so the cell stays `UNDEF` through the `cast` instead of turning into 0; a match of the empty string is `""`. To make several columns of one, use `split_column`, which puts the new columns in the old one's place and returns a new frame:

```ruby
df = df.split_column("code", "-", into: ["kind", "num"])   # "A-12" -> "A", "12"
```

A cell is split into at most as many pieces as there are names, so with more separators the rest stays in the last column (`"B-7-x"` gives `"B"`, `"7-x"`), and with fewer the columns it does not reach are `UNDEF`; a masked cell is `UNDEF` in all of them. `sep` is a String or a Regexp as `String#split` takes it (write a group as `(?:...)`, since a capturing group adds pieces).

Read with `types: :string`, all the columns of a file are views over one object array, so the `CAString` of each column holds no copy of its own. Read otherwise, the file is read without making a String per cell: a column cast to a number never holds Strings, and each column left as text is a `CAString` of its own. `to_const_string` packs a column of read-only text into one buffer, which is lighter for a large column that is no longer edited.

The inference casts a column to `:int64` when every cell that is not missing is an integer that fits, to `:float64` when every such cell is a number, to `:boolean` when every such cell is `true` or `false` (in any case), to `:time` when every such cell is a year-first date or time (`"2024-01-01"`, `"2024/1/2 3:04"`, `"2024-01-01T12:00:00.5Z"`), and leaves it as text otherwise. A column of `0` and `1` is inferred as `:int64`: it could equally be counts, so say which with `types: { "flag" => :boolean }`, or with `cast("flag" => :boolean)` on the integer column. A number with a leading zero (`"007"`) is a code and keeps its column as text, and so does an integer too long for `:int64` (an identifier), which a float would round. A day-first or month-first date (`"01/02/2024"`) is not read as time, since which one it is cannot be told; cast it with `parse_time` and a format. A field that is blank but present — a quoted `""`, or spaces kept by `strip: false` — is a value, not a missing cell, so a column holding one is kept as text: `""` is not a number. Name the column's type in `types:` to read it as numbers with its blank cells `UNDEF`, or read with `strip: true` to make unquoted spaces missing. (`df.cast(:infer)` on a frame in memory cannot tell how a cell was written, and counts a blank cell as missing.) A duration column (`"194400s"`, `"3 @ 10 m"`, as `to_csv` writes a `CATimedelta`) is never inferred; read it back with `types: { "lag" => :timedelta }`. `df.infer_types` returns the same decision as a map, so it can be checked, written into the code, or adjusted:

```ruby
df = CAFrame.read_csv("obs.csv", types: :string)
df.infer_types        # => { "time" => :time, "temp" => :float64, "count" => :int64 }
df = df.cast(df.infer_types.merge("count" => :int32))
```

**Mostly one rule, with exceptions.** `default:` in the map sets every column the map does not name — `:infer` to infer them (what `read_csv` does without `default:`), `:string` to keep them text, or a type to cast them all — and a named column takes its own entry instead. `:string` (or `nil`) leaves a column as the text it was read as, which is how to keep a column out of inference:

```ruby
CAFrame.read_csv("obs.csv", types: { "count" => :int32, "id" => nil })
# infer the rest; count is int32; id stays text even though it reads as a number

CAFrame.read_csv("obs.csv", types: { default: :float64, ["station", "note"] => nil })
# every column float64 except station and note
```

`read_csv` infers by default, so its map without `default:` is the same as one with `default: :infer`; `types: :infer` is that too. `cast` and `from_records`, which take the same map, cast only what a map without `default:` names. `default:` is a Symbol and column names are Strings, so they cannot collide; any other Symbol key raises. `from_records` takes the same `types:`, and so does `cast` itself: `types:` is handed to `df.cast(types)`, so `df.cast(:infer)` and `df.cast(default: :infer, "id" => nil)` do the same to a frame already read.

**A file's own spelling of missing.** An unquoted empty field, and a cell a short row never reached, are `UNDEF` without asking. Files that write missing some other way — a `-999` sentinel, `///`, `NA` — say so with `missing:`. A field whose text is one of the tokens becomes `UNDEF` **before** `types:` casts, so the sentinel never reaches the column as a number:

```ruby
CAFrame.read_csv("obs.csv", missing: ["-999", "///"],
                 types: { "temp" => :float64 })
# -999 and /// are UNDEF in every column; temp is float64 without a -999.0 in it

CAFrame.read_csv("obs.csv", missing: { default: "-999", "rh" => ["-999", "-"], "id" => [] })
# -999 in every column; rh also takes "-"; in id, -999 is a real value
```

In a Hash, `default:` gives the tokens for every column and a **column name gives that column's own, replacing the default** (`[]` or `""` for none). Without `default:`, the columns the Hash does not name keep only the empty field. `default:` is a Symbol and column names are Strings, so the two cannot collide; any other Symbol key raises.

Tokens are **Strings, compared with the field's text as read** — after `strip:`, whether the field was quoted or not. So `"-999"` does not match `-999.0`, and a number given as a token (`missing: -999`) raises instead of quietly matching some spellings and not others. `""` means the empty field, which is missing already, so a quoted `""` stays the empty string. A Hash naming a column the file does not have raises `KeyError`.

Parsing uses a **built-in tokenizer** (no external dependency). The body of a UTF-8 file is read in C, a few megabytes at a time, straight into one object array; the columns are handed to the frame as views over it, so the build is cheap. Text in another encoding (unless the IO transcodes it to UTF-8), `strip: true`, and a record the C reader does not take go through the same rules in Ruby, which is also what reports a malformed record. Options: `sep:` (default `","`, and it may be longer than one character, as `"::"`), `quote:` (`'"'`), `strip:` (trim spaces from unquoted fields, default `false` = RFC 4180 spacing), `encoding:` (default `"bom|utf-8"`, strips a BOM).

Input that cannot be read as written **raises rather than losing data**. A quoted field must end at the separator or the end of the record: text after the closing quote (`"ab"cd`, or a space as in `"x" ,2`) raises `CAFrame::CSVParser::MalformedCSV`, except that `strip:` lets spaces through there as it does around an unquoted field. A quote inside an unquoted field (`5"in`) raises too: a field that holds a quote is written quoted, with the quote doubled (`"5""in"`), which is how `to_csv` writes it. So does a quoted field that is never closed, and a record with more fields than there are columns. A record goes on past the end of its line only inside a quoted field.

The message starts with the file and the line, in the form an editor or a terminal jumps to:

```
obs.csv:5004: a quote inside unquoted field 2 ("ab\"c"); ... (record 5003)
```

The line is the file's, counting the header, the lines `skip` dropped and the lines inside quoted fields; for a field never closed it is the line the field opens on. The record number follows when it is not the same. An IO with no path gives `line 5004:` instead. The error also answers `path`, `lineno` and `record`.

**Blank lines.** In a file of more than one column, a line that is empty, or only spaces and tabs with no separator, is not a row and is skipped. In a file of one column it is a row, because an empty line is how a missing single cell is written — `to_csv` writes a masked cell of a one-column frame that way — and spaces are a value (`UNDEF` with `strip: true`). So a blank last line of a one-column file reads as a masked last row: it cannot be told from one that `to_csv` wrote. Strip it from the file, or give the frame another column, if it is not meant as a row. A file without a header is treated the same way once its column count is known.

A header that names a column twice raises `ArgumentError`, since a frame keeps one column per name; name the columns yourself, as in `header: 0, column_names: [...]` (below), to read such a file.

**A file in another encoding** is read by naming its encoding and the one to transcode to. A CSV written by Excel in Japanese is CP932 — what Windows calls Shift_JIS, with the characters plain Shift_JIS lacks (`①`, `髙`, `㈱`):

```ruby
df = CAFrame.read_csv("obs.csv", encoding: "CP932:UTF-8")
df["地点"]                         # names and cells are UTF-8

File.open("obs.csv", "r:CP932:UTF-8") { |io| CAFrame.read_csv(io) }
```

Name both halves. `encoding: "CP932"` alone reads the file but leaves names and cells in CP932, so `df["地点"]` written in UTF-8 source finds no column. Naming plain `Shift_JIS` for an Excel file reads until the first character it lacks, then raises `Encoding::UndefinedConversionError`. Left at the default, a file that is not UTF-8 raises `invalid byte sequence in UTF-8`; both errors say to pass `encoding:`. Which encoding a file is in cannot be told from its bytes, so the message names the option, not a value.

`from_csv` reads text in its String's encoding. Bytes with no encoding (ASCII-8BIT, as `File.binread` and many HTTP bodies give) are read as UTF-8, and refused with `ArgumentError` when they are not UTF-8; give such text its encoding first, as in `CAFrame.from_csv(body.force_encoding("CP932").encode("UTF-8"))`.

For files with a title, a units row, or no header, say on which **lines** the header and the data are. A line is given by its index from 0, as in `File.readlines(path)[i]`:

```ruby
CAFrame.read_csv("obs.csv")                              # header at 0, data after it
CAFrame.read_csv("obs.csv", header: 2)                   # two title lines above
CAFrame.read_csv("obs.csv", header: 0, data: 3)          # units on lines 1-2
CAFrame.read_csv("big.csv", data: 1..100)                # the first 100 data lines
CAFrame.read_csv("raw.csv", column_names: %w[date temp rh])   # no header line
CAFrame.read_csv("raw.csv", header: false)               # names c0, c1, ...
CAFrame.read_csv("obs.csv", attrs: [:units])             # units on line 1, as attributes
```

An empty field of the header names no column, so that column takes the name `header: false` would give it, by its place in the line (`c2` for the third field).

`header:` is the line of the column names (default 0), or `false` for none. `data:` is the first line of the data (default the line after the header), or a Range of lines (`4..`, `...101`). A record that starts within `data:` is read whole, even when a quoted field carries it past the last line. A malformed-record error names the line from 1, as an editor numbers it, so the line `e.lineno` is index `e.lineno - 1`.

`column_names:` names the columns. Given alone, the file is taken to have no header line; given with `header:`, it replaces the names on that line. There have to be as many names as the file has columns -- those of the header line, or else of the first record -- or it raises `ArgumentError`.

`attrs:` reads the lines right below the header as column attributes, one attribute key per line in the order given: field j of the line becomes that attribute of column j, so after `attrs: [:units]` the call `df["temp"].attr(:units)` answers the field under `temp`. An empty field gives the column no such attribute, and a quoted `""` gives it the empty string. The values are Strings. The data starts below these lines; `data:` may still name a later line. `attrs:` needs a header line. It reads what `write_csv(attrs:)` writes; a file whose attribute lines sit elsewhere is read with a reading block (below) and `r.header(:units)`.

`columns:` reads only some of the columns, in the order given: names of the header or of `column_names:` (with no header, the names `c0`, `c1`, ...), or indexes from 0 (Integers and Ranges, `0..2`, `3..`). The fields of the others are passed over without being made into Strings, so a few columns of a wide file take little more time and memory than a narrow file would. `types:` and `missing:` then name the columns selected.

```ruby
CAFrame.read_csv("wide.csv", columns: %w[date temp rh])
CAFrame.read_csv("raw.csv", header: false, columns: [0, 3])   # names c0, c3
```

To name the columns read, give `columns:` a Hash: its keys select as above (a name or an index, not a Range) and its values are the names the frame gives the columns. `types:` and `missing:` then use the new names. `column_names:` stays the names of the file's columns, so the two do not overlap.

```ruby
CAFrame.read_csv("raw.csv", header: false, columns: { 2 => "code", "c7" => "area" },
                 types: { "code" => :categorical })
```

For anything else, pass a **reading block**. It is given the reader, which reads in the order the block says, with `skip(n)` / `header` / `header(name)` / `column_names(...)` / `columns(...)` / `data`:

```ruby
CAFrame.read_csv("obs.csv") do |r|
  r.skip 2              # drop 2 preamble lines
  r.header              # next line is the header
  r.header(:units)      # a second header: each column's units attribute
  r.data                # the rest are data rows
end

CAFrame.read_csv("obs.csv") { it.skip 2; it.header; it.data }
```

A header read with a name, as `r.header(:units)`, gives each column an attribute of that name: field j of the line becomes `attr(:units)` of column j, so `df["temp"].attr(:units)` answers `"K"` after reading. An empty field gives the column no such attribute (`attr` answers `nil`); a quoted `""` gives it the empty string, as in a data cell. The line may have fewer fields than the file has columns, but not more. The attributes stay with the column through row selection, `copy` and the other verbs that keep the column; a column computed from it has none. The line's fields are also returned, for a block that wants them there and then.

The reader comes as the block's parameter rather than as `self`, so a local variable that happens to be named `data` or `header` cannot stand in for the verb; a block without a parameter raises. A block and `header:` / `data:` / `column_names:` / `columns:` cannot be given together.

To swap in a different parser (the stdlib `csv`, or a typed-table source), pass `parser:` — a callable `source -> [headers, rows]`, handed the path or IO `read_csv` was given; `from_csv` hands it a `StringIO` of the text. When given, it owns parsing, so `sep:` / `quote:` / `strip:` / `encoding:` and any block are its concern:

```ruby
require "csv"
CAFrame.read_csv("obs.csv",
                 parser: ->(p) { t = CSV.read(p); [t.shift, t] })   # first row = header
```

## Writing CSV (`write_csv` / `to_csv`)

```ruby
df.write_csv("out.csv")       # write a CSV file, returns self
df.write_csv($stdout)         # or to an open IO
csv = df.to_csv               # the same text as a String
df.to_csv(sep: ";", header: false, index: false)
df.write_csv("out.csv", attrs: [:units, :long_name])   # attribute lines below the names
```

`write_csv` and `to_csv` take the same options. CSV is the text form of the same flat table `to_ca` needs: every column must be **1-D** (an N-D column has no flat CSV cell and raises — export it per column, or use `to_records` + JSON for the structured shape). Unlike `to_ca` it does **not** promote to a common data type — each column is formatted to text on its own, so numbers, strings, and time / categorical columns sit side by side.

What reading the text back keeps: the names, the values and the mask. Text carries no type, so the types come from `types:` or inference; the index comes back as the first column (`set_index` it again); a time column is read in the finest unit its text shows (an `"h"` column comes back in `"s"`, a week in days), except that a year column (`2024`) comes back as integers and a month column (`2024-06`) as text, which `parse_time("t", "%Y-%m")` reads as time in days; a complex column is written as Ruby writes a Complex (`1.0+2.0i`) and comes back as text; and a categorical as text with its labels' order lost (`types: { "c" => :categorical }` makes one again).

The index (if any) is written as the first column under `axis_name` unless `index: false`. A frame with rows but nothing to write — no columns, and its index left out with `index: false` — is refused, as lines with no fields would read back as no rows. A **masked cell (UNDEF) becomes an empty field**, which `read_csv` reads back as UNDEF (parse-mask) — so mask round-trips. A genuine empty string is written quoted (`""`) to stay distinct from missing. Fields containing the separator, a quote, or a newline are quoted with internal quotes doubled (RFC 4180). Options `sep` / `quote` mirror `read_csv`; `header` / `index` default to true.

`attrs:` writes, below the name row, one line per attribute key given, in that order. Field j of a line is that attribute of column j, and of the index for the index column. A column without the attribute gets an empty field, an empty String is written `""`, and a number is written as its `to_s`; an Array or Hash value raises, since a field cannot hold it. `read_csv` with the same `attrs:` reads the lines back as attributes, as Strings: an attribute `10` comes back as `"10"`. It needs `header: true`, as the lines are told apart from the data only by their place below the names.

```
temp,rh
K,%
"temperature, air",""
1.5,50.0
```

A float32 value is written as the shortest decimal that reads back as the same float32 (`0.1`, not `0.10000000149011612`, the double it widens to), and so is each part of a cmplx64 one; reading the file with `types:` of `:float32` gives the values back bit for bit.

A boolean column is written as `1` / `0`, as a boolean is in every other serialization. Reading it back as boolean takes `types: { "flag" => :boolean }`, which reads `1` / `0` and also `true` / `false` in any case (the spelling pandas, R and spreadsheets write); a blank field is UNDEF and any other text follows `on_error:`. `cast("flag" => :boolean)` turns an integer column of 0 / 1 into a boolean one by the same rule.

`encoding:` transcodes the text before it is written; left out, the CSV is UTF-8. A character the encoding cannot hold raises `Encoding::UndefinedConversionError` instead of being dropped, naming the cell:

```ruby
df.write_csv("out.csv", encoding: "CP932")   # for Excel in Japanese
# to_csv: row 1500 of "s" ("東😀"): "😀" (U+1F600) cannot be written in CP932
```

The CSV is built in UTF-8, so a String cell in another encoding is transcoded. A cell that is not text raises naming the cell too: bytes that are not valid in their encoding (`Encoding::InvalidByteSequenceError`), and bytes with no encoding, ASCII-8BIT (`Encoding::CompatibilityError`; give them one with `force_encoding`). Rows are counted from 0, as `df[i]` is.

`precision:` writes each float cell rounded to that many decimal places, still as a float (`precision: 0` writes `3.0`, so the column reads back as floats), and each part of a complex cell likewise; NaN and infinities are written as they are, and a value that rounds to zero keeps its sign (`-0.4` at 0 places is `-0.0`), as `-0.0` is written without `precision:`. Without it a float is written in full, so `read_csv` reads back the same value: `df.write_csv("out.csv", precision: 2)`.

`missing:` writes a masked cell as a given String instead of an empty field, for a reader that expects a sentinel. It takes the same forms as on `read_csv` — one String, or a Hash with `default:` and per-column overrides (the index goes by its axis name), where `""` is the empty field — so the same argument reads the file back with the mask in place:

```ruby
spec = { default: "-999", "comment" => "" }
df.write_csv("out.csv", missing: spec)
CAFrame.read_csv("out.csv", missing: spec)   # the mask comes back
```

If a real value would be written as a column's token, the file could not tell the two apart, so `to_csv` raises and names the column and row.

## See also

- [CAFrame](CAFrame.md) — the frame a file is read into and written from.
