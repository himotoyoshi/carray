# The iterator family — one reduction surface, seven engines

CArray 3.0 has a family of **iterators** that all answer the same question —
*"fold each piece of the array to a value"* — but differ in what a *piece* is
and how the pieces are laid out. They share a common set of method names so that
once you know one, you can read the others; each supplies its own fast engine.

| iterator | a *piece* is… | built by | output shape |
|---|---|---|---|
| [`CASlabIterator`](SlabIterator.md) | a fiber along the marked axes | `a[nil, :>]` / `each_slab` | outer shape (source minus the slab axes) |
| [`CAWindowIterator`](CAWindowIterator.md) | an overlapping window per anchor | `a.windows(-1..1)` | reference-shaped (rolling); shrunk for `:truncate` |
| [`CAKeyWindowIterator`](CAKeyWindowIterator.md) | the cells whose key lies within a width of each cell's key | `a.windows(on: key, before: w)` | source-shaped (one window per cell) |
| [`CABlockIterator`](CABlockIterator.md) | a non-overlapping tile | `a.blocks(3, 3)` | tile grid (ceil) |
| [`CACategoricalIterator`](CACategoricalIterator.md) | the cells of one category | `value.group_by_category(cat)` | length-`k` (one per category) |
| [`CAGroupIterator`](CAGroupIterator.md) | a coordinate-classified group | `value[cat, nil, …]` | slot order (group → `k`, band → length) |
| [`CASegmentIterator`](CASegmentIterator.md) | a run of consecutive cells between two offsets | `value.segments(offsets: o)` | length-`k` (one per segment) |

They descend from a **form-only base**, `CAIterator`, which carries no engine of
its own — it only declares the shared shape accessors (`shape` / `ndim`) and
the common reduction surface every member is expected to
provide. There is deliberately **no** `include Enumerable`: names like `min` /
`sum` / `to_a` are not allowed to leak in and silently fold the pieces the wrong
way. A method a member does not provide raises a clean `NotImplementedError`,
never a wrong answer.

## The common surface

Every family member provides these (the surface `CASlabIterator` and
`CACategoricalIterator`, the two reference members, both have):

```
sum  accumulate  prod  mean  min  max                     # tier 1
variance  stddev  all  any
variancep  stddevp  minmax                                # tier 2
wsum  wmean                                               # weighted
median  percentile  quantile                             # tier 3 (order statistics)
first  last  nunique                                     # position / distinct
count  count_not_masked  count_masked  elements          # count family
each  reduce                                             # generic iteration
```

Each reduction is the corresponding **core `CArray` reduction lifted to the
piece**, so its data type, mask handling, empty / all-masked contract (identity for
`sum` / `prod` / `count`, `UNDEF` for ratios and extrema), and ε-close numeric
contract are the core's, unchanged — the iterator adds no new semantics. `all` /
`any` require a boolean payload, as `CArray#all` / `#any` do, and take
`skip_masked: false` as they do: a piece is `UNDEF` when a masked cell could
change it (a categorical's `axis:` form does not have it, and raises
`NotImplementedError`). A member that sorts its pieces (`sort_addr`) takes
`masked_position: :first` / `:last` for where the masked cells go, as
`CArray#sort_addr` does. `accumulate` is
`sum` kept in the source's own data type, wrapping at its width, where `sum`
answers in the type the core promotes to (float64 for an integer source).
`first` / `last` are the first and last present values of a piece, in the
piece's own order (`UNDEF` for a piece with none), and `nunique` counts its
distinct present values (0 for none); like the core ones they take no
`min_count:` or `fill_value:`.

A member whose pieces do not overlap also fills masked cells within each
piece: `strip_mask(method: :forward)` carries a piece's last present
value forward and `:backward` its next one back, as
`CArray#strip_mask(method:)` does, never across into another piece. A cell with
nothing to carry in its piece stays masked. `:linear`, which needs a coordinate
a piece does not have, is the core's alone.

