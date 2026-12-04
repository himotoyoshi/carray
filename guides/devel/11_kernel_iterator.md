# 11 The kernel iterator

> **Status: draft.** Written through once; not yet re-verified against a live
> build. See [README](README.md) for conventions.

The kernel iterator is the **default surface** for writing a per-axis
kernel. It feeds any of CArray's ~22 view kinds to your code through one
uniform interface, so you write the computation and nothing else — no
materialisation, no attach/detach, no outer-axis walk, no mask gather. This
chapter walks the engine surface end-to-end; the generator that emits the
typical kernel for you is [ch. 12](12_mkkernel_dsl.md).

> **Before touching the engine** (`ext/ca_kernel_iterator.c`), read the
> engine-internals memo first.
> This chapter covers the *author surface* — the freeze contract below
> insulates you from the engine internals' planned overhaul.

## The two-tier freeze contract

The surface is deliberately split into a **frozen** author-facing layer and
a **free-to-refactor** engine. The point is that the engine can be
re-implemented across all of 3.x without breaking a single ext-gem kernel.
`rake kernel_surface_check` (`utils/check_kernel_surface_freeze.rb`)
mechanically pins the frozen names.

**Frozen** (never rename / re-arity / change semantics — additions only):

- the author macros — the `CA_FOR_EACH_SLAB` (and `_SLAB_INOUT`),
  `_FIBER` (including `_FIBER_PAIR` / `_FIBER_PAIR_MASKED`) and `_WHOLE`
  families; the `CA_SLAB_REDUCE_*` / `CA_SLAB_MAP_T` / `CA_SLAB_SCAN_T` /
  `CA_SLAB_SCAN_TA` suites, except the macros only the kernel generator
  emits (listed under Internal below); `CA_L2_FOR_EACH`; the mask helper
  `CA_FOR_EACH_UNMASKED`;
- the raw entry points the macros expand to — `ca_iter_state_init_l1`,
  `ca_iter_state_init_l2`, `ca_iter_state_init_l2_paired`,
  `ca_iter_state_next_slab`, `ca_iter_state_next_slab_axes`,
  `ca_iter_state_sync_slab`, `ca_iter_state_finish`,
  `ca_iter_state_close`, `ca_iter_check_init`, `ca_iter_check_same_shape`;
- the author entry points beside them — `ca_iter_ensure` (a body that can
  raise) and `ca_iter_register_source_kind` (an externally installed view
  class);
- the tokens authors write literally — `CA_SLAB_AXES`, `CA_SLAB_WHOLE`,
  `CA_KERNEL_READ`, `CA_KERNEL_WRITE`, `CA_KERNEL_NO_MASK`,
  `CA_KERNEL_FIBER_CONTIG`, `CA_ITER_SRC_ATTACH`, `CA_ITER_OK`,
  `CA_ITER_ERR_NOT_CHEAP`, `CA_ITER_ERR_POLICY`, `CA_ITER_ERR_FLAGS`,
  `CA_ITER_ERR_READONLY`, `CA_ITER_ERR_MASK`, `CA_ITER_ERR_MASK_NOT_ALLOWED`
  (`CA_SLAB_FREE` and the routing tokens are internal);
- the slab-delivery state fields a kernel reads — `slab_ndim`, `slab_dims`,
  `slab_strides`, `slab_mask_strides`, `slab_elements`, `outer_ndim`,
  `outer_axes`, `outer_dims`;
- the identifiers injected into the body-macro expressions — `v` (current
  element), `r` (output cell), `w` (parallel-array weight), `acc`
  (accumulator), `idx` (flat slab index), `first` (first-unmasked flag).

**Internal** (refactor freely): the bodies of the state-machine functions (their names and signatures are frozen, above) and the engine's own functions such as `ca_iter_can_alias`; the macros only the kernel generator (`ext/mkkernel.rb`) emits — `CA_SLAB_REDUCE_SUM8_EX` / `MIN8_EX` / `MAX8_EX` / `STAR8_EX`, `CA_SLAB_REDUCE_T_MIN_EX` / `_MAX_EX` / `_STAR_EX`, `CA_SLAB_REDUCE_SUM8_NARROW_EX` / `M2_NARROW_EX`, `CA_SLAB_REDUCE_T_SETTLE` with `CA_SLAB_SETTLE_BLOCK`, and `CA_SLAB_SCAN_T_GATED`; the `alias_mode` / `src_kind` routing constants (`CA_ITER_ALIAS_*`, the `CA_ITER_SRC_*` kinds other than `CA_ITER_SRC_ATTACH`, `CA_KERNEL_CHUNK_HINT` and `CA_SLAB_FREE`); and every non-frozen `ca_iter_state` field (scratch, fiber-cache, descriptor cache, stack-tile cache, …). Except `CA_SLAB_FREE`, which stays visible as a value of `ca_slab_policy_t`, the installed headers do not declare these, so an extension cannot use them. An extension sees the non-frozen part of `ca_iter_state` as one opaque array, `_carray_private`; the struct keeps its fixed size, `CA_ITER_STATE_SIZE`.

