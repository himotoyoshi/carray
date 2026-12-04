# CACategoricalIterator — per-category reduction (`group_by_category`)

`value.group_by_category(cat)` groups the payload array `value` by the
categories of a [`CACategorical`](../objects/CACategorical.md) and returns a
**`CACategoricalIterator`** — an iterator over the categories whose reduction
methods (`sum`, `mean`, `median`, `variance`, …) return one value per category.

The categorical carries the classification; `value` is just the data. A cell of
`value` belongs to a category iff the corresponding cell of `cat` has that
category. `value` and `cat` must have the same number of elements (both are read
flat) — the per-fiber form below relaxes this, accepting a classifier shaped
for the reduce axis or for the kept cells instead.

```ruby
require "carray"

keys   = CA_OBJECT(%w[b a b c a b])
values = CA_INT32([10, 20, 30, 40, 50, 60])
cat    = keys.categorize                     # labels discovered: ["b", "a", "c"]

grp = values.group_by_category(cat)

grp.labels        #  => ["b", "a", "c"]
grp.elements      #  => [ 3, 2, 1 ]              cells per category
grp.sum           #  => [ 100, 70, 40 ]          int64, as CArray#sum
grp.accumulate    #  => [ 100, 70, 40 ]          int32, the fold kept in type
grp.mean          #  => [ 33.333…, 35.0, 40.0 ]  float64
grp.median        #  => [ 30.0, 35.0, 40.0 ]
```

Every result is a length-`k` CArray aligned to `cat.labels` (`k` = number of
groups, available as `#ngroups`): result cell `i` is the statistic of the cells
whose category is `labels[i]`. The category vocabulary is `#labels`.

Grouping by a categorical computes the order of its cells by category (an int64
per cell) once and keeps it on the categorical, so grouping several payload
columns by the same categorical computes it only once. It is freed with the
categorical.

## The reductions

Each one is the core `CArray` reduction lifted to the category, so the result
data type is whatever `CArray#<op>` promotes the value to — asked of the core
itself, not restated here.

