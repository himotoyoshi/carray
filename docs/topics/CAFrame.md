# CAFrame reference

This page lists the exact rules of `CAFrame`: what each verb accepts, what it refuses and with which exception, what it returns, and what the result shares with the frame it came from. It is meant to be looked up. How to use a frame, with worked examples, is the subject of the CAFrame guide (`guides/dataframe` in the repository); this page does not repeat what the guide explains and gives only the rules the guide leaves out.

The sections follow the order of the guide's chapters.

### Contents

1. [The model](#the-model)
2. [Building a frame](#building-a-frame)
3. [Looking at a frame](#looking-at-a-frame)
4. [Getting columns and rows](#getting-columns-and-rows)
5. [Selecting and sorting rows](#selecting-and-sorting-rows)
6. [Editing columns](#editing-columns)
7. [The index](#the-index)
8. [Grouping rows](#grouping-rows)
9. [Combining frames](#combining-frames)
10. [Reshaping](#reshaping)
11. [Exporting](#exporting)
12. [View, copy and sharing](#view-copy-and-sharing)
13. [Read-only frames](#read-only-frames)
14. [N-D columns](#n-d-columns)

---

## The model

A frame is an ordered set of named columns. Each column is a [`CArray`](../WhatIsCArray.md), and every column has the same length `N` along axis 0, the row axis. The axes after axis 0 are free, so a column may be N-D (see [N-D columns](#n-d-columns)). `df["temp"]` returns the CArray the frame holds, not a copy, and `CAFrame.new("temp" => t)` stores `t` itself.

A frame may also have an **index**: a row-aligned array of labels kept beside the columns, not among them. The name of the row axis, `axis_name`, is `"row"` unless it is set; it is also the name of the index.

**The row count.** The columns hold the row count. A frame with no columns but an index has the index's length as its row count. A frame with neither columns nor an index has `nrow` 0, and the next column given to it sets `N` afresh, whatever its length. A frame that still has a column or an index refuses a column of another length with `ArgumentError`.

**Sub-frames are views.** A frame of some columns (`select`) holds the same column CArrays. A frame of some rows (`filter`, `head`, `tail`, a row slice) holds views of the columns. In both cases a write through the sub-frame reaches the original frame, and the other way around. [View, copy and sharing](#view-copy-and-sharing) lists what each operation shares.

### Names shared with Ruby's `Array` and `Enumerable`

A frame does not include `Enumerable`. It has no `each`, `map` or `size` (the rows are read with `each_row`, and their number with `nrow`). Some verbs have the name of a method of `Array`, `Hash` or `Enumerable` but act on the whole frame or on its columns:

| verb | on a frame | the Ruby method of the same name |
|---|---|---|
| `select(*names)` | a sub-frame of the named columns; a block raises `ArgumentError` | the elements for which the block is true |
| `filter(cond)`, `filter { \|f\| ... }` | the rows where a boolean CArray is true; the block is called once, with the frame | the same as `select` |
| `sort_by { \|f\| ... }` | the block is called once, with the frame, and returns the key CArray (or an Array of them) | the block is called once for each element |
| `drop(*names)` | the frame without the named columns; a block raises `ArgumentError` | the elements after the first `n` |
| `first`, `last` | a frame of one row: the first or the last present value of each column | the first or the last `n` elements |
| `count`, `min`, `max`, `sum` | a frame of one row: the reduction of each column; `count` counts the present cells | one value over the elements |
| `group_by(*keys)` | a `CAGroupedFrame` keyed by the named columns | a Hash keyed by the block's value |
| `append(name, col)` | adds a column | adds elements |
| `at(label)` | the row whose index label is `label` | the element at a position |
| `index` | the index of the frame, or `nil` | the position of a value |
| `join(other, on:)` | joins two frames on key columns | a String of the elements |

`df[i]`, `to_a`, `empty?` and `==` treat the frame as an Array of rows: the row at position `i` (as a Hash), an Array of the rows, whether there are no rows, and whether two frames hold the same table (see [Size, names and types](#size-names-and-types)).

---

## Building a frame

### `CAFrame.new`

- A column may be a `CArray` (kept as it is, not copied), a Ruby `Array`, or anything else that answers `to_ca`, such as a lazy view.
- A Ruby `Array` is typed by its values in the same way as [`from_records`](#caframefrom_records) types a record's values. In particular, `CATime` and `CATimedelta` elements give a `CATime` / `CATimedelta` column in the finest resolution among them. `df["x"] = [...]` and the values a group's block returns are typed in the same way.
- A column name is a non-empty String, here and in every verb that names a column. A Symbol keyword that is not one of the options (`axis_name:`, `index:`, `attrs:`, `types:`, `on_error:`) raises `TypeError` instead of becoming a column. `"index"` is an ordinary column name: `CAFrame.new("index" => col)` makes a column named `"index"`.
- Other verbs refuse a Symbol column name in the same way (`drop: a column name is a String (got :temp)`).
- A name given twice raises `ArgumentError` (`select: names "temp" more than once`). This applies to the verbs that take columns (`select`, `drop`, `group_by`, `sort_by_key`) and to those that make them (`into:`, a CSV header). Only `df["a", "a"]` returns a column twice, as `Hash#values_at` does.

### `CArray#to_frame`

- Each column is a view of the array, mask included: a write or a mask set through either one is seen by the other.
- The names must be Strings, one per column and none repeated.
- Axis 0 holds the rows and cannot be the column axis, so a 1-D array is refused. A 1-D array is given a column axis with `:_`: `a[nil, :_].to_frame("x")`.

### `CAFrame.from_records`

A column is built from the types of its non-`nil` values:

| the column's non-nil values are… | column built as |
|---|---|
| all `Integer` | `:int64` |
| `Integer` and `Float` | `:float64`, unless an `Integer` is past 2^53; then `:object` |
| `Integer`, `Float` and `Complex` | `:cmplx128` |
| strings | a text column (`CAString`) |
| `CATime::Element` / `CATimedelta::Element` | a `CATime` / `CATimedelta` column in the finest resolution among them |
| `DateTime`, booleans, `Rational`, `BigDecimal`, mixed values, or an `Integer` that `int64` cannot hold | `:object` (the values as they are) |
| numeric arrays of one shape | an N-D column (see [Making N-D columns from records](#making-n-d-columns-from-records)) |

A record with no key at all gives no column and therefore no row: the row count is held by the columns, as in `CAFrame.new`. `from_records([{}, {}])` has `nrow` 0.

### `CAFrame.read_csv`

Every option of `read_csv`, `from_csv`, `write_csv` and `to_csv` is listed in [Reading and writing CSV](CAFrameCSV.md).

---

## Looking at a frame

### Printing — `p`, `puts`, `to_table`

`to_table(precision: nil)` prints float cells as Ruby renders them, without rounding.

### How often each value occurs — `value_counts`

- `value_counts(*names)` counts every column when no name is given.
- With one column, the values are the result's index. With several, the values are the result's first columns.
- The counts are a column named `"count"`; `name:` gives another name.
- `sort:` orders the rows by `:count` (the default, the most frequent first, ties in the order the values first appear), by `:value`, or not at all (`false`).
- A row with a masked value in the counted columns is not counted.

### Checking a frame just read — `describe`

- `type` is the data type, or the Face's class for a Face column, as `data_types` gives it.
- `min`, `max`, `mean` and `stddev` are given where the column's kind has them and are `UNDEF` elsewhere: real numbers and booleans get all four; complex numbers get `mean` and `stddev` only, since they have no order; `CATime` and `CATimedelta` get all four, as times and durations; text, categorical and record columns get the counts only.
- A column with no present cell has `UNDEF` statistics.
- The index is not a column and is not summarized.
- `describe(*names)` picks the columns as [`select`](#a-frame-of-some-columns--select) picks them, so `describe(:numeric)` summarizes the number columns.

### One reduction of every column — `df.mean`, `df.max`, ...

The reductions of a grouped frame also work on the frame itself, with every row in one group. The result is a frame of one row, with no index.

- Given names, the result holds those columns. Without names, it holds every column whose type has the reduction.
- Without names, an object column with no present value (in a frame with no rows, or all `UNDEF`) is left out, except by `count`. An object column whose cells do not answer the reduction (a text cell among numbers for `sum`) is left out too. A cell "does not answer" when it raises `TypeError`, `ArgumentError`, `NoMethodError` or `RangeError`, so an object of one's own whose `+` raises one of these through its own bug is also left out. Naming the column reduces it and lets the error through.
- A column keeps its type where the reduction keeps it: the minimum of a time column is a time.
- The reductions are `sum` `mean` `min` `max` `prod` `accumulate` `median` `variance` `stddev` `variancep` `stddevp` `percentile` `quantile` (these take `min_count:` and `fill_value:`) and `first` `last` `nunique` `count` `all` `any`. All take `keep_rows:`. `percentile` takes the percentage first (`df.percentile(90, "rain")`), and `quantile` gives five columns per column (`"rain_p0"` … `"rain_p100"`).
- The values a grouped frame computes for each row also work on the frame, down all its rows: `rank_index`, `cumsum`, `cumprod`, `cummax`, `cummin`, `cumcount` and `lag` (see [Values within a group](#values-within-a-group--lag-rank_index-running-values)).
- A frame with no rows still gives one row: a sum of nothing is 0, and a mean is `UNDEF`.
- A frame's verbs take the column names first, so a verb that a column also has can read its arguments differently. `df.count("a")` counts the present cells of the column `"a"`, while `df["a"].count(v)` counts the cells equal to `v`. `df.lag("a", n: 2)` takes the step as `n:`. To use a column's own form, reduce the column.

### Size, names and types

- `shape` is `[nrow, ncol]`; the index is not counted.
- `empty?` is true when the frame has no rows.
- `df == other` is true when `other` holds the same table: the same column names in the same order, each column equal as `CArray#==` has it (data type, shape, present values, and the positions of masked cells; a NaN equals a NaN, so a frame equals its copy and the frame read back from its CSV), the same index and the same row axis name. Attributes are not compared.
- The Arrays and Hashes that `column_names`, `data_types` and `columns` return are made for each call, so changing one does not change the frame. The CArrays inside them are not copies: `columns` holds the stored columns, and `index` is the stored index.

### Attributes of the frame

`attr`, `set_attr`, `set_attrs`, `delete_attr`, `attrs`, `attrs_symkey` and `has_attr?` follow the rules of the same methods on a CArray: a Symbol or String key, stored as a String, and a JSON-compatible value, stored as a frozen copy. A [read-only frame](#read-only-frames) refuses to change them.

`set_column_attrs`:

- sets attributes on the columns it names, or on every column when it names none; given no attributes, it sets each column's own name as the attribute `"name"`;
- takes the attributes as keywords, as a Hash given last, or both; an empty Hash sets nothing;
- keeps a column's other attributes, skips the index (which is not a column), and returns the frame;
- checks every name, key and value before anything is written;
- works on a frozen or protected frame, since the attributes belong to the columns; a frozen column refuses them, and then no column is changed.

Frames made by `select`, `rename`, `append`, `drop`, `paste` and `dup` share their column arrays, so an attribute set through one of them lands on the shared array and every frame sharing the column sees it. A name is different: it is what this frame calls the column. So the name is not set on the shared array. The column is replaced in this frame by a view of it (`refer`: the same data, Face and mask), and the name goes on the view; the array's other attributes still show through the view. Each frame shows its own name, and a frame that has named nothing shows no name. Giving names replaces columns, so a frozen frame refuses it with `FrozenError`, except when every column named is already the frame's own named view. The array a column was made from (the one passed to `CAFrame.new`, for example) carries no name.

A frame made from this one takes its attributes when it holds the same table:

- a selection of rows: `df[rows]`, `filter`, `head`, `tail`, `sort_by`, `sort_by_key`, `join(how: :semi / :anti)`, and a group's `filter`;
- a change of columns: `select`, `append`, `drop`, `rename`, `split_column`, `contrast_columns`, `stack_columns`, `unstack_column`;
- `copy`, `dup` and `clone`.

A frame computed from it starts with no attributes: a summary (`describe`, `verify`, grouped reductions, `aggregate`, `resample`, a window's reductions, `lag`), a combination (`join`, `join_asof`, `align`, `paste`, `CAFrame.meld` / `concatenate` / `stack`, `unstack`) or a reshape (`pivot`, `melt`, `stack_rows`, `unstack_rows`). Each frame has its own set: setting an attribute on a frame made from this one does not change this one.

---

## Getting columns and rows

### Columns by name

- A key list that mixes Strings and other types raises `ArgumentError`.
- A Ruby Array is not a key of `df[]`: `df[["a", "b"]]` raises `ArgumentError`. Use `df["a", "b"]` for the columns or `df.select("a", "b")` for a frame.

### One row as a Hash

- When the frame has an index, the row Hash includes it under the row axis name.
- A position out of range raises `IndexError`.

### Rows as a sub-frame

- A Range selects positions only. Its endpoints must be integers; any other Range raises.
- A masked cell of an integer row selector selects no row but keeps its place: the sub-frame has a row there whose cells, index included, are all masked. A masked cell of a boolean selector selects no row and adds none.

### First and last rows — `head`, `tail`

`n` larger than `nrow` gives the whole frame, `n` of 0 gives a frame with no rows, and a negative `n` raises `ArgumentError`.

### One row by its label — `at`

- The label is matched exactly, so any index type works: numbers, strings and other objects, times, categoricals. `at(Float::NAN)` finds a NaN label, such as the one `group_by` gives the rows whose key is NaN.
- A numeric index is looked up with a number. A String, `true` or `false` raises `ArgumentError`; a label read from text is converted first (`at(Float(s))`).
- In a numeric index, the label is read in the index's type: `at(0.1)` on a `float32` index finds the `float32` cell nearest 0.1, as writing `0.1` into that column would store it.
- In an object index, `at` compares labels with Ruby's `==`, so `at(1.0)` finds a label `1`. `join`, `align` and `group_by` compare object keys with `eql?`, so there `1` and `1.0` are different keys. Casting the column to a numeric type makes the two agree.
- `at(UNDEF)` raises `ArgumentError`. A row whose index cell is masked has no label, so `at` cannot reach it; two undefined labels are not the same label.

### A frame of some columns — `select`

- `select` takes an Array of names (`select(["a", "b"])`), as every verb that takes names in this way does.
- A Symbol picks the columns of a kind:
  - `:numeric` — integers, floats and complex numbers, as `CArray#numeric?` says;
  - `:float`, `:integer`, `:complex` — of any width, as `float?`, `integer?` and `complex?` say; `:integer` includes the unsigned types;
  - `:string` — `CAString`, `CAConstString`, `CAFixlenString`, and an object column whose present cells are all Strings;
  - `:time` (`CATime`), `:timedelta` (`CATimedelta`), `:categorical`;
  - a data type as `cast` names it (`:float64`, `:int32`, `:boolean`, …). A Face column is not counted as its storage type.
- Kinds, names, Ranges of names and Regexps can be mixed in one call. `drop`, `transform`, `describe` and `unmask` take the same forms.

---

## Selecting and sorting rows

### `filter` — rows matching a condition

`filter` takes either a selector or a block, not both; both together raise `ArgumentError`. `df.filter(mask)` selects the same rows as `df[mask]`.

### Checking rows against rules — `verify`

- A rule is a name and anything that responds to `call`. It receives the frame and returns a boolean `CArray` with one entry per row on its first axis.
- The result has this frame's index and row axis name. A rule may not take the name of the row axis when the frame has an index.
- A verdict column is the array the rule returned. A rule that returns a column of the frame itself (`->(f) { f["ok"] }`) shares it with the frame, so writing the verdict writes the column; `f["ok"].copy` keeps them apart.
- A rule over an N-D column may answer per cell, in the column's shape; `.all(axis: 1)` then gives one verdict per row.
- A rule that returns anything but a boolean `CArray` with this frame's number of rows raises `ArgumentError` naming the rule. An error raised inside a rule passes through.

### `sort_by_key` — reorder rows by key columns

- Each key is a column name, the index's axis name, or a `[name, :asc | :desc]` pair. `descending: true` applies to the keys given as bare names; a pair keeps its own direction.
- NaN comes after the numbers in both ascending and descending order, and before the masked cells when `masked_position:` is `:last`. To place NaN with the masked cells, mask it first (`df["temp"][:is_nan] = UNDEF`).
- A complex column cannot be a key (`CArray::DataTypeError`); sort by a part of it with `sort_by`, for example `df.sort_by { |f| f["z"].abs }`.
- In `nlargest` and `nsmallest`, several keys break ties in turn.

### `sort_by` — sort by a computed key

`sort_by` takes `masked_position:` as `sort_by_key` does.

### Repeated rows — `is_duplicate`

- Values compare as `group_by` compares keys: NaN is one value, and `-0.0` and `0.0` are one value.
- The index is compared only when it is named, by the row axis name.
- An N-D column cannot be compared and raises `ArgumentError`; compare one of its components.

---

## Editing columns

### Adding, removing and renaming columns

- **`append(name, col)`** replaces an existing column of that name in its place. With `before:` or `after:`, an existing column of that name is moved there. The column's length must be `N`. Only a frame with no columns and no index takes `N` from the appended column; a frame of zero rows that still has a column or an index requires length 0.
- **`rename`** with a block gives each column its new name from its old one (`df.rename { |name| name.upcase }`); the block is given the index's name too. Names may be exchanged (`rename("a" => "b", "b" => "a")`). Two columns, or a column and the index, ending up with one name raise `ArgumentError`.

**`df["name"] = value`** acts on this frame only:

- `df["c"] = col` binds the name to `col`, whose length must equal `nrow`. A frame with no columns and no index takes `nrow` from the first column assigned.
- `df["c"] = v` with a single value that is not a column (a number, a String, a time) gives a column holding `v` on every row, typed as a record's value is (see [`from_records`](#caframefrom_records)). On a frame with zero rows that has a column or an index, the result is a column of length 0. A frame with no columns and no index has no row count to repeat the value on, and raises `ArgumentError`.
- `df["c"] = nil` removes the column; `df["c"] = UNDEF` masks every cell of the stored column in place.
- A `CAFrame` on the right-hand side raises `ArgumentError`.
- When the frame has an index, its axis name is not a column name: assigning to it raises and points at `set_index` / `reset_index`.

### The same computation on several columns — `transform`

- The result keeps the names, the index and the frame's attributes.
- The block returns a CArray or an Array of one value per row. An Array is typed by its values; the empty Array of a frame with no rows keeps the type of the column it was given. A single value raises `ArgumentError`.
- What the block returns becomes the column as it is, so a view stays a view and a write to a cell reaches what it was made from. A lazy expression is evaluated.
- All the blocks run before the frame is built, so a refusal leaves no half-made frame.

### Changing a column's type

**`cast`**, by source and target:

- **Text to a number.** A text column (object, `CArray.string`, `CArray.const_string`) is read as decimal numbers; `nan` and `inf` are read for float targets. An integer target decides from the digits whether a value is an integer, so a long integer is not rounded.
- **A Ruby number in an object column** follows the same rule: an Integer that fits, or a Float, Rational or BigDecimal with no fractional part, is kept; `2.5` becomes `UNDEF` for an integer target rather than being truncated, so `"2.5"` and `2.5` in one column agree.
- **Text to `:time`** parses as [`parse_time`](#text--parse_time) without a format does.
- **Text to `:timedelta`** reads the text `to_csv` writes for a `CATimedelta` column: an integer and its unit (`"194400s"`, `"-2h"`, `"3M"`), or `"3 @ 10 m"` for a unit of several ticks. Cells written in different units are brought to the finest of them. A column that mixes calendar units (`Y`, `M`) with fixed-length ones is refused, since they have no common unit. `:timedelta` is never inferred; it must be named.
- **To `:string`.** A text column stays as it is, and an object column of Strings becomes a `CAString`. A number or time column raises `CArray::DataTypeError`; numbers are written as text with `format`.
- **A number to a number**, and other targets, go through `to_type`.

**`promote`**:

- Without an argument, the type is the one `CArray.result_type` picks, the same type [`to_ca`](#a-matrix--to_ca) reads the columns at. A frame already of one type is returned with its columns unchanged.
- With an argument, the type must be a widening for every column. A narrowing target raises and points at `cast`. `:object` is the widest type and is always accepted.

**Face columns.** A Face column (`CATime`, `CACategorical`, `CAConstString`) decides its own conversions under `cast` and `promote`. `:object` gives its surface values (labels, not codes; `CATime::Element`, not serials). A numeric target gives what the Face declares in `#to_numeric`; a Face that declares nothing raises. The widening rule of `promote` applies to plain columns only.

### Finding the types — `infer_types`

- Only text columns are examined: object columns, `CAString` and `CAConstString`. A column that already has another type is not listed.
- An object column's cells are read as their text, so Ruby numbers there (`[1, 2]`, or `1` beside `"2"`) are typed as their text would be.
- A column is listed only when every present cell reads as one type, tried in this order: a number (`:int64` when every value is an integer that fits in int64, otherwise `:float64`); `:boolean`; `:time`, in the finest unit the text shows.
- Blank, `nil` and masked cells take no part. A column with no present cell is not listed.

### Splitting a text column — `split_column`

- A masked cell is `UNDEF` in every new column.
- `sep` is a String or a Regexp, as in `String#split`. A Regexp with a capturing group adds the captured pieces as fields, so groups are written as `(?:...)`.
- The new columns are `CAString`.
- Only a 1-D text column can be split. `into:` takes two or more distinct names, none of them an existing column; otherwise `ArgumentError`.

### Numeric columns from a categorical — `contrast_columns`

- The new columns are named after the old column and the label (`"weather_rain"`); `into:` gives the names instead.
- The new columns are int8. A masked cell is `UNDEF` in every new column.
- Only a 1-D column can be expanded. A new name that is already a column raises `ArgumentError`; name the columns with `into:`.

### Time columns

#### Text — `parse_time`

`parse_time(name, format = nil, unit: nil, on_error: :mask)` parses an object `CArray` of Strings, a `CAString`, a `CAConstString` or a `CAFixlenString`. Any other column raises.

**Without a format**, only text written year first is read:

- the date as `YYYY-M-D` or `YYYY/M/D` (month and day with or without a leading zero);
- optionally a time of day after `T` or a space: `h:mm`, `:ss`, a fraction of up to nine digits, or after `T` the hour alone as `hh`;
- optionally a zone: `Z`, `+09:00`, `+0900`, `+09`. A time without a zone is UTC.

**`:infer`** takes the candidate formats from the first present cell (see [Formats `:infer` recognizes](#formats-infer-recognizes)), and each later cell drops the candidates it does not fit. It raises `CAFrame::UnreadableColumn` when no candidate fits the first cell, when none is left, or when a cell does not fit the chosen format, whatever `on_error:` says. It raises `CAFrame::AmbiguousTimeFormat` when more than one candidate is left at the end; `formats` lists them.

**The unit.** With a format, the unit is the finest field the format writes (`"%d/%m/%Y"` gives `:D`, `"%d/%m/%Y %H:%M"` gives `:s`, `%L` gives `:ms`). `unit:` takes the spellings `CArray.time` takes (`:s`, `"10 minutes"`, a `CATime::Resolution`). The inferred unit is the finest that any cell shows, so one cell with nanoseconds puts the whole column in `:ns`, which spans only the years 1677 to 2262. A date outside that span raises `RangeError` naming the column and the cell, under every `on_error:`, rather than becoming `UNDEF`; a coarser `unit:` (`unit: :us`) avoids it.

**Hour 24** is read only as `24:00:00`, the end of the day (the next midnight); `24:30` does not parse.

#### Formats `:infer` recognizes

- Dates day-first or month-first, separated by `/`, `-` or `.`, with four- or two-digit years.
- Month names, as in `Jan 2, 2024` or `2 Jan 2024`.
- `YYYYMMDD`.
- Each with an optional time (`h:mm`, `h:mm:ss`, a fraction of a second, or `AM` / `PM`) and an optional zone (`+0900`, `+09:00`, `+09`, `Z`, `UTC` or `GMT`).
- Japanese dates `2024年1月2日`, with an optional `3時4分`, `3時4分5秒` or `3:04` time.

A zone named after a place (`JST`, `CST`) is not a candidate, since some of those names mean different offsets in different places.

#### Counts since an origin — `to_time`

`to_time(name, grid = nil, unit: :s, origin: nil)`:

- `origin` takes a String, a `Time`, a `Date` or a time element. An Integer raises `TypeError`.
- A float column is accepted only when every value is whole; a fractional value raises `CAFrame::UnreadableColumn` (a finer `unit:` is the remedy). A non-numeric column raises.
- A `CATime::Grid` carries the unit and the origin as one value and is passed as `unit:` with no `origin:` beside it, so a netCDF `units` attribute (`CATime::Grid.parse("hours since 1990-01-01")`) goes in directly. The keyword `origin:` is read on the `unit` grid, so `unit: :D, origin: "1980-01-01 12:00"` drops the 12:00; `CATime::Grid.parse("days since 1980-01-01 12:00")` keeps it.

### Masking and filling cells

**`unmask`** takes these forms:

```ruby
df.unmask(method: { "temp" => :linear, "rain" => :forward })   # a method per column
df.unmask("temp" => 0.0, "rain" => 0.0)                       # a value per column
```

- The columns before the value or `method:` are given as `select` takes them (`df.unmask(:numeric, 0.0)`). With no column named, every column that has a masked cell is filled.
- Every named column is checked before any is filled.
- A `CAGroupedFrame`'s `unmask` takes the same forms and leaves the key columns out.
- `:forward` and `:backward` work for any column type.
- `:linear` interpolates against the index when one is set, and against the row position otherwise. The index need not be in order: the present values are read as one series in the order of the index, as `windows(on:)` and `join_asof` read it. Present values at the same index keep their row order. A row whose index is masked, NaN or infinite has no place on the line: its value is not used, and a missing value there stays missing. An index that is neither numeric nor a time raises `ArgumentError`; to interpolate by position in that case, use the column's own `unmask(method: :linear)`. A column with fewer than two present cells is left unchanged.
- A categorical column's codes are read-only, so `mask` and `unmask` raise on one. `strip_mask`, or binding a new column, fills it instead.

**`strip_mask`**:

- A positional value is a value, even when it is a Symbol.
- A column named in a Hash is filled whatever it holds. A column that cannot take its value raises, naming the column.
- The filled columns are new arrays; the other columns are this frame's own, shared as `select` shares them. The index is not filled.

### Masking, deleting and splicing rows

`df[sel] =` with a row selector acts on rows: `UNDEF` masks the rows across every column, `nil` deletes them, and a `CAFrame` splices its rows in their place.

- `sel` is classified as a key for a 1-D column is ([Indexer decision tree](Indexer_decision_tree.md)): a slice (`Range` / `ArithmeticSequence`), a boolean `CArray`, an integer `CArray`, or an `Integer`. A Ruby `Array` raises `ArgumentError`; rows 0 and 2 are written `df[CA_INT64([0, 2])]`.
- Masking and deleting accept any of these forms; they are passed on to the column's indexer, so their errors are CArray's.
- A splice needs a contiguous span, so it takes an `Integer` or a slice with step 1; a strided or scattered selector raises.
- `= UNDEF` keeps the shape and the index, so the masked rows keep their labels.
- `= nil` keeps the remaining rows in order and shrinks the index with them.
- `= other`: `other` may have any number of rows. When the frame has an index, `other` must have one too, and the indexes are woven together. Each column, and the index, keeps this frame's attributes; those of `other` are not taken.

`drop_masked`: a masked cell of an N-D column counts for its row; the index counts only when it is named by the row axis name.

**Shared storage after a delete or a splice.**

- `= nil` rebinds each column to a row-gather view of its former self (`col[keep]`). The remaining rows still share storage with the original columns: a write through the frame after the delete reaches a column taken out before it, and the other way around. The original full-length buffers stay alive behind the views; `copy` frees them.
- `= other` rebuilds each column with `CArray.meld` of three pieces: a view of the rows before the span, a snapshot of `other`'s column, and a view of the rows after it. The spliced rows are independent of `other`, even when `other` has as many rows as the span. The rows outside the span still share storage with the original columns, as with `= nil`. A column taken out before the splice keeps its own length and its own values in the replaced span.

---

## The index

- Where a verb takes columns to read or change — `df[...]`, `select`, `drop`, `melt(id:)`, `unmask`, `cast`, the reductions — the index's name raises `KeyError` and points at `df.index`. Where a verb takes a key — `group_by`, `sort_by_key`, `join(on:)`, `pivot(index:)`, `resample`, `windows(on:)` — the index's name names the index.
- While the frame has an index, its axis name cannot also be a column name. Building such a frame, or `append` of a column with that name, raises `ArgumentError`.
- `reset_index` restores the axis name the frame had before `set_index`. A frame built with an index (`CAFrame.new(..., index:)`) had no earlier name, so `reset_index` leaves the default `"row"`. A frame derived from such a frame (a row slice, `filter`, `copy`) behaves the same way.

### A frame with only an index

A frame with an index and no columns has the index's length as `nrow`. `at`, `filter`, `head`, `sort_by_key`, `align`, `copy`, `to_csv` and `to_records` carry the index as they would carry a column. `to_ca` raises, having no column to stack. Such a frame refuses a column of another length (`column "b" has axis-0 length 99, expected 3`); see [The model](#the-model) for a frame with neither columns nor an index.

---

## Grouping rows

### Keys and groups

- With a single key, the result's index keeps the key's data type and Face.
- With a composite key, each key is a column of the result, before the reduced columns, keeping its data type and Face. A `CArray` key among several is named by its position: `key0`, `key1`, ….
- A result column (an `aggregate` or `table` name) with a key's name raises `ArgumentError`.
- Keys are compared as values: all NaN keys are one group, and `-0.0` and `0.0` are one group. A composite key compares each of its columns in the same way.
- A frame whose number of rows has changed since `group_by` was called (a splice or a deletion with `df[rows] =`) has rows the grouping does not know, so every verb of the grouping raises `ArgumentError` until the frame is grouped again.

### The same reduction for every column

- A boolean column has `sum`, `mean`, `min` and `max`. A time column has `median` and `stddev` (a duration) but no `sum`, `variance` or `prod`.
- A named column whose type lacks the reduction raises `CArray::DataTypeError`, as the transforms below and the windowed reductions do.
- `first`, `last`, `nunique`, `count`, `all` and `any` take no `min_count:` or `fill_value:`.
- One `fill_value` goes to every reduced column and must suit each one (a number into a string column raises). A Hash gives a value per column and leaves the columns it does not name as they are: `min(fill_value: { "temp" => -99.0, "note" => "-" })`.

### `aggregate`

- With a block, a value that is not a `CArray` with one value per group along its first axis raises `ArgumentError`.
- Giving both a spec and a block raises `ArgumentError`.

### `table`

- The values the block returns, and those a Proc reduction of `aggregate` returns, are typed as `from_records` types a record's values. Arrays become an N-D column only when every group gives one of the same shape; a list whose length varies from group to group is an `object` column.
- The columns are the names any group's Hash has, in the order they first appear. A group whose Hash lacks a name is `UNDEF` in that column.
- With no group, or with every value `UNDEF`, a column has no value to be typed by and is an object column. A Symbol reduction (`:mean`) keeps the column's type.

### Going through the groups — `each`, `group_sizes`

- `each` yields each group's label (an Array of the key values for several keys) and its rows as a sub-frame sharing the frame's columns, in the order of `labels`. Without a block it returns an Enumerator.
- `group_sizes(name: ...)` names the column other than `"size"`, for a frame with a key of that name.
- A row whose key is masked is in no group, so neither `each` nor `group_sizes` sees it.

### One column — the group iterator

- `grp[array]` takes any `CArray` with one entry per row, matched to the rows by position, as a `CArray` key of `group_by` is. An array whose first axis is not the rows raises `ArgumentError`.
- An N-D array is grouped along its first axis; `axis: 0` given to its reductions keeps the trailing shape.

### Keeping the rows — `keep_rows:`

- The columns and their types are those of the same call without `keep_rows:`. An N-D column keeps its trailing shape.
- Given one name, the result is that column's `CArray`; given several, a frame of them on the frame's rows and index.
- `keep_rows:` works for `resample`: each row gets the result of its time bin.

### Values within a group — `lag`, `rank_index`, running values

- `lag(before: d)` / `lag(after: d)` gives each row the value of its group's row whose key is exactly `d` earlier / later, and `UNDEF` where there is none.
- Given one name, these give the `CArray`; given several, a frame of those columns on the frame's rows and index; without names, a frame of every column whose type has the operation, the keys left out. A key column named to them raises: within a group the key is one value.
- **A lag by a distance.** The key is the index, or the column `on:` names: a time (the distance is a duration, `"1 hour"` or a `CATimedelta` value), a duration, or a number. The key must match exactly. The rows need not be in time order. A key that repeats within a group raises. A row whose key is masked, NaN or infinite gets `UNDEF`. A time is moved on the finer of its unit and the distance's unit. `n:` and a distance together raise `ArgumentError`.
- `CAFrame#lag` takes the same arguments without groups.
- `lag` gives new arrays in every form. Its result shows the column's attributes, as `CArray#lag` does; `rank_index` and the running values show none.
- **`grp.unmask`** fills within each group and never across into another group. A row whose key is masked is left as it is. `:linear` interpolates between the group's present values against the index (against the row position within the group when there is no index), reading each group in the order of the index. A constant fills every masked cell.
- An N-D column runs along the rows, keeping its trailing shape. A row whose key is masked gets `UNDEF`. These verbs work for `resample` too, within each time bin.

### The largest rows of each group — `nlargest`, `nsmallest`

The result is a sub-frame: the groups in the order of `labels`, each group's rows ordered as `CAFrame#nlargest` orders them. A group with fewer than `n` rows gives all of them. A row whose group key is masked is in no group.

### Keeping whole groups — `filter`

- A group whose value is `UNDEF` is not kept, and neither is a row whose key is masked.
- The result is a frame, not a grouping. `to_frame` on a grouped frame gives all of its rows as a frame, which shares the cells but not the set of columns.

### Time bins — `resample`

- The result's index is in the time column's unit (a month bin of a day column is labelled `2024-01-01`), and its row axis is named after the time column.
- With `by:` and `keep_empty: true`, every group has every bin from the first to the last bin of the whole frame. A row whose `by:` value is masked belongs to no group.
- A row whose time is masked belongs to no bin.

### Windows bounded by a key — `windows`

- `exclude:` leaves out the lower end (the default), the upper end, both or neither.
- A row whose key is masked, NaN or infinite is in no window and has no window; its answers are `UNDEF`.
- `first_key` / `last_key` give the keys each window really starts and ends at.
- One name gives that column's `CArray` on the rows; several give a frame on the frame's rows and index. The reductions are those of a group, `percentile` and `quantile` among them (`w.percentile(90, "rain")`).
- With `at:`, every answer is one per point, and a reduction is a frame with a row per point, the points as its index and the `on:` column's name as its row axis name. A window with no row answers as an empty reduction does. `at:` and `by:` together raise `ArgumentError`.

The reductions and checks are those of `CArray#windows(on:)`; see [CAKeyWindowIterator](CAKeyWindowIterator.md).

---

## Combining frames

### `join` — match rows by key

- With `on:` given as a Hash, a column of the other frame with the same name as this frame's key gets the right suffix.
- A column of the other frame named as this frame's row axis collides with the index, which keeps its name; only that column takes the right suffix.

The rows of the result and their order:

| `how:` | rows | order | a row only on the right |
|---|---|---|---|
| `:left` (default) | the pairs, and each unmatched left row | left rows, each one's matches in right order | — |
| `:inner` | the pairs | left rows, each one's matches in right order | — |
| `:outer` | the pairs, each unmatched left row, each unmatched right row | as `:left`, then the unmatched right rows | its index is masked |
| `:right` | the pairs, and each unmatched right row | right rows, each one's matches in left order | its index is masked |

When a left row matches several right rows under `:left`, it repeats, and the left columns are views of this frame's columns picked by row.

**`view: :full`.**

- A hole has no cell to write, so `unmask` leaves it masked. `strip_mask` gives new columns with every hole filled, connected to neither frame.
- The key column of an `:outer` join holds the left key on the left rows and the right key on the right-only rows, welded as `CArray.meld` welds them. Both keys must be of one kind: the same type and, for a Face, the same state (time unit, categorical labels). Otherwise `view: :full` raises `ArgumentError`, whether or not the join has a right-only row. A `CAConstString` key cannot be welded at all.

**`:semi` and `:anti`.** Passing `suffixes:` raises `ArgumentError`. A row with a masked key matches nothing, so `:semi` leaves it out and `:anti` keeps it. The result is a sub-frame of this frame; its columns and index are views of the selected rows.

**How keys are compared.**

- An integer key beside a float key is read as the float. A key holding an integer past 2^53 for `float64` (2^24 for `float32`) is refused with `ArgumentError`, even when the float happens to hold that integer (such as 2^60), so whether a key is refused depends on its size alone. `concatenate`, `stack` and `stack_columns` refuse in the same way.
- A negative signed value never matches a large unsigned one.
- Time keys in different units: the result's key column is the left key for `:left` and `:inner`, the right key for `:right`, and in the finer of the two units for `:outer`.
- A time key against a column of `Time`, `Date` or date-string values (an object or string column) reads those values as instants.
- Text held in different ways (fixed-width strings of different widths, a `CAConstString` or a categorical column against a plain text column) is compared by its strings.
- The key column of an `:outer` join shows the attributes the two key columns have alike; a `:left` or `:inner` join's key shows the left key's, and a `:right` join's the right key's. It keeps a type both sides share: a categorical key stays categorical, with the left's labels followed by the right's new ones, and a `CAConstString` or `CAString` key stays one. Keys of two different kinds, or a Face key against a plain array, give an object column, whichever frame is the receiver.
- An object key compares Ruby objects with `eql?`, and a time key refuses plain integers.
- A key may be the index, by the row axis name, on either side. An unmatched right row of an `:outer` or `:right` join takes its label from the right, as a key column takes its value.

### `join_asof` — the nearest key

- `by:` takes one name or an Array. A row with a masked `by:` cell matches nothing.
- `tol:` is the same kind of quantity as the key: a number for a numeric key; for a time key, a duration (a String in the spellings `CArray.time(unit:)` takes, or a `CATimedelta` value). A bare number for a time key raises `ArgumentError`, since its length would depend on the unit the column is stored in.
- When several rows of the other frame share a key, `:floor` takes the last of them and `:ceil` the first; `:round` takes the first on an exact match, and otherwise does what `:floor` or `:ceil` does on its nearer side.
- A masked or NaN key in either frame matches nothing. Keys of different types or units are compared as `join` compares them, except that an object key is placed by `<=>`, so `2` sits at `2.0`.
- `on:` names a column or the index (by the row axis name) in each frame. `on:` and `by:` take a Hash for keys named differently, as `join`'s `on:` does.
- The result shares this frame's columns and index; the other frame's columns are gathered into new arrays. `view: :full` makes them views, as for `join`.

### `align` — conform to a reference key set

- `key` is a column name or the index's axis name.
- When a key value appears more than once in the frame, the first row with it is taken.
- `reference` is a `CArray` or a Ruby `Array`, matched against the key by value, as `join` compares keys.
- A Ruby `Array` is read as values of the key's kind, so the key keeps its kind in the result: `[1, 2.5]` against a float key gives float keys, and `[Time.utc(2024, 1, 2), "2024-01-03"]` against a time key gives times. A text or categorical key (`CAString`, `CAFixlenString`, `CAConstString`, `CACategorical`) keeps its class. A categorical key keeps its labels and gains the new values as labels. For a `CAString`, `CAFixlenString` or `CAConstString` key, a value that is not a String raises `TypeError`; `nil` gives a masked key.
- The key column (or the index) of the result is a copy of `reference` with the key's attributes: a later write to `reference` does not reach the result, and the result's attributes are not written onto `reference`.

### `CAFrame.meld` / `CAFrame.concatenate` — rows after rows

- Columns are matched by name, in the first frame's order. Every frame must have the same set of column names, or `ArgumentError` is raised.
- The index is joined as the columns are when every frame has one; their axis names must agree. If no frame has one, the result has none. A mix raises.
- `CAFrame.meld(df)` returns a view sharing `df`'s columns, and `CAFrame.concatenate(df)` an independent copy.
- A frame with no rows takes no part in the data types: a header-only CSV reads as text columns, and joined to a typed frame it neither makes `meld` refuse nor changes `concatenate`'s column types. It still needs the same columns, and an index exactly when the others have one.

### `paste` — columns side by side

This frame's index is kept; `other`'s index, if any, is not carried. The result is a new frame.

---

## Reshaping

### `pivot` — long to wide

- `index:` may name the frame's index as well as a column.
- Both keys are sorted ascending, NaN last. The `index` key names the result's row axis. The `columns` key values become column names through `to_s`. A key whose values cannot be put in order (`nil` beside numbers, numbers beside strings) raises `ArgumentError`.
- A row whose `index` or `columns` key is masked belongs to no cell.
- A Face column stays that Face, and so does a Face index.
- With an Array of value columns, all of the first value's columns come before the next value's. Two output columns that would share a name raise.
- With `aggregate:`, masked values are left out of the reduction, so a pair whose values are all masked is `UNDEF`.

### `pivot_grid`

Axis 0 follows the `index` key and axis 1 the `columns` key. Missing pairs, masked keys, repeats and `aggregate:` behave as in `pivot`. The grid keeps the value column's data type, Face included. It takes one value column.

### `melt` — wide to long

- The column naming each row's source is a text column (`CAString`).
- When the frame has an index, it is carried as an id column named after the row axis.
- Value columns of different number types meet at a type that holds every value of each column's type: an `int8` and a `uint8` column at `int16`, an `int32` and a `float64` column at `float64`. Each part is a converting view of its own column, so the result is still a view; a write reaches the column under that column's own type (a `7.5` written into an integer column's part becomes `7`). The type is decided by the column types, not by the values they hold. A mixture that no type holds (an `int64` beside a `float64`, an `int64` beside a `uint64`) raises `ArgumentError`, as do numbers with text or with a time.
- `melt` followed by `pivot` on the same keys gives the id column back as the index, and the value columns in ascending order of their names.

---

## Exporting

### Ruby records — `to_records`

Beyond what the guide lists, a round trip through `from_records(df.to_records)` turns a `float32` column into `float64` and a boolean column into an object column of `true` / `false`. A frame with no rows gives `[]`, which has no column names in it.

### Rows as Arrays — `to_a`

A cell is what the column's own `to_a` gives: a masked cell is `UNDEF`, a time column's cell is its element, and an N-D column's cell is an Array.

**`nil` and `UNDEF` on the way out.** In memory a masked cell is `UNDEF`, and an object column can also hold a Ruby `nil` as a value. Neither `to_records` nor `to_csv` keeps the two apart: both write either one as missing, and both read missing back as `UNDEF`. So a `nil` held as a value in an object column comes back masked.

### CSV — `write_csv` / `to_csv`

`write_csv` returns the frame. Every column must be 1-D. The options are listed in [Reading and writing CSV](CAFrameCSV.md#writing-csv-write_csv--to_csv).

### A matrix — `to_ca`

- `to_ca(writable: true)` raises when a column is read-only or is read at a promoted type, since a write there would not reach the stored value.
- `CArray.tabulate(df.columns)` builds an independent matrix directly.

---

## View, copy and sharing

The guide lists which operations share cells. These rules are not in its lists:

- `df.unstack(axis:)` returns frames whose columns are views of this frame's columns.
- `df.stack_rows(by:, on:)` (with `on:`) returns a new frame that shares nothing; without `on:` it is a view.
- `df.lag(...)` and `grouped.lag(...)` share nothing in every form.
- `df.dup` and `df.clone` share every column and the index; adding or dropping a column name affects only the new frame.
- `df.protect` makes the frame read-only; the arrays it was built from stay writable.

---

## Read-only frames

- `freeze` and `protect` change the frame and return it.
- A frame with `protect` refuses a write of `UNDEF` through a column as well: a mask is a cell.
- Setting an attribute on a column (`df["temp"].set_attr(...)`) works even with `protect`, which guards the values, not the metadata.
- `protect` replaces each column, and the index, with a read-only view of itself. `df["temp"]` returns the read-only view, not the array the frame was built from. A column that is already read-only (a categorical, a `CAConstString`) is kept as it is.
- Frames derived from a protected frame by views (`select`, `filter`, a row slice) refuse cell writes too; they are not frozen.
- `dup` is not frozen and therefore not protected, though its columns are the same read-only views. `clone` keeps both.
- A frame already frozen with `freeze` cannot be protected afterwards, since its columns can no longer be replaced: `protect` raises `FrozenError`.

---

## N-D columns

### Making N-D columns from records

In `from_records`, an array cell of one shape across every record becomes one N-D column; a nested cell `[[1, 2], [3, 4]]` gives an `(N, 2, 2)` column. Cells of different shapes, nesting that is not rectangular, or non-numeric elements give an object column; so do cells with no value at all (every element `nil`, or empty arrays).

### From columns side by side — `stack_columns` / `unstack_column`

**Choosing the columns.**

- A Range means this frame's columns from the first name to the last, in the frame's order (not the names Ruby would count between the two); `...` leaves the last one out.
- An Array is taken in its own order. A Regexp matches in the frame's order.
- A name that is not a column, a Range that runs backwards, or a column named twice raises.

**`stack_columns`:**

- `into:` is the new column's name, a String. The new column takes the place of the first of the stacked columns; the others leave the returned frame.
- `shape:` arranges the columns in row-major order (the last axis runs fastest) and must hold exactly as many as there are. Without it the columns make one axis.
- Columns of different data types are read at a common type. Stacked columns that are themselves N-D keep their axes after the new ones.
- The new column has no attributes of its own, and `unstack_column` does not give the stacked columns theirs back.

**`unstack_column`:**

- It puts one column per position in the N-D column's place, in row-major order, as views.
- Without `into:` the columns are named `"temp_0"`, or `"temp_6_2"` with two axes.
- When `into:` names as many columns as the first axis after the row axis is long, the column is split along that axis only, and each new column keeps the axes after it: a `(n, 2, 3)` column with two names gives two `(n, 3)` columns.
- A column whose axes hold no position (an `(n, 0)` column) raises.

### From rows of a group — `stack_rows` / `unstack_rows`

- `by:` takes keys as `group_by` does: column names, or a CArray of one value per row. A computed key folds consecutive rows: `h.stack_rows(by: h["time"].floor(unit: :D))` makes an hourly series one row per day. Every row needs a key.
- The frame's own index, if it has one, is stacked as a column named after the row axis. A frame with no column besides the key, and no index, raises `ArgumentError`.
- Without `on:`, every group must have the same number of rows, or `stack_rows` raises; the result is a view. With `on:`, position k is the k-th value of that column in the order it first appears in the frame; a group with no row for a value gets `UNDEF` there, a group with two rows for one value raises, and the `on:` column is stacked too, with the same values in every row. The result is a new frame.
- `unstack_rows` spreads every N-D column along its first axis after the row axis, repeating the other columns and the index once per position; the N-D columns must agree on that length. The index stays the index.
- An N-D column the frame had before `stack_rows` (a wind vector `(N, 2)`) is `(groups, rows, 2)` after it and spreads back to `(N, 2)`. On a frame that was never stacked, `unstack_rows` spreads such a column's components into rows.

### Layers — `CAFrame.stack` / `unstack`

- `axis:` counts a column's own axes, 0 being the row axis, so it starts at 1 and defaults to 1. The layer axis comes at the same place in every column (`v:float64[2]` becomes `float64[3, 2]`). Axis 0 raises `ArgumentError` (rows are joined by `meld` / `concatenate`), and so does a negative axis, which would name a different axis in columns with different numbers of axes.
- Every frame must have the same columns, the same number of rows, and the same index by value under the same axis name (or none). The result takes the first frame's index.
- Each column of the result is a `CAStack` over the frames' columns. A column whose data type differs between the frames is read at a common type.
- `group_by` refuses a stacked column as a key; group by a component (`s.group_by(s["station"][nil, 0])`).
- `unstack(axis:)` gives one frame per position on that axis, each with this frame's index. Every column must have the axis with the same length; a column without it raises `ArgumentError`.

### How each operation treats N-D columns

| operation | with an N-D column |
|---|---|
| row selection (`df[...]`, `filter`, `head`, `sort_by_key`, …) | the axes after the row axis are carried along |
| `df[i]` / `each_row` | the cell is a view of that row's slice; writing it reaches the frame |
| `filter` | the condition must be one value per row; an N-D condition raises |
| `verify` | a rule may answer per cell in the column's shape |
| `sort_by_key` / `sort_by` | a key must be one value per row; an N-D key raises |
| keys of `group_by`, `join`, `join_asof`, `align`, `is_duplicate` | must be one value per row; an N-D column is refused |
| `group_by` / `resample` reductions, `aggregate` with a Symbol | reduced along the rows; each group keeps the shape |
| `windows` reductions | reduced along the rows over each row's window, keeping the shape |
| `aggregate` with a Proc | the Proc receives each group's slice, shaped `(rows in the group, ...)` |
| `unmask` | filled down the rows: each position is a series of its own, never filled from a neighbouring component |
| `join` / `join_asof` / `align` (columns brought in) | gathered; a row with no match comes back fully masked |
| `paste` | no restriction |
| `meld` / `concatenate` | the axes after the row axis must agree across frames, also for a frame with no rows |
| `pivot` / `pivot_grid` | kept in every output column; in `pivot_grid` they come after the two key axes. `aggregate:` needs 1-D value columns |
| `melt` | the value columns must share one shape after the row axis |
| `describe` | `type` shows the shape (`float64[2]`); `count` and `masked` count elements, not rows, and `unique` and the statistics are taken over all elements together |
| `to_table` / `p` | each row's slice as a bracketed list, each element shown as a scalar cell of its kind would be |
| `to_records` | the cell becomes a Ruby `Array`, which `from_records` reads back as the same N-D column |
| `to_csv` | raises |
| `to_ca` | raises when any column is N-D, even if every column has the same shape |

---

## See also

- [What is CArray](../WhatIsCArray.md) — the array type columns are made of.
- [Reading and writing CSV](CAFrameCSV.md) — every option of `read_csv` / `to_csv`.
- [CACategorical](../objects/CACategorical.md) — categorical columns.
- [CATime](CATime.md) — time columns and time indices.
- [CAFace](CAFace.md) — semantic column types carried through joins and gathers.
- [MemoryView](../interop/MemoryView.md) — zero-copy interchange from a column.