`each` / `reduce` are the escape hatch for a statistic not in the named list:
`each { |piece| … }` yields each piece and returns the iterator (an
`Enumerator` with no block); `reduce { |piece| … }` folds each piece to one
value, and `reduce(init) { |acc, e| … }` fiber-folds each piece. The values
fill `:object` cells, so what the block returns is kept as it is. The fold
receives only present cells: a masked cell, and a cell outside a window, is
not passed, and a piece with none present answers `init`. Each piece folds
into its own copy of `init` (`init.dup`), so `acc << e` stays in its piece.

An answer is a CArray of the shape the member gives. Its class is not part of
the answer: it may be a view of an array the member made for the answer (its
cells are the answer's own, and writing to it changes nothing else), so test
what it holds, not `class` or `entity?`. The same holds for the core's answers
that are built inside the method, such as `unique(sort: true)` and `mode`.

## Where the members differ

The differences are as meaningful as the common surface — they follow from what
a piece *is*.

| method | Slab | Window | Key window | Block | Categorical | Group | Segment |
|---|:--:|:--:|:--:|:--:|:--:|:--:|:--:|
| tier 1 / 2, `minmax`, `wsum` / `wmean` | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |
| `median` / `percentile` / `quantile` | ✓ | ✓ ¹ | ✓ | ✓ | ✓ | ✓ | ✓ |
| `first` / `last` / `nunique` | ✓ | ✓ ¹ | ✓ | ✓ | ✓ | ✓ | ✓ |
| count family, `elements`, `each` / `reduce` | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |
| `min_index` / `max_index` (position **within** a piece) | ✓ | ✓ | ✓ | ✓ | ✓ | — ² | ✓ |
| `min_addr` / `max_addr` (flat **source** address of the winner) | ✓ | ✓ ³ | ✓ | ✓ | ✓ | ✓ | ✓ |
| `map` (per-piece transform, scattered back to the source) | ✓ | — ⁴ | — ⁴ | ✓ | ✓ | ✓ | ✓ |
| `sort_addr` (per-piece sort → source addresses) | ✓ | — ⁴ | — ⁴ | ✓ | ✓ | ✓ | ✓ |
| `cumsum` / `cumprod` / `cummax` / `cummin` / `cumcount` (per-cell running scan) | ✓ | — ⁴ | — ⁴ | ✓ | ✓ | ✓ ⁵ | ✓ |
| `lag(n)` (the value `n` steps earlier in the same piece) | ✓ ⁶ | — ⁴ | — ⁴ | ✓ | ✓ | ✓ ⁵ | ✓ |
| `rank_index` (each cell's rank within its piece) | ✓ ⁶ | — ⁴ | — ⁴ | ✓ | ✓ | ✓ ⁵ | ✓ |
| `strip_mask(method: :forward / :backward)` (fill within the piece) | ✓ ⁶ | — ⁴ | — ⁴ | ✓ | ✓ | ✓ ⁵ | ✓ |

1. Window order statistics, `first` / `last` and `nunique` leave the UNDEF
   margin of the default `:skip` out of each window, as they leave out any
   masked cell.
2. A group preserves source order, so a *within-group* index is weak; the group
   offers the flat **source address** (`min_addr` / `max_addr`) instead — the
   `_addr` vs `_index` split (a group indexes back into the original array).
3. A window's winner is a single cell, so its source address is well-defined even
   with overlap. When the winner is a boundary cell, `bounds: :nearest` resolves
   to the edge source cell it replicates and `bounds: :fill` (a padded margin
   value with no source cell) yields a masked result.
4. A window's pieces overlap (a key window's too) and its margin cells are
   padding with no source address, so a scatter-back (`map`), a per-cell running scan (`cumsum` etc.,
   a cell would land in many windows with no single running value), a
   per-cell source `sort_addr`, a `lag` (a cell has no single position to
   step back from), an `rank_index` (no single rank) and a fill (no single value
   to be filled with) are all ill-defined; use `reduce` for a custom per-window
   fold, and `CArray#lag(n, axis:)` / `CArray#rank_index(axis:)` along an axis.
5. A group's scans, `lag`, `rank_index` and `strip_mask` take `axis: :group`; its `cumcount` is the running member
   ordinal within each group.
6. A slab's `lag`, `rank_index` and `strip_mask` run along its one slab axis (a multi-axis slab
   raises, as its scans do); its `lag` is a view of the source, as
   `CArray#lag` is, where the other members return a new array.