| method | result data type | notes |
|---|---|---|
| `elements` | int64 | cells classified into the category (includes value-masked cells); alias `group_sizes` |
| `count` | int64 | present (non-masked) cells; `count` with no argument is `count_not_masked` |
| `count_not_masked` | int64 | present (non-masked) cells — the denominator the value reductions divide by |
| `count_masked` | int64 | masked cells in the category; `count(UNDEF)` is the same |
| `count(v)` | int64 | cells whose value equals `v` |
| `sum` | as `CArray#sum` | int64 for a signed integer value (uint64 for an unsigned one; float64 where a sum is out of that range), cmplx128 for a complex one, object for an object one — see `accumulate` to stay in the value's type |
| `accumulate` | value data type | the same fold kept in the value's own type, wrapping at its width (exact for a wide integer payload) |
| `wsum(w)` / `wmean(w)` | as `CArray#wsum` (an integer total for an integer value and integer weights) / float64 | weighted; `w` is a per-cell weight CArray in the source order (same elements as the value) |
| `prod` | as `CArray#prod` | as `sum`: int64 / uint64 for an integer value, float64 past that range; empty / all-masked category is the identity `1` |
| `min` / `max` | as `CArray#min` / `#max` | the value's own type (a boolean value widens to uint64, as in the core) |
| `mean` | as `CArray#mean` | float64 for an integer value, exact for an object one |
| `variance` / `stddev` | as `CArray#variance` / `#stddev` | sample (ddof = 1) |
| `median` | as `CArray#median` | = `percentile(50)` |
| `percentile(p)` | as `CArray#percentile` | `p` in `0..100`; for a fraction `q` use `percentile(q * 100)` |
| `quantile` | `Array<CArray>` | five-number summary `[min, Q1, median, Q3, max]` (no argument) |
| `minmax` | `Array<CArray>` | `[min, max]` pair |
| `variancep` / `stddevp` | as `CArray#variancep` / `#stddevp` | population (ddof = 0) |
| `min_index` / `max_index` | int64 | group-local index (position within the category's members) |
| `min_addr` / `max_addr` | int64 | flat source address of the min / max (indexes back into the raveled source) |
| `sort_addr` | int64 | length-`nvalid` flat source addresses that sort each group, group-major (see below) |
| `all` / `any` | boolean | boolean value data type only (as for `CArray#all` / `#any`) |
| `first` / `last` | as `CArray#first` / `#last` | the first / last present member, in source order; `UNDEF` for a category with none |
| `nunique` | int64 | distinct present members, as `CArray#nunique` counts them; 0 for a category with none |

`prod`, `all`, `any`, and `count(v)` are currently per-group fallbacks (they
delegate to the CArray reduction over each category's members); a fused kernel
for them is a later refinement.

The guiding rule is simple:

> **A category's statistic equals the CArray reduction over that category's
> members.** `grp.mean[i]` is `members.mean`, `grp.variance[i]` is
> `members.variance`, and so on.

So everything you know about how a reduction treats an ordinary array — how it
skips masked cells, what it returns on a short or empty array — carries over
unchanged to each group. The sections below spell out the consequences.

A value that carries a [Face](CAFace.md) — a `CATime` column, say — answers in
that Face, as the core does: `min`, `max` and `median` come back as a `CATime`
of elements. Which reductions a Face defines at all stays the core's business,
so one it does not (a sum of timestamps) refuses here too, in the core's words.

### Sorting within groups

`sort_addr` returns a single length-`nvalid` (`= elements.sum`) int64 array of
the flat **source** addresses that sort each category's members, laid out
group-major: segment `c` holds category `c`'s source addresses in
ascending-value order, and the segments follow `labels` order. Splitting it by
the `elements` prefix sum gives the per-group order, and gathering the source
by it yields the values grouped and sorted within each group:

```ruby
keys = %w[b a b c a b]
val  = CA_INT32([10, 30, 60, 40, 50, 20])
grp  = val.group_by_category(CA_OBJECT(keys).categorize)   # b={10,60,20}, a={30,50}, c={40}

grp.sort_addr                    #  => [ 0, 5, 2, 1, 4, 3 ]   flat source addresses
val.reshape(6)[grp.sort_addr]    #  => [ 10, 20, 60, 30, 50, 40 ]   sorted within b | a | c
```

A masked value sorts to the tail of its segment (as `CArray#sort` sends masked
cells to the end), so the first address of a segment is its minimum but the last
is the masked cell, not the maximum. There is no group-local sort index: the
grouped copy is already category-contiguous, so a group-local rank order is weak
— only the source-address form is offered, mirroring `min_addr` (kept) versus a
group-local min index into the source (skipped).

## Excluded cells

A category can exclude cells in two ways, both handled the same: the cell simply
does not join any group.

- **Out-of-vocabulary** — with a fixed vocabulary, a key that is not a label is
  dropped.
- **Masked category** — a masked cell of `cat` (see
  [`CACategorical`](../objects/CACategorical.md)) is dropped. The mask is authoritative: a
  cell whose code is masked is excluded even if the code itself is a valid
  category index.

```ruby
keys   = %w[x y z x q x]                        # 'q' is out of vocabulary
values = CA_FLOAT64([1, 2, 3, 4, 5, 6])
cat    = CA_OBJECT(keys).categorize(labels: %w[x y z w])   # 'w' never appears

grp = values.group_by_category(cat)
grp.labels   #  => ["x", "y", "z", "w"]
grp.elements    #  => [ 3, 1, 1, 0 ]     'q' at index 4 dropped; x = {1,4,6}
grp.sum      #  => [ 11.0, 2.0, 3.0, 0.0 ]
```

## Masks and missing values

Two masks meet here: the categorical's exclusion (above) and a mask carried by
`value` itself. They are different, and the difference shows up in the counts.

- `elements` counts the cells **classified** into a category — including cells whose
  `value` is masked.
- `count_not_masked` counts the **present** cells — the ones a reduction actually
  uses.

They agree unless `value` carries a mask.

```ruby
keys = %w[a a a b]
vals = CA_FLOAT64([10, 20, 30, 40]); vals[1] = UNDEF   # one value missing
cat  = CA_OBJECT(keys).categorize(labels: %w[a b c])

grp = vals.group_by_category(cat)
grp.elements             #  => [ 3, 1, 0 ]     cells classified into a / b / c
grp.count_not_masked  #  => [ 2, 1, 0 ]     present cells (a lost one)
grp.sum               #  => [ 40.0, 40.0, 0.0 ]     10 + 30, skipping the masked 20
grp.mean              #  => [ 20.0, 40.0, _ ]       40 / 2 present, not 40 / 3
```

`mean` divides by `count_not_masked`, exactly as `CArray#mean` skips masked
cells. See [Masks and missing values](../../guides/users/05_masks.md) for the mask contract.

### Empty and all-masked categories

A category with no present cells — either an empty category (no members) or one
whose members are all masked — reduces like an empty array. That means the
category behaves as though you reduced an empty CArray:

- `sum` returns the additive identity **`0`** (unmasked); `prod`-like identities
  follow the same rule.
- `mean`, `median`, `variance`, `stddev`, `min`, `max` return **`UNDEF`**
  (masked) — there is no value to report.
- the counts (`elements`, `count_not_masked`, `count_masked`) are always defined
  integers (`0`), never masked.

```ruby
# category 'c' above is empty:
grp.sum[2]              #  => 0.0        empty sum is the identity (unmasked)
grp.mean.is_masked[2]   #  => true       empty mean is undefined (masked)
```

Because the empty slot in `mean` / `variance` / … is a genuine masked cell (not a
magic number like `NaN`), a downstream calculation on `grp.mean` propagates the
missing-ness through the mask.

### Too few values: `min_count:` and `fill_value:`

The value reductions (`sum`, `accumulate`, `min`, `max`, `minmax`, `mean`,
`median`, `percentile`, `variance`, `stddev`, `variancep`, `stddevp`, `prod`,
`wsum`, `wmean`) take `min_count:` and `fill_value:` as the core reduction of
the same name does. A category with fewer than `min_count` present cells is
masked, and `fill_value` then fills the masked cells, those `min_count` made
and those an empty category gives. For `wsum` and `wmean` a cell is present
when its value and its weight both are:

```ruby
grp.mean(min_count: 2)                     #  => [ 20.0, _, _ ]
grp.sum(min_count: 2, fill_value: -1.0)    #  => [ 40.0, -1.0, -1.0 ]
```

### A single-value category

The sample variance divides by n − 1, so it has no value for a single value:
a single-value category is masked, the same as `CArray#variance` on a
one-element array. The population variance of one value is `0.0`:

```ruby
cat = CA_OBJECT(%w[a b b]).categorize
grp = CA_FLOAT64([5, 10, 20]).group_by_category(cat)
grp.variance    #  => [ UNDEF, 50.0 ]   'a' has one value
grp.variancep   #  => [ 0.0, 25.0 ]
```

## Iterating the categories

When you need something the named reductions do not cover, `each`, `reduce`, and
`map` hand you each category's members (a CArray, in `labels` order) so you can
compute it yourself — the same escape hatch as `each_slab` / `reduce_slab` /
`map_slab`.

```ruby
cat = CA_OBJECT(%w[a a b b]).categorize
grp = CA_FLOAT64([10, 20, 30, 40]).group_by_category(cat)

grp.each { |members| p members.to_a }      # side effect only; returns self
#  => [10.0, 20.0]
#  => [30.0, 40.0]

# reduce: one value per category (a custom per-category reduction)
grp.reduce { |members| members.max - members.min }   #  => [10.0, 10.0]
grp.reduce(0.0) { |acc, x| acc + x }                 #  => [30.0, 70.0]

# map: group-wise element-wise transform, back into a NEW array of the source
# shape (block returns a same-length CArray, or a scalar to broadcast)
grp.map { |members| members - members.mean }         #  => [-5.0, 5.0, -5.0, 5.0]
```

`each` with no block returns an `Enumerator`. An empty category yields an empty
array. `map` returns a new CArray shaped like the source `value` (the original
is untouched; use `value[] = grp.map { ... }` for in-place); cells in no category
are `UNDEF` in the result. The iterator does **not** mix in `Enumerable`, so only
the methods documented here are defined — a name that is not defined is a plain
`NoMethodError`, not a wrong answer.

The result of `map` has the value's data type, or `data_type:` when you give
one. A [Face](CAFace.md) value gives a result in the same Face (a `CATime`
column maps to a `CATime`); a read-only Face — a categorical, a const string —
cannot be written cell by cell, so its result is an object array of the surface
values.

### Running values within a category

`cumsum`, `cumprod`, `cummax`, `cummin` and `cumcount` are the running
counterparts of the reductions: the result is shaped like the source, and each
cell holds its category's running value up to and including it, in source
order. A cell in no category is `UNDEF`; a masked cell inside a category holds
the running value, as `CArray#cumsum` does.

```ruby
grp.cumsum     #  => [10.0, 30.0, 30.0, 70.0]
grp.cumcount   #  => [1, 2, 1, 2]
```

Each answers as the core scan of the same name does over the category's
members: the data type is the core's (`cumsum` of a boolean is uint64), a Face
keeps its Face (`cummin` of a `CATime` column is a `CATime`), and a scan the
core refuses (`cumsum` of a `CATime` column) is refused here, in the core's
words.

`lag(n)` gives each cell the value `n` steps earlier among its category's
members, in source order, as `CArray#lag` does along an axis: a cell with no
such member is `UNDEF`, so a lag never reaches into another category. A
negative `n` looks ahead. With `axis:` the categorical classifies the
positions along that axis, as for the scans.

```ruby
v   = CA_FLOAT64([10, 20, 11, 21, 12])
grp = v.group_by_category(CA_OBJECT(%w[a b a b a]).categorize)
grp.lag        #  => [UNDEF, UNDEF, 10.0, 20.0, 11.0]
v - grp.lag    #  => the change since the previous member of the same category
```

`strip_mask(method: :forward)` / `strip_mask(method: :backward)` fill each masked
cell from its category's members (the last present one before it, or the next
one after it), never from another category; a cell with nothing to carry
stays masked, and the value itself is not modified.

`rank_index` ranks each cell among its category's members (int64, `0` the
smallest), with the keywords of `CArray#rank_index` (`descending:`, `method:
:ordinal` or `:dense`, `kind:`); a masked cell, and a cell in no category, is
`UNDEF`.