Adding new surface is fine and expected (a new flag bit, a new `_EX`
macro variant, a new catalog macro). Changing a frozen name is a 3.x
breaking change — update the doc contract and the guard in the same
commit.

## Whole, fiber, slab: the three grains

The iterator delivers data at one of three granularities:

- **`CA_FOR_EACH_WHOLE`** hands you the whole array as one contiguous
  run, in row-major order: `p[i]` for `i` in `0...n`, and the body runs
  once. It is the grain for a kernel that wants every cell and no axes —
  a whole-array scan, a hash of the values, a copy into a library
  buffer. Contiguity is kept by copying when it has to be: a source that
  does not lend contiguous memory (a transpose, a strided block, a
  selection, a converting view) is gathered first. A reduction that also
  runs per axis is better written once with `CA_FOR_EACH_SLAB` over the
  chosen axes, every axis for the whole array — which also reads a
  strided source in place.

- **`CA_FOR_EACH_SLAB`** hands you a contiguous *multi-dimensional*
  sub-block (a **slab**) per outer-axis position. You read it through the
  frozen `slab_*` fields. This is the general grain — multi-axis
  reductions, per-axis maps.
- **`CA_FOR_EACH_FIBER`** hands you a single 1-D run with the **data
  contiguity guaranteed**: you index `p[i]` with no stride arithmetic. It
  is the right grain for kernels that *require* contiguity — sort, search,
  per-axis SIMD, handing a fiber to libc `qsort`.

The six FIBER forms compose the contiguity guarantee with masking, an
output operand and a second source:

| Form | What it delivers |
|------|------------------|
| `CA_FOR_EACH_FIBER` | contig data (`p[i]`); no mask cursor (masked cells read as values; add `CA_KERNEL_NO_MASK` to refuse a masked source) |
| `CA_FOR_EACH_FIBER_INOUT` | + a parallel contig output (`p_out[i]`) |
| `CA_FOR_EACH_FIBER_MASKED` | + contig mask (`m[i]`) |
| `CA_FOR_EACH_FIBER_INOUT_MASKED` | + both |
| `CA_FOR_EACH_FIBER_PAIR` | one contig fiber from **each of two sources** at the same position |
| `CA_FOR_EACH_FIBER_PAIR_MASKED` | + both mask cursors |

The engine picks alias (zero-copy when the fiber stride permits) or
per-fiber materialise (including per-fiber mask gather for non-innermost
axes) — invisibly to the kernel.

## The author-facing macros: signatures at a glance

The single-input slab walk:

```c
CA_FOR_EACH_SLAB(st, ca, axes, naxes, flags, p, m)
        /* ca_iter_state st; char *p; boolean8_t *m;
           int8_t axes[]; int8_t naxes; uint32_t flags;
           (policy = CA_SLAB_AXES is implicit) */
```

The input-output slab walk (map kernels):

```c
CA_FOR_EACH_SLAB_INOUT(st_in, st_out, ca_in, ca_out,
                       axes, naxes,
                       p_in, p_out, m_in, m_out)
```

The whole-array pair — the whole array as one contig run:

```c
CA_FOR_EACH_WHOLE       (st, ca, flags, p, n);
CA_FOR_EACH_WHOLE_MASKED(st, ca, flags, p, n, m);
        /* ca_iter_state st; char *p; ca_size_t n; boolean8_t *m;
           m is NULL when the source has no mask */
```

The fiber family — contig 1-D delivery, axis pinned to a single value:

```c
CA_FOR_EACH_FIBER       (st, ca, axis, flags, p, n);
CA_FOR_EACH_FIBER_MASKED(st, ca, axis, flags, p, n, m);
CA_FOR_EACH_FIBER_INOUT (st_in, st_out, ca_in, ca_out, axis,
                         flags, p_in, p_out, n);
CA_FOR_EACH_FIBER_INOUT_MASKED(st_in, st_out, ca_in, ca_out, axis,
                               flags, p_in, p_out, n, m);
CA_FOR_EACH_FIBER_PAIR  (st_a, st_b, ca_a, ca_b, axis,
                         flags, p_a, p_b, n);
CA_FOR_EACH_FIBER_PAIR_MASKED(st_a, st_b, ca_a, ca_b, axis,
                              flags, p_a, p_b, n, m_a, m_b);
```

The `PAIR` forms are for a C routine that takes two vectors of equal
length -- a dot product, a correlation, an interpolation of `y` over `x`.
Both sources are walked along the same axis and must agree in shape; the
masked form yields both mask cursors, since whether a cell may be used is
a question about both fibers.

Each fiber macro auto-sets `CA_KERNEL_FIBER_CONTIG`; the engine guarantees
contig data delivery (gathers strided fibers into per-state scratch when
needed). The INOUT and PAIR macros require their two arrays to have the
same shape (`ndim` and every `dim[k]`) and raise `ArgumentError` before
opening either walk when they do not.

L2 inner-loop helper — fast-path contig within a strided callback:

