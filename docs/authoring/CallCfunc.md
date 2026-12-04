# The call_cfunc author surface

`ca_call_cfunc_*` is the **scalar-callback bridge**: it takes a plain C
function that operates on one cell at a time (`void (*)(void *p0, void
*p1, …)`) and runs it across whole CArray operands, handling data-type
adaptation, output allocation, mask propagation, broadcasting, and the
attach/sync lifecycle for you. It is how a C extension wraps an existing
scalar C math routine — `lgamma`, a GSL special function, a PROJ
coordinate transform — into a vectorized CArray operation.

It is one of three author surfaces. Pick by shape:

| You are writing… | Use |
|---|---|
| a standard op across all data types (sum, sqrt, `+`, sort, …) | the **mkkernel DSL** — [`MkKernelDSL.md`](MkKernelDSL.md) |
| a per-axis / reduction / scan / contig-fiber kernel | the **kernel_iterator** macros — [`HOW_TO_WRITE_KERNEL.md`](HOW_TO_WRITE_KERNEL.md) |
| a wrapper around a scalar C function (one cell in → one cell out, fixed data type) | **`ca_call_cfunc_*`** (this doc) |

`call_cfunc` is the oldest of the three (the "function/callback form"
sibling of the L0 per-element macro). It predates kernel_iterator and is
intentionally kept: it is the most ergonomic surface when you already
have a scalar C function and just want it applied element-wise with
automatic casting and masking. Companion gems (carray-gsl, a PROJ
binding, …) are its main consumers, and a few in-tree functions use it
(`CAMath.lgamma`, `CAMath.spherical_to_xyz`).

> The whole `ca_call_cfunc_*` family is **generated** by
> `ext/mk_call_cfunc.rb` into `ext/carray_call_cfunc.c` +
> `ext/carray_call_cfunc.h` (declarations are pulled in via `carray.h`).
> Do not edit the generated files; to add an arity, edit the generator.

## Contents