```ruby
grp.rank_index      #  => [0, 0, 1, 1, 2]
```

## N-dimensional value and categorical

`value` and `cat` may be N-dimensional; both are read flat, so the result is
still a length-`k`, one-per-category array. Cells are grouped by category
regardless of position.

```ruby
keys = CA_OBJECT([%w[a b], %w[b a]])      # 2x2
vals = CA_FLOAT64([[1, 2], [3, 4]])
grp  = vals.group_by_category(keys.categorize)
grp.labels   #  => ["a", "b"]
grp.sum      #  => [ 5.0, 5.0 ]     a = {(0,0), (1,1)}, b = {(0,1), (1,0)}
```

## Reducing along an axis (`axis:`)

Everything above reads both arrays flat and answers one value per category.
Given `axis:`, the reduction is done **per fiber** instead: the value is cut into
fibers along that axis, each fiber is grouped, and the axes that were not reduced
are kept.

```ruby
temp = CA_FLOAT64([[10, 12, 14],          # 4 days x 3 stations
                  [11, 13, 15],
                  [20, 22, 24],
                  [21, 23, 25]])
day  = CA_OBJECT(%w[weekday weekday weekend weekend]).categorize

grp = temp.group_by_category(day)
grp.mean(axis: 0)   #  => [[10.5, 12.5, 14.5],     weekday, per station
                    #      [20.5, 22.5, 24.5]]     weekend, per station
```