```c
CA_L2_FOR_EACH(T, ptr, n, stride, p, body);
```

It wraps an L2 callback signature `(ptr, n, stride_bytes)` with a
`stride == sizeof(T)` fast-path branch. When the runtime stride matches
the element size, `body` runs against a `T *p` that the compiler can
autovectorise; otherwise `p` is recomputed per iteration.

## The four-part kernel form

Every kernel — generated or hand-written — has the same shape. The single-
axis float64 sum below is what the macros expand to:

```c
static VALUE
rb_ca_sum_one_axis (volatile VALUE self, VALUE vaxis)
{
  CArray *ca, *co;
  int8_t  slab_axes[1];

  /* Block 1: input */
  GetCArray(self, ca);
  slab_axes[0] = (int8_t) NUM2INT(vaxis);

  /* Block 2: output (dims derived from slab_axes) */
  volatile VALUE vout = rb_ca_new_reduced(self, slab_axes, 1, CA_FLOAT64, 0);
  GetCArray(vout, co);

  /* Block 3: iter init */
  ca_iter_state st;
  int rc = ca_iter_state_init_l2(&st, ca, CA_SLAB_AXES, slab_axes, 1, 0);
  if ( rc != CA_ITER_OK ) rb_raise(rb_eRuntimeError, "init failed rc=%d", rc);

  /* Block 4: per-slab walk */
  double     *op = (double *) co->ptr;
  char       *p;
  boolean8_t *m;
  ca_size_t   out_i = 0;
  while ( ca_iter_state_next_slab_axes(&st, &p, &m) ) {
    double    acc    = 0.0;
    ca_size_t stride = st.slab_strides[0];
    ca_size_t n      = st.slab_dims[0];
    for ( ca_size_t j = 0; j < n; j++ ) {
      if ( m == NULL || !m[j * st.slab_mask_strides[0]] )
        acc += *(double *)(p + j * stride);
    }
    op[out_i++] = acc;
  }
  ca_iter_state_finish(&st);
  return vout;
}
```

What you wrote: the accumulation. What you did **not** write — and this is
the whole point — view materialisation (the source could be a transposed
view, a CAStride chain, a slice; same code works), parent attach/detach,
output dim calculation, the outer-axis walk, and the mask gather. The
iterator delivered all of it.

## The state machine: full entry-point reference

The six frozen entry points every walk goes through (the other frozen
functions, `init_l2_paired`, `close`, `ca_iter_check_init`,
`ca_iter_check_same_shape`, `ca_iter_ensure` and
`ca_iter_register_source_kind`, are listed in the freeze contract above):

```c
int  ca_iter_state_init_l1 (ca_iter_state    *st,
                            struct _CArray   *src,
                            ca_slab_policy_t  policy,
                            int8_t           *axes,
                            int8_t            naxes,
                            uint32_t          flags);

int  ca_iter_state_init_l2 (ca_iter_state    *st,
                            struct _CArray   *src,
                            ca_slab_policy_t  policy,
                            int8_t           *axes,
                            int8_t            naxes,
                            uint32_t          flags);

int  ca_iter_state_next_slab         (ca_iter_state *st,
                                      char         **out_ptr,
                                      boolean8_t   **out_mask,
                                      ca_size_t     *out_n);

int  ca_iter_state_next_slab_axes    (ca_iter_state *st,
                                      char         **out_ptr,
                                      boolean8_t   **out_mask);

void ca_iter_state_sync_slab         (ca_iter_state *st);
void ca_iter_state_finish            (ca_iter_state *st);
```

The engine also has an alias-eligibility predicate, `ca_iter_can_alias(ap, level)`. It is internal to carray: the installed headers do not declare it, and a kernel does not call it (the walk decides for itself; see "`ca_iter_can_alias` and the level-aware decision" below).

### `init_l1` vs `init_l2` — picking a level

- **`init_l1`** prepares an **L1 contig** walk. The kernel sees one slab
  yielded by `ca_iter_state_next_slab` with stride implicit at `bytes`.
  Source routing: entity / CAStride-contig → alias; CAStride non-contig →
  scratch path (`ca_copy_data` compose-fold gathers into a malloc'd
  buffer); descriptor views and `CA_ITER_SRC_ATTACH` views → scratch;
  a source the classifier does not recognise → `CA_ITER_ERR_NOT_CHEAP`.
  `init_l1` takes `CA_SLAB_WHOLE` only.
- **`init_l2`** prepares an **L2 strided** walk over the axes you name.
  The kernel sees per-slab pointers and reads the byte strides from the
  state. Source routing covers entity / CAStride contig (alias),
  CAStride non-contig (strided over the root, no scratch, when the root
  lends memory; a gathered scratch when it does not), and the
  descriptor-framework views (CAGrid / CASelect / CAWindow / CAShift / CSA) via the
  per-axis-descriptor engine. `init_l2` takes `CA_SLAB_AXES` only; to
  walk the array one strided row at a time, name the last axis.

`init_l2` is the entry point modern kernels use; `init_l1` is kept for
strictly contig-only paths.

