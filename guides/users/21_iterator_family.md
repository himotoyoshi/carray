# The iterator family

CArray 3.0 has a family of seven **iterators** that all answer the same question — *"fold each piece of the array to a value"* — but disagree about what a *piece* is. A piece can be a slab along an axis, a sliding window, a window that spans a width of a key, a non-overlapping tile, the cells of one category, a coordinate-classified group, or a run of consecutive cells. Code for one member reads like code for any other, because they share a single reduction surface: `mean`, `min`, `stddev`, `median`, `wsum`, and the rest are spelled the same way everywhere.

This chapter is the map. It shows the one shared question, the common surface, and where the members legitimately differ — then points to the chapter that covers each member in full.

## The seven members

Every member takes a source array, decides what a piece is, and reduces each piece with the same method names. What changes from member to member is how the iterator is built and the shape of the result.

| iterator | a *piece* is… | built by | output shape | chapter |
|---|---|---|---|---|
| `CASlabIterator` | the cells along the marked axis | `a[nil, :>]` / `each_slab` | source shape minus the slab axis | [11](11_slab_iteration.md) |
| `CAWindowIterator` | an overlapping window per anchor | `a.windows(-1..1)` | reference-shaped (rolling) | [22](22_window_iteration.md) |
| `CAKeyWindowIterator` | the cells whose key lies within a width of each cell's key | `a.windows(on: key, before: w)` | source-shaped (one window per cell) | — |
| `CABlockIterator` | a non-overlapping tile | `a.blocks(2, 2)` | tile grid (ceil) | [23](23_block_iteration.md) |
| `CACategoricalIterator` | the cells sharing one category | `value.group_by_category(cat)` | length-`k`, one per category | [24](24_categories_and_grouping.md) |
| `CAGroupIterator` | a coordinate-classified group | `value[cat, nil]` | group slots × preserved band axes | [24](24_categories_and_grouping.md) |
| `CASegmentIterator` | a run of consecutive cells between two offsets | `value.segments(offsets: o)` | length-`k`, one per segment | [24](24_categories_and_grouping.md) |

The rule is: **choose a member by what a piece should be**, then call the reduction. The engine of each member is different and tuned for its own layout, but the surface is the same.

```ruby
a = CArray.int32(2, 3).seq
#  => [ [ 0, 1, 2 ],
#       [ 3, 4, 5 ] ]

a[nil, :>].mean          # slab: mean of each row
#  => [ 1.0, 4.0 ]

a.blocks(2, 2).sum       # block: sum of each (up-to) 2x2 tile
#  => [ [ 8, 7 ] ]
```

## The form-only base

All seven descend from `CAIterator`, a **form-only base**. It carries no engine of its own — each member supplies its own. What the base declares is only two things: the shared shape accessors (`shape` and `ndim`) and the list of reduction names every member is expected to provide.

`CAIterator` deliberately does **not** `include Enumerable`. That is a design decision, not an oversight. `Enumerable` would inject `min`, `max`, `sum`, `count`, `to_a`, and other methods — names that already mean something precise on this surface. If `Enumerable#min` leaked in, `it.min` might silently compare *pieces* against each other instead of folding *within* each piece, and the result would be a plausible-looking wrong answer with no error. So the family spells out its whole surface explicitly and lets nothing slip in behind it.

The same principle governs the abstract methods. If a member has not implemented a required reduction, calling it raises a clean `NotImplementedError` naming the member — never a wrong answer:

```
CAWindowIterator does not provide #map (optional)
```

An error is better than a silent fold in the wrong direction.

## The common reduction surface

Every member provides the reductions below. This is the surface the two reference members — `CASlabIterator` and `CACategoricalIterator` — both carry; the others are held to the same list.

```
sum  accumulate  prod  mean  min  max                     # tier 1
variance  stddev  all  any
variancep  stddevp  minmax                                # tier 2
median  percentile  quantile                              # tier 3 (order statistics)
first  last  nunique                                      # position / distinct
wsum  wmean                                               # weighted
count  count_not_masked  count_masked  elements           # count family
each  reduce                                              # generic iteration
```

Each of these is the **core CArray reduction lifted to the piece**. It is not a new implementation with its own rules; it is exactly the reduction from [Reduction and statistics](04_reduction_and_statistics.md), applied to one piece at a time. So the piece reduction inherits, unchanged:

- **the same result data type** — `sum` on an integer source answers in `int64` (`float64` past that range) in the family exactly as the core `sum` does, and `accumulate` is the same fold kept in the source's own type, wrapping at its width;
- **the same mask handling** — masked cells are skipped, and if the piece carries a mask the reduction is mask-aware;
- **the same empty / all-masked contract** — a piece with no contributing cells yields the reduction's identity where one exists (`0` for `sum`, `1` for `prod`, `0` for `count`) and `UNDEF` where none does (`mean`, `min`, `max`, the ratios, the order statistics). See [Reduction and statistics](04_reduction_and_statistics.md);
- **the same ε-close numeric contract** — floating reductions are accurate to a small relative error, not bit-exact.

`all` / `any` require a boolean payload, just as `CArray#all` / `#any` do.

A few worked calls, on the slab member as the reference:

```ruby
d = CA_FLOAT64([[1, 2, 3, 4],
               [5, 6, 7, 8]])
it = d[nil, :>]                      # slab per row

it.wmean(CA_FLOAT64([1, 1, 2, 2]))    # weighted mean per row
#  => [ 2.8333333333333335, 6.833333333333333 ]

it.median                            # median of each row
#  => [ 2.5, 6.5 ]

it.count_not_masked                  # contributing cells per row
#  => [ 4, 4 ]

it.elements                          # cells per piece (mask ignored)
#  => [ 4, 4 ]
```

### General methods: `each` and `reduce`

When the statistic is not in the named list, use `each` or `reduce`. `each { |piece| … }` visits every piece (without a block it returns an `Enumerator`, so `.map`, `.each_with_index`, and other `Enumerator` methods can be chained). `reduce { |piece| … }` folds each piece to one value with a block:

```ruby
d[nil, :>].reduce { |slab| slab.max - slab.min }   # range of each slab
#  => [ 3.0, 3.0 ]

d[nil, :>].each.map { |slab| slab.sum }
#  => [10.0, 26.0]
```

`reduce(init) { |acc, e| … }` is the inject-style form: the block receives each present element of the piece in turn. A masked element, and an element outside a window, is not passed, and a piece with no present element gives `init`. Each piece starts from its own copy of `init` (`init.dup`), so a block that changes `acc` in place, such as `acc << x`, does not carry into the next piece.

## Where the members differ

The differences matter as much as the shared surface, and they all follow from what a piece *is*.

| method | Slab | Window | Key window | Block | Categorical | Group | Segment |
|---|:--:|:--:|:--:|:--:|:--:|:--:|:--:|
| tier 1 / 2, `minmax`, `wsum` / `wmean` | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |
| `median` / `percentile` / `quantile` | ✓ | ✓ ¹ | ✓ | ✓ | ✓ | ✓ | ✓ |
| `first` / `last` / `nunique` | ✓ | ✓ ¹ | ✓ | ✓ | ✓ | ✓ | ✓ |
| count family, `elements`, `each` / `reduce` | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |
| `min_index` / `max_index` (position **within** a piece) | ✓ | ✓ | ✓ | ✓ | ✓ | — ² | ✓ |
| `min_addr` / `max_addr` (flat **source** address of the winner) | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |
| `map` (transform each piece, scattered back) | ✓ | — ³ | — ³ | ✓ | ✓ | ✓ | ✓ |
| `sort_addr` (sort each piece → source addresses) | ✓ | — ³ | — ³ | ✓ | ✓ | ✓ | ✓ |
| `cumsum` and the other running scans, `lag`, `rank_index`, `strip_mask(method:)` | ✓ | — ³ | — ³ | ✓ | ✓ | ✓ ⁴ | ✓ |

1. Window order statistics, `first`, `last` and `nunique` leave the UNDEF margin of the default `:skip` out of each window, as they leave out any masked cell. See [Window iteration](22_window_iteration.md).
2. A group preserves source order, so a *within-group* index is weak; the group offers the flat source address instead (see below).
3. A window's pieces overlap (a key window's too), and a window's margin cells are padding with no source address. A scatter-back (`map`), a source address for each cell (`sort_addr`) and a running value for each cell are therefore ill-defined, and these raise `NotImplementedError`.
4. A group's scans, `lag`, `rank_index` and `strip_mask` take `axis: :group`.

### Position — `_index` vs `_addr`

Two families of "where is the winner" methods coexist, and they answer different questions.

- **`min_index` / `max_index`** give the position of the extreme *within the piece*. A slab, window, or tile has a natural local index (`0`-based along the piece), usable with `take_along_axis`.
- **`min_addr` / `max_addr`** give the **flat address in the original array** of the winning cell — the index into `source.reshape(source.elements)`.