The result is shaped `[k, *value.shape without axis]` — the category axis first,
then the axes that were kept. Above that is `[2, 3]`: two categories by three
stations.

### What the classifier may look like

The classifier does not have to line up cell-for-cell with the value. Three
shapes are accepted, told apart by shape:

| `cat.shape` | one category per … |
|---|---|
| `[value.shape[axis]]` | position along the reduce axis — every fiber classified the same way (above) |
| `value.shape` | cell — each fiber classified independently |
| `value.shape` without `axis` | kept cell — the classification is a property of the position, not of the fiber |

The second gives each fiber its own grouping:

```ruby
flag = CA_OBJECT([%w[ok bad ok],
                  %w[ok ok bad],
                  %w[bad ok ok],
                  %w[ok ok ok]]).categorize
temp.group_by_category(flag).mean(axis: 0)
#  => [[14.0, 19.333…, 21.0],    "ok" cells of each station
#      [20.0, 12.0,    15.0]]    "bad" cells of each station
```

The third classifies the kept cells, so each of them belongs to one category and
a result row holds that category's cells and the identity elsewhere:

```ruby
site = CA_OBJECT(%w[north south south]).categorize   # one per station
temp.group_by_category(site).sum(axis: 0)
#  => [[62.0,  0.0,  0.0],       north: station 0 summed over the days
#      [ 0.0, 70.0, 78.0]]       south: stations 1 and 2
```

