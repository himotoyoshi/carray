# Indexer reference

This page is the reference for `[]` and `[]=` on a CArray. It walks through every form the indexer accepts, what shape it gives back, and what class the result has. For a gentler introduction see [Indexing and slicing](02_indexing_and_slicing.md); for the underlying classifier wire format see `docs/topics/Indexer_decision_tree.md`.

**Every form of `[]` except `:>` returns a view onto the original storage** — writing through it reaches back to the source. That property is the subject of [Views](06_views.md); this page just notes the class of view each form produces.

Most examples use this 3-by-4 array:

```ruby
a = CArray.int32(3, 4).seq!
#  => [ [ 0,  1,  2,  3 ],
#       [ 4,  5,  6,  7 ],
#       [ 8,  9, 10, 11 ] ]
```

---

## 1. One argument per axis

The general form takes one argument per axis. Each argument independently selects from its axis; the result drops the axes indexed by an integer and keeps the rest.

### 1.1 Integer — pick one position

A plain `Integer` selects a single index along that axis.

```ruby
a[1, 2]      #  => 6
a[0, 0]      #  => 0
a[2, 3]      #  => 11
```

A Float that holds an integer is read as that integer (`a[1.0, 2.0]` is `a[1, 2]`), up to 2**53, where a Float stops telling neighbouring integers apart. A Float with a fraction, NaN, Inf or past 2**53 raises `IndexError`.

Negative integers count from the end.

```ruby
a[-1, -1]    #  => 11    last element
a[-1, 0]     #  => 8     last row, first column
a[0, -1]     #  => 3     first row, last column
```

When every axis is given an integer, the call resolves to one element. The result is a plain Ruby object — `Integer`, `Float`, etc. — not a zero-dimensional array.

```ruby
a[1, 2].class                                   #  => Integer
CArray.float64(2, 2).seq![0, 1].class            #  => Float
```

* **Shape back:** scalar (axis dropped).
* **Class back:** the underlying Ruby type (`Integer`, `Float`, ...).

### 1.2 `nil` — keep the whole axis

`nil` in an axis position means "every index along this axis". This form takes a row, a column, or a slab.

```ruby
a[1, nil]    #  => [ 4, 5, 6, 7 ]      second row
a[nil, 2]    #  => [ 2, 6, 10 ]        third column
a[nil, nil]  #  => the whole array, as a view
```

* **Shape back:** the axis is kept at full length.
* **Class back:** `CABlock`.

### 1.3 Range — a contiguous run

A `Range` selects a contiguous run. Both inclusive (`..`) and exclusive (`...`) ranges work; negative endpoints count from the end.

```ruby
a[nil, 1..2]      #  columns 1 and 2 of every row
#  => [ [ 1,  2 ],
#       [ 5,  6 ],
#       [ 9, 10 ] ]

a[0..1, nil]      #  rows 0 and 1
#  => [ [ 0, 1, 2, 3 ],
#       [ 4, 5, 6, 7 ] ]

a[0, 0...2]       #  => [ 0, 1 ]      exclusive: endpoint dropped
a[nil, 1..-1]     #  every column except the first
a[nil, -2..-1]    #  the last two columns
```