- [Two layers](#two-layers)
- [The typed dispatcher `ca_call_cfunc_M_N`](#the-typed-dispatcher-ca_call_cfunc_m_n)
- [The raw layer `ca_call_cfunc_N` + fsync](#the-raw-layer-ca_call_cfunc_n--fsync)
- [Reentrant `_r` variants (userdata)](#reentrant-_r-variants-userdata)
- [The per-chunk family `ca_call_cslab_*`](#the-per-chunk-family-ca_call_cslab_)
- [What the bridge handles for you](#what-the-bridge-handles-for-you)
- [Arity matrix](#arity-matrix)
- [Discipline](#discipline)

## Two layers

- **Typed dispatcher** `ca_call_cfunc_M_N` — the surface you normally
  call. You declare the data type of each operand; it wraps inputs to
  their declared type, allocates the output(s), runs the kernel, and
  returns the result(s). `M` = number of **outputs**, `N` = number of
  **inputs**.
- **Raw layer** `ca_call_cfunc_N` — `N` already-prepared CArray operands
  plus an `fsync` string saying which are outputs. The typed dispatcher
  is a thin wrapper over this; call it directly only when you need to
  manage the operands yourself.

## The typed dispatcher `ca_call_cfunc_M_N`

This is the normal entry point. Signature shape (for `M` outputs, `N`
inputs):

```c
VALUE ca_call_cfunc_M_N(
    int8_t dty1, …, int8_t dtyM,     /* output data types  */
    int8_t dtx1, …, int8_t dtxN,     /* input data types   */
    void (*kernel)(void *p_out1, …, void *p_outM,
                   void *p_in1,  …, void *p_inN),
    VALUE rx1, …, VALUE rxN);        /* input CArray VALUEs */
```

The kernel's pointer order is **outputs first, then inputs** — the same
order as the data-type arguments. Each `void *` points at one cell of
the corresponding operand; cast it to the declared C type and read/write.

### Example: 1 output, 1 input (`lgamma`)

```c
static void
mathfunc_lgamma (void *p0, void *p1)
{
  *(double *) p0 = lgamma(*(double *) p1);   /* p0 = out, p1 = in */
}

static VALUE
rb_camath_lgamma (VALUE mod, VALUE rx1)
{
  return ca_call_cfunc_1_1(CA_FLOAT64, CA_FLOAT64,   /* out f64, in f64 */
                           mathfunc_lgamma, rx1);
}
```

If `rx1` is an `int32` array it
is auto-cast to `float64` on read; the result is a fresh `float64` array
shaped like `rx1`. If `rx1` is a scalar (a CScalar, or a Ruby number, which becomes
one), the return is a Ruby Float rather than a CArray (see below).

### Example: 3 outputs, 3 inputs (spherical → cartesian)

```c
static void
mathfunc_sph_to_xyz (void *p0, void *p1, void *p2,    /* x, y, z (out) */
                     void *p3, void *p4, void *p5)    /* r, theta, phi (in) */
{
  double r = *(double*)p3, theta = *(double*)p4, phi = *(double*)p5;
  *(double*) p0 = r * sin(theta) * cos(phi);
  *(double*) p1 = r * sin(theta) * sin(phi);
  *(double*) p2 = r * cos(theta);
}

static VALUE
rb_camath_sph_to_xyz (VALUE mod, VALUE rx1, VALUE rx2, VALUE rx3)
{
  return ca_call_cfunc_3_3(CA_FLOAT64, CA_FLOAT64, CA_FLOAT64,   /* 3 outputs */
                           CA_FLOAT64, CA_FLOAT64, CA_FLOAT64,   /* 3 inputs  */
                           mathfunc_sph_to_xyz, rx1, rx2, rx3);
}
```

**Return value:** `M == 1` returns the single output CArray (or a Ruby
value when the output is a CScalar, which happens when every input is a
scalar). `M > 1` returns a Ruby Array of the `M` outputs (`[x, y, z]`
above), each given as a Ruby value in that case.

**What the dispatcher does**, per output:
- each input is wrapped to its declared `dtx` via `rb_ca_wrap_readonly`
  (zero-cost when the type already matches, a `CAFake` cast view
  otherwise);
- each output is a fresh template (`rb_ca_template_n`) shaped like
  the first non-scalar input, with the declared `dty` data type;
- it delegates to the raw `ca_call_cfunc_(M+N)` with the right `fsync`.

## The raw layer `ca_call_cfunc_N` + fsync

```c
VALUE ca_call_cfunc_N(void (*func)(void *p0, …, void *p_{N-1}),
                      const char *fsync,
                      VALUE rcx0, …, VALUE rcx_{N-1});
```

`N` is the **total** operand count (outputs + inputs). `fsync` is an
`N`-character string of `'1'` / `'0'`:

- `'1'` — this operand is an **output**: attach + sync-back (the kernel
  writes to it; changes are written through to the array).
- `'0'` — this operand is an **input**: read-only, never attached (see
  the attach-safety contract below).

Operands are passed in `fsync` order. The typed dispatcher builds the
`fsync` as `"1"*M + "0"*N` and passes outputs first — e.g. `ca_call_cfunc_1_1`
→ `"10"`, `ca_call_cfunc_3_3` → `"111000"`, `ca_call_cfunc_2_1` → `"110"`.

Call the raw layer directly only when you are managing operands yourself
(you already hold prepared CArray `VALUE`s and want explicit control over
which are written back) — for example an in-place transform that writes
back into an input array (`fsync = "1"`). Most code should use the typed
dispatcher.

## Reentrant `_r` variants (userdata)

Every raw and typed function has an `_r` sibling that threads a trailing
`void *userdata` to **every** per-cell callback invocation. This is the
POSIX `_r` convention (cf. `qsort_r`), and it is the idiomatic way to
give the kernel outer context — a scale factor, a configuration flag, a
library plan handle, a running counter — **without file-static or global
state**.

```c
typedef struct { double scale; double threshold; size_t hit_count; } ud_t;

/* kernel gains a trailing void *userdata */
static void
kernel_2_2 (void *p_y, void *p_x, void *p_a, void *p_b, void *userdata)
{
  ud_t *ud = (ud_t *) userdata;
  double a = *(double *) p_a, b = *(double *) p_b;
  *(double *) p_y = a * ud->scale;
  *(double *) p_x = b * ud->scale;
  if (a > ud->threshold) ud->hit_count++;   /* userdata may be MUTATED */
}

static VALUE
demo (VALUE self, VALUE r_a, VALUE r_b, VALUE r_scale, VALUE r_threshold)
{
  ud_t ud = { NUM2DBL(r_scale), NUM2DBL(r_threshold), 0 };
  VALUE result = ca_call_cfunc_2_2_r(CA_FLOAT64, CA_FLOAT64,   /* outputs */
                                     CA_FLOAT64, CA_FLOAT64,   /* inputs  */
                                     kernel_2_2, r_a, r_b, &ud);
  return rb_ary_new_from_args(2, result, LONG2NUM((long) ud.hit_count));
}
```

A complete extension that uses this form is
`spec/spec_ai/ext_cfunc_r_smoke/cfunc_r.c`, a test fixture of the
repository.

> **Note — there is no `_ex` variant.** A proposed `ca_call_cfunc_M_N_ex`
> with declarative userdata / params / mask-policy slots was explored and
> **rejected**. The `_r` userdata
> passthrough covers the outer-state need; richer per-operand mask policy
> belongs in the kernel_iterator surface, not here.

## The per-chunk family `ca_call_cslab_*`

Beside the per-cell family there is a per-chunk family with the same layers and the same arities. Its callback is called once for a chunk of cells rather than once for a cell, so the loop over the cells is yours and the compiler can vectorise it. All of its forms take one of two callback types:

```c
typedef void (*ca_cslab_t)   (char **base, ca_size_t *stride, ca_size_t n,
                              const boolean8_t *m0);
typedef void (*ca_cslab_r_t) (char **base, ca_size_t *stride, ca_size_t n,
                              const boolean8_t *m0, void *userdata);
```

- `base[i]` points at the chunk's first cell of operand `i`, and `stride[i]` is the distance between its cells in bytes, in the order the operands were passed (for the typed forms: outputs first, then inputs). Cell `k` of operand `i` is at `base[i] + k * stride[i]`.
- `n` is the number of cells in the chunk.
- `m0` is the chunk's part of the mask of the inputs, one byte per cell (`m0[k]`), or `NULL` when no input carries a mask. The callback is called for masked cells too: skipping them is the callback's work. The outputs get the inputs' mask as in the per-cell family.
- A non-contiguous input is copied into a scratch buffer one chunk at a time, so its `stride` is then the cell size.

The forms:

```c
/* raw: N operands in fsync order */
VALUE ca_call_cslab_N   (ca_cslab_t func, const char *fsync,
                         VALUE rcx0, …, VALUE rcx_{N-1});
VALUE ca_call_cslab_N_r (ca_cslab_r_t func, const char *fsync,
                         VALUE rcx0, …, VALUE rcx_{N-1}, void *userdata);

/* typed: M outputs, N inputs */
VALUE ca_call_cslab_M_N   (int8_t dty1, …, int8_t dtyM,
                           int8_t dtx1, …, int8_t dtxN,
                           ca_cslab_t slabfunc,
                           VALUE rx1, …, VALUE rxN);
VALUE ca_call_cslab_M_N_r (int8_t dty1, …, int8_t dtyM,
                           int8_t dtx1, …, int8_t dtxN,
                           ca_cslab_r_t slabfunc,
                           VALUE rx1, …, VALUE rxN, void *userdata);
```

The typed forms wrap the inputs, allocate the outputs and return them as the typed per-cell forms do. For example, one output and one input:

```c
static void
add_one (char **base, ca_size_t *stride, ca_size_t n, const boolean8_t *m0)
{
  ca_size_t k;
  for (k = 0; k < n; k++) {
    if (m0 && m0[k]) continue;
    *(double *) (base[0] + k * stride[0]) =
      *(const double *) (base[1] + k * stride[1]) + 1.0;
  }
}

static VALUE
rb_add_one (VALUE self, VALUE rx)
{
  return ca_call_cslab_1_1(CA_FLOAT64, CA_FLOAT64, add_one, rx);
}
```

`spec/spec_ai/ext_cslab_smoke/cslab.c`, a test fixture of the repository, is a complete extension that uses the raw and the typed `_r` forms.

## What the bridge handles for you

- **Data-type adaptation** — inputs are wrapped to their declared type
  (`rb_ca_wrap_readonly`); the kernel always sees the declared C type.
- **Output allocation** — outputs are templated from the (broadcast)
  input shape with the declared output type.
- **Broadcasting** — scalar operands collapse (stride 0); non-scalar
  operands must agree in shape (a mismatch raises `ArgumentError`, even
  when the two arrays hold the same number of cells). There is no
  implicit NumPy-style trailing-axis alignment (CArray policy).
- **Scalar outputs** — a scalar output pairs only with scalar inputs; beside
  an array operand the raw layer raises `ArgumentError`.
- **Mask handling** — the masks of all **input** operands are OR-folded
  and propagated to the outputs; masked cells are **skipped** (the
  callback is not invoked for them). You never touch mask pointers. An
  output's mask is overwritten either way: with no masked input, a mask
  the output already had is cleared.
- **Attach-safety** — input-only operands (`fsync == '0'`) are **never**
  attached: the engine alias-checks and, for non-alias views, uses
  `xmalloc` + `ca_xfer_all` to get a contiguous read buffer (the slab
  variants use chunk-sized arena scratch). Only output
  operands (`fsync == '1'`) use `ca_attach` + `ca_sync`. This honors the
  input-only-operand invariant (no giant-parent materialise from a
  shrinking input view).
- **Raising** — the callback may `rb_raise` to refuse a value. The bridge
  then detaches and frees what it holds before the exception propagates;
  so does a raise while reading an input (a conversion that fails). The
  outputs are left partly written: treat them as undefined.
- **Scalar fold-back** — CScalar outputs are returned as plain Ruby
  values, matching CArray's scalar surface.

The per-operand acquire/broadcast/mask/release lifecycle lives in
`ext/ca_sweep_engine.{c,h}`, which is carray's own and is not declared
to an extension; each `ca_call_cfunc_N` keeps only the arity-specific
inner loop.

## Arity matrix

Generated by `ext/mk_call_cfunc.rb`:

- **Raw**: `ca_call_cfunc_1` … `ca_call_cfunc_7` (+ `_r`). Total operands
  1–7. The per-chunk `ca_call_cslab_1` … `ca_call_cslab_7` (+ `_r`) have
  the same range.
- **Typed** `ca_call_cfunc_M_N` (+ `_r`), `M` outputs × `N` inputs, and
  the per-chunk `ca_call_cslab_M_N` (+ `_r`) for the same pairs:

  | outputs `M` | available inputs `N` |
  |---|---|
  | 1 | 1, 2, 3, 4, 5, 6 |
  | 2 | 1, 2, 3, 4 |
  | 3 | 1, 2, 3 |

  (constrained by the raw max of 7 total operands). Need a pair outside
  this matrix, or more than 7 operands? Add it to `TYPED_PAIRS` /
  `RAW_ARITIES` in `ext/mk_call_cfunc.rb` and regenerate, or drop to the
  raw layer.

**Regenerating**: the generator runs at build time (extconf / Makefile
rule, same pattern as the other CArray generators). `CARRAY_DEV=1 rake
build_ext` picks up edits to `mk_call_cfunc.rb` automatically.

## Discipline

- **This is a scalar-callback bridge, not a kernel framework.** Use it
  to wrap an existing per-cell C function. For per-axis work, reductions,
  scans, or contig-fiber kernels, use kernel_iterator
  ([`HOW_TO_WRITE_KERNEL.md`](HOW_TO_WRITE_KERNEL.md)); for a standard op
  across the full data-type matrix, use the mkkernel DSL
  ([`MkKernelDSL.md`](MkKernelDSL.md)).
- **Don't hand-roll the attach lifecycle around a scalar function.**
  Reaching for `ca_attach_n` + a per-data-type kernel to apply a scalar C
  routine is the pre-3.0 pattern this surface replaced; it reintroduces
  the shrinking-view giant-parent materialise problem. Let `call_cfunc`
  own the lifecycle.
- **Carry outer state via `_r` userdata, not file-static / globals.**
- **Don't add a thin `mygem_*` wrapper** around `ca_call_cfunc_*`. Call
  the CArray primitive directly.

## See also

- [`HOW_TO_WRITE_KERNEL.md`](HOW_TO_WRITE_KERNEL.md) — the kernel_iterator
  C author surface (per-axis / reduction / scan / contig-fiber).
- [`MkKernelDSL.md`](MkKernelDSL.md) — the mkkernel DSL (standard op
  families across all data types).
- [`WritingCExtensions.md`](WritingCExtensions.md) — first-generation
  `ca_attach` / `ca_sync` C extension guide.
- `ext/mk_call_cfunc.rb` — the generator (arity matrix + template).
- `spec/spec_ai/ext_cfunc_r_smoke/cfunc_r.c` — a complete extension that uses the `_r` form.
