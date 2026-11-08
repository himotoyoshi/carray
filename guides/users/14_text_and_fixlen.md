# Text, fixed-length strings, and records

CArray's numeric types all store one value per element in a fixed number of bytes. This chapter covers the corner of the library that reads *the bytes* themselves as something structured — a short label, a variable-length UTF-8 string, or a fixed-width record with named fields.

Four representations of text arrays and one representation of struct arrays share the same shape / mask / view algebra as the numeric types; choosing between them is a **storage trade-off**, not a different API. The uniform surface is worth stating up front:

| type              | storage                                    | mutable | portable¹ | when to use                              |
|-------------------|--------------------------------------------|---------|-----------|-------------------------------------------|
| **`CAString`**    | one Ruby `String` per cell (`CA_OBJECT`)   | yes     | no        | general-purpose, arbitrary length / encoding |
| **`CAFixlenString`** | K bytes per cell (`CA_FIXLEN`)          | yes     | **yes**   | bounded-width columns; interchange / on-disk / stacking |
| **`CAConstString`** | int64 `(start, end)` pairs + one shared buffer | **no** | no    | large read-mostly label / key columns that are sorted, grouped, or joined |
| raw `CA_FIXLEN`   | K bytes per cell, no string interpretation | yes     | yes       | actual byte blobs (record bodies, binary payloads) — not "strings" |
| **`CARecord`**    | K-byte record per cell (`CA_FIXLEN`) plus a struct schema | yes | **yes** | array of structs (named fields) |

¹ *portable* means the type survives multi-parent constructions (`CArray.stack`, `Marshal`, MemoryView export as one block). Only fixed-width bytes are self-contained; a shared string buffer and a Ruby object payload belong to one process.

The three string Faces are just different *readings* of underlying storage; they convert freely to each other. `CARecord` is the same idea one level up: it reads K bytes as a struct with named fields instead of as a string.

## Choosing a string type

- **General string work?** `CAString`. Ruby `String`s directly, any length, any encoding, fully mutable.
- **Fixed-width column** (a database `CHAR(K)`, a fixed record field, a column to `Marshal`, stack, or export without copying)? `CAFixlenString`.
- **Big, read-mostly labels or keys** that are sorted, grouped, or joined? `CAConstString` — one shared byte buffer plus `(start, end)` ranges, so slicing / gathering / sorting only rearranges the ranges.
- **A few distinct labels repeated many times** (a *category*)? Use the categorical type (see [Categories and grouping](24_categories_and_grouping.md)) — it stores each distinct value once plus a small code per element.
- **Actual byte blobs**, not strings? Raw `CA_FIXLEN`.

## Construction

All three Faces share the same construction conventions — a Ruby `Array` of strings, a block form (with the arity-0 fill shortcut from [Creating arrays](01_creating_arrays.md)), and `nil` cells as `UNDEF`:

```ruby
CArray.string(["alpha", "", "gamma"])           #  CAString
CArray.string(3) { |i| "item#{i}" }             #  block form
CArray.string(["a", nil, "b"])                  #  nil → masked element

CArray.fixlen_string(["ab", "cde"], bytes: 4)   #  CAFixlenString, slot width 4
CArray.fixlen_string(labels)                    #  width defaults to the widest value
CArray.fixlen_string(x, bytes: 3, truncate: :silent)   #  :error (default) | :silent

CArray.const_string(["alpha", "", "gamma"])     #  CAConstString
CArray.const_string(labels, encoding: Encoding::UTF_8)

CArray.new(CA_FIXLEN, [n], bytes: 3)            #  raw K-byte blobs (not a Face)
```

Two shared conventions to know about:

- **`nil` is a masked element; `""` is a valid empty string.** They are distinct: `nil` fetches as `UNDEF`, `""` is a real zero-length string.
- **A block of arity 0 is evaluated once and broadcast** — the same fill shortcut as `CArray.float64(n) { 1.0 }`. Use `{ |i| ... }` to compute a value for each element.

Type-specific:

- **`string`** — every cell of a `CAString` is a Ruby `String`. A value that is neither a String nor `nil` (a Symbol, a number, a nested Array) raises `TypeError`. The Array form makes a 1-D array; for more dimensions, build an object array first and pass it in: `CArray.string(CA_OBJECT([["a", "b"], ["c", "d"]]))`.
- **`fixlen_string`** — `bytes:` is the slot width (default: the widest input). A value longer than the slot at construction time is governed by `truncate:`: `:error` (default) raises, `:silent` keeps the leading `bytes` bytes. Once the array exists, a store to one cell, `fix[i] = long`, always truncates silently — the fixed-width store has no length check.
- **`const_string`** — element encoding must match `:encoding` (default UTF-8); pure-ASCII passes regardless. Every element's bytes are stored once in logical order, with no offset-sharing dedup, so for a high-duplication column use `CACategorical` instead.

## Fetch, encoding, and padding

```ruby
CArray.string(["a"])[0]                      #  => "a"    (the stored Ruby String, its own encoding)
CArray.fixlen_string(["a"], bytes: 3)[0]     #  => "a"    (trailing NUL stripped; UTF-8, the array's encoding)
CArray.const_string(["a"])[0]                #  => "a"    (frozen, in the column encoding)
CArray.new(CA_FIXLEN, [1], bytes: 3)
     .tap { |r| r[0] = "a" }[0]              #  => "a\x00\x00"   (raw bytes; no Face)
```

The important difference is that **`CAFixlenString` strips the trailing NUL on fetch.** A fixed slot pads shorter strings with NUL bytes, and that padding is *padding, not content*. `str_len`, `upcase`, and the other string operations see the logical string (`"a"`, length 1), not the padded `"a\x00\x00"`. The storage keeps the padding (so `bytes`, sorting, and MemoryView still see the raw K bytes, and a raw `CA_FIXLEN` array returns them intact), but the string reading hides it.

Fetched fixlen strings are in the array's encoding, `a.encoding`: the encoding of the strings it was made from, UTF-8 if they were ASCII, `BINARY` if they disagreed. `to_const_string` keeps it. `CAConstString` returns **frozen** strings in the column's encoding.

Views (`ct[1..3]`, `ct[mask]`, transpose, gather) return the same Face class. For `CAConstString` the view **shares the underlying buffer** — only the `(start, end)` ranges are rearranged, no bytes are copied — which is what makes a large read-mostly column cheap to slice.

## String operations

All three String Faces mix in a common set of string operations (numeric arrays deliberately have none of these — that separation is a large part of what makes the Faces earn their weight). The output category follows the category of a plain `String` method: a String result is a `CAString`, an Integer result an `:int32` CArray, a Boolean result a `:boolean` CArray. Mask and shape are carried.

```ruby
s = CArray.string(["  Foo ", "bar", "BAZ"])

# transforms → CAString
s.upcase        #  => ["  FOO ", "BAR", "BAZ"]
s.strip         #  => ["Foo", "bar", "BAZ"]
s.gsub("a", "@")
# also: downcase capitalize swapcase lstrip rstrip chomp
#       delete_prefix delete_suffix center ljust rjust
#       encode force_encoding scrub extract(regexp, repl='\0')

# predicates → :boolean
s.start_with?("B")   #  => [0, 0, 1]
s.end_with?("Z")
s.include?("a")
s.match?(/^[A-Z]+$/)

# set membership → :boolean (marks every matching cell)
s.in?("bar", "BAZ")  #  => [0, 1, 1]

# lengths / positions → :int32
s.str_len            #  character length of each cell
s.bytesize
CArray.string(["banana", "raspberry"]).str_index("a")   #  substring position in each cell
CArray.string(["banana", "raspberry"]).rindex("a")

# numeric parse
CArray.string(["12", "x", "34"]).to_i   #  => [12, 0, 34]     (also to_f)
```

Two naming quirks are worth calling out. Methods use the plain Ruby `String` name where it does not collide with a CArray method (`upcase`, `strip`, `start_with?`, `to_i`, …). The few names that clash keep a `str_` prefix: `str_len` and `str_index`, because `#length` and `#index` already mean array-level things (element count, first-occurrence flat address).

On a `CAString`, the operators work cell by cell as a `String`'s do, and give a `CAString`: `s + "!"`, `s + other`, `s * 2`, `s % args`, and `pmax` / `pmin` (also named `maximum` / `minimum`). `CAFixlenString` has `pmax` / `pmin` too, and gives a `CAFixlenString` as wide as the wider operand; it takes no other operator, nor does `CAConstString`. `to_string` gives a `CAString` that does.

```ruby
s = CArray.string(["a", "b"])
(s + "!").upcase   #  => ["A!", "B!"]
```