A degenerate exclusive range where `start == last` gives a zero-length axis (`{start, count = 0, step = 1}` in the classifier's terms). Negative endpoints are normalised by plain addition of the axis length before bounds-checking.

Endless and beginless ranges work too:

```ruby
a[0, 1..]         #  => [ 1, 2, 3 ]    from column 1 to the end
a[0, ..2]         #  => [ 0, 1, 2 ]    from the start through column 2
a[0, ..-2]        #  => [ 0, 1, 2 ]    from the start to the second-to-last
```

* **Shape back:** the axis is kept at the length of the range.
* **Class back:** `CABlock`.

### 1.4 `Enumerator::ArithmeticSequence` — a strided run

Ruby's `(start..stop).step(n)` produces an arithmetic sequence; CArray accepts it directly.

```ruby
v = CArray.int32(10).seq!           #  => [ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9 ]
v[(0..9).step(2)]                  #  => [ 0, 2, 4, 6, 8 ]
v[(1..8).step(3)]                  #  => [ 1, 4, 7 ]
```

The step says the direction, as it does in Ruby: a negative step walks
down, an endless one with a negative step goes down to the first element,
and a step that points away from the end reads nothing.

```ruby
v[3.step(by: -1)]                  #  => [ 3, 2, 1, 0 ]
v[(8..2).step(-3)]                 #  => [ 8, 5, 2 ]
v[(0..4).step(-1)]                 #  => [ ]
```

A `step` of zero is a `ArgumentError`.

* **Shape back:** the axis is kept at `(count, step)` length.
* **Class back:** `CABlock`.

### 1.5 A Ruby Array is not an index

A Ruby `Array` in an axis position raises `TypeError`. Ruby has no literal that holds a start, a count and a step together, so a run is written as a Range, with `%` for a step. `range % step` is Ruby's `Range#%`, the same as `range.step(step)`.

| run                                              | write                                        |
|--------------------------------------------------|----------------------------------------------|
| one element, keeping the axis                    | `i..i`                                       |
| `count` elements starting at `start`             | `start...start + count`                      |
| every `step`-th element from `start` to the end  | `(start..) % step`                           |
| `count` elements starting at `start`, `step` apart | `(start..start + (count - 1) * step) % step` |

```ruby
v = CArray.int32(10).seq!
v[2..2]               #  => [ 2 ]                length-1 axis (not a scalar)
v[(0..) % 2]          #  => [ 0, 2, 4, 6, 8 ]    every other element from 0
v[3...7]              #  => [ 3, 4, 5, 6 ]       four elements starting at 3
v[(1..5) % 2]         #  => [ 1, 3, 5 ]          three elements, step 2
```

Note that `i..i` keeps the axis (it is a one-cell run), while a bare integer `i` drops it (it is a scalar). This distinction matters for things like translating to NetCDF hyperslab notation.

A list of positions that is not a run is an integer CArray (section 3).

### 1.6 The rubber sigil — `:~` (or `false`)

`:~` (and the legacy `false`) is the **rubber sigil**: it stands for as many `nil` axes as it takes to fill the rest of the shape. It is useful when only a few axes at known positions matter.

```ruby
a[:~, 1]     #  => [ 1, 5, 9 ]        same as a[nil, 1]
a[1, :~]     #  => [ 4, 5, 6, 7 ]     same as a[1, nil]
a[false]     #  => the whole array (legacy form for a[])
```

In a 3-D array `:~` can expand to more than one axis:

```ruby
v = CArray.int32(2, 3, 4).seq!
v[1, :~].shape    #  => [3, 4]    :~ expands to two nils
v[:~, 0].shape    #  => [2, 3]    :~ expands to two nils
```

At most one `:~` may appear; using it lifts the strict arity check, so `argc` can be less than `ndim`. `argc > ndim + 1` is still an error.

---

## 2. Single-argument shortcuts on a multi-dimensional array

When a multi-dimensional array receives *one* argument, the indexer treats it as addressing the *flattened* array. Three forms apply.

### 2.1 Single integer — flat address

```ruby
a[5]      #  => 5    the 5th element in row-major order
a[11]     #  => 11   the last element
```

Addresses count elements in row-major order; see [Vocabulary](08_vocabulary.md).

* **Shape back:** scalar.
* **Class back:** Ruby `Integer` / `Float` / ...

### 2.2 Single `nil` — flatten

```ruby
a[nil]   #  => [ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 ]
```

This is the flatten form. The result is a 1-D view onto the same storage.

* **Shape back:** 1-D, length `a.elements`.
* **Class back:** `CARefer`.

### 2.3 Single Range / ArithmeticSequence — flat slice

```ruby
a[1..3]            #  => [ 1, 2, 3 ]    flat positions 1..3
a[(0..11).step(3)] #  => [ 0, 3, 6, 9 ] every third element in flat order
```

The triple `[start, count, step]` is computed by a recursive scan in flat (1-D) address space.

* **Shape back:** 1-D.
* **Class back:** `CABlock`.

---

## 3. Indexing with a CArray

A CArray of integers or booleans in an index position triggers a different form, depending on its data type and shape.

### 3.1 Boolean CArray of the same shape — `SELECT`

A boolean mask of the array's shape picks out the cells where it is true, in row-major order, as a 1-D array. A 1-D mask with as many elements as the array picks by position among all the cells.

```ruby
a[a.gt(5)]
#  => [ 6, 7, 8, 9, 10, 11 ]
```

This is the form built on top of comparisons (see [Element-wise operations](03_elementwise.md)) and is the canonical way to filter elements.

A boolean array of another shape, or a 1-D one of another size, is an `ArgumentError` (`.flatten` a mask of the right size but another shape to select by position).

* **Shape back:** 1-D, length = number of true cells.
* **Class back:** `CASelect`.

### 3.2 Integer CArray on a 1-D source — `GRID`

For a 1-D `b`, an integer CArray picks elements at the given positions:

```ruby
b = CA_INT32([10, 20, 30, 40, 50])
b[CA_INT32([0, 2, 4])]   #  => [ 10, 30, 50 ]
```

* **Shape back:** same shape as the index CArray.
* **Class back:** `CAGrid`.

### 3.3 Integer CArray on a multi-d source — `MAPPING`

When the source has `ndim > 1`, a single integer CArray is treated as flat addresses into the source:

```ruby
a[CA_INT32([0, 5, 11])]    #  => [ 0, 5, 11 ]     flat positions 0, 5, 11
a[CA_INT32([[0, 1], [10, 11]])]
#  => [ [ 0,  1 ],
#       [ 10, 11 ] ]                            keeps the index shape
```

* **Shape back:** same shape as the index CArray.
* **Class back:** `CAGrid` when the index is 1-D; `CARefer` (a flat mapping view) when the index is itself multi-dimensional.

A CArray of any other data type (not boolean, not integer) is an `IndexError`.

### 3.4 Several integer CArrays — `GRID` (Cartesian)

Pass one integer CArray per axis to take the **Cartesian product** of the picks.

```ruby
a[CA_INT32([0, 2]), CA_INT32([1, 3])]
#  => [ [ 1, 3 ],
#       [ 9, 11 ] ]
```

This form mixes with `nil`:

```ruby
a[CA_INT32([0, 2]), nil]
#  => [ [ 0, 1,  2,  3 ],
#       [ 8, 9, 10, 11 ] ]
```

* **Shape back:** product of the index CArray sizes (or `nil` axis lengths).
* **Class back:** `CAGrid`.

---

## 4. Symbol keys — `:eq`, `:gt`, `:lt`, ...

A symbol in the first argument position is sugar for asking the array a question about itself and indexing by the answer:

```ruby
a[:method, arg]   # is  a[a.method(arg)]
```

The method must answer with a boolean array of the same shape as `a`, as a condition does. Any other answer raises: `a[:sum]` raises `TypeError`, because a number, a list of addresses or an array of ranks would otherwise be read as some other kind of index and pick the wrong cells. Keyword arguments go to the method as keywords (`a[:m, k: 1]` is `a[a.m(k: 1)]`).

So `:eq` turns the indexer into a **condition matcher**, the same as building a boolean mask first and using the form in §3.1.

```ruby
c = CArray.int32(5).seq!    #  => [ 0, 1, 2, 3, 4 ]

c[:eq, 2]    #  => [ 2 ]
c[:gt, 2]    #  => [ 3, 4 ]
c[:lt, 3]    #  => [ 0, 1, 2 ]
c[:ne, 2]    #  => [ 0, 1, 3, 4 ]
c[:ge, 2]    #  => [ 2, 3, 4 ]
c[:le, 2]    #  => [ 0, 1, 2 ]
```

For floating arrays, `:is_invalid` picks every NaN and infinity:

```ruby
e = CA_FLOAT64([1.0, Float::NAN, 3.0, Float::INFINITY, 5.0])
e[:is_invalid]    #  => [ NaN, Infinity ]
```

The same keys work on `[]=`, where they replace cells that match the condition:

```ruby
d = CArray.int32(5).seq!
d[:gt, 2] = 0       #  => [ 0, 1, 2, 0, 0 ]
d[:eq, 0] = -1      #  => [ -1, 1, 2, -1, -1 ]
```

This form is useful in the middle of a chain. Selecting by a property of a value means naming that value twice, and a chain has no name for it. Without the symbol key, the code must break the chain or use `then`:

```ruby
a = CA_FLOAT64([1.0, 0.0, -1.0, 4.0])
b = CA_FLOAT64([2.0, 0.0, 4.0, 0.0])
a / b                                  #  => [ 0.5, NaN, -0.25, Infinity ]

(a / b)[:is_finite]                    #  => [ 0.5, -0.25 ]

t = a / b; t[t.is_finite]              #  the same, having named it
(a / b).then { |t| t[t.is_finite] }    #  the same again
```

The `[]=` forms above buy the same thing: `d[:gt, 2] = 0` says once what `d[d.gt(2)] = 0` says twice, and the condition is about the very array being written.

There is no table of accepted keys — any method name works, because the form is the identity above. The ones worth knowing are the comparisons (`:eq`, `:ne`, `:gt`, `:ge`, `:lt`, `:le`) and the predicates (`:is_invalid`, `:is_finite`, `:is_nan`, `:is_masked`, `:is_not_masked`), plus any user-defined method that returns a boolean.

Read the identity both ways: `a[:fill, 0]` is `a[a.fill(0)]`, which empties `a` and then indexes it. Name a question, not a change.

See [Masks and missing values](05_masks.md) for the `[:eq, v] = UNDEF` mask-by-condition pattern, and for the return-form counterparts (`mask_eq`, `mask_where`, `mask_invalid`).

* **Shape back:** 1-D, length = number of matching cells.
* **Class back:** `CASelect`.

---

## 5. Repetition — `:%`

This sigil turns the indexer into a repetition operation rather than a selection.

`:%` in the first position turns the array into a `CARepeat` view of the given target shape. The source is replicated to fill the new axes.

```ruby
v = CA_INT32([1, 2, 3])
v[:%, 2, 3].shape    #  => [3, 2, 3]
v[:%, 2, 3]
#  => [ [ [ 1, 1, 1 ],
#         [ 1, 1, 1 ] ],
#       [ [ 2, 2, 2 ],
#         [ 2, 2, 2 ] ],
#       [ [ 3, 3, 3 ],
#         [ 3, 3, 3 ] ] ]
```

* **Class back:** `CARepeat`.

---

## 6. Adding axes — `:_`

`:_` introduces a new size-1 axis at its position. Unlike every other indexer form, `:_` *adds* an axis rather than selecting from one.

```ruby
v = CA_INT32([1, 2, 3])
v[:_, nil].shape    #  => [1, 3]    add a leading size-1 axis (a row)
v[nil, :_].shape    #  => [3, 1]    add a trailing size-1 axis (a column)

m = CArray.int32(2, 3).seq!
m[nil, :_, nil].shape   #  => [2, 1, 3]    new axis inserted between the existing axes
```

This is the canonical way to line up shapes for broadcasting; see [Broadcasting](07_broadcasting.md) for the full story.

If every other index is a scalar, the axes those scalars name are all dropped and what is left is exactly what `:_` asked for:

```ruby
v[1, :_].shape       #  => [1]       one element, held at rank 1
v[1, :_, :_].shape   #  => [1, 1]    the same element at rank 2
```

The result is still a view — it reads, writes back to `v`, and carries the mask. Note that it states its rank, so `v[1, :_]` pairs with another 1-D array, not with a 2-D one. To keep an axis rather than drop it, index it with something that is not a scalar — `v[1..1, :_]` gives `[1, 1]` — which is the same rule every axis follows.

* **Class back:** `CAStride` (a reshape view).

---

## 7. Slab iteration — `:>`

`:>` marks an axis as a slab axis. Unlike every other form, `:>` does not return a view. It returns a `CASlabIterator`, which walks the slabs of the array. See [Slab iteration](11_slab_iteration.md).

```ruby
a = CArray.int32(3, 4).seq!

a[nil, :>].class    #  => CASlabIterator
a[nil, :>].sum      #  => [ 6, 22, 38 ]                  the slabs run along axis 1
a[:>, nil].sum      #  => [ 12, 15, 18, 21 ]             the slabs run along axis 0

b = CArray.int32(2, 3, 4).seq!
b[:>, nil, :>].sum  #  => [ 60, 92, 124 ]                each slab has axes 0 and 2
```

The other positions select which slabs to walk. `nil` selects all of them. A Range or an integer selects part of them, and an integer keeps its axis in the result:

```ruby
a[0..1, :>].sum     #  => [ 6, 22 ]
a[1, :>].sum        #  => [ 22 ]
```

`:_` cannot be used in the same index as `:>`, and assignment through `:>` raises `IndexError`.

* **Class back:** `CASlabIterator` (not a view).

---

## 8. Writing through the indexer

Every form above can sit on the left of an assignment. The right-hand side is either a scalar (filling every selected cell) or an array of the matching shape (copied in cell by cell).

### 8.1 Fill with a scalar

```ruby
a = CArray.int32(3, 4).seq!

a[1, nil] = -1              #  fill the whole second row
a[nil, 0] =  0              #  zero the first column
a[0..1, 1..2] = 99          #  fill a 2x2 block
a[a.gt(5)] = 0              #  zero every cell greater than 5
a[:eq, 0] = -1              #  same effect through the predicate key
```

### 8.2 Copy from a matching-shape source

```ruby
a = CArray.int32(3, 4).seq!
a[nil, 0] = CA_INT32([7, 8, 9])
a[0..1, 0..1] = CA_INT32([[100, 200], [300, 400]])
```

A slice of one array can be copied into a slice of another:

```ruby
src = CArray.int32(3, 4).seq!
dst = CArray.int32(3, 4)
dst[0..1, 1..2] = src[1..2, 0..1]
```

### 8.3 Whole-array assignment with `a[] = ...`

`[]` with no arguments addresses the array as a whole. This is the usual way to replace the contents in place without allocating a new entity. It is especially useful for writing a view of `a` back into `a` itself:

```ruby
a = CArray.int32(3, 4).seq!
a[] = 0                                     #  zero everything
a[] = CA_INT32([[1, 2, 3, 4],
              [5, 6, 7, 8],
              [9,10,11,12]])                #  replace contents
```

See [Views](06_views.md) for the view-into-itself idiom — e.g. `a[] = a.flip(0)`, which reverses `a` in place without ever allocating a separate buffer.

### 8.4 Masking through `[]= UNDEF`

Assigning `UNDEF` through any of these forms masks the selected cells rather than overwriting their value:

```ruby
b = CArray.float64(5).seq!
b[b.lt(2)] = UNDEF       #  mask cells less than 2
b[:gt, 3]  = UNDEF       #  same idea through the predicate key
```

See [Masks and missing values](05_masks.md) for the full story.

### 8.5 An assignment that raises

A store that raises may leave part of the destination written: its values and its mask after the raise are not specified.

---

## 9. Quick lookup

| Index form                                       | Region          | View class           |
|--------------------------------------------------|-----------------|----------------------|
| `a[]`                                            | ALL             | `CARefer`            |
| `a[i, j]` (all axes integer)                     | POINT           | scalar (Ruby object) |
| `a[i, nil]`, `a[nil, j]`, `a[i, 1..2]`, ...      | BLOCK           | `CABlock`            |
| `a[nil, nil]`                                    | BLOCK           | `CABlock`            |
| `a[i]` on multi-d                                | ADDRESS         | scalar               |
| `a[nil]` on multi-d                              | FLATTEN         | `CARefer`            |
| `a[Range]` on multi-d                            | ADDRESS_COMPLEX | `CABlock`            |
| `a[bool_carray]` (matching elements)             | SELECT          | `CASelect`           |
| `a[:eq, v]`, `a[:gt, v]`, ..., `a[:is_invalid]`  | SELECT          | `CASelect`           |
| `a[int_carray]` (1-D index)                      | GRID            | `CAGrid`             |
| `a[int_carray]` (multi-d index, flat mapping)    | MAPPING         | `CARefer`            |
| `a[int_carray, int_carray, ...]` (one index array for each axis) | GRID            | `CAGrid`             |
| `a[:%, shape...]`                                | REPEAT          | `CARepeat`           |
| `a[..., :_, ...]`                                | (newaxis)       | `CAStride`           |
| `a[:~, ...]` or `a[false]`                       | (rubber)        | depends on the rest  |
| `a[nil, :>]`, `a[:>, nil]`, ...                  | (slab)          | `CASlabIterator`     |

For the wire-format detail behind this table — the exact payload each region carries, every error condition, and the recursive flat-address scan used by `ADDRESS_COMPLEX` — see `docs/topics/Indexer_decision_tree.md`.