When the first and the third shape are both possible — a square value makes that
happen — the first is taken. A classifier fitting none of the three is refused,
with all three named.

### Which reductions take it

`sum`, `mean`, `min`, `max`, `minmax`, `prod`, `accumulate`, `count`,
`count_not_masked`, `variance`, `stddev`, `variancep`, `stddevp`, `median`,
`percentile(p)`, `all`, `any`, and `wsum(w)` / `wmean(w)`.

`median` and `percentile` with `axis:` take each group's cells and ask the core
for its order statistic along the axis, one call per group, so the answer is
the core's — an empty group is `UNDEF`, as for `mean`. With many groups this is
slower than the other reductions, which run once over the whole value.

`quantile` does not take `axis:`; use `percentile` for each fraction. Neither
do `count(v)`, `count_masked`, `elements`, and the index and address members.

The running values (`cumsum`, `cumprod`, `cummax`, `cummin`, `cumcount`) and
`map` take `axis:` too, when the categorical classifies the positions along the
axis (its shape is `[value.shape[axis]]`). They keep the source shape: each cell
holds its category's running value along the axis, per fiber, and `map` hands
the block each category's positions along the axis with every other axis kept.

```ruby
temp.group_by_category(day).cummax(axis: 0)   # running maximum per station,
                                              # within weekdays and within weekends
temp.group_by_category(day).map(axis: 0) { |g| g - g.mean }
```

A categorical shaped otherwise is refused, since a running value follows the
positions along the axis.

`wsum` / `wmean` want a weight array of the value's shape exactly; broadcast it
yourself before passing it.

### When the values are read

A reduction with `axis:` reads the value array when you call it, so a write
through the source between two calls is visible to the second. The reductions
without `axis:` work from a copy laid out when the iterator was built, and do not
see such a write — build a new iterator for that.

Asking for several `axis:` statistics runs the fused kernel once for each.
Keep the result if you want to share one run; `minmax(axis:)` already takes both
of its answers from a single run.

## Relationship to `axis_group`

Both group a categorical, but they answer different needs:

- [`axis_group`](AxisGroup.md) groups a **grid** by coordinate categoricals along
  chosen axes and scatters the monoid reductions (`sum`, `mean`, `min`, `max`,
  `variance`) directly into the group cells — no intermediate copy, so peak
  memory stays flat. Reach for it when you group along axes and want a monoid.
- `group_by_category` lays the values out as category-contiguous blocks once and
  then folds each block. This materialization is what lets it serve the **order
  statistics** (`median`, `percentile`) — which need every value of a
  group held together — and to answer several statistics on the same grouping
  cheaply. Reach for it for a flat categorical, for order statistics, or when you
  want many statistics per group.

## Relationship to `segments`

`group_by_category` is a sort followed by a segment reduction. The sort gathers
the value so that each category is one contiguous run of a copy; every reduction
without `axis:` is then the [`CASegmentIterator`](CASegmentIterator.md) reduction
over that copy, and `CACategoricalIterator` descends from `CASegmentIterator`.
When the pieces are already contiguous in the value — rows of a sparse matrix,
records of a ragged array — `value.segments(offsets: o)` gives the same
reductions without the sort.

## See also

- [`CACategorical`](../objects/CACategorical.md) — the classifier this consumes.
- [`AxisGroup`](AxisGroup.md) — grid group-by along axes (the scatter path).
- [`CASegmentIterator`](CASegmentIterator.md) — the same reductions over runs already contiguous in the value.
- [Masks and missing values](../../guides/users/05_masks.md) — the mask contract the
  reductions follow.
- [Reduction and statistics](../../guides/users/04_reduction_and_statistics.md) — the
  per-array reductions each group delegates to.