### The two `next_slab*` callees

The two pull variants correspond to two slab grains. **Use the one
that matches your init**:

- `ca_iter_state_next_slab` — paired with `init_l1`. Yields one whole
  contig 1-D slab (the whole array in step 1; later phases may chunk it).
- `ca_iter_state_next_slab_axes` — paired with `init_l2(... CA_SLAB_AXES,
  axes, naxes, ...)`. This is the K-D slab API: the kernel reads
  `st.slab_dims[]` / `st.slab_strides[]` (constant across the walk) and
  walks slabs with a multi-dimensional offset computation.

A pull returns 1 with the cursor populated, or 0 to signal end-of-walk.
After a 0 return all subsequent calls return 0.

### `sync_slab` and `finish`

After each `next_slab*` + body, the caller invokes `sync_slab`
**unconditionally**. The state machine internally branches on `alias_mode`:

- READ walk (`!(flags & CA_KERNEL_WRITE)`) → no-op.
- alias path (no scratch) → no-op; the kernel wrote to parent storage
  directly through `alias_ptr`.
- scratch path → send back the cells the kernel changed in the scratch.

A view can show one root cell more than once: a repeated index
(`a[CA_INT64([0, 0, 2]), nil]`), a `tile`, a stack or meld that holds the
same parent twice. When a kernel writes such a view, which of the values
written to the repeated positions the root cell ends with is not
specified. It depends on the route the walk takes, and a value equal to
the one the kernel was given is not sent back. The same holds for a view
that reads several root cells as one, such as the mask of a `refer` to a
wider type (each of its cells is the OR of the cells under it): a cell
written with the value it was given is not sent back, so what its root
cells end with is not specified.

`finish` releases everything: scratch buffers, attached parents, fiber
caches, the K-parent ptr cache for CAStack, the per-tile cache, the
descriptor-framework cache. Calling `finish` after a successful init is
mandatory; calling it after a failed init (`init_l2` returned an
`ERR_*`) is **not** required — the engine releases resources on the
error path.

### Two states walked together

A kernel that reads one array and writes another holds two states in the
same frame. Open the second one with `ca_iter_state_init_l2_paired`:

```c
int  ca_iter_state_init_l2_paired (ca_iter_state    *st,
                                   ca_iter_state    *first,
                                   struct _CArray   *src,
                                   ca_slab_policy_t  policy,
                                   int8_t           *axes,
                                   int8_t            naxes,
                                   uint32_t          flags);
```