**Reductions vs per-cell surface.** The reductions collapse a piece to one value
(output = the piece grid). `map` and the scans (`cumsum` …) instead write **one
value per source cell** — their output is **source-shaped**. A running scan is
single-valued only when every cell belongs to exactly one piece, which is why the
partition members (slab / block / categorical / group / segment) provide it and the
overlapping windows do not.

**Position — `_index` vs `_addr`.** `min_index` is the position of the minimum
*within the piece* (a window/tile/slab has a natural local index, usable with
`take_along_axis`). `min_addr` is the **flat address in the original array** of
the winning cell (`source.reshape(source.elements)[it.min_addr]`). A group has
no meaningful within-piece index, so it exposes `min_addr` only; a window/block
exposes the within-piece index.

**Member-specific methods** (outside the common surface):

- `CAWindowIterator`: `correlate(kernel)` / `convolve(kernel)` (bounded
  cross-correlation / convolution), the `bounds:` policy, and `min_count:` /
  `fill_value:` on every reduction for boundary strictness.
- `CAKeyWindowIterator`: `bounds` (the key range each window covered),
  `first_key` / `last_key`, `first_addr` / `last_addr`, `is_complete`, and
  `for_value`.
- `CASlabIterator`: `sort_index` (within-axis rank, for `take_along_axis`).
- `CAGroupIterator`: `labels` and the whole `axis_group` grouping machinery.
- `CACategoricalIterator`: `labels`. A categorical iterator is a segment
  iterator over a category-sorted copy of the value, so it descends from
  `CASegmentIterator` and adds the labels and the `axis:` form.

## Calling conventions

Five of the members fix their pieces at construction, so a reduction takes no
axis:

```ruby
a[nil, :>].mean                 # slab
a.windows(-1..1).mean           # window (rolling)
v.windows(on: t, before: 2.0).mean  # key window
a.blocks(2, 2).mean             # block (pooling)
a.segments(offsets: o).mean     # segment
```

**`CACategoricalIterator` takes either form.** With no axis it reads the value
and the classifier flat, which needs one classifier cell per value cell, and
answers one value per category. With `axis:` it groups each fiber along that
axis and keeps the other axes, and the classifier may instead carry one cell per
position along that axis, or one per kept cell:

```ruby
values.group_by_category(keys).mean          # one value per category
                                             # keys.elements == values.elements

grid.group_by_category(day).mean(axis: 0)    # per category, per kept cell
                                             # day.elements == grid.shape[0]
```

See [`CACategoricalIterator`](CACategoricalIterator.md) for the classifier
shapes the axis form accepts, and for which reductions take it.

**`CAGroupIterator` is the other one that asks for an axis**: the same array
indexer produces either a plain selection or a grouping, so a group reduction
takes `axis: :group` to engage the grouping (without it the value is reduced
plainly):

```ruby
value[cat, nil].mean(axis: :group)   # per-group mean, band axis preserved
```

See [`CAGroupIterator`](CAGroupIterator.md) for why, and for the grouping shapes.

## Choosing a member

- **A statistic per row/column/plane** of a regular array → slab (`a[nil, :>]`).
- **A rolling / sliding statistic** (moving average, bounded convolution) →
  window (`a.windows`).
- **A statistic over a span of a key** (the last hour, the last seven days),
  where the cells are not evenly spaced → key window (`a.windows(on:)`).
- **Pooling / downsampling** into non-overlapping tiles → block (`a.blocks`).
- **Group by a label** (one array of keys) → categorical
  (`value.group_by_category`).
- **Group by axis coordinates** of a grid (month × region, a category map) →
  group (`value[cat, …]`).
- **Consecutive runs** whose boundaries you already have (the rows of a sparse
  matrix, the records of a ragged array) → segment (`value.segments`).