Choosing among Strings gives a `CAString` too: `cond.then_else("yes", "no")`, and `choose`, `CArray.select` and `conditional` when every choice is a String or a `CAString`. `CArray.select` counts its `default:` as a choice, and it is `0` unless given, so pass a String (`default: ""`) to get a `CAString`. A Symbol, or a String beside a value of another kind, gives an object array.

In-place forms (`upcase!`, `strip!`, `gsub!`, …) exist on the **mutable** Faces only — `CAString` and `CAFixlenString`. `CAConstString` is read-only (that immutability is exactly what makes the shared buffer safe); the transforms return a fresh `CAString` instead, which can be chained into `.to_const_string` to re-compact.

### Numbers → strings: explicit format

A numeric array has no string reading, so the string builders reject it:

```ruby
CArray.string(int_array)          #  => CArray::DataTypeError
```

Turn numbers into strings explicitly with `#format` / `CArray.format`. This is the only route:

```ruby
values.format("%03d")                       #  => CAString ["001", "042", ...]
labels.format("%s = %d", values)            #  interleave a second array
CArray.format("%s = %d", labels, values)    #  class form (scalars broadcast)
```

## Ordering and search

Ordering is by byte value (`memcmp`), which equals Ruby `String#<=>` within a given encoding — so it is faithful to sorting the Ruby strings for the common case where every element shares an encoding:

```ruby
a.sort         #  sorted, same Face class  (CAConstString: a no-copy view)
a.sort_copy    #  sorted, standalone       (owned copy)
a.sort_index   #  ascending permutation → :int64
a.min / a.max  #  byte-extremum element (skips masked; nil / UNDEF if all-masked)
```

`sort` on a `CAConstString` is cheap precisely because it is a view: the `(start, end)` pairs are gathered, the bytes never move. `sort_copy` gives an owned, compacted result as an independent column.

The same three Faces support the search side:

```ruby
ct.search("foo")            #  flat index of the first match, or nil
ct.find_value_index("foo")  #  low-level primitive backing search
```

## Masks

A masked (`UNDEF`) cell prints as `_` and is skipped by mask-aware operations. Same interface as any other CArray (see [Masks and missing values](05_masks.md)):

```ruby
a = CArray.string(["a", "b", "c"])
a[1] = UNDEF
a.is_masked.to_a             #  => [false, true, false]
a.include?("b").to_a         #  => [false, UNDEF, false]    (masked cell propagates)
a.include?("b").count(true)  #  => 0
```

Assignment accepts `UNDEF`, which masks the cell. Assigning `nil` raises `TypeError`: `nil` stands for a masked cell only when a text or time array is built from Ruby values. The numeric constructors refuse it, and `CA_INT32([1, nil])` raises `TypeError`.

## Numeric gate

There is no meaningful numeric reduction of a string column, and CArray refuses to produce one silently. `CAConstString` and `CAFixlenString` present a `CA_FIXLEN` surface, so numeric kernels raise:

```ruby
ct.sum    #  => CArray::DataTypeError
ct.mean   #  => CArray::DataTypeError
```

`CAConstString`'s storage is `int64` `(start, end)` pairs — running a numeric kernel over them would produce garbage; the gate prevents exactly that. `CAString` is object-backed, so a numeric fold fails at the element level with the same effect. Use the string operations and `sort` / `min` / `max` above.

## Conversions between the Faces

The `to_*` family converts between the three String Faces (these are String-Face methods, not on plain CArray). Each follows the `to_ca` principle: **self, zero-copy** when self is already the target Face compatibly, **materialise** (shape and mask carried) otherwise:

```ruby
face.to_string                              #  → CAString
face.to_fixlen_string(bytes: K, truncate:)  #  → CAFixlenString
face.to_const_string(encoding:)             #  → CAConstString
```

For example `ct.upcase` returns a `CAString`; chain `.to_const_string` (or `.to_fixlen_string(bytes: K)`) to re-compact the transformed result into the chosen storage.

For a **non-Face** source — a raw `CA_FIXLEN` array or an object array of Strings — use the builders instead. They accept a CArray directly: a raw `CA_FIXLEN` reads as NUL-stripped strings; an object array of Strings wraps zero-copy, and every cell that is not masked must be a String (`nil` raises; mask it with `UNDEF` instead):