It takes what `init_l2` takes, plus the state already open. When either
walk later raises (a gather or a write-back through a source's slots),
the engine finishes both; with plain `init_l2` it would finish only the
one that raised and jump over the other. If opening the second state
raises or is declined, the first is finished before the function
returns, so there is nothing left to close. The `_INOUT` macros open
their states this way.

## The slab-delivery contract (frozen kernel-readable state)

When `init_l2(... CA_SLAB_AXES ...)` succeeds, the kernel reads:

| Field | Type | Meaning |
|-------|------|---------|
| `st.slab_ndim` | `int8_t` | number of slab axes (= `naxes`) |
| `st.slab_dims[k]` | `ca_size_t` | size along slab axis k, k ∈ [0..slab_ndim) |
| `st.slab_strides[k]` | `ca_size_t` | data byte stride along slab axis k |
| `st.slab_mask_strides[k]` | `ca_size_t` | mask element stride (`boolean8_t` units) |
| `st.slab_elements` | `ca_size_t` | Π slab_dims |
| `st.outer_ndim` | `int8_t` | = `src->ndim - slab_ndim` |
| `st.outer_axes[k]` | `int8_t` | complement of `slab_axes` (= the iterator's outer walk) |
| `st.outer_dims[k]` | `ca_size_t` | dim along outer axis k |

The same fields are populated by the FIBER family with `slab_ndim == 1`
and `slab_dims[0] = n` (the fiber length).

The slabs are handed out in row-major order over `outer_dims`, the last
outer axis fastest. A kernel that writes one output per slab keeps its own
position over `outer_dims` and advances it the same way; the engine's own
position is in the private part of the state.

### Walking a K-D slab

Within the body of one `next_slab_axes` call, the kernel walks the slab
with `slab_dims[]` and `slab_strides[]`. The canonical inner walk is:

```c
ca_size_t idx = 0;
ca_size_t s[CA_RANK_MAX] = {0};
for (ca_size_t i = 0; i < st.slab_elements; i++) {
  /* compute data and mask offsets from s[] */
  ca_size_t d_off = 0, m_off = 0;
  for (int8_t k = 0; k < st.slab_ndim; k++) {
    d_off += s[k] * st.slab_strides[k];
    m_off += s[k] * st.slab_mask_strides[k];
  }
  if (m == NULL || !m[m_off]) {
    T v = *(T *)(p + d_off);
    /* ... reduce, map, scan ... */
  }
  /* carry-walk s[] row-major */
  for (int8_t k = st.slab_ndim - 1; k >= 0; k--) {
    if (++s[k] < st.slab_dims[k]) break;
    s[k] = 0;
  }
  idx++;
}
```

In practice you never write this — the body-macro suite below expresses
the same walk in three lines.

## Slab policies

`policy` to `init_l1` / `init_l2`:

```c
typedef enum {
  CA_SLAB_FREE  = 0,    /* engine-chosen chunk; reserved */
  CA_SLAB_AXES  = 1,    /* user-pinned slab axes (the default) */
  CA_SLAB_WHOLE = 2     /* whole array in one slab */
} ca_slab_policy_t;
```

`CA_SLAB_AXES` is the workhorse — it is what gives reductions / scans /
maps their per-axis semantics, and the only policy `init_l2` takes.
`CA_SLAB_WHOLE` is the L1 entry point for "give me everything as one
contig run"; `init_l2` refuses it with `CA_ITER_ERR_POLICY`. `CA_SLAB_FREE` is reserved for
a chunk-hinted walk; init returns `CA_ITER_ERR_POLICY` for it.

## Kernel flags

`flags` (bitfield) to `init_l1` / `init_l2`:

```c
#define CA_KERNEL_READ          0x0   /* default; no flag = READ */
#define CA_KERNEL_WRITE         0x1   /* kernel scatters back; sync timed */
#define CA_KERNEL_NO_MASK       0x2   /* reject masked source */
#define CA_KERNEL_FIBER_CONTIG  0x8   /* gather strided fibers into scratch */
```

(`0x4` is reserved; carray declares it only for its own build, and init
refuses it with `CA_ITER_ERR_FLAGS`.)

Choose them based on what the kernel needs:

- A pure reduction reads `CA_KERNEL_READ` (= no flag). The kernel writes
  to its own output entity, not the source.
- A per-axis transform that writes back into the source sets
  `CA_KERNEL_WRITE`. The engine then runs `sync_slab` to scatter each
  slab's results back through the view's access pattern, with sync timed
  correctly relative to the outer walk. Writing to a read-only view is
  rejected with `CA_ITER_ERR_READONLY`.
- A kernel that genuinely cannot accept a masked source declares
  `CA_KERNEL_NO_MASK`; the engine then rejects a masked source rather
  than silently dropping the mask. A source that has a mask is refused
  even when no cell is masked (after `unmask`, say): the engine looks at
  whether the mask exists, not at its cells. The `_FIBER` forms without MASKED in
  the name hand out no mask cursor; without `CA_KERNEL_NO_MASK` a masked
  source is walked with its masked cells read as values.
- `CA_KERNEL_FIBER_CONTIG` is set internally by the FIBER macros — direct
  callers leave it clear to get the legacy L2-strided semantic.

## Error codes

`init_l1` / `init_l2` return one of:

```c
#define CA_ITER_OK                     0
#define CA_ITER_ERR_NOT_CHEAP          1   /* source not recognised (a view with no attach slot) */
#define CA_ITER_ERR_POLICY             2   /* policy not implemented, or axes refused */
#define CA_ITER_ERR_FLAGS              3   /* flag combination invalid; also NULL st / src */
#define CA_ITER_ERR_READONLY           4   /* WRITE on read-only view */
#define CA_ITER_ERR_MASK               5   /* reserved: never returned */
#define CA_ITER_ERR_MASK_NOT_ALLOWED   6   /* NO_MASK + masked src */
```

On error the engine releases anything it claimed; `finish` is not
required. The block-form macros raise `RuntimeError` naming the code
(`kernel iterator: ... (rc=N)`), and neither the body nor `finish` runs.
A kernel that wants to handle a refusal itself reads the code from the
raw API.

## The body-macro suite

Hand-writing the K-D walk is rarely necessary. The frozen macros express
the common shapes with the injected identifiers (`v` = current value,
`acc` = accumulator, `r`/`w` = output / weight cells, `idx`, `first`).

### Reductions

The base reducer:

```c
CA_SLAB_REDUCE_T(T, st, p, m, acc, INIT, REDUCE);
        /* T:        element load type (double, int32_t, ...)
           acc:      lvalue (any numeric type) — receives the result
           INIT:     initial value expression (0, 0.0, -INFINITY, ...)
           REDUCE:   statement folding `v` (T) into `acc`. e.g.
                       acc += v                       (sum)
                       if (v > acc) acc = v           (max)
                       if (v == target) acc += 1      (count_equal) */
```

The "EX" form exposes a `masked_cnt` lvalue that the macro increments on
every skipped cell — needed when a kernel's mask policy depends on the
count of masked cells (e.g. variance's `min_count` policy):

```c
CA_SLAB_REDUCE_T_EX(T, st, p, m, acc, INIT, REDUCE, masked_cnt);
```

### Stopping once the answer is settled

A fold whose result can be decided before the end of the slab (`any`
at the first true cell, `all` at the first false one) can stop early:

```c
CA_SLAB_REDUCE_T_SETTLE(T, st, p, m, acc, INIT, REDUCE, SETTLED);
        /* SETTLED: e.g. acc for any, !acc for all */
```

The slab is walked in blocks of `CA_SLAB_SETTLE_BLOCK` cells. Each block
is the same branch-free loop as `CA_SLAB_REDUCE_T_EX`, and `SETTLED` is
tested between blocks, so a slab that never settles keeps the speed of
the plain fold. Masked cells are skipped. `idx` and the masked count are
not provided. The kernel generator emits it for `all` / `any` / `none`;
it is not part of the author surface.

### SIMD-licensed reductions

A sum has a variant that licenses the compiler to reassociate the
accumulator (= ε-close, not bit-exact):

```c
CA_SLAB_REDUCE_T_PLUS_EX(T, st, p, m, acc, INIT, REDUCE, masked_cnt);
        /* #pragma omp simd reduction(+:acc) */
```

Pass a throwaway `ca_size_t` for `masked_cnt` when the count is not
needed. The min / max / product counterparts (`_MIN_EX` / `_MAX_EX` /
`_STAR_EX`) are emitted by the kernel generator for kernels that do not
take its 8-way form, and are not part of the author surface.

The macros apply the SIMD pragma **only in the no-mask + innermost-contig
branch**. Masked or strided branches keep the byte-identical non-reassoc
walk so the contract degrades gracefully.

### Two-array (weighted) reductions

```c
CA_SLAB_REDUCE_ARRAY_T_EX(T, T_W, st, p, m, st_w, p_w,
                          acc, INIT, REDUCE, masked_cnt);
CA_SLAB_REDUCE_ARRAY_T_PLUS_EX(T, T_W, st, p, m, st_w, p_w,
                               acc, INIT, REDUCE, masked_cnt);
```

The two operands are driven by two parallel `ca_iter_state` machines,
yielding slab pointers in lockstep. The REDUCE expression binds both `v`
(source cell, T) and `w` (weights cell, T_W). The PLUS variant gets the
`+:acc` SIMD pragma. Used by `wsum` / `wmean` — and any future weighted
reduction the DSL knows how to emit.

### Element-wise transforms (maps)

```c
CA_SLAB_MAP_T(T_IN, T_OUT, st_in, p_in, st_out, p_out, MAP_EXPR);
        /* MAP_EXPR: statement binding `r` (T_OUT lvalue) given `v` (T_IN).
           e.g.  r = sqrt(v)
                 r = (T_OUT)(v * v + 1) */
```

Both states must share slab geometry. The macro hoists the inner contig
fast-path for both sides. Mask handling is the caller's responsibility —
INOUT mask propagation is done outside the macro (typically via
`ca_copy_mask_overlay` at dispatcher time).

### Prefix scans

```c
CA_SLAB_SCAN_T(T_LOAD, T_OUT, st_in, p_in, m_in, st_out, p_out,
               INIT, STEP);
        /* STEP: statement binding `v` (T_LOAD, input), `r` (T_OUT lvalue,
                 output), and `acc` (T_OUT, running accumulator).
                   cumsum:   acc += v;        r = acc
                   cummax:   if (v > acc) acc = v;  r = acc
                   cumcount: (void) v;        r = ++acc */
```

The accumulator resets to `INIT` at the start of each outer iteration —
so per-fiber. Masked input cells skip the STEP and write the current
`acc` to the output (= "running aggregate excluding masked cell" — the
3.0 semantics chosen so downstream reductions stay continuous).

A wider variant decouples the accumulator type and exposes a `first` flag
to the STEP — used by adjacent-compare scans like `uniq_scan`:

```c
CA_SLAB_SCAN_TA(T_LOAD, T_OUT, T_ACC, st_in, p_in, m_in,
                st_out, p_out, INIT, STEP);
        /* STEP sees `v`, `r`, `acc` AND `first` (int, 1 on the first
           unmasked cell of each fiber, else 0). */
```

## Levels L1/L2/L3 and "deliver, materialising if needed"

The iterator drops to a dispatch *level* depending on what the source view
allows:

- **L1** — flat contiguous; the kernel writes a single inner loop with
  `p[i]`.
- **L2** — strided callback; the kernel walks per-slab with a byte
  stride. This is what the body-macro suite uses today.
- **L3** — multi-dimensional; reserved for a future K-D primitive.

A higher level can fall back to a lower one, **materialising** the data if
that is the only way to deliver it ([ch. 10](10_author_surface_overview.md)
"deliver the materials" principle). The kernel never learns whether its
data was aliased or materialised. If you need raw speed and the universal
path costs some SIMD inhibition, the lever is to *drop a level* (L2→L1) or
to use `CA_L2_FOR_EACH` to recover the contig fast-path within the L2
callback. The surface itself stays universal.

### `ca_iter_can_alias` and the level-aware decision

How the engine decides whether a walk can read the source's memory in place. `ca_iter_can_alias` is internal to carray (the installed headers do not declare it); a kernel does not call it.

```c
int ca_iter_can_alias (void *ap, int level);
```

- `level == 1` — alias iff `parent->ptr` can be handed to the kernel as
  one contig run with stride implicit = `bytes`. True for entities and
  row-major-contig CAStride.
- `level == 2` — alias iff per-outer-axis slabs can be yielded as
  `parent->ptr + offset` with a native `stride_bytes`. Any CAStride-family
  view qualifies.
- `level == 3` — currently falls back to level-1 semantics.

`ca_attach_is_alias` (in [ch. 15](15_carray_h_helper_reference.md)) is the
level-1 oracle used by Tier-A delegate paths; inside carray, new code in
the kernel_iterator path calls `ca_iter_can_alias` with an explicit
level.

## Masks: propagated by default

A kernel receives the source's mask *by default*: the `m` pointer in the
body is the per-slab mask base (or `NULL` when the source has no mask).
What a masked cell means for the output is the kernel's to decide — the
engine does not mask the output for it; a kernel that should mask its
output where its input is masked writes that mask itself
([ch. 5](05_mask_and_undef.md)). To opt out — for a kernel that genuinely
cannot accept a masked source — declare `CA_KERNEL_NO_MASK`; the engine
then rejects a masked source with `CA_ITER_ERR_MASK_NOT_ALLOWED`. The
`_FIBER` forms without MASKED in the name hand out no mask cursor, so
without `CA_KERNEL_NO_MASK` they read masked cells as values.

### Mask helper macro

For kernels that read the mask directly:

```c
#define CA_FOR_EACH_UNMASKED(p, mask, n, body)   /* skip masked cells */
```

`mask` may be `NULL` (every cell runs `body`). Reach for it in hand-written kernels when the body-macro suite
doesn't fit.

## The WRITE path in detail

A kernel that writes back declares `CA_KERNEL_WRITE`. The engine then:

1. Validates the source is not read-only (`ca_is_readonly` → returns
   `CA_ITER_ERR_READONLY`).
2. On each `next_slab*` it yields the slab in the right alias mode (alias
   if the kernel can write directly through parent storage; scratch if
   the view's access pattern requires gather + scatter).
3. After the kernel's body, `sync_slab` either is a no-op (alias) or
   sends back the cells the kernel changed in the slab (scratch path).
4. On `close`, a slab the body left without syncing (a `break`) is sent
   back, then the walk finishes: any remaining scratch is freed and the
   parent is detached.  `finish` alone drops such a slab.

The CA_KERNEL_FIBER_CONTIG path additionally caches a per-fiber data
offset (`last_data_off`) so `sync_slab` can compute the right scatter
destination without re-deriving it from `outer_idx` (both are fields in
the engine's private part of the state).

## Per-axis (`axis:`) computation — the project goal

`CA_SLAB_AXES` is what opens per-axis computation: it splits the array's
axes into *slab axes* (the inner ones the kernel reduces/scans over) and
*outer axes* (the ones it iterates). A reduce kernel accepts **multiple**
slab axes (`a.sum(1, 2)`); a scan kernel is **single-axis** (multi-axis
cumsum is semantically ambiguous — the user chains
`a.cumsum(axis: 1).cumsum(axis: 2)`). This is the mechanism behind the project
goal of opening per-axis capability to every stat method, while keeping
the flatten (no-arg) form.

## CAObject and Faces need no special path

A kernel uses `ca_attach` only where the kernel iterator cannot be used,
and a CAObject (a view whose cells come from a Ruby callback) is not such
a case: the classifier sends it through `CA_ITER_SRC_ATTACH`
like the other views that compute their cells, and the iterator gathers
the slab through the view's own transfer slots; a write walk is written
back through the same slots, and one over a read-only CAObject is refused
with `CA_ITER_ERR_READONLY`. Faces are stripped on entry and re-lifted on the
result, so a kernel never sees a Face ([ch. 9](09_faces.md)).

## Internal routing (free-to-refactor)

These constants are **not** part of the freeze contract — they are INTERNAL routing keys of the engine and of the internal fields of `ca_iter_state`. Apart from `CA_ITER_SRC_ATTACH`, the installed headers do not declare them, so an extension cannot name them:

`src_kind`:

```c
CA_ITER_SRC_CASTRIDE             /* entity, CAStride family */
CA_ITER_SRC_DESCRIPTOR           /* CAGrid / CASelect / CAWindow / CAShift / CSA */
CA_ITER_SRC_DESCRIPTOR_L2_ALIASABLE
CA_ITER_SRC_ATTACH               /* CAFake / CAByteSwap / CABitfield / CABitarray / CAReduce /
                                    CAObject / CATile / CARoll / CAStack / CAMeld / CARemap /
                                    lazy views */
```

The classifier reads these off the source's op table, which only works for the
view classes compiled into the engine. A class installed from outside declares
its kind with `ca_iter_register_source_kind(obj_type, CA_ITER_SRC_ATTACH)` in its
`Init_`; without it the source is delivered the same way, by the transfer walk through its
xfer slots, so the
declaration states the routing rather than changing it. It is the one part of
this routing an external author touches, so it is additive rather than
free-to-refactor. See [ch. 8](08_view_catalog.md), "Adding a
standalone view", step 6.

`alias_mode`:

```c
CA_ITER_ALIAS_NONE              /* scratch materialise (SRC_ATTACH walks use this) */
CA_ITER_ALIAS_CONTIG            /* parent.ptr+offset, stride implicit */
CA_ITER_ALIAS_STRIDED           /* L2 stride-aware */
CA_ITER_ALIAS_PER_SLAB          /* T3 fallback via axis-dispatch gather */
CA_ITER_ALIAS_PER_SLAB_HOIST    /* T3 STRIDE-innermost specialisation */
CA_ITER_ALIAS_STACK             /* CAStack K-axis slab direct ptr access */
CA_ITER_ALIAS_STACK_OUTER_K     /* CAStack with K-axis in outer iter */
CA_ITER_ALIAS_PER_FIBER_FUSED   /* per-fiber fused xfer dispatch */
```

A kernel author never inspects these — they exist for the engine's own
routing decisions, and an extension sees `alias_mode` only as part of the
opaque `_carray_private` bytes of the state. If a kernel seems to need
the route, the right setting is almost certainly a higher-level flag (set
`CA_KERNEL_FIBER_CONTIG`, use `CA_L2_FOR_EACH`, …).

## Block-form macros (one-screen kernels)

The `CA_FOR_EACH_SLAB`, `CA_FOR_EACH_FIBER*` and `CA_FOR_EACH_WHOLE*` macros are wrappers around
the state-machine entry points; they handle `init` / `next` / `sync` /
`finish` so the kernel body shrinks to its essential statement.

Constraints (the same across the family):

- The kernel pre-declares the state struct (`ca_iter_state st;`), the
  slab cursor (`char *p`), and any mask cursor (`boolean8_t *m`) — C99
  does not allow two different-typed declarations in a `for` init clause,
  so they live in the surrounding scope.
- `break;` from the body exits cleanly (= the outer for's teardown clause
  runs `ca_iter_state_close`). In a write walk `close` writes back the
  slab the body was in before it finishes the walk.
- `return;` from the body LEAKS resources (scratch, parent attach). If
  you need early return, drop to the raw API.
- A body that **raises** leaks the same way. The walk releases what it
  holds when the raise is its own (a gather, or a write-back through the
  source's transfer slots), but the body runs in the caller's frame,
  where the engine has no hold on it. A body that can raise — an
  object-lane body calling back into Ruby — runs through `ca_iter_ensure`
  (below). In a write walk, the cells written before the raise stay where
  the walk lends the array's memory and are lost where it gathered a copy.
- The macros are not statement-equivalent — they expand to nested `for`
  constructs. Don't follow them with `else`.
- INOUT macros require the same shape for input and output (`ndim` and
  every `dim[k]`) and raise `ArgumentError` before opening either walk
  when they differ. Authors that want broadcasting must drop to the raw
  API.

### A body that can raise: `ca_iter_ensure`

`ca_iter_ensure(n, states, body, arg)` runs `body(arg)` and finishes the
walks in `states[0..n)` however the body leaves — by returning, by
`break`, or by raising. The states belong to the caller's frame, not the
body's: once the body raises, its frame is gone, and the cleanup runs
where it was. So the body gets them through `arg` and opens them there,
with the raw API or a block macro, which take the state as an lvalue:

```c
typedef struct {
  ca_iter_state st;          /* in the caller's frame, not the body's */
  CArray       *ca;
  int8_t        axis;
  VALUE        *op;
} sum_ctx;

static VALUE
sum_body (VALUE arg)
{
  sum_ctx    *c = (sum_ctx *) arg;
  char       *p;
  boolean8_t *m;
  ca_size_t   n, out_i = 0;
  CA_FOR_EACH_FIBER_MASKED(c->st, c->ca, c->axis, CA_KERNEL_READ, p, n, m) {
    VALUE acc = INT2FIX(0);
    for ( ca_size_t i = 0; i < n; i++ ) {
      if ( m && m[i] ) continue;
      acc = rb_funcall(acc, rb_intern("+"), 1, ((VALUE *) p)[i]);  /* may raise */
    }
    c->op[out_i++] = acc;
  }
  return Qnil;
}

/* ... */
sum_ctx c = { .ca = ca, .axis = axis, .op = (VALUE *) co->ptr };
ca_iter_ensure(1, &c.st, sum_body, (VALUE) &c);
```

The states are marked unopened before the body runs, so a state the body
never opens costs nothing, and the body may finish a walk itself (finishing is
idempotent). A state declared inside the body is not covered. Scratch the
body allocates across a Ruby call belongs in `ALLOCV_N`, which the unwind
collects.

## Where to go next

- Generating typed coverage instead of hand-writing per type →
  [ch. 12](12_mkkernel_dsl.md).
- The element-wise sweep surface for whole-buffer transfers →
  [ch. 13](13_sweep_author_surface.md).
- The primitives the engine is built from →
  [ch. 15](15_carray_h_helper_reference.md).
- The engine internals memo (read before any engine-side refactor).

---
*When done, update the status row in [README](README.md).*