```ruby
m = CA_FLOAT64([[3, 1, 2],
               [6, 4, 5]])
it = m[nil, :>]

it.min_index    # position of the min within each row
#  => [ 1, 1 ]

it.min_addr     # flat address of each row's min in the source
#  => [ 1, 4 ]
```

Row 0's minimum is at local position `1`; that same cell is flat address `1` in the source. Row 1's minimum is at local position `1`, which is flat address `4`.

A group has no meaningful within-piece index — its cells keep source order rather than a compact local order — so it exposes `min_addr` / `max_addr` only, and no `min_index`. A window or block exposes the within-piece index.

### Member-specific methods

Beyond the common surface, each member adds methods that only make sense for it:

| member | extra methods |
|---|---|
| `CAWindowIterator` | `correlate(kernel)` / `convolve(kernel)`, the `bounds:` policy, and `min_count:` / `fill_value:` on every reduction for boundary strictness |
| `CAKeyWindowIterator` | `bounds` (the key range each window covered), `first_key` / `last_key`, `first_addr` / `last_addr`, `is_complete` |
| `CASlabIterator` | `sort_index` (within-axis rank, for `take_along_axis`), `map_slab` / `reduce_slab` block forms |
| `CAGroupIterator` | `labels` and the `axis_group` grouping machinery |
| `CACategoricalIterator` | `labels` |

## Calling conventions

Six of the seven members **bind the axis at construction time**. The pieces are chosen when the iterator is built, so the reduction itself takes no `axis`:

```ruby
a = CArray.int32(2, 3).seq

a[nil, :>].mean                    # slab — axis marked by the indexer
#  => [ 1.0, 4.0 ]

CArray.int32(6).seq.windows(-1..1).mean   # window — offsets fix the pieces
#  => [ 0.5, 1.0, 2.0, 3.0, 4.0, 4.5 ]

key = CA_FLOAT64([0, 10, 20, 90, 100])
CA_FLOAT64([10, 12, 14, 20, 22]).windows(on: key, before: 30.0).mean   # key window — the key and the width fix the pieces
#  => [ 10.0, 11.0, 12.0, 20.0, 21.0 ]

a.blocks(2, 2).mean                # block — tile size fixes the pieces
#  => [ [ 2.0, 3.5 ] ]
```

```ruby
val = CA_FLOAT64([10, 20, 30, 40, 50])
cat = CA_OBJECT(["a", "b", "a", "b", "a"]).categorize

val.group_by_category(cat).mean    # categorical — the label array fixes the pieces
#  => [ 30.0, 30.0 ]

CA_FLOAT64([1, 2, 3, 4, 5]).segments(offsets: [0, 2, 5]).mean   # segment — the offsets fix the pieces
#  => [ 1.5, 4.0 ]
```

### The group iterator is the exception

`CAGroupIterator` needs `axis: :group`. The reason is that the array indexer `value[cat, nil]` is overloaded: with a plain integer index it is an ordinary selection, and with a categorical it *can* be a grouping. To keep the two apart, a group reduction engages the grouping only with `axis: :group`. Without it, the value is reduced plainly.

```ruby
row_cat = CA_OBJECT(["x", "y", "x"]).categorize   # classifies axis 0
val     = CA_FLOAT64([[1, 2],
                     [3, 4],
                     [5, 6]])

val[row_cat, nil].mean(axis: :group)   # mean of each group, band axis preserved
#  => [ [ 3.0, 4.0 ],
#       [ 3.0, 4.0 ] ]

val[row_cat, nil].mean                 # no :group — reduced plainly
#  => 3.5
```

Groups `x` (rows 0 and 2) and `y` (row 1) each collapse to their mean along the classified axis, and the band axis (the two columns) is preserved. See [Categories and grouping](24_categories_and_grouping.md) for the grouping shapes and the `labels` machinery.

## Choosing a member

Pick by what a piece should be:

- **A statistic per row / column / plane** of a regular array → slab (`a[nil, :>]`). See [Slab iteration](11_slab_iteration.md).
- **A rolling / sliding statistic** (moving average, bounded convolution) → window (`a.windows`). See [Window iteration](22_window_iteration.md).
- **Pooling / downsampling** into non-overlapping tiles → block (`a.blocks`). See [Block iteration](23_block_iteration.md).
- **Group by a label** (one array of keys) → categorical (`value.group_by_category`). See [Categories and grouping](24_categories_and_grouping.md).
- **Group by axis coordinates** of a grid (month × region, a category map) → group (`value[cat, …]`). See [Categories and grouping](24_categories_and_grouping.md).

The full reference for the family, including the exact abstract contract and the optional-method rules, is `docs/IteratorFamily.md`.