```ruby
CArray.string(obj_array)          #  CA_OBJECT of Strings → CAString (zero-copy wrap)
CArray.const_string(raw_fixlen)   #  K-byte blobs → CAConstString (padding stripped)
CArray.fixlen_string(raw_fixlen)  #  → CAFixlenString (zero-copy wrap)
```

## Interop and portability

Portability is what usually decides the type at a boundary:

- **`CAFixlenString`** is portable — its fixed-width bytes survive `CArray.stack`, `Marshal`, and MemoryView export. Use this type when the strings must cross a boundary as a single contiguous block.
- **`CAString`** belongs to one process (Ruby `String`s on the heap), so it has no MemoryView of the strings. It stacks and concatenates with other `CAString`s; an object array of Strings joins them after `CArray.string(o)`.
- **`CAConstString`** also belongs to one process (a shared buffer), and does not participate in multi-parent constructions: each array's cells point into its own buffer. `copy` gives an independent in-process column; `to_fixlen_string(bytes: K)` gives a portable one.
- **Variable-length + MemoryView.** MemoryView is fixed-item-size and cannot represent a variable-length column in a single view. A `CAConstString`'s `(start, end)` pairs and byte buffer can be exported as two integer MemoryViews and reassembled out of band, but there is no single zero-copy MemoryView of "the strings".

The `CAConstString` buffer is a pure concatenation of the element bytes (= the Apache Arrow values layout, no length prefix), so it can back an Arrow string array directly, and an Arrow `String` / `LargeString` column imports into a `CAConstString`.

## Raw `CA_FIXLEN`

For binary blobs — record bodies, packed structs, images, anything stored as K bytes per cell with no string meaning — use raw `CA_FIXLEN` with no Face on top:

```ruby
a = CArray.new(CA_FIXLEN, [3], bytes: 4)
a[0] = "foo"
a[0]                       #  => "foo\x00"    (raw bytes; no NUL stripping)
```

Fetch, assignment, boolean masking, sort, and comparison all work — but they all operate on the **raw bytes**, padding included. A String compared with the cells is first padded with zero bytes to the cell width, so a shorter query matches a cell holding the same bytes followed by zero bytes:

```ruby
labels = CArray.new(CA_FIXLEN, [4], bytes: 5)
labels[] = ["red", "blue", "red", "green"]

labels.eq("red")           #  => [true, false, true, false]
labels.eq("red\x00\x00")   #  => [true, false, true, false]   the same comparison
labels.eq("re")            #  => [false, false, false, false]  "re\x00\x00\x00" is not "red\x00\x00"
```

A cell whose bytes after `"red"` are not all zero does not match `"red"`.

A `CAFixlenString` over the same storage strips the padding automatically — that is exactly what the Face is for. Use raw `CA_FIXLEN` when the bytes really are bytes; use `CAFixlenString` when they are strings.

## `CARecord` — array of structs

A `CARecord` is the array-of-structs Face: an array whose elements are instances of a user-defined struct data class, laid out as one fixed-width record per cell. The record bytes live in an ordinary `CA_FIXLEN` entity; the Face on top adds only the knowledge of *which struct class* those bytes decode to.

### Defining the struct type

The element type is a `CAStruct` data class, built with the `CArray.struct` DSL:

```ruby
GeoCoord = CArray.struct { float64 :lat; float64 :lng }
GeoCoord::DATA_SIZE         #  => 16   (bytes per record)

Pixel = CArray.struct { uint8 :r; uint8 :g; uint8 :b }
Pixel::DATA_SIZE            #  => 3
```

Field types are the usual numeric types (`int32`, `float64`, and so on). The struct class knows its own byte size; that is what `CARecord` uses to allocate the storage.

### Construction

Two entry points: allocate fresh storage, or wrap an existing entity.

```ruby
a = CARecord.new(GeoCoord, 5)          #  1-D, 5 records
CARecord.new(GeoCoord, 3, 4)           #  2-D, shape [3, 4]
a.class                                #  => CARecord
a.data_class                           #  => GeoCoord
a.parent.data_type                     #  => :fixlen

ent = CArray.new(CA_FIXLEN, [3], bytes: GeoCoord::DATA_SIZE)
w   = CARecord.wrap(ent, GeoCoord)     #  zero-copy wrap of an existing entity
```

Or pin the `data_class` on a named subclass — a natural home for domain methods over the record array:

```ruby
class CAGeoCoord < CARecord
  data_class GeoCoord

  def centroid
    [self["lat"].mean, self["lng"].mean]
  end
end

g = CAGeoCoord.new(100)                #  no more data_class argument needed
```

`data_class` is immutable once declared — re-declaring it on the subclass raises.

### Field access

Indexing a `CARecord` by **field name** projects a column view onto the underlying bytes. The result is an ordinary numeric array that can be used in calculations — the Face is stripped, because a `lat` column of floats is no longer a `GeoCoord`:

```ruby
a = CARecord.new(GeoCoord, 3)
a["lat"][] = [1.0, 2.0, 3.0]
a["lng"][] = [4.0, 5.0, 6.0]

a["lat"].to_a                #  => [1.0, 2.0, 3.0]     (an ordinary float64 view)
a["lat"].mean                #  => 2.0
```

The view shares storage with the record array, so writes flow back into it:

```ruby
a["lat"][] = CArray.float64(3).seq
a[0]["lat"]                  #  => 0.0    (assignment is visible on the record side)
```

Indexing by **integer** decodes a single cell to a struct instance:

```ruby
v = a[0]
v.class                      #  => GeoCoord
v["lat"]                     #  => 0.0
```

Field projection composes with the ordinary view algebra — a slice or transpose of a `CARecord` can still project its fields:

```ruby
a[1..2]["lat"].to_a          #  => [1.0, 2.0]
```

### Masking

Masks work as they do for any Face — the mask is carried on the parent, and masking a cell marks the whole record:

```ruby
a = CARecord.new(GeoCoord, 5)
a.mask = 0
a[2] = UNDEF
a.count_masked               #  => 1
a.mask.to_a                  #  => [false, false, true, false, false]
```

### Ordering — by the named members

A record's bytes are no order of its values, so a record array has an order only when its struct names one with `order_by:`. The members are compared in the order given, NaN after every number:

```ruby
Site = CArray.struct(order_by: [:lat, :lng]) { float64 :lat; float64 :lng }
a = CARecord.new(Site, 3)
a["lat"][] = [3.0, 1.0, 1.0]
a["lng"][] = [0.0, 5.0, 2.0]
a.sort_index.to_a            #  => [2, 1, 0]   by lat, then lng
a.min.values                 #  => [1.0, 2.0]
a[1] < a[0]                  #  => true
```

The sort family, `min` / `max`, `partition_copy` and the comparison operators all follow it. Without `order_by:` they raise.

To sort by one field without declaring an order, sort **that field's projection** and gather the records by the resulting index:

```ruby
order = a["lat"].sort_index  #  sort by lat numerically
a[order]                     #  records reordered by lat
```

The projection carries the field's numeric semantics, so the sort is faithful; the gather then reorders the records by the numeric ranking.

### Arithmetic is off

`CARecord` presents a `CA_FIXLEN` surface, which gates numeric kernels off:

```ruby
a + a     #  => CArray::DataTypeError
```

`record + record` is meaningless (what would it even mean?), and CArray prefers to say so loudly rather than silently produce a byte-sum of the two fixed blobs. Do the arithmetic on the field projections instead.

### Portability

The record bytes travel: `CArray.save` / `CArray.load` (see [Input and output](19_input_output.md)) round-trip a `CARecord` as raw bytes, and MemoryView export works. The binary format carries the bytes only — the `data_class` identity is not embedded, so a load must name it again, by loading into a `CARecord` of the right type.

## Quick recap

- Four representations of text arrays plus one representation of struct arrays share CArray's shape / mask / view algebra; choose by storage properties, not by API.
- `CAString` for general-purpose Ruby strings, `CAFixlenString` for bounded-width portable columns, `CAConstString` for large read-mostly label / key columns, raw `CA_FIXLEN` for actual byte blobs.
- The three Faces share one string-operation surface (transforms / predicates / lengths / positions), converting freely between them with `to_string` / `to_fixlen_string` / `to_const_string`.
- Ordering is by bytes (`memcmp`); numeric kernels are gated off; numbers → strings is always the explicit `#format`.
- `CARecord` reads K bytes as a struct with named fields; `a["field"]` is a live projection that can be used in calculations, `a[i]` decodes to a struct instance, and a record array sorts by the members its struct names in `order_by:` (or through a field projection when it names none).
