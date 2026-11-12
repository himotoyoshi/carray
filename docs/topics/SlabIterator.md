# Slab iterator — per-axis Ruby block surface

CArray provides three `CArray` instance methods — `map_slab`,
`reduce_slab`, and `each_slab` — that iterate over an array one
**slab** (a sub-array cut out by `axis:`) at a time and hand each
slab to a Ruby block. They let you run per-axis kernels in a few
lines of Ruby without writing C.

| method | semantics | output shape |
|---|---|---|
| `map_slab(axis:, data_type:) { \|slab\| ... }` | Per-axis element-wise vectorise | same as self |
| `reduce_slab(axis:, [init:, data_type:]) { ... }` | Per-axis reduction (dual surface) | self.shape minus the named axes |
| `each_slab(axis:) { \|slab\| ... }` | Side-effect iteration | self (= return self) |

If `axis:` names one axis, the slab is a **1-D CArray**. If `axis:`
names several axes, the slab is a CArray with the shape of those axes.
Standard CArray operations (`sum`, `mean`, indexing, arithmetic,
`.copy`) work directly on the slab.

## When to reach for the slab iterator

Two situations where this surface is the right tool:

1. **Ergonomics** — a few lines of Ruby instead of a C kernel and a
   recompile.
2. **Ad-hoc prototyping** — useful before committing to a C kernel.

What the slab iterator is **not** designed for:

- Hot inner loops where a native data_type kernel exists (`sum`,
  `mean`, `sort`, etc.). The structural `rb_yield` cost (~100 ns per
  call) keeps the slab iterator roughly 10–100× slower than a native
  reduction on cheap kernels. This is by design — the slab iterator
  is a Ruby-side surface, not a replacement for C kernels.

## Surface

### `map_slab(axis:, data_type:) { |slab| ... }`

`numpy.apply_along_axis` analogue. The block returns either:

- a **CArray of the same shape as the slab** → scattered into the output slab, or
- a **scalar** (Ruby Numeric / Boolean / `nil`, or any VALUE when the
  output data_type is `:object`) → broadcast to fill the output slab.

```ruby
# centre each row
ca.map_slab(axis: 1) { |row| row - row.mean }

# per-row sum (broadcast over slab — every cell in the row holds the sum)
ca.map_slab(axis: 1) { |row| row.sum }

# data_type override
ca.map_slab(axis: 1, data_type: :int32) { |row| row * 10 }
```

Returning a `CArray` with the wrong shape or a Ruby symbol on a numeric
output is a strict `ArgumentError`. The block's slab is borrowed; never
escape it (see "Slab persistence" below).

### `reduce_slab(axis:, [init:, data_type:]) { ... }`

Dual surface. `init:` presence picks the form (decided at `__init__`
time, no per-iter branch):

```ruby
# per-slab block form (no init):
ca.reduce_slab(axis: -1) { |slab| slab.median }

# per-element fiber form (init given):
ca.reduce_slab(axis: 0, init: 0.0) { |acc, x| acc + x }
```

Output shape is `self.shape` with the slab axes removed. A 1-D self
reducing axis 0 returns a 1-D length-1 result.

The per-slab block form requires a **scalar** return — even a
1-element `CArray` is rejected; extract via `slab[0]` or `slab.sum`
etc. The per-element fiber form lets `acc` be any Ruby object (use
`data_type: :object` for non-Numeric accumulators). A masked element is
not passed to the block, and a slab whose elements are all masked gives
`init`. Each slab starts from its own copy of `init` (`init.dup`), so a
block that changes `acc` in place (`acc << x`) does not carry into the
next slab.

### `each_slab(axis:) { |slab| ... }`

Side-effect only. The block's return value is discarded; the method
returns `self`. Without a block, returns an `Enumerator` so you can
chain `.map`, `.each_with_index`, etc.

```ruby
ca.each_slab(axis: 0) { |row| fits.write_row(row) }

# Enumerator support — safe when the block extracts scalars
sums = ca.each_slab(axis: 1).map { |row| row.sum }
```

`break` / `next` / `return` propagate through `rb_ensure` so the T1
substrate is cleaned up before the non-local exit.

## Axis convention

`axis:` is the **operation's target axis**, not the axis that survives
in the output. `map_slab` / `each_slab` give the block a slab with the
axes in `axis:`; `reduce_slab` collapses those axes. The visibility difference
flows from operation semantics; the axis itself is the same.

```ruby
ca.map_slab(axis: 1)    { |row| ... }  # row spans axis 1
ca.reduce_slab(axis: 1) { |row| ... }  # axis 1 collapsed in output
```

Negative axes are supported (`axis: -1` is the innermost). An array of
axes (`axis: [k1, k2]`) gives the block a slab spanning all of them.

## The slab is read-only

Writing through the slab raises. The slab is a window onto the source when
the fiber it covers is contiguous and a copy in the iterator's scratch when
it is not, so a write used to reach the array on one axis and disappear on
the next, with nothing in the surface saying which you would get.

```ruby
ca.each_slab(axis: 0) { |row| row[] = 0 }   # RuntimeError
```

To produce values per slab, return them — `map_slab` collects the block's
result and `reduce_slab` folds it. To write in place, assign through the
array itself (`ca[] = ...`), or write a C kernel with `CA_KERNEL_WRITE`.

## Slab persistence — block-only contract

