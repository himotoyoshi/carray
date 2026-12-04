# Errors

The exception classes CArray raises, by what went wrong. The classes follow Ruby's own use of them: a value of the wrong kind is a `TypeError`, a value of the right kind that is not acceptable is an `ArgumentError`, an index outside the array is an `IndexError`, and a number that does not fit is a `RangeError`.

A message opens with the name of the method that was called, as in `sum: axis 5 out of range for ndim 2`, so that the call that raised can be found in a longer expression.

## The classes

| What went wrong | Class | Example |
|---|---|---|
| An index outside the array | `IndexError` | `a[99]` on 12 cells |
| A Symbol of one character that is not an index | `IndexError` | `a[:x]` |
| A Ruby `Array` given as an index | `TypeError` | `a[[0, 1]]` (use a Range, or a CArray of positions) |
| An axis outside the array | `ArgumentError` | `a.sum(axis: 5)` on a 2-D array |
| An axis that is not an Integer | `TypeError` | `a.sum(axis: 1.5)` |
| An unknown keyword | `ArgumentError` | `a.sum(axes: 1)` |
| Two shapes that do not agree | `ArgumentError` | `a + b` with shapes `[3, 4]` and `[4, 3]`, a store of the wrong shape, `a.reshape(5, 5)` on 12 cells |
| A boolean selector of another shape | `ArgumentError` | `a[(a > 5).transpose]` |
| `nil` stored into a numeric or boolean cell | `TypeError` | `a[0] = nil` (assign `UNDEF` to mask the cell) |
| A Ruby `Array` given as one value | `TypeError` | `a[0] = [1]` |
| A String that does not read as the cell's type | `ArgumentError` | `a[0] = "x"` on an `int32` array |
| A number that does not fit the cell's type | `RangeError` | `a[0] = 300` on an `int8` array |
| An operand of the wrong kind | `TypeError` | `a + :x`, `a + [1]`, `time + 1` |
| A data type the operation does not take | `CArray::DataTypeError` | `CA_CMPLX128([1]).min`, `median` of a fixed-length string array |
| An unknown data type | `ArgumentError` | `CArray.new(:foo, [2])` |
| A write to a read-only array | `RuntimeError` | a write to a view of a read-only array, or to an array marked read-only |
| A write to a frozen array | `FrozenError` | `a.freeze; a[0] = 1` |
| An operation an iterator does not provide | `NotImplementedError` | `min_index` of a group iterator (use `min_addr`) |

## Classes CArray defines

Besides `CArray::DataTypeError`, these classes belong to CArray. Each is a `StandardError`, so a bare `rescue` catches it, and the parent classes below are safe to name in a `rescue`.

| Class | Parent | Raised when |
|---|---|---|
| `CArray::DataTypeError` | `TypeError` | An operation is given a data type it does not take |
| `CAStruct::Error` | `StandardError` | The parent of the two classes below; rescue it to catch either |
| `CAStruct::DefinitionError` | `CAStruct::Error` | A struct or union definition is not well formed (a member name used twice, a member with no type) |
| `CAStruct::DecodeError` | `CAStruct::Error` | `decode` or `encode` is given data that is not the struct's binary form |
| `CAFrame::UnreadableColumn` | `StandardError` | The contents of a column do not read as asked: a cell that is not the type `cast` or `types:` names, a cell `parse_time` cannot read, a column with no time format that fits. The message names the column and the cell |
| `CAFrame::AmbiguousTimeFormat` | `StandardError` | More than one time format fits every cell of a column (`"01/02/2024"`); `formats` gives the candidates |
| `CAFrame::CSVParser::MalformedCSV` | `StandardError` | `read_csv` meets text that is not CSV as written. The message opens with the path and line; `path`, `lineno` and `record` give the same to a program |

## Two notes

`CArray::DataTypeError` is a subclass of `TypeError`, so `rescue TypeError` catches it too.

`NotImplementedError` is a `ScriptError`, not a `StandardError`, so a bare `rescue` does not catch it. It is raised only for an operation an iterator does not provide; anything a caller can give wrongly raises one of the other classes.