The slab CArray is **reused per iteration**: its underlying `ptr` is
mutated in place. Capturing the slab object across iterations leaves
every entry referring to the same CArray, showing only the last iter's
data. This is documented and **not runtime-checked** (= per-cell access
hooks would defeat the cost model).

Use `slab.copy` or `slab.to_a` inside the block to snapshot. `slab.dup`
is a view sharing the slab's buffer, so after the walk it shows the
last slab too (except where the slab happens to be a window onto the
source):

```ruby
# CORRECT — snapshots taken in the block
rows = []
ca.each_slab(axis: 1) { |row| rows << row.copy }

# TRAP — every entry refers to the same persistence-trapped object
refs = []
ca.each_slab(axis: 1) { |row| refs << row }   # refs all point at iter N-1 data
```

A MemoryView export of the slab (`Fiddle::MemoryView.new(row)`,
`CArray.wrap_memory_view(row)`, or a C extension that reads it) is valid only
for the iteration it was made in. Inside the block it reads the current slab,
so handing each slab to another library there works. When the slab is a copy
in the iterator's scratch (a non-contiguous axis), the next iteration refills
that scratch and the walk frees it at its end, and an export taken out of the
block keeps pointing at it. Export `row.copy` to keep one.

In-block derived views (`row[range]`, `row + 1`,
`(row > 0).as_int32`, `row.median`) read the current iter's data
correctly. The slab is presented as a `CAStride` whose
`(parent, base_offset, strides)` triple is updated per iteration so
that derived views see the right window.

## Mask handling

The slab carries the source's mask: a masked cell of the source is
masked in the slab, so `slab.sum` or `slab.count_masked` in the block
see it. A masked cell of the CArray the block returns from `map_slab`
is masked in the output, and `UNDEF` returned from a `reduce_slab`
block masks that cell of the output.

## Over a Face

Over a Face (`CATime`, a record type, ...) each slab is handed to the
block as that Face, so `slab.max` or `slab[0]` answer in the Face's own
values. With no `data_type:`, `map_slab` and `reduce_slab` answer in the
Face too, and a block value is read the way the Face reads a stored
value (a `CATime::Element`, a string it parses, another `CATime`):

```ruby
t.reduce_slab(axis: 1) { |row| row.max }   # a CATime, one per row
```

A read-only Face (`CAConstString`, `CACategorical`) has nothing to write
into, so its results come back in `:object` cells holding the values the
block returned. A `data_type:` you pass is used as given.

## Base mechanism — short tour

The implementation lives entirely in `ext/carray_slab.{c,h}`. Each
entry point (`rb_ca_map_slab` / `rb_ca_reduce_slab` /
`rb_ca_each_slab`) stack-allocates a per-call `ca_slab_iter_state_t`,
populates it via the nofail `slab_state_init`, and runs the body
under `rb_ensure` so the per-form loop (`slab_state_run_body`) and
the cleanup (`slab_state_finish`) are both guaranteed. There is no
Ruby-visible iterator object.

On each iteration the slab view is presented as a `CAStride` whose
four addressing fields are slid:

| field         | role                                                                       |
|---------------|----------------------------------------------------------------------------|
| `parent`      | `self` (ALIAS mode) or an internal `CAWrap` carrier (SCRATCH mode)         |
| `strides[0]`  | the kernel iterator's slab stride — constant across the walk               |
| `base_offset` | byte offset of the current fiber within `parent` — updated per iter (ALIAS)|
| `ptr`         | contig delivery: either an alias into the source or a scratch buffer       |

The ALIAS / SCRATCH choice is made once at init time. ALIAS is used
when the kernel iterator can hand back a pointer directly into source
memory (innermost axis on a contiguous source); SCRATCH is used when
non-innermost axes require strided fibers to be gathered into an
internal buffer.

## Tutorial examples

### Per-row normalisation

```ruby
zscore = ca.map_slab(axis: 1) { |row| (row - row.mean) / row.std }
```

### Per-column rank via Ruby Array

```ruby
ranks = ca.map_slab(axis: 0) do |col|
  sorted = col.to_a.each_with_index.sort.map(&:last)
  rank   = Array.new(sorted.size)
  sorted.each_with_index { |orig_i, r| rank[orig_i] = r }
  CArray.int32(rank.size) { |i| rank[i] }
end
```

### Per-row median of CA_OBJECT (routed through `reduce_slab` internally)

```ruby
ca = CArray.object(rows, cols) { |i, j| some_struct(i, j) }
medians = ca.median(axis: 1)        # dispatches through reduce_slab on CA_OBJECT
```

### Stencil via `each_slab` + view composition

```ruby
out = CArray.float64(*ca.shape)
ca.each_slab(axis: 1) do |row|
  # `row` is a length-N 1-D CAStride; slice + neighbour ops freely
  out[row.position[0], 1..-2] = (row[0..-3] + row[1..-2] + row[2..-1]) / 3.0
end
```

### Ad-hoc inject reduction

```ruby
# weighted geometric mean per column
weights = [0.2, 0.3, 0.5]
ca.reduce_slab(axis: 0, init: 1.0) do |acc, x|
  acc * (x ** weights[some_index_logic])  # user-controlled
end
```

## See also

- [`HOW_TO_WRITE_KERNEL.md`](../authoring/HOW_TO_WRITE_KERNEL.md) — the C-side
  counterpart, for cases where the `rb_yield` cost of the slab
  iterator is the bottleneck.
