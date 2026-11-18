/* ---------------------------------------------------------------------------

  Operator dispatch: the drivers behind CArray's arithmetic / comparison
  operators (rb_ca_call_monop / _binop / _triop / _moncmp / _bincmp),
  plus the chunked-gather and safe-mask-overlay helpers that let the eager
  slow path materialise operands without attaching attach-hostile views.

---------------------------------------------------------------------------- */

#include <math.h>
#include <stdarg.h>

#include "carray.h"
#include "ca_binop_dispatch.h"  /* ca_binop_op_id_of_table */
#include "ca_monop_dispatch.h"  /* ca_monop_op_id_of_table */
#include "ca_triop_dispatch.h"  /* ca_triop_fma, ca_triop_fms */

/* Operand scratch for a chunked / gathered kernel run.

   For CA_OBJECT the scratch holds VALUEs, and an object-lane kernel
   calls rb_funcall per cell -- a collection in the middle would free
   whatever the gather pulled in from a lazy operand, since those cells
   exist nowhere else.  The object form of the arena acquire keeps the
   slot marked until it is released. */
static void *
ca_op_acquire_operand_scratch (CArray *ca, ca_size_t n_elements)
{
  return ( ca->data_type == CA_OBJECT )
           ? ca_lazy_arena_acquire_object(n_elements)
           : ca_lazy_arena_acquire(n_elements * ca->bytes);
}

#include "ca_obj_face.h"   /* ca_face_reconcile_comparison (comparison Face gate) */

/* A kernel table with no entry for `data_type`, the type the operator
   would run in.  Name the method and the type, or the Face, rather than
   leave it to the table's stub, which knows neither.  The eager operators
   and the lazy builders refuse through here, so the two say the same. */
void
ca_op_refuse_unimplemented (VALUE operand, int8_t data_type, VALUE eclass)
{
  const char *name = ca_calling_method_name();
  ca_face_refuse_numeric(operand, name, eclass);
  rb_raise(eclass, "%s: not defined for data_type %s",
           name, ca_type_name[data_type]);
}

VALUE rb_mCAMath;

extern ca_binop_func_t ca_binop_mul[CA_NTYPE];
extern ca_binop_func_t ca_binop_add[CA_NTYPE];

void
ca_zerodiv (void)
{
  rb_raise(rb_eZeroDivError, "divided by 0");
}

/* Chunked gather helpers for the eager slow path.  Instead of an ALLOCV
   full-size materialise, gather per-region via xfer_stride into arena
   scratch, dropping the memory peak from O(operand_size) to O(chunk).

   Policy:
   - target chunk = 4096 elements (~32KB at f64), L1d-friendly
   - N-D shape: outer-axis chunking, row-aligned
   - mask handling: via the ca_copy_mask_overlay path

   These three helpers (ca_chunk_inner_size / ca_chunk_compute_n /
   ca_chunked_gather) are extern so ca_sweep_engine.c can reuse the same
   chunk policy + region-gather mechanism for the chunked slab family
   (ca_call_cslab_*) without duplicating the implementation. */

#define CA_CHUNK_TARGET_ELEMENTS 4096

ca_size_t
ca_chunk_inner_size (CArray *ca)
{
  /* product of all dims except outermost; 1 for ndim <= 1 / scalar */
  ca_size_t inner = 1;
  int8_t k;
  if (ca->ndim <= 1) return 1;
  for (k = ca->ndim - 1; k >= 1; k--) inner *= ca->dim[k];
  return inner;
}

ca_size_t
ca_chunk_compute_n (ca_size_t total, ca_size_t inner, ca_size_t bytes_per_cell)
{
  /* Compute chunk_n in elements aligned to outer axis: a multiple of
     `inner` (or = inner if target < inner = 1 row/chunk fallback).
     Result is clamped to `total`. */
  ca_size_t target_bytes = CA_CHUNK_TARGET_ELEMENTS * 8;  /* ~32KB at f64 */
  ca_size_t target_n = target_bytes / (bytes_per_cell > 0 ? bytes_per_cell : 1);
  ca_size_t chunk_n;
  if (target_n < 1) target_n = 1;
  if (inner <= 0) inner = 1;
  if (target_n >= inner) {
    chunk_n = (target_n / inner) * inner;  /* round down to inner multiple */
  } else {
    chunk_n = inner;                        /* 1 row/chunk fallback */
  }
  if (chunk_n > total) chunk_n = total;
  if (chunk_n < 1) chunk_n = 1;
  return chunk_n;
}

/* Gather `n` elements starting at flat-offset `off` from `ca` into `dest`
   (contig native byte layout of the chunked region).  Requires:
   - `off` and `n` are multiples of inner = Π_{k>=1} ca->dim[k]
   - `n` represents `outer_rows * inner` consecutive flat-addr cells
   For ndim <= 1: simple linear region. */
void
ca_chunked_gather (CArray *ca, ca_size_t off, ca_size_t n, void *dest)
{
  ca_size_t starts[CA_RANK_MAX];
  ca_size_t counts[CA_RANK_MAX];
  ca_size_t strides[CA_RANK_MAX];
  int8_t k;
  ca_size_t inner, bytes, s;

  bytes = ca->bytes;

  if (ca->ndim <= 1) {
    /* 1-D (or scalar reified to 1-D via elements): single axis chunk */
    starts[0]  = (ca->ndim == 0) ? 0 : off;
    counts[0]  = (ca->ndim == 0) ? 1 : n;
    strides[0] = bytes;
    ca_xfer_stride(ca, starts, counts, strides, dest, CA_XFER_GET);
    return;
  }

  inner = 1;
  for (k = ca->ndim - 1; k >= 1; k--) inner *= ca->dim[k];

  starts[0] = (inner > 0) ? off / inner : 0;
  counts[0] = (inner > 0) ? n   / inner : 0;
  for (k = 1; k < ca->ndim; k++) {
    starts[k] = 0;
    counts[k] = ca->dim[k];
  }

  /* native contig strides for the chunked shape */
  s = bytes;
  for (k = ca->ndim - 1; k >= 0; k--) {
    strides[k] = s;
    s *= counts[k];
  }
  ca_xfer_stride(ca, starts, counts, strides, dest, CA_XFER_GET);
}

/* The chunked kernel run shared by the binop / triop / bincmp drivers.

   Each input operand is acquired once and read chunk by chunk:
   - a scalar (step 0) is gathered once, or aliased
   - an alias array is read through its own ptr at the chunk offset
   - any other array is gathered into an arena scratch every chunk

   The acquires, the gathers and the kernel itself can all raise (a view
   that refuses the transfer, an object lane calling Ruby), so the run
   goes through ca_lazy_arena_protect and the release -- scratches back to
   the arena, aliases detached -- happens however it ends. */

#define CA_CHUNKED_MAX_OPERANDS 3

typedef struct ca_chunked_run {
  int         n_op;
  CArray     *ca[CA_CHUNKED_MAX_OPERANDS];
  ca_size_t   step[CA_CHUNKED_MAX_OPERANDS];
  char       *src[CA_CHUNKED_MAX_OPERANDS];
  void       *scratch[CA_CHUNKED_MAX_OPERANDS];
  int         per_chunk[CA_CHUNKED_MAX_OPERANDS];
  int         attached[CA_CHUNKED_MAX_OPERANDS];
  ca_size_t   n_total;
  ca_size_t   chunk_n;
  /* Calls the kernel on cells [off, off + n) with p[k] the chunk of
     operand k. */
  void      (*kernel)(struct ca_chunked_run *run, ca_size_t off, ca_size_t n,
                      char **p);
  void       *data;    /* the driver's kernel table and output */
} ca_chunked_run_t;

static void
ca_chunked_run_init (ca_chunked_run_t *run, ca_size_t n_total,
                     ca_size_t chunk_n)
{
  MEMZERO(run, ca_chunked_run_t, 1);
  run->n_total = n_total;
  run->chunk_n = chunk_n;
}

static void
ca_chunked_run_add (ca_chunked_run_t *run, CArray *ca, ca_size_t step)
{
  run->ca[run->n_op]   = ca;
  run->step[run->n_op] = step;
  run->n_op++;
}

static void
ca_chunked_run_acquire (ca_chunked_run_t *run, int k)
{
  CArray *ca = run->ca[k];
  if ( ca_attach_is_alias(ca) ) {
    ca_attach(ca);   /* window: released by ca_chunked_run on the way out */
    run->attached[k] = 1;
    run->src[k] = (char *) ca->ptr;
  }
  else if ( run->step[k] == 0 ) {
    run->scratch[k] = ca_op_acquire_operand_scratch(ca, 1);
    ca_xfer_all(ca, run->scratch[k], CA_XFER_GET);
    run->src[k] = (char *) run->scratch[k];
  }
  else {
    run->scratch[k] = ca_op_acquire_operand_scratch(ca, run->chunk_n);
    run->src[k] = (char *) run->scratch[k];
    run->per_chunk[k] = 1;
  }
}

static VALUE
ca_chunked_run_loop (VALUE arg)
{
  ca_chunked_run_t *run = (ca_chunked_run_t *) arg;
  char     *p[CA_CHUNKED_MAX_OPERANDS];
  ca_size_t off;
  int k;

  for ( k = 0; k < run->n_op; k++ ) {
    ca_chunked_run_acquire(run, k);
  }
  for ( off = 0; off < run->n_total; off += run->chunk_n ) {
    ca_size_t n = ( off + run->chunk_n > run->n_total )
                  ? run->n_total - off : run->chunk_n;
    for ( k = 0; k < run->n_op; k++ ) {
      if ( run->per_chunk[k] ) {
        ca_chunked_gather(run->ca[k], off, n, run->scratch[k]);
        p[k] = run->src[k];
      }
      else {
        p[k] = run->src[k] + ( run->step[k] ? off * run->ca[k]->bytes : 0 );
      }
    }
    run->kernel(run, off, n, p);
  }
  return Qnil;
}

/* The object arrays among the operands are recorded as computed over
   (ca_computing_run) while the run reads them. */
static VALUE
ca_chunked_run_body (VALUE arg)
{
  ca_chunked_run_t *run = (ca_chunked_run_t *) arg;
  return ca_computing_run(run->n_op, run->ca, ca_chunked_run_loop, arg);
}

static VALUE
ca_chunked_run_release (VALUE arg)
{
  ca_chunked_run_t *run = (ca_chunked_run_t *) arg;
  int k;
  for ( k = run->n_op - 1; k >= 0; k-- ) {
    if ( run->scratch[k] ) {
      ca_lazy_arena_release(run->scratch[k]);
      run->scratch[k] = NULL;
    }
  }
  for ( k = run->n_op - 1; k >= 0; k-- ) {
    if ( run->attached[k] ) {
      ca_detach(run->ca[k]);
      run->attached[k] = 0;
    }
  }
  return Qnil;
}

static void
ca_chunked_run (ca_chunked_run_t *run)
{
  ca_lazy_arena_protect(ca_chunked_run_body, ca_chunked_run_release,
                        (VALUE) run);
}

/* ---- Kernels that can raise -----------------------------------------

   An operator kernel runs with its alias operands attached.  Most kernels
   cannot raise and are called directly.  Two kinds can:

   - a kernel that can raise on a cell (ca_op_raises_on_cell: an object
     lane, which calls Ruby for every cell; an integer division, remainder
     or reciprocal by zero; an integer power of zero to a negative power)
   - a data type the operator has no kernel for (the not_implement slot)

   Those run through ca_op_guarded, which releases the operands the call
   holds if the kernel raises.  An operand the kernel writes in place (the
   receiver of a bang form) is synced first, so the cells written reach
   its parent as they would for an entity. */

static int
ca_op_is_integer (int8_t dt)
{
  return ( dt >= CA_INT8 && dt <= CA_UINT64 );
}

int
ca_op_raises_on_cell (int kind, int op_id, int8_t dt)
{
  if ( dt == CA_OBJECT ) {
    return 1;
  }
  if ( ! ca_op_is_integer(dt) ) {
    return 0;
  }
  switch ( kind ) {
  case CA_OP_KIND_MONOP:
    return op_id == CA_MONOP_RCP;
  case CA_OP_KIND_BINOP:
    switch ( op_id ) {
    case CA_BINOP_DIV:
    case CA_BINOP_MOD:
    case CA_BINOP_QUO:
    case CA_BINOP_FMOD:
    case CA_BINOP_RCP_MUL:
    case CA_BINOP_POW:
    case CA_BINOP_IPOWER:
      return 1;
    default:
      return 0;
    }
  default:
    return 0;
  }
}

/* The eager forms: a kernel that can raise on a cell
   (ca_op_raises_on_cell), or a data type the operator has no kernel for. */
static int
ca_monop_may_raise (ca_monop_func_t func[], int8_t dt)
{
  return func[dt] == ca_monop_not_implement
      || ca_op_raises_on_cell(CA_OP_KIND_MONOP, ca_monop_op_id_of_table(func), dt);
}

static int
ca_binop_may_raise (ca_binop_func_t func[], int8_t dt)
{
  return func[dt] == ca_binop_not_implement
      || ca_op_raises_on_cell(CA_OP_KIND_BINOP, ca_binop_op_id_of_table(func), dt);
}

static int
ca_triop_may_raise (ca_triop_func_t func[], int8_t dt)
{
  return func[dt] == ca_triop_not_implement
      || ca_op_raises_on_cell(CA_OP_KIND_TRIOP, -1, dt);
}

static int
ca_moncmp_may_raise (ca_moncmp_func_t func[], int8_t dt)
{
  return func[dt] == ca_moncmp_not_implement
      || ca_op_raises_on_cell(CA_OP_KIND_MONCMP, -1, dt);
}

static int
ca_bincmp_may_raise (ca_bincmp_func_t func[], int8_t dt)
{
  return func[dt] == ca_bincmp_not_implement
      || ca_op_raises_on_cell(CA_OP_KIND_BINCMP, -1, dt);
}

/* One kernel call, packed so that it can run under rb_ensure. */

typedef struct {
  ca_monop_func_t f;
  ca_size_t n; boolean8_t *m;
  char *p1; ca_size_t i1;
  char *p2; ca_size_t i2;
} ca_monop_call_t;

static VALUE
ca_monop_call (VALUE arg)
{
  ca_monop_call_t *k = (ca_monop_call_t *) arg;
  k->f(k->n, k->m, k->p1, k->i1, k->p2, k->i2);
  return Qnil;
}

typedef struct {
  ca_binop_func_t f;
  ca_size_t n; boolean8_t *m;
  char *p1; ca_size_t i1;
  char *p2; ca_size_t i2;
  char *p3; ca_size_t i3;
} ca_binop_call_t;

static VALUE
ca_binop_call (VALUE arg)
{
  ca_binop_call_t *k = (ca_binop_call_t *) arg;
  k->f(k->n, k->m, k->p1, k->i1, k->p2, k->i2, k->p3, k->i3);
  return Qnil;
}

typedef struct {
  ca_triop_func_t f;
  ca_size_t n; boolean8_t *m;
  char *p1; ca_size_t i1;
  char *p2; ca_size_t i2;
  char *p3; ca_size_t i3;
  char *p4; ca_size_t i4;
} ca_triop_call_t;

static VALUE
ca_triop_call (VALUE arg)
{
  ca_triop_call_t *k = (ca_triop_call_t *) arg;
  k->f(k->n, k->m, k->p1, k->i1, k->p2, k->i2, k->p3, k->i3, k->p4, k->i4);
  return Qnil;
}

typedef struct {
  ca_moncmp_func_t f;
  ca_size_t n; boolean8_t *m;
  char *p1; ca_size_t i1;
  boolean8_t *p2; ca_size_t i2;
} ca_moncmp_call_t;

static VALUE
ca_moncmp_call (VALUE arg)
{
  ca_moncmp_call_t *k = (ca_moncmp_call_t *) arg;
  k->f(k->n, k->m, k->p1, k->i1, k->p2, k->i2);
  return Qnil;
}

typedef struct {
  ca_bincmp_func_t f;
  ca_size_t n; boolean8_t *m;
  char *p1; ca_size_t b1; ca_size_t i1;
  char *p2; ca_size_t b2; ca_size_t i2;
  char *p3; ca_size_t b3; ca_size_t i3;
  double tol;
} ca_bincmp_call_t;

static VALUE
ca_bincmp_call (VALUE arg)
{
  ca_bincmp_call_t *k = (ca_bincmp_call_t *) arg;
  k->f(k->n, k->m, k->p1, k->b1, k->i1, k->p2, k->b2, k->i2,
       k->p3, k->b3, k->i3, k->tol);
  return Qnil;
}

typedef struct {
  VALUE    (*run)(VALUE);
  VALUE      arg;
  int        done;
  int        n;
  CArray   **held;
  const char *mode;     /* per held array: 'r' read, 'w' written in place */
  CArray   **ops;       /* every operand, attached or gathered */
} ca_op_guard_t;

static VALUE
ca_op_guard_run (VALUE varg)
{
  ca_op_guard_t *g = (ca_op_guard_t *) varg;
  return g->run(g->arg);
}

static VALUE
ca_op_guard_body (VALUE varg)
{
  ca_op_guard_t *g = (ca_op_guard_t *) varg;
  ca_computing_run(g->n, g->ops, ca_op_guard_run, varg);
  g->done = 1;
  return Qnil;
}

static VALUE
ca_op_guard_sync (VALUE varg)
{
  ca_sync((void *) varg);
  return Qnil;
}

/* Runs only after a raise: the caller closes the operands itself when the
   kernel returns.  rb_ensure keeps the kernel's exception across this, so
   a sync failing in here is dropped rather than let replace it. */
static VALUE
ca_op_guard_release (VALUE varg)
{
  ca_op_guard_t *g = (ca_op_guard_t *) varg;
  int k;
  if ( g->done ) {
    return Qnil;
  }
  for ( k = g->n - 1; k >= 0; k-- ) {
    CArray *ca = g->held[k];
    if ( ! ca || ! ca->ptr ) {
      continue;
    }
    if ( g->mode[k] == 'w' ) {
      int tag = 0;
      /* protect: a sync that raises is dropped so that every held array is detached */
      rb_protect(ca_op_guard_sync, (VALUE) ca, &tag);
      rb_set_errinfo(Qnil);
    }
    ca_detach(ca);
  }
  return Qnil;
}

/* Runs the kernel packed in `call` with `held` attached; see above.  NULL
   entries in held are skipped.  ops lists every operand the kernel reads
   or writes, attached or gathered into a buffer, so that the object
   arrays among them are recorded as computed over (ca_computing_run)
   while the kernel runs; NULL means the operands are the held arrays. */
static void
ca_op_guarded (VALUE (*run)(VALUE), void *call,
               int n, CArray **held, const char *mode, CArray **ops)
{
  ca_op_guard_t g;
  g.run  = run;
  g.arg  = (VALUE) call;
  g.done = 0;
  g.n    = n;
  g.held = held;
  g.mode = mode;
  g.ops  = ops ? ops : held;
  rb_ensure(ca_op_guard_body, (VALUE) &g, ca_op_guard_release, (VALUE) &g);
}

/* ORs one operand's mask into ma through an arena scratch.  The scratch
   is acquired inside the bracket: the transfer below opens a bracket of
   its own, and an entry from depth 0 treats every slot as free. */
typedef struct {
  void       *scratch;   /* first: released by ca_lazy_arena_release_held */
  CArray     *mask;
  boolean8_t *ma;
  ca_size_t   elements;
} ca_mask_overlay_or_t;

static VALUE
ca_mask_overlay_or_body (VALUE arg)
{
  ca_mask_overlay_or_t *o = (ca_mask_overlay_or_t *) arg;
  boolean8_t *ms;
  /* Locals, not o->ma / o->elements: a store through a boolean8_t may alias
     *o, so reading them through o reloads both every iteration and keeps
     the loop from vectorizing. */
  boolean8_t *ma = o->ma;
  ca_size_t elements = o->elements;
  ca_size_t j;
  o->scratch = ca_lazy_arena_acquire(elements);
  ms = (boolean8_t *) o->scratch;
  ca_xfer_all(o->mask, o->scratch, CA_XFER_GET);
  for ( j = 0; j < elements; j++ ) ma[j] |= ms[j];
  return Qnil;
}

/* Operand mask overlay without calling ca_attach on the operand masks.

   `ca_copy_mask_overlay` (carray_mask.c) attaches each operand mask via
   ca_attach(cs->mask) before OR-folding into the output mask.  For
   attach-hostile operand masks (= mock fixture, CAStack expansion,
   per-region xfer-only views) that raises.

   This helper instead materialises each operand mask via ca_xfer_all into
   a transient arena scratch and OR-folds byte-wise into ca_out->mask.
   Memory peak: one mask scratch at a time (= elements bytes, 1 B/cell),
   released between operands.

   CAREFUL: ca_out's mask is written through ca_out->mask->ptr, so ca_out
   is an entity (a fresh one from ca_template_safe) or an attached view.
   Each operand other than a scalar has ca_out's number of elements
   (ArgumentError otherwise); at most 8 operands.

   A bang operation's ca_out can share its root with an operand, so its
   mask buffer may be the root's mask that a later operand's mask reads
   (`r.fma!(m, r.flip(0))`).  When more than one operand is read and one
   of them shares ca_out's root, the operands' masks are folded into a
   scratch first and ORed into ca_out's mask at the end, so every operand
   is read before ca_out's mask changes.

   This gathers the full mask once; a per-chunk mask gather inside the
   chunked branch is a possible future optimisation. */
void
ca_mask_overlay_safe (CArray *ca_out, int n, ...)
{
  va_list ap;
  CArray *slist[8];
  int i, any_mask = 0, n_read = 0, shares = 0;

  if ( n < 0 || n > 8 ) {
    rb_raise(rb_eRuntimeError, "ca_mask_overlay_safe: n out of range");
  }
  va_start(ap, n);
  for ( i = 0; i < n; i++ ) {
    slist[i] = va_arg(ap, CArray *);
  }
  va_end(ap);

  /* An array operand's mask is gathered over ca_out's cells. */
  for ( i = 0; i < n; i++ ) {
    CArray *cs = slist[i];
    if ( cs && ! ca_is_scalar(cs) && cs->elements != ca_out->elements ) {
      rb_raise(rb_eArgError,
               "mask operand has %lld elements, the output %lld",
               (long long) cs->elements, (long long) ca_out->elements);
    }
  }
  for ( i = 0; i < n; i++ ) {
    if ( slist[i] && ca_has_mask(slist[i]) ) any_mask = 1;
  }

  if ( ! any_mask ) return;

  for ( i = 0; i < n; i++ ) {
    CArray *cs = slist[i];
    if ( ! cs || cs == ca_out ) {
      continue;
    }
    n_read++;
    if ( ca_shares_root(ca_out, cs) ) {
      shares = 1;
    }
  }

  ca_update_mask(ca_out);
  {
    int created_new = 0;
    volatile VALUE hacc = 0;
    boolean8_t *mout, *ma;
    ca_size_t elements = ca_out->elements;

    if ( ! ca_out->mask ) {
      ca_create_mask(ca_out);
      created_new = 1;
    }

    mout = (boolean8_t *) ca_out->mask->ptr;
    if ( n_read > 1 && shares ) {
      ma = ALLOCV_N(boolean8_t, hacc, elements);
      memset(ma, 0, elements);
    }
    else {
      ma = mout;
    }

    /* Fresh mask → zero-init.  Existing mask (= bang variant where
       ca_out IS one of the operands) → preserve as initial accumulator
       (= ca_out's own contribution is already in `ma`, OR in others).
       This is structurally equivalent to ca_copy_mask_overlay_n's
       behavior which OR'd into existing mask without clearing.        */
    if ( created_new ) {
      memset(mout, 0, elements);
    }

    for ( i = 0; i < n; i++ ) {
      CArray *cs = slist[i];
      if ( ! cs ) continue;
      ca_update_mask(cs);
      if ( ! cs->mask ) continue;

      if ( ca_is_scalar(cs) ) {
        boolean8_t bit = 0;
        ca_xfer_all(cs->mask, &bit, CA_XFER_GET);
        if ( bit ) memset(ma, 1, elements);
      } else {
        ca_mask_overlay_or_t o;
        o.scratch  = NULL;
        o.mask     = cs->mask;
        o.ma       = ma;
        o.elements = elements;
        ca_lazy_arena_protect(ca_mask_overlay_or_body,
                              ca_lazy_arena_release_held, (VALUE) &o);
      }
    }

    if ( ma != mout ) {
      ca_size_t j;
      for (j=0; j<elements; j++) {
        mout[j] |= ma[j];
      }
      ALLOCV_END(hacc);
    }
  }
}

/* ca_mask_overlay_safe into a bang operation's self, which is attached:
   reading an operand's mask can call Ruby (a CAObject's mask hooks) and
   raise, and self is then detached before the raise goes on.  Nothing has
   been written to self's data yet, so there is nothing to sync. */
typedef struct {
  CArray *out;
  CArray *src[3];
  int     n;
} ca_overlay_args_t;

static VALUE
ca_overlay_attached_body (VALUE arg)
{
  ca_overlay_args_t *a = (ca_overlay_args_t *) arg;
  if ( a->n == 2 ) {
    ca_mask_overlay_safe(a->out, 2, a->src[0], a->src[1]);
  }
  else {
    ca_mask_overlay_safe(a->out, 3, a->src[0], a->src[1], a->src[2]);
  }
  return Qnil;
}

static void
ca_mask_overlay_attached (CArray *out, int n,
                          CArray *s0, CArray *s1, CArray *s2)
{
  ca_overlay_args_t a;
  a.out = out;
  a.n   = n;
  a.src[0] = s0;
  a.src[1] = s1;
  a.src[2] = s2;
  ca_fill_or_detach(1, &out, ca_overlay_attached_body, (VALUE) &a);
}

/* Monop driver.  ca1 is input-only (the driver does not attach it); ca2
   is the output (a new entity, attach legit).  fast = ca_attach_is_alias(ca1)
   → 1-shot; slow = ALLOCV + ca_xfer_all without ca_func[X].attach. */
VALUE
rb_ca_call_monop (VALUE self, ca_monop_func_t func[])
{
  volatile VALUE out;
  CArray *ca1, *ca2;   /* ca2 = ca1.op */

  TypedData_Get_Struct(self, CArray, &carray_data_type, ca1);

  /* Boolean-as-numeric promotion: an arithmetic monop (-@ etc.) has no
     boolean kernel (func[CA_BOOLEAN] == ca_monop_not_implement), so coerce
     a bool input to CA_INT64 -- `-b` yields [-1, 0, ...] as its 0/1 numeric
     storage.  Monops that DO define a boolean kernel are left as bool. */
  if ( ca1->data_type == CA_BOOLEAN && func[CA_BOOLEAN] == ca_monop_not_implement ) {
    self = rb_ca_wrap_readonly(self, INT2NUM(CA_INT64));
    TypedData_Get_Struct(self, CArray, &carray_data_type, ca1);
  }
  if ( func[ca1->data_type] == ca_monop_not_implement ) {
    ca_op_refuse_unimplemented(self, ca1->data_type, rb_eCADataTypeError);
  }

  ca2 = ca_has_mask(ca1) ? ca_template_safe(ca1) : ca_template(ca1);
  out = ca_wrap_struct(ca2);

  ca_mask_overlay_safe(ca2, 1, ca1);

  /* No cell to compute: the strided walks below hand the kernel a first
     row before they look at the outer counts. */
  if ( ca2->elements == 0 ) return out;

  if ( ca_attach_is_alias(ca1) ) {
    ca_monop_call_t k;
    k.f  = func[ca1->data_type];
    k.n  = ca1->elements;
    k.m  = ( ca2->mask ) ? (boolean8_t *)ca2->mask->ptr : NULL;
    k.p2 = ca2->ptr; k.i2 = 1;
    ca_attach(ca1);   /* window: the kernel runs through ca_op_guarded when it can raise */
    k.p1 = ca1->ptr; k.i1 = 1;
    if ( ca_monop_may_raise(func, ca1->data_type) ) {
      ca_op_guarded(ca_monop_call, &k, 1, &ca1, "r", NULL);
    }
    else {
      ca_monop_call((VALUE) &k);
    }
    ca_detach(ca1);
  }
  else {
    /* Strided-walk fast path: when ca1 is a non-alias CAStride-family view
       that composes to a ptr-bearing root, walk strides directly into the
       kernel instead of staging via ca_xfer_all + a contig-kernel pass.
       Saves 2x bandwidth (no gather buffer write+read).  Output ca2 is a
       contig entity; per-row output offset = row_idx * inner_count *
       ca2->bytes. */
    int strided_path_done = 0;
    {
      extern ca_operation_function_t ca_stride_func;
      if ( ca1->data_type != CA_OBJECT && ca_func[ca1->obj_type].attach == ca_stride_func.attach ) {
        CAStride *cs1 = (CAStride *) ca1;
        CArray   *root1;
        ca_size_t strides1[CA_RANK_MAX];
        ca_size_t base1;
        int8_t    ndim = cs1->ndim;
        int8_t    k;
        int       ok = 1;

        ca_stride_compose_to_root(cs1, &root1, strides1, &base1);

        if ( !root1->ptr ) ok = 0;

        /* element-stride conversion: strides must be byte-multiples of bytes */
        if ( ok ) {
          for ( k = 0; k < ndim; k++ ) {
            if ( strides1[k] % ca1->bytes != 0 ) { ok = 0; break; }
          }
        }
        if ( ok && (base1 % ca1->bytes != 0) ) ok = 0;

        if ( ok ) {
          int8_t    inner_axis = ndim - 1;
          ca_size_t inner_n = (ndim >= 1) ? cs1->dim[inner_axis] : ca1->elements;
          ca_size_t s1_inner = (ndim >= 1) ? strides1[inner_axis] / ca1->bytes : 1;
          ca_size_t idx[CA_RANK_MAX];
          ca_size_t out_off = 0;
          ca_size_t e1_strides[CA_RANK_MAX];
          ca_size_t e1_base;
          char     *p1_root;

          for ( k = 0; k < ndim; k++ ) {
            e1_strides[k] = strides1[k] / ca1->bytes;
          }
          e1_base = base1 / ca1->bytes;
          p1_root = (char *) root1->ptr;

          for ( k = 0; k < ndim; k++ ) idx[k] = 0;

          if ( ndim == 0 || ndim == 1 ) {
            ca_size_t n_call = (ndim == 0) ? 1 : inner_n;
            func[ca1->data_type](n_call,
                                 ( ca2->mask ) ? (boolean8_t *) ca2->mask->ptr : NULL,
                                 p1_root + e1_base * ca1->bytes,
                                   (ndim == 0) ? 0 : s1_inner,
                                 ca2->ptr, 1);
          }
          else {
            /* empty: the function returns on a result with no cells, above */
            while ( 1 ) {
              ca_size_t off1 = e1_base;
              for ( k = 0; k < ndim - 1; k++ ) {
                off1 += idx[k] * e1_strides[k];
              }
              func[ca1->data_type](inner_n,
                                   ca2->mask
                                     ? ((boolean8_t *) ca2->mask->ptr) + out_off
                                     : NULL,
                                   p1_root + off1 * ca1->bytes, s1_inner,
                                   (char *) ca2->ptr + out_off * ca2->bytes, 1);
              out_off += inner_n;
              k = ndim - 2;
              while ( k >= 0 ) {
                if ( ++idx[k] < cs1->dim[k] ) break;
                idx[k] = 0; k--;
              }
              if ( k < 0 ) break;
            }
          }
          strided_path_done = 1;
        }
      }
    }

    if ( !strided_path_done ) {
      volatile VALUE h1 = Qnil;
      char *p1;
      (void) h1;
      p1 = ALLOCV_N(char, h1, ca1->elements * ca1->bytes);
      ca_xfer_all(ca1, p1, CA_XFER_GET);
      {
        ca_monop_call_t k;
        CArray *none[1] = { NULL };
        k.f  = func[ca1->data_type];
        k.n  = ca1->elements;
        k.m  = ( ca2->mask ) ? (boolean8_t *)ca2->mask->ptr : NULL;
        k.p1 = p1;       k.i1 = 1;
        k.p2 = ca2->ptr; k.i2 = 1;
        if ( ca_monop_may_raise(func, ca1->data_type) ) {
          ca_op_guarded(ca_monop_call, &k, 1, none, "r", &ca1);
        }
        else {
          ca_monop_call((VALUE) &k);
        }
      }
      ALLOCV_END(h1);
    }
  }

  /* the INT64 view of a boolean operand is reached only through ca1 */
  RB_GC_GUARD(self);
  return out;
}

VALUE
rb_ca_call_monop_bang (VALUE self, ca_monop_func_t func[])
{
  CArray *ca1;         /* ca1.op! */

  rb_ca_modify(self);

  TypedData_Get_Struct(self, CArray, &carray_data_type, ca1);
  if ( func[ca1->data_type] == ca_monop_not_implement ) {
    ca_op_refuse_unimplemented(self, ca1->data_type, rb_eCADataTypeError);
  }

  ca_attach(ca1);   /* window: the kernel runs through ca_op_guarded when it can raise */
  {
    ca_monop_call_t k;
    k.f  = func[ca1->data_type];
    k.n  = ca1->elements;
    k.m  = ( ca1->mask ) ? (boolean8_t *)ca1->mask->ptr : NULL;
    k.p1 = ca1->ptr; k.i1 = 1;
    k.p2 = ca1->ptr; k.i2 = 1;
    if ( ca_monop_may_raise(func, ca1->data_type) ) {
      ca_op_guarded(ca_monop_call, &k, 1, &ca1, "w", NULL);
    }
    else {
      ca_monop_call((VALUE) &k);
    }
  }
  ca_sync_detach(ca1);

  return self;
}

/* Dtype-changing monop dispatch.  Allocates output of data_type
   out_data_types[in_data_type].  When out_data_type == in_data_type this is identical
   to rb_ca_call_monop; when they differ (e.g. abs on cmplx128 -> f64),
   the output array has different cell size from input.  No bang form
   (= data_type change in-place is ill-defined; bang must preserve data_type). */
VALUE
rb_ca_call_monop_typed (VALUE self, ca_monop_func_t func[],
                                    int8_t out_data_types[])
{
  volatile VALUE out;
  CArray *ca1, *ca2;
  int8_t out_dt;

  TypedData_Get_Struct(self, CArray, &carray_data_type, ca1);

  out_dt = out_data_types[ca1->data_type];
  if ( out_dt < 0 ) {
    ca_op_refuse_unimplemented(self, ca1->data_type, rb_eCADataTypeError);
  }

  /* Allocate output with the per-op output data_type.  Same shape as input. */
  ca2 = carray_new(out_dt, ca1->ndim, ca1->dim, 0, NULL);
  out = ca_wrap_struct(ca2);

  /* Same fast/slow pattern as rb_ca_call_monop.  ca1 input-only, ca2 output. */
  ca_mask_overlay_safe(ca2, 1, ca1);

  /* No cell to compute: the strided walks below hand the kernel a first
     row before they look at the outer counts. */
  if ( ca2->elements == 0 ) return out;

  if ( ca_attach_is_alias(ca1) ) {
    ca_monop_call_t k;
    k.f  = func[ca1->data_type];
    k.n  = ca1->elements;
    k.m  = ( ca2->mask ) ? (boolean8_t *)ca2->mask->ptr : NULL;
    k.p2 = ca2->ptr; k.i2 = 1;
    ca_attach(ca1);   /* window: the kernel runs through ca_op_guarded when it can raise */
    k.p1 = ca1->ptr; k.i1 = 1;
    if ( ca_monop_may_raise(func, ca1->data_type) ) {
      ca_op_guarded(ca_monop_call, &k, 1, &ca1, "r", NULL);
    }
    else {
      ca_monop_call((VALUE) &k);
    }
    ca_detach(ca1);
  }
  else {
    /* Same strided-walk fast path as rb_ca_call_monop, but the output ca2
       may have a different cell size (ca2->bytes may differ from
       ca1->bytes, e.g. abs cmplx128 -> f64). */
    int strided_path_done = 0;
    {
      extern ca_operation_function_t ca_stride_func;
      if ( ca1->data_type != CA_OBJECT && ca_func[ca1->obj_type].attach == ca_stride_func.attach ) {
        CAStride *cs1 = (CAStride *) ca1;
        CArray   *root1;
        ca_size_t strides1[CA_RANK_MAX];
        ca_size_t base1;
        int8_t    ndim = cs1->ndim;
        int8_t    k;
        int       ok = 1;

        ca_stride_compose_to_root(cs1, &root1, strides1, &base1);

        if ( !root1->ptr ) ok = 0;

        if ( ok ) {
          for ( k = 0; k < ndim; k++ ) {
            if ( strides1[k] % ca1->bytes != 0 ) { ok = 0; break; }
          }
        }
        if ( ok && (base1 % ca1->bytes != 0) ) ok = 0;

        if ( ok ) {
          int8_t    inner_axis = ndim - 1;
          ca_size_t inner_n = (ndim >= 1) ? cs1->dim[inner_axis] : ca1->elements;
          ca_size_t s1_inner = (ndim >= 1) ? strides1[inner_axis] / ca1->bytes : 1;
          ca_size_t idx[CA_RANK_MAX];
          ca_size_t out_off = 0;
          ca_size_t e1_strides[CA_RANK_MAX];
          ca_size_t e1_base;
          char     *p1_root;

          for ( k = 0; k < ndim; k++ ) {
            e1_strides[k] = strides1[k] / ca1->bytes;
          }
          e1_base = base1 / ca1->bytes;
          p1_root = (char *) root1->ptr;

          for ( k = 0; k < ndim; k++ ) idx[k] = 0;

          if ( ndim == 0 || ndim == 1 ) {
            ca_size_t n_call = (ndim == 0) ? 1 : inner_n;
            func[ca1->data_type](n_call,
                                 ( ca2->mask ) ? (boolean8_t *) ca2->mask->ptr : NULL,
                                 p1_root + e1_base * ca1->bytes,
                                   (ndim == 0) ? 0 : s1_inner,
                                 ca2->ptr, 1);
          }
          else {
            /* empty: the function returns on a result with no cells, above */
            while ( 1 ) {
              ca_size_t off1 = e1_base;
              for ( k = 0; k < ndim - 1; k++ ) {
                off1 += idx[k] * e1_strides[k];
              }
              func[ca1->data_type](inner_n,
                                   ca2->mask
                                     ? ((boolean8_t *) ca2->mask->ptr) + out_off
                                     : NULL,
                                   p1_root + off1 * ca1->bytes, s1_inner,
                                   (char *) ca2->ptr + out_off * ca2->bytes, 1);
              out_off += inner_n;
              k = ndim - 2;
              while ( k >= 0 ) {
                if ( ++idx[k] < cs1->dim[k] ) break;
                idx[k] = 0; k--;
              }
              if ( k < 0 ) break;
            }
          }
          strided_path_done = 1;
        }
      }
    }

    if ( !strided_path_done ) {
      volatile VALUE h1 = Qnil;
      char *p1;
      (void) h1;
      p1 = ALLOCV_N(char, h1, ca1->elements * ca1->bytes);
      ca_xfer_all(ca1, p1, CA_XFER_GET);
      {
        ca_monop_call_t k;
        CArray *none[1] = { NULL };
        k.f  = func[ca1->data_type];
        k.n  = ca1->elements;
        k.m  = ( ca2->mask ) ? (boolean8_t *)ca2->mask->ptr : NULL;
        k.p1 = p1;       k.i1 = 1;
        k.p2 = ca2->ptr; k.i2 = 1;
        if ( ca_monop_may_raise(func, ca1->data_type) ) {
          ca_op_guarded(ca_monop_call, &k, 1, none, "r", &ca1);
        }
        else {
          ca_monop_call((VALUE) &k);
        }
      }
      ALLOCV_END(h1);
    }
  }

  return out;
}

int
rb_ca_test_castable (VALUE other)
{
  volatile VALUE retval;
  if ( rb_respond_to(other, rb_intern("castable_to_carray?")) ) {
    retval = rb_funcall(other, rb_intern("castable_to_carray?"), 0);
    return RTEST(retval); 
  }
  else {
    return 1;
  }
}

VALUE 
rb_ca_binop_pass_to_other (VALUE self, VALUE other, ID method)
{
  volatile VALUE pair;
  pair = rb_funcall(other, rb_intern("coerce"), 1, self);
  self  = rb_ary_entry(pair, 0);
  other = rb_ary_entry(pair, 1);
  return rb_funcall(self, method, 1, other);
}

/* Gather a boolean operand's value + mask bytes into vbuf/mbuf, broadcasting
   a scalar operand across n cells.  Uses ca_copy_data (materialise, no
   attach) so views / lazy sources are handled transparently. */
static void
kleene_gather_bool (CArray *ca, boolean8_t *vbuf, boolean8_t *mbuf, ca_size_t n)
{
  if ( ca->elements == n ) {
    ca_copy_data(ca, (char *) vbuf);
    ca_update_mask(ca);
    if ( ca->mask ) {
      ca_copy_data(ca->mask, (char *) mbuf);
    }
    else {
      memset(mbuf, 0, n);
    }
  }
  else {                          /* scalar operand: gather one, broadcast */
    boolean8_t v = 0, m = 0;
    ca_copy_data(ca, (char *) &v);
    ca_update_mask(ca);
    if ( ca->mask ) {
      ca_copy_data(ca->mask, (char *) &m);
    }
    memset(vbuf, v, n);
    memset(mbuf, m, n);
  }
}

/* Kleene three-valued mask fixup for boolean AND (is_or=0) / OR (is_or=1).

   After the value-blind binop, a masked output cell can still be resolved by
   the *known* side: `unknown | true = true`, `unknown & false = false`.  This
   pass forces those cells to the known result and unmasks them; genuinely
   undetermined cells (U|U, U&U, U|F, U&T) keep the blind mask.  All other
   cells were already correct from the value kernel.

   Gate: boolean data type + output has a mask (else no-op -- the hot path is
   untouched, integer bitwise stays blind).  `out` is a fresh entity, so
   out->ptr / out->mask->ptr are writable without attach. */
VALUE
ca_kleene_bool_fixup (VALUE vout, VALUE vself, VALUE vother, int is_or)
{
  CArray *out, *a, *b;
  volatile VALUE va, vb, holder;
  boolean8_t *ov, *om, *av, *am, *bv, *bm;
  ca_size_t n, i;

  TypedData_Get_Struct(vout, CArray, &carray_data_type, out);
  if ( out->data_type != CA_BOOLEAN ) {
    return vout;                       /* integer bitwise: blind, unchanged */
  }
  ca_update_mask(out);
  if ( ! out->mask ) {
    return vout;                       /* no undetermined cells to resolve */
  }

  /* Re-normalise the operands the same way rb_ca_call_binop did, so scalar /
     CScalar / view operands all present as boolean CArrays. */
  va = vself; vb = vother;
  ca_binop_read_boolean_as_truth(1, &va, &vb);
  rb_ca_cast_self_or_other(&va, &vb);
  TypedData_Get_Struct(va, CArray, &carray_data_type, a);
  TypedData_Get_Struct(vb, CArray, &carray_data_type, b);

  /* One temporary of Ruby's for all four: reading an operand can raise. */
  n  = out->elements;
  av = ALLOCV_N(boolean8_t, holder, 4 * (n > 0 ? n : 1));
  am = av + n;
  bv = am + n;
  bm = bv + n;
  kleene_gather_bool(a, av, am, n);
  kleene_gather_bool(b, bv, bm, n);

  ov = (boolean8_t *) out->ptr;
  om = (boolean8_t *) out->mask->ptr;
  for (i = 0; i < n; i++) {
    if ( ! om[i] ) {
      continue;                        /* cell already determined */
    }
    if ( is_or ) {
      if ( ( ! am[i] && av[i] ) || ( ! bm[i] && bv[i] ) ) {     /* known TRUE */
        ov[i] = 1;
        om[i] = 0;
      }
    }
    else {
      if ( ( ! am[i] && ! av[i] ) || ( ! bm[i] && ! bv[i] ) ) { /* known FALSE */
        ov[i] = 0;
        om[i] = 0;
      }
    }
  }

  ALLOCV_END(holder);
  return vout;
}

/* Binop driver, split into fast / slow path.
   - fast: both operands alias-attachable (= entity / cscalar / contig
           CAStride) → 1-shot ca_attach_n + kernel call.
   - slow: at least one operand needs materialise → use ca_xfer_all to
           gather into ALLOCV scratch, never calling ca_func[X].attach
           on the operand.  Honors the core invariant "the driver does
           not attach an input-only operand", which keeps CAStack /
           CATile expansion, attach-hostile roots, and unattachable test
           fixtures working.
   Output `ca3` is always a new entity (write target, attach legitimate). */
typedef struct {
  ca_binop_func_t *func;
  int8_t           dt;
  CArray          *out;
  ca_size_t        step_out;
} ca_binop_chunk_t;

static void
ca_binop_chunk_kernel (ca_chunked_run_t *run, ca_size_t off, ca_size_t n,
                       char **p)
{
  ca_binop_chunk_t *d = (ca_binop_chunk_t *) run->data;
  ca_size_t o = d->step_out ? off : 0;
  d->func[d->dt](n,
                 d->out->mask ? ((boolean8_t *) d->out->mask->ptr) + o : NULL,
                 p[0], run->step[0],
                 p[1], run->step[1],
                 (char *) d->out->ptr + o * d->out->bytes, d->step_out);
}

/* A boolean array as an object array of true / false.  The ordinary cast
   gives 1 / 0, which a logical operator on an object array reads as two
   true values (0 is true in Ruby).  Masked cells stay masked. */
static VALUE
ca_boolean_as_truth_objects (VALUE vb)
{
  CArray *cb;
  ca_size_t i;
  VALUE out;
  TypedData_Get_Struct(vb, CArray, &carray_data_type, cb);
  out = rb_carray_new(CA_OBJECT, cb->ndim, cb->dim, 0, NULL);
  for ( i = 0; i < cb->elements; i++ ) {
    rb_ca_store_addr(out, i, rb_ca_fetch_addr(vb, i));
  }
  return out;
}

static int
ca_value_is_type (VALUE v, int8_t data_type)
{
  CArray *ca;
  if ( ! rb_obj_is_carray(v) ) return 0;
  TypedData_Get_Struct(v, CArray, &carray_data_type, ca);
  return ca->data_type == data_type;
}

/* A logical operator (`logical`: one with a boolean kernel) between a
   boolean array and an object array reads the boolean cells as true /
   false.  The eager binop and the lazy builder both call this before
   anything else decides the operands' types, so both read them alike. */
/* The other operand of a logical operator beside a boolean array.  A
   boolean array takes true / false, and the integers 1 / 0 as true /
   false, as it does in a store; a scalar Integer or an integer CScalar
   holding 1 / 0 is read as true / false here.  Any other number, and an
   array of numbers, has no truth value for the operator, which refuses
   it.  Any other value is left to the operator. */
static VALUE
ca_boolean_logical_operand (VALUE v)
{
  CArray *ca;
  VALUE x;
  ca_size_t idx0 = 0;

  if ( RB_INTEGER_TYPE_P(v) ) {
    x = v;
  }
  else if ( rb_obj_is_carray(v) ) {
    GetCArray(v, ca);
    if ( ca->data_type == CA_BOOLEAN || ca->data_type == CA_OBJECT ) {
      return v;
    }
    if ( ! RTEST(rb_obj_is_cscalar(v)) || ca_is_face(ca) ||
         ! ca_is_integer_type(ca) ) {
      rb_raise(rb_eCADataTypeError,
               "%s: the other operand of a boolean array is an array of %s; "
               "compare it (ne(0)) for its truth, or cast the boolean "
               "array (to_type) for integer bits",
               ca_calling_method_name(), ca_type_name[ca->data_type]);
    }
    x = rb_ca_fetch_index(v, &idx0);
    if ( x == CA_UNDEF ) {
      return x;
    }
  }
  else if ( rb_obj_is_kind_of(v, rb_cNumeric) ) {
    x = v;   /* a Float or other number has no truth value here */
  }
  else {
    return v;
  }
  if ( x == INT2FIX(0) ) {
    return Qfalse;
  }
  if ( x == INT2FIX(1) ) {
    return Qtrue;
  }
  rb_raise(rb_eCADataTypeError,
           "%s: a boolean array takes true / false / 1 / 0 as the other "
           "operand, got %" PRIsVALUE,
           ca_calling_method_name(), x);
  return Qnil;
}

/* A logical operator (`logical`: one with a boolean kernel) beside a
   boolean array reads the other operand by its truth: the cells of an
   object array as true / false, and 1 / 0 as true / false.  The eager
   binop and the lazy builder both call this before anything else decides
   the operands' types, so both read them alike. */
void
ca_binop_read_boolean_as_truth (int logical, volatile VALUE *pa,
                                volatile VALUE *pb)
{
  if ( ! logical ) {
    return;
  }
  if ( ca_value_is_type(*pa, CA_BOOLEAN) && ca_value_is_type(*pb, CA_OBJECT) ) {
    *pa = ca_boolean_as_truth_objects(*pa);
  }
  else if ( ca_value_is_type(*pb, CA_BOOLEAN) && ca_value_is_type(*pa, CA_OBJECT) ) {
    *pb = ca_boolean_as_truth_objects(*pb);
  }
  else if ( ca_value_is_type(*pa, CA_BOOLEAN) ) {
    *pb = ca_boolean_logical_operand(*pb);
  }
  else if ( ca_value_is_type(*pb, CA_BOOLEAN) ) {
    *pa = ca_boolean_logical_operand(*pa);
  }
}

/* An integer array an operator has no kernel for says so before its
   scalar operand is looked at: an Integer beside it keeps the array's
   type, so the range of the Integer is not what stops the operation. */
static void
ca_binop_refuse_unimplemented_integer (VALUE array, VALUE scalar,
                                       ca_binop_func_t func[])
{
  CArray *ca;

  if ( ! rb_obj_is_carray(array) || RTEST(rb_obj_is_cscalar(array)) ) {
    return;
  }
  if ( ! RB_INTEGER_TYPE_P(scalar) &&
       ! ( rb_obj_is_carray(scalar) && RTEST(rb_obj_is_cscalar(scalar)) &&
           RTEST(rb_ca_is_integer_type(scalar)) ) ) {
    return;
  }
  GetCArray(array, ca);
  if ( ca_is_integer_type(ca) && ! ca_is_face(ca) &&
       func[ca->data_type] == ca_binop_not_implement ) {
    ca_op_refuse_unimplemented(array, ca->data_type, rb_eCADataTypeError);
  }
}

VALUE
rb_ca_call_binop (volatile VALUE self, volatile VALUE other,
                                         ca_binop_func_t func[])
{
  volatile VALUE out, receiver;
  CArray *ca1, *ca2, *ca3; /* ca3 = ca1.op(ca2) */
  int self_is_scalar, other_is_scalar;
  ca_size_t n_kernel;
  ca_size_t i1, i2, i3;
  int fast_path;

  ca_binop_read_boolean_as_truth(func[CA_BOOLEAN] != ca_binop_not_implement,
                                 &self, &other);

  receiver = rb_obj_is_carray(other) ? Qnil : self;

  ca_binop_refuse_unimplemented_integer(self, other, func);
  ca_binop_refuse_unimplemented_integer(other, self, func);

  ca_scalar_operands_for_op(&self, &other,
      ca_binop_scalar_operand_mode(ca_binop_op_id_of_table(func)));

  /* pmax and its kin pick by order, so a value the array can not hold is
     refused as an ordering refuses it. */
  if ( ! rb_obj_is_carray(other) && rb_obj_is_carray(self) &&
       ca_binop_picks_by_order(ca_binop_op_id_of_table(func)) ) {
    CArray *cs;
    GetCArray(self, cs);
    /* a boolean array picks as its 0 / 1 int64 numbers */
    if ( func[cs->data_type == CA_BOOLEAN ? CA_INT64 : cs->data_type]
         != ca_binop_not_implement ) {
      ca_refuse_foreign_order(other, self);
    }
    else {
      /* an array the op is not defined for says so, whatever the operand */
      ca_op_refuse_unimplemented(self, cs->data_type, rb_eCADataTypeError);
    }
  }

  /* do implicit casting */
  rb_ca_cast_self_or_other(&self, &other);

  TypedData_Get_Struct(self, CArray, &carray_data_type, ca1);
  TypedData_Get_Struct(other, CArray, &carray_data_type, ca2);

  /* A Face whose cells are not Ruby values does not go down to an object
     array to meet a single Ruby object: an operator it does not define for
     an array of its own stays undefined. */
  if ( ca1->data_type == CA_OBJECT && rb_obj_is_carray(receiver) ) {
    CArray *ca0;
    TypedData_Get_Struct(receiver, CArray, &carray_data_type, ca0);
    if ( ca_is_face(ca0) && ca0->data_type == CA_FIXLEN ) {
      ca_op_refuse_unimplemented(receiver, ca0->data_type,
                                 rb_eCADataTypeError);
    }
  }

  /* Boolean-as-numeric promotion: an arithmetic op (+ - * / % ** ...) has
     no boolean kernel, so its func[CA_BOOLEAN] slot is ca_binop_not_implement.
     When both operands promoted to CA_BOOLEAN (= bool op bool), coerce them
     to CA_INT64 so `b1 + b2` behaves as its 0/1 numeric storage.  Signed
     (not the u64 used by bool reductions) because `b1 - b2` must reach -1.
     Logical ops (& | ^) DO have a boolean kernel, so this leaves them as
     bool.  A bool op numeric already promoted away from CA_BOOLEAN above. */
  if ( ca1->data_type == CA_BOOLEAN && func[CA_BOOLEAN] == ca_binop_not_implement ) {
    self  = rb_ca_wrap_readonly(self,  INT2NUM(CA_INT64));
    other = rb_ca_wrap_readonly(other, INT2NUM(CA_INT64));
    TypedData_Get_Struct(self,  CArray, &carray_data_type, ca1);
    TypedData_Get_Struct(other, CArray, &carray_data_type, ca2);
  }
  if ( func[ca1->data_type] == ca_binop_not_implement ) {
    ca_op_refuse_unimplemented(ca_is_face(ca1) ? self : other, ca1->data_type,
                               rb_eCADataTypeError);
  }

  self_is_scalar  = RTEST(rb_obj_is_cscalar(self));
  other_is_scalar = RTEST(rb_obj_is_cscalar(other));

  /* output template + kernel n + strides (= preserve existing dispatch
     matrix: scalar×scalar / scalar×array / array×scalar / array×array) */
  if ( self_is_scalar && other_is_scalar ) {
    ca3 = ( ca_has_mask(ca1) || ca_has_mask(ca2) ) ? ca_template_safe(ca1)
                                                   : ca_template(ca1);
    n_kernel = ca1->elements;
    i1 = 0; i2 = 0; i3 = 0;
  }
  else if ( self_is_scalar /* && !other_is_scalar */ ) {
    ca3 = ( ca_has_mask(ca1) || ca_has_mask(ca2) ) ? ca_template_safe(ca2)
                                                   : ca_template(ca2);
    n_kernel = ca2->elements;
    i1 = 0; i2 = 1; i3 = 1;
  }
  else if ( other_is_scalar /* && !self_is_scalar */ ) {
    ca3 = ( ca_has_mask(ca1) || ca_has_mask(ca2) ) ? ca_template_safe(ca1)
                                                   : ca_template(ca1);
    n_kernel = ca1->elements;
    i1 = 1; i2 = 0; i3 = 1;
  }
  else {  /* array vs array */
    if ( ca1->elements != ca2->elements ) {
      rb_raise(rb_eRuntimeError, "elements mismatch (%" PRId64 " <-> %" PRId64 ")",
                                 (ca_size_t) ca1->elements,
                                 (ca_size_t) ca2->elements);
    }
    ca3 = ( ca_has_mask(ca1) || ca_has_mask(ca2) ) ? ca_template_safe(ca1)
                                                   : ca_template(ca1);
    n_kernel = ca1->elements;
    i1 = 1; i2 = 1; i3 = 1;
  }
  out = ca_wrap_struct(ca3);

  /* Mask overlay via the safe variant: materialises operand masks with
     ca_xfer_all instead of attaching them, so a mask on an attach-hostile
     input-only operand does not raise. */
  ca_mask_overlay_safe(ca3, 2, ca1, ca2);

  /* No cell to compute: the strided walks below hand the kernel a first
     row before they look at the outer counts. */
  if ( ca3->elements == 0 ) return out;

  /* path decision: alias-attachable both → fast path */
  fast_path = ca_attach_is_alias(ca1) && ca_attach_is_alias(ca2);

  if ( fast_path ) {
    /* FAST PATH: both operands alias. */
    ca_binop_call_t k;
    CArray *held[2];
    k.f  = func[ca1->data_type];
    k.n  = n_kernel;
    k.m  = ( ca3->mask ) ? (boolean8_t *) ca3->mask->ptr : NULL;
    k.p3 = ca3->ptr; k.i3 = i3;
    ca_attach_n(2, ca1, ca2);   /* window: the kernel runs through ca_op_guarded when it can raise */
    k.p1 = ca1->ptr; k.i1 = i1;
    k.p2 = ca2->ptr; k.i2 = i2;
    if ( ca_binop_may_raise(func, ca1->data_type) ) {
      held[0] = ca1; held[1] = ca2;
      ca_op_guarded(ca_binop_call, &k, 2, held, "rr", NULL);
    }
    else {
      ca_binop_call((VALUE) &k);
    }
    ca_detach_n(2, ca1, ca2);
  }
  else if ( ca1 == ca2 ) {
    /* SAME-OPERAND SHARING.  When the same view appears on both sides
       (`mt + mt`, `(view) < (view)` etc.), materialise once and share the
       scratch buffer between both kernel inputs.  When !fast_path &&
       ca1 == ca2, ca1 must be non-alias (if it were alias, fast_path would
       be true), so a single ALLOCV + ca_xfer_all suffices. */
    volatile VALUE h_shared = Qnil;
    char *p_shared;
    (void) h_shared;

    p_shared = ALLOCV_N(char, h_shared, ca1->elements * ca1->bytes);
    ca_xfer_all(ca1, p_shared, CA_XFER_GET);
    {
      ca_binop_call_t k;
      CArray *none[2] = { NULL, NULL };
      k.f  = func[ca1->data_type];
      k.n  = n_kernel;
      k.m  = ( ca3->mask ) ? (boolean8_t *) ca3->mask->ptr : NULL;
      k.p1 = p_shared; k.i1 = i1;
      k.p2 = p_shared; k.i2 = i2;
      k.p3 = ca3->ptr; k.i3 = i3;
      if ( ca_binop_may_raise(func, ca1->data_type) ) {
        ca_op_guarded(ca_binop_call, &k, 2, none, "rr", (CArray *[]){ ca1, ca2 });
      }
      else {
        ca_binop_call((VALUE) &k);
      }
    }
    ALLOCV_END(h_shared);
  }
  else {
    /* SLOW PATH (distinct operands): CHUNKED materialise via arena.
       Memory peak: O(operand_size) → O(chunk).  Per-operand decision:
       - i==0 scalar  → gather 1 element once (fixed, stride 0 in kernel)
       - alias array  → use ca->ptr + off*bytes (no copy, contig alias)
       - non-alias array → per-chunk gather into arena scratch

       Threshold dispatch: count the non-alias array operands.  If only 1
       needs per-chunk gather, chunking gives no memory-peak win (the other
       operand is already alias = no scratch) but pays per-iter dispatch
       overhead, so fall back to a 1-shot ALLOCV for that operand.  Only
       when both operands need gather (a structural 2x peak reduction) do
       we keep the chunked path.

       Decision matrix:
       - both array & both non-alias (= mt + mt2) → CHUNKED (peak 2x win)
       - one non-alias array + one alias/scalar (= mt + 3.14, mt + entity)
         → 1-shot ALLOCV  */
    int8_t dt = ca1->data_type;
    ca_size_t chunk_n;
    int nonalias_arrays;
    int use_chunked;

    nonalias_arrays = 0;
    if ( i1 == 1 && !ca_attach_is_alias(ca1) ) nonalias_arrays++;
    if ( i2 == 1 && !ca_attach_is_alias(ca2) ) nonalias_arrays++;
    use_chunked = (nonalias_arrays >= 2);

    /* Unified strided-walk path.  Eligibility: both operands are array
       (i==1) and at least one needs gather.  Each operand must compose to
       a ptr-bearing root,
       either as CAStride family (via ca_stride_compose_to_root) or as an
       entity (CA_OBJ_ARRAY / CA_OBJ_ARRAY_WRAP) treated as a view
       CAStride with row-major byte strides + base 0.  When eligible, walk
       per-row directly into the kernel and skip the chunked-gather / ALLOCV
       materialise pass — saves 2x bandwidth (no gather buffer write+read).
       Output ca3 is contig entity; per-row output offset = row_idx *
       inner_count.  The use_chunked / ALLOCV blocks below remain as a
       fallback (dead on the success path) but fire for views outside the
       CAStride+entity family (CASelect / CAGrid / CAReduce
       etc.). */
    if ( dt != CA_OBJECT && i1 == 1 && i2 == 1 && nonalias_arrays >= 1 ) {
      extern ca_operation_function_t ca_stride_func;
      CArray   *root1 = NULL, *root2 = NULL;
      ca_size_t strides1[CA_RANK_MAX], strides2[CA_RANK_MAX];
      ca_size_t base1 = 0, base2 = 0;
      int8_t    ndim = ca1->ndim;
      int8_t    k;
      int       ok = 1;

      /* operand 1: CAStride family -> compose, entity -> synthesize */
      if ( ca_func[ca1->obj_type].attach == ca_stride_func.attach ) {
        ca_stride_compose_to_root((CAStride *) ca1, &root1, strides1, &base1);
      }
      else if ( ca1->obj_type == CA_OBJ_ARRAY ||
                ca1->obj_type == CA_OBJ_ARRAY_WRAP ) {
        ca_size_t stride_bytes = ca1->bytes;
        root1 = ca1;
        base1 = 0;
        for ( k = ca1->ndim - 1; k >= 0; k-- ) {
          strides1[k] = stride_bytes;
          stride_bytes *= ca1->dim[k];
        }
      }
      else ok = 0;

      if ( ok ) {
        if ( ca_func[ca2->obj_type].attach == ca_stride_func.attach ) {
          ca_stride_compose_to_root((CAStride *) ca2, &root2, strides2, &base2);
        }
        else if ( ca2->obj_type == CA_OBJ_ARRAY ||
                  ca2->obj_type == CA_OBJ_ARRAY_WRAP ) {
          ca_size_t stride_bytes = ca2->bytes;
          root2 = ca2;
          base2 = 0;
          for ( k = ca2->ndim - 1; k >= 0; k-- ) {
            strides2[k] = stride_bytes;
            stride_bytes *= ca2->dim[k];
          }
        }
        else ok = 0;
      }

      if ( ok ) {
        if ( !root1->ptr || !root2->ptr ) ok = 0;
        if ( ca2->ndim != ndim ) ok = 0;

        /* element-stride conversion: strides must be byte-multiples of bytes */
        if ( ok ) {
          for ( k = 0; k < ndim; k++ ) {
            if ( strides1[k] % ca1->bytes != 0 ) { ok = 0; break; }
            if ( strides2[k] % ca2->bytes != 0 ) { ok = 0; break; }
          }
        }
        if ( ok && (base1 % ca1->bytes != 0 || base2 % ca2->bytes != 0) ) ok = 0;
      }

      if ( ok ) {
        int8_t    inner_axis = ndim - 1;
        ca_size_t inner_n = (ndim >= 1) ? ca1->dim[inner_axis] : ca1->elements;
        ca_size_t s1_inner = (ndim >= 1) ? strides1[inner_axis] / ca1->bytes : 1;
        ca_size_t s2_inner = (ndim >= 1) ? strides2[inner_axis] / ca2->bytes : 1;
        ca_size_t idx[CA_RANK_MAX];
        ca_size_t out_off = 0;
        ca_size_t e1_strides[CA_RANK_MAX], e2_strides[CA_RANK_MAX];
        ca_size_t e1_base, e2_base;
        char     *p1_root, *p2_root;

        for ( k = 0; k < ndim; k++ ) {
          e1_strides[k] = strides1[k] / ca1->bytes;
          e2_strides[k] = strides2[k] / ca2->bytes;
        }
        e1_base = base1 / ca1->bytes;
        e2_base = base2 / ca2->bytes;
        p1_root = (char *) root1->ptr;
        p2_root = (char *) root2->ptr;

        for ( k = 0; k < ndim; k++ ) idx[k] = 0;

        if ( ndim == 0 || ndim == 1 ) {
          ca_size_t n_call = (ndim == 0) ? 1 : inner_n;
          func[dt](n_call,
                   ( ca3->mask ) ? (boolean8_t *) ca3->mask->ptr : NULL,
                   p1_root + e1_base * ca1->bytes, (ndim == 0) ? 0 : s1_inner,
                   p2_root + e2_base * ca2->bytes, (ndim == 0) ? 0 : s2_inner,
                   ca3->ptr, i3);
        }
        else {
          /* empty: the function returns on a result with no cells, above */
          while ( 1 ) {
            ca_size_t off1 = e1_base, off2 = e2_base;
            for ( k = 0; k < ndim - 1; k++ ) {
              off1 += idx[k] * e1_strides[k];
              off2 += idx[k] * e2_strides[k];
            }
            func[dt](inner_n,
                     ca3->mask
                       ? ((boolean8_t *) ca3->mask->ptr) + out_off
                       : NULL,
                     p1_root + off1 * ca1->bytes, s1_inner,
                     p2_root + off2 * ca2->bytes, s2_inner,
                     (char *) ca3->ptr + out_off * ca3->bytes, i3);
            out_off += inner_n;
            k = ndim - 2;
            while ( k >= 0 ) {
              if ( ++idx[k] < ca1->dim[k] ) break;
              idx[k] = 0; k--;
            }
            if ( k < 0 ) break;
          }
        }

        return out;
      }
      /* else fall through to the use_chunked / ALLOCV path */
    }

    if ( !use_chunked ) {
      /* 1-shot ALLOCV path.  At most 1 operand needs ALLOCV; the other is
         alias-direct. */
      volatile VALUE h1 = Qnil, h2 = Qnil;
      char *p1 = NULL, *p2 = NULL;
      int a1 = 0, a2 = 0;
      (void) h1; (void) h2;

      /* Gathers first: a gather can raise, and nothing is attached yet. */
      if ( ! ca_attach_is_alias(ca1) ) {
        p1 = ALLOCV_N(char, h1, ca1->elements * ca1->bytes);
        ca_xfer_all(ca1, p1, CA_XFER_GET);
      }
      if ( ! ca_attach_is_alias(ca2) ) {
        p2 = ALLOCV_N(char, h2, ca2->elements * ca2->bytes);
        ca_xfer_all(ca2, p2, CA_XFER_GET);
      }
      if ( ca_attach_is_alias(ca1) ) {
        ca_attach(ca1);  p1 = (char *) ca1->ptr;  a1 = 1;   /* window: an alias attach, cannot raise */
      }
      if ( ca_attach_is_alias(ca2) ) {
        ca_attach(ca2);  p2 = (char *) ca2->ptr;  a2 = 1;   /* window: as above */
      }

      {
        ca_binop_call_t k;
        CArray *held[2];
        k.f  = func[dt];
        k.n  = n_kernel;
        k.m  = ( ca3->mask ) ? (boolean8_t *) ca3->mask->ptr : NULL;
        k.p1 = p1; k.i1 = i1;
        k.p2 = p2; k.i2 = i2;
        k.p3 = ca3->ptr; k.i3 = i3;
        if ( ca_binop_may_raise(func, dt) ) {
          held[0] = a1 ? ca1 : NULL;
          held[1] = a2 ? ca2 : NULL;
          ca_op_guarded(ca_binop_call, &k, 2, held, "rr", (CArray *[]){ ca1, ca2 });
        }
        else {
          ca_binop_call((VALUE) &k);
        }
      }

      if ( a2 ) { ca_detach(ca2); } else { ALLOCV_END(h2); }
      if ( a1 ) { ca_detach(ca1); } else { ALLOCV_END(h1); }

      return out;
    }

    /* Compute chunk_n: target ~32KB worth of cells, row-aligned to the
       larger-inner operand's outer axis. */
    {
      ca_size_t inner = 1;
      ca_size_t maxb = ca1->bytes > ca2->bytes ? ca1->bytes : ca2->bytes;
      if (ca3->bytes > maxb) maxb = ca3->bytes;
      if (i1 == 1) inner = ca_chunk_inner_size(ca1);
      if (i2 == 1) {
        ca_size_t inner2 = ca_chunk_inner_size(ca2);
        if (inner2 > inner) inner = inner2;
      }
      chunk_n = ca_chunk_compute_n(n_kernel, inner, maxb);
    }

    {
      ca_binop_chunk_t d;
      ca_chunked_run_t run;
      d.func = func; d.dt = dt; d.out = ca3; d.step_out = i3;
      ca_chunked_run_init(&run, n_kernel, chunk_n);
      ca_chunked_run_add(&run, ca1, i1);
      ca_chunked_run_add(&run, ca2, i2);
      run.kernel = ca_binop_chunk_kernel;
      run.data   = &d;
      ca_chunked_run(&run);
    }
  }

  return out;
}

/* An input of a bang operation that lives in the same root as the target
   may share memory with it, and read in place it would show the kernel
   cells the kernel has already written (`a[1..5].add!(a[0..4])` would
   become a running sum).  Such an input is gathered whole before the
   kernel runs.  The target itself (`a.add!(a)`) reads each cell before
   writing it, so it is read in place. */
static int
ca_bang_input_may_overlap (CArray *target, CArray *input)
{
  return input != target && ca_shares_root(input, target);
}

/* Bang (in-place) variant.  Invariant: the input-only operand (= other)
   must not be attached; self IS the output (write target, attach
   legitimate).  Same fast/slow pattern as rb_ca_call_binop, applied to
   `other` only.
   self always goes through ca_attach + ca_sync (= write-back to root). */
VALUE
rb_ca_call_binop_bang (VALUE self, VALUE other, ca_binop_func_t func[])
{
  CArray *ca1, *ca2;   /* ca1.op!(ca2) */
  int self_is_scalar, other_is_scalar;
  ca_size_t i1, i2;

  rb_ca_modify(self);

  /* a boolean receiver reads the other operand by its truth, as the
     operator does */
  if ( func[CA_BOOLEAN] != ca_binop_not_implement &&
       ca_value_is_type(self, CA_BOOLEAN) ) {
    other = ca_boolean_logical_operand(other);
  }

  ca_binop_refuse_unimplemented_integer(self, other, func);

  /* the receiver is the write target and stays as it is */
  ca_scalar_operand_for_op((volatile VALUE *) &other, self,
      ca_binop_scalar_operand_mode(ca_binop_op_id_of_table(func)));

  /* do implicit casting */
  rb_ca_cast_other(&self, &other);

  TypedData_Get_Struct(self, CArray, &carray_data_type, ca1);
  TypedData_Get_Struct(other, CArray, &carray_data_type, ca2);
  if ( func[ca1->data_type] == ca_binop_not_implement ) {
    ca_op_refuse_unimplemented(self, ca1->data_type, rb_eCADataTypeError);
  }

  self_is_scalar  = RTEST(rb_obj_is_cscalar(self));
  other_is_scalar = RTEST(rb_obj_is_cscalar(other));

  /* self is the write target, so its shape is the result's by definition
     and the destination rule applies (the same one assignment uses), not
     the symmetric one a binary operation is held to. */
  if ( !other_is_scalar ) {
    ca_broadcast_to_destination(self, &other);
    TypedData_Get_Struct(other, CArray, &carray_data_type, ca2);
    other_is_scalar = RTEST(rb_obj_is_cscalar(other));
  }

  /* kernel strides: cscalar → 0 (broadcast).  ca1 is both src1 (input)
     and dst (output), same stride.  ca2 is input only. */
  i1 = self_is_scalar  ? 0 : 1;
  i2 = other_is_scalar ? 0 : 1;

  /* self IS the output (= write target).  Always attach + ca_sync
     (= legitimate per refined invariant; self can be view e.g.
     `arr[i,nil].add!(b)`, sync writes back to root). */
  {
    volatile VALUE h2 = Qnil;
    char *p2 = NULL;
    int   a2 = 0;
    int   in_place2 = ca_attach_is_alias(ca2) &&
                      ! ca_bang_input_may_overlap(ca1, ca2);
    ca_binop_call_t k;
    CArray *held[2];
    (void) h2;

    /* other is input only: materialised via ca_xfer_all when it cannot be
       read in place -- before self is attached, since a gather can raise. */
    if ( ! in_place2 ) {
      p2 = ALLOCV_N(char, h2, ca2->elements * ca2->bytes);
      ca_xfer_all(ca2, p2, CA_XFER_GET);
    }

    ca_attach(ca1);   /* window: the overlay detaches it if it raises; the
                         kernel runs through ca_op_guarded when it can */
    ca_mask_overlay_attached(ca1, 2, ca1, ca2, NULL);

    if ( in_place2 ) {
      ca_attach(ca2);   /* window: an alias attach, which cannot raise */
      p2 = ca2->ptr;
      a2 = 1;
    }

    k.f  = func[ca1->data_type];
    k.n  = ca1->elements;
    k.m  = ( ca1->mask ) ? (boolean8_t *) ca1->mask->ptr : NULL;
    k.p1 = ca1->ptr; k.i1 = i1;
    k.p2 = p2;       k.i2 = i2;
    k.p3 = ca1->ptr; k.i3 = i1;
    if ( ca_binop_may_raise(func, ca1->data_type) ) {
      held[0] = ca1;
      held[1] = a2 ? ca2 : NULL;
      ca_op_guarded(ca_binop_call, &k, 2, held, "wr", (CArray *[]){ ca1, ca2 });
    }
    else {
      ca_binop_call((VALUE) &k);
    }

    if ( a2 ) { ca_detach(ca2); } else { ALLOCV_END(h2); }
  }

  ca_sync_detach(ca1);

  /* a cast or broadcast view of other is reached only through ca2 */
  RB_GC_GUARD(other);
  return self;
}

/* ------------------------------------------------------------------- */
/* Triop driver — 3 inputs, 1 output, eager-only.                       */
/*                                                                       */
/* Approach: instead of enumerating the 2^3 = 8 scalar/array combos in   */
/* line as `rb_ca_call_binop` does, we reuse `ca_set_iterator(3, ...)`   */
/* from carray_call_cfunc.c which collapses any operand with             */
/* `is_scalar == true` to a stride-0 walker.  Same uniform inner loop    */
/* for all 8 cases.  Output is templated from the first non-scalar       */
/* operand (or self if all are scalar).                                  */
/* ------------------------------------------------------------------- */

static VALUE
rb_ca_triop_select_template (VALUE self, VALUE other2, VALUE other3,
                             CArray *ca1, CArray *ca2, CArray *ca3)
{
  /* Template from the first non-scalar operand; fall back to self if
     all three are scalars.  Mask is allocated when any operand has
     a mask.                                                          */
  int has_mask = ca_has_mask(ca1) || ca_has_mask(ca2) || ca_has_mask(ca3);
  CArray *src;
  if      ( ! rb_obj_is_cscalar(self)   ) src = ca1;
  else if ( ! rb_obj_is_cscalar(other2) ) src = ca2;
  else if ( ! rb_obj_is_cscalar(other3) ) src = ca3;
  else                                    src = ca1;
  return has_mask ? ca_wrap_struct(ca_template_safe(src))
                  : ca_wrap_struct(ca_template(src));
}

/* Per-operand acquire/release macros for input-only operands.  Used by
   the triop / bincmp drivers where 3 inputs make inline branching
   unwieldy.

   - alias-cheap operand → ca_attach (= O(1)) + use ca->ptr directly
   - else → ALLOCV scratch + ca_xfer_all without ca_func[X].attach

   GATHER every operand before ATTACH-ing any: a gather can raise, and an
   operand attached before it would be left attached.  Pair with RELEASE;
   `h` must be a volatile VALUE declared by the caller (Qnil when nothing
   was gathered, which ALLOCV_END takes as a no-op). */
#define EAGER_GATHER_INPUT(ca_, p_, h_) do {                          \
    if ( ! ca_attach_is_alias(ca_) ) {                                \
      (p_) = ALLOCV_N(char, (h_), (ca_)->elements * (ca_)->bytes);    \
      ca_xfer_all((ca_), (p_), CA_XFER_GET);                          \
    }                                                                 \
  } while (0)

#define EAGER_ATTACH_INPUT(ca_, p_, attached_) do {                   \
    if ( ca_attach_is_alias(ca_) ) {                                  \
      ca_attach(ca_);   /* window: an alias attach, cannot raise */   \
      (p_) = (char *)(ca_)->ptr;                                      \
      (attached_) = 1;                                                \
    }                                                                 \
    else {                                                            \
      (attached_) = 0;                                                \
    }                                                                 \
  } while (0)

#define EAGER_RELEASE_INPUT(ca_, h_, attached_) do {                  \
    if ( (attached_) ) { ca_detach(ca_); }                            \
    else { ALLOCV_END(h_); }                                          \
  } while (0)

/* triop driver.  3 inputs are input-only (the driver does not attach
   them); cao = new entity output (attach is legit).  Each input
   independently uses fast (= alias) or slow (= ALLOCV + ca_xfer_all)
   path. */
/* The triop output is always a fresh array the size of the run; for the
   bang form it is self, read and written in place. */
typedef struct {
  ca_triop_func_t *func;
  int8_t           dt;
  CArray          *out;
  int              in_place;
} ca_triop_chunk_t;

static void
ca_triop_chunk_kernel (ca_chunked_run_t *run, ca_size_t off, ca_size_t n,
                       char **p)
{
  ca_triop_chunk_t *d = (ca_triop_chunk_t *) run->data;
  char       *out = (char *) d->out->ptr + off * d->out->bytes;
  boolean8_t *m   = d->out->mask ? ((boolean8_t *) d->out->mask->ptr) + off
                                 : NULL;
  if ( d->in_place ) {
    d->func[d->dt](n, m,
                   out,  1,
                   p[0], run->step[0],
                   p[1], run->step[1],
                   out,  1);
  }
  else {
    d->func[d->dt](n, m,
                   p[0], run->step[0],
                   p[1], run->step[1],
                   p[2], run->step[2],
                   out,  1);
  }
}

/* Whether v leaves the answer in ca's type: an Integer, an integer
   CScalar, or an array of ca's type.  A Float or an array of another type
   decides another type of answer. */
static int
ca_triop_operand_keeps_type (VALUE v, CArray *ca)
{
  CArray *cv;
  if ( RB_INTEGER_TYPE_P(v) ) {
    return 1;
  }
  if ( ! rb_obj_is_carray(v) ) {
    return 0;
  }
  TypedData_Get_Struct(v, CArray, &carray_data_type, cv);
  if ( ca_is_face(cv) ) {
    return 0;
  }
  if ( RTEST(rb_obj_is_cscalar(v)) ) {
    return ca_is_integer_type(cv);
  }
  return cv->data_type == ca->data_type;
}

/* fma and fms are + and *, so a scalar the receiver's type can not hold
   is taken as + and * take it (modulo 2 ** bits), when no operand of
   another type decides the type of the answer; otherwise the three
   operands are left to the promotion. */
void
ca_triop_ring_scalar_operands (volatile VALUE *self, volatile VALUE *other2,
                               volatile VALUE *other3)
{
  CArray *ca;
  if ( ! rb_obj_is_carray(*self) ) {
    return;
  }
  GetCArray(*self, ca);
  if ( ! ca_triop_operand_keeps_type(*other2, ca) ||
       ! ca_triop_operand_keeps_type(*other3, ca) ) {
    return;
  }
  ca_scalar_operand_for_op(other2, *self, CA_SCALAR_FOR_RING);
  ca_scalar_operand_for_op(other3, *self, CA_SCALAR_FOR_RING);
}

/* clip is max with its lower bound and min with its upper one, so a bound
   the receiver's type can not hold is taken as those take it
   (ca_scalar_operand_for_op). */
static void
ca_triop_scalar_operands (volatile VALUE *self, volatile VALUE *other2,
                          volatile VALUE *other3, ca_triop_func_t func[])
{
  if ( func == ca_triop_clip ) {
    ca_scalar_operand_for_op(other2, *self, CA_SCALAR_FOR_MAX);
    ca_scalar_operand_for_op(other3, *self, CA_SCALAR_FOR_MIN);
  }
  else if ( func == ca_triop_fma || func == ca_triop_fms ) {
    ca_triop_ring_scalar_operands(self, other2, other3);
  }
}

VALUE
rb_ca_call_triop (VALUE self, VALUE other2, VALUE other3,
                  ca_triop_func_t func[])
{
  volatile VALUE out;
  CArray *ca1, *ca2, *ca3, *cao;

  ca_triop_scalar_operands((volatile VALUE *) &self, (volatile VALUE *) &other2,
                           (volatile VALUE *) &other3, func);

  /* After this, all three CArrays share the same data_type. */
  rb_ca_cast_three(&self, &other2, &other3);

  TypedData_Get_Struct(self,   CArray, &carray_data_type, ca1);
  TypedData_Get_Struct(other2, CArray, &carray_data_type, ca2);
  TypedData_Get_Struct(other3, CArray, &carray_data_type, ca3);

  /* Boolean-as-numeric promotion (same rule as rb_ca_call_binop): an
     arithmetic triop (fma / fms) has no boolean kernel, so its
     func[CA_BOOLEAN] slot is ca_triop_not_implement.  When all three
     operands promoted to CA_BOOLEAN (= every operand boolean), coerce
     them to CA_INT64 so `a * b + c` behaves as their 0/1 numeric storage
     (signed, so a product/sum can reach negative in fms).  A boolean
     mixed with a numeric already promoted away from CA_BOOLEAN via the
     pairwise casts above. */
  if ( ca1->data_type == CA_BOOLEAN && func[CA_BOOLEAN] == ca_triop_not_implement ) {
    self   = rb_ca_wrap_readonly(self,   INT2NUM(CA_INT64));
    other2 = rb_ca_wrap_readonly(other2, INT2NUM(CA_INT64));
    other3 = rb_ca_wrap_readonly(other3, INT2NUM(CA_INT64));
    TypedData_Get_Struct(self,   CArray, &carray_data_type, ca1);
    TypedData_Get_Struct(other2, CArray, &carray_data_type, ca2);
    TypedData_Get_Struct(other3, CArray, &carray_data_type, ca3);
  }
  if ( func[ca1->data_type] == ca_triop_not_implement ) {
    ca_op_refuse_unimplemented(ca_is_face(ca1) ? self
                               : ca_is_face(ca2) ? other2 : other3,
                               ca1->data_type, rb_eCADataTypeError);
  }

  /* Element-count check: all non-scalar operands must agree.            */
  {
    ca_size_t n = 1;
    if ( ! rb_obj_is_cscalar(self)   ) n = ca1->elements;
    if ( ! rb_obj_is_cscalar(other2) ) {
      if ( n == 1 ) n = ca2->elements;
      else if ( ca2->elements != n ) {
        rb_raise(rb_eRuntimeError, "elements mismatch in triop (op2: %" PRId64 " != %" PRId64 ")",
                 (ca_size_t) ca2->elements, n);
      }
    }
    if ( ! rb_obj_is_cscalar(other3) ) {
      if ( n == 1 ) n = ca3->elements;
      else if ( ca3->elements != n ) {
        rb_raise(rb_eRuntimeError, "elements mismatch in triop (op3: %" PRId64 " != %" PRId64 ")",
                 (ca_size_t) ca3->elements, n);
      }
    }
  }

  out = rb_ca_triop_select_template(self, other2, other3, ca1, ca2, ca3);
  TypedData_Get_Struct(out, CArray, &carray_data_type, cao);

  ca_mask_overlay_safe(cao, 3, ca1, ca2, ca3);

  {
    ca_size_t s1 = rb_obj_is_cscalar(self)   ? 0 : 1;
    ca_size_t s2 = rb_obj_is_cscalar(other2) ? 0 : 1;
    ca_size_t s3 = rb_obj_is_cscalar(other3) ? 0 : 1;

    /* Binop-style threshold dispatch: count non-alias array operands;
       >= 2 → CHUNKED (memory peak amortizes), else 1-shot ALLOCV.  3-way
       same-operand sharing is not done (a rare pattern like `fma(a, a, b)`;
       for now a non-alias `a` is gathered twice — wasteful but correct). */
    int nonalias_arrays = 0;
    int use_chunked;
    if ( s1 == 1 && !ca_attach_is_alias(ca1) ) nonalias_arrays++;
    if ( s2 == 1 && !ca_attach_is_alias(ca2) ) nonalias_arrays++;
    if ( s3 == 1 && !ca_attach_is_alias(ca3) ) nonalias_arrays++;
    use_chunked = (nonalias_arrays >= 2);

    if ( !use_chunked ) {
      volatile VALUE h1 = Qnil, h2 = Qnil, h3 = Qnil;
      char *p1 = NULL, *p2 = NULL, *p3 = NULL;
      int attached1, attached2, attached3;
      (void) h1; (void) h2; (void) h3;

      EAGER_GATHER_INPUT(ca1, p1, h1);
      EAGER_GATHER_INPUT(ca2, p2, h2);
      EAGER_GATHER_INPUT(ca3, p3, h3);
      EAGER_ATTACH_INPUT(ca1, p1, attached1);
      EAGER_ATTACH_INPUT(ca2, p2, attached2);
      EAGER_ATTACH_INPUT(ca3, p3, attached3);

      {
        ca_triop_call_t k;
        CArray *held[3];
        k.f  = func[ca1->data_type];
        k.n  = cao->elements;
        k.m  = ( cao->mask ) ? (boolean8_t *) cao->mask->ptr : NULL;
        k.p1 = p1; k.i1 = s1;
        k.p2 = p2; k.i2 = s2;
        k.p3 = p3; k.i3 = s3;
        k.p4 = cao->ptr; k.i4 = 1;
        if ( ca_triop_may_raise(func, ca1->data_type) ) {
          held[0] = attached1 ? ca1 : NULL;
          held[1] = attached2 ? ca2 : NULL;
          held[2] = attached3 ? ca3 : NULL;
          ca_op_guarded(ca_triop_call, &k, 3, held, "rrr", (CArray *[]){ ca1, ca2, ca3 });
        }
        else {
          ca_triop_call((VALUE) &k);
        }
      }

      EAGER_RELEASE_INPUT(ca3, h3, attached3);
      EAGER_RELEASE_INPUT(ca2, h2, attached2);
      EAGER_RELEASE_INPUT(ca1, h1, attached1);
    }
    else {
      /* CHUNKED PATH: per-operand decision matrix (the binop pattern
         extended to 3 inputs).  scalar/alias same as before; non-alias
         array goes through per-chunk gather. */
      int8_t dt = ca1->data_type;
      ca_size_t chunk_n;
      ca_size_t n_total = cao->elements;

      {
        ca_size_t inner = 1;
        ca_size_t maxb = ca1->bytes;
        if ( ca2->bytes > maxb ) maxb = ca2->bytes;
        if ( ca3->bytes > maxb ) maxb = ca3->bytes;
        if ( cao->bytes > maxb ) maxb = cao->bytes;
        if ( s1 == 1 ) inner = ca_chunk_inner_size(ca1);
        if ( s2 == 1 ) {
          ca_size_t inn = ca_chunk_inner_size(ca2);
          if ( inn > inner ) inner = inn;
        }
        if ( s3 == 1 ) {
          ca_size_t inn = ca_chunk_inner_size(ca3);
          if ( inn > inner ) inner = inn;
        }
        chunk_n = ca_chunk_compute_n(n_total, inner, maxb);
      }

      {
        ca_triop_chunk_t d;
        ca_chunked_run_t run;
        d.func = func; d.dt = dt; d.out = cao; d.in_place = 0;
        ca_chunked_run_init(&run, n_total, chunk_n);
        ca_chunked_run_add(&run, ca1, s1);
        ca_chunked_run_add(&run, ca2, s2);
        ca_chunked_run_add(&run, ca3, s3);
        run.kernel = ca_triop_chunk_kernel;
        run.data   = &d;
        ca_chunked_run(&run);
      }
    }
  }

  /* the INT64 views of a boolean triop are reached only through ca1..ca3 */
  RB_GC_GUARD(self);
  RB_GC_GUARD(other2);
  RB_GC_GUARD(other3);
  return out;
}

/* triop_bang (in-place) driver.  ca1 = self = output (write target,
   attach legit; keep ca_attach + ca_sync); ca2/ca3 = input only (fast/slow
   dispatch via EAGER_ACQUIRE/RELEASE). */
static VALUE
ca_triop_bang_chunked (VALUE arg)
{
  ca_chunked_run((ca_chunked_run_t *) arg);
  return Qnil;
}

VALUE
rb_ca_call_triop_bang (VALUE self, VALUE other2, VALUE other3,
                       ca_triop_func_t func[])
{
  CArray *ca1, *ca2, *ca3;

  rb_ca_modify(self);

  ca_triop_scalar_operands((volatile VALUE *) &self, (volatile VALUE *) &other2,
                           (volatile VALUE *) &other3, func);

  rb_ca_cast_other(&self, &other2);
  rb_ca_cast_other(&self, &other3);

  TypedData_Get_Struct(self,   CArray, &carray_data_type, ca1);
  TypedData_Get_Struct(other2, CArray, &carray_data_type, ca2);
  TypedData_Get_Struct(other3, CArray, &carray_data_type, ca3);
  if ( func[ca1->data_type] == ca_triop_not_implement ) {
    ca_op_refuse_unimplemented(self, ca1->data_type, rb_eCADataTypeError);
  }

  /* self is the write target, so the destination rule applies to each
     input operand in turn (the same one assignment uses). */
  if ( ! rb_obj_is_cscalar(other2) ) {
    ca_broadcast_to_destination(self, &other2);
    TypedData_Get_Struct(other2, CArray, &carray_data_type, ca2);
  }
  if ( ! rb_obj_is_cscalar(other3) ) {
    ca_broadcast_to_destination(self, &other3);
    TypedData_Get_Struct(other3, CArray, &carray_data_type, ca3);
  }

  {
    ca_size_t s2 = rb_obj_is_cscalar(other2) ? 0 : 1;
    ca_size_t s3 = rb_obj_is_cscalar(other3) ? 0 : 1;

    /* Threshold dispatch on the input-only operands (ca2 / ca3).  Self
       (ca1) IS the output (attached + ca_sync as usual).  >= 2 non-alias
       input arrays → chunked, else 1-shot ALLOCV. */
    /* An input that may share memory with self is gathered whole, never
       read in place or per chunk: either would read cells already
       written. */
    int overlap2 = ca_bang_input_may_overlap(ca1, ca2);
    int overlap3 = ca_bang_input_may_overlap(ca1, ca3);
    int nonalias_arrays = 0;
    int use_chunked;
    if ( s2 == 1 && !ca_attach_is_alias(ca2) ) nonalias_arrays++;
    if ( s3 == 1 && !ca_attach_is_alias(ca3) ) nonalias_arrays++;
    use_chunked = (nonalias_arrays >= 2) && !overlap2 && !overlap3;

    if ( !use_chunked ) {
      volatile VALUE h2 = Qnil, h3 = Qnil;
      char *p2 = NULL, *p3 = NULL;
      int attached2, attached3;
      ca_triop_call_t k;
      CArray *held[3];
      (void) h2; (void) h3;

      int in_place2 = ca_attach_is_alias(ca2) && !overlap2;
      int in_place3 = ca_attach_is_alias(ca3) && !overlap3;

      /* The gathers can raise, so they run before self is attached. */
      if ( ! in_place2 ) {
        p2 = ALLOCV_N(char, h2, ca2->elements * ca2->bytes);
        ca_xfer_all(ca2, p2, CA_XFER_GET);
      }
      if ( ! in_place3 ) {
        p3 = ALLOCV_N(char, h3, ca3->elements * ca3->bytes);
        ca_xfer_all(ca3, p3, CA_XFER_GET);
      }

      /* self IS the output (= write target; attach legit per refined
         invariant) */
      ca_attach(ca1);   /* window: the overlay detaches it if it raises; the
                           kernel runs through ca_op_guarded */
      ca_mask_overlay_attached(ca1, 3, ca1, ca2, ca3);

      attached2 = attached3 = 0;
      if ( in_place2 ) {
        ca_attach(ca2);   /* window: an alias attach, cannot raise */
        p2 = (char *) ca2->ptr;
        attached2 = 1;
      }
      if ( in_place3 ) {
        ca_attach(ca3);   /* window: as above */
        p3 = (char *) ca3->ptr;
        attached3 = 1;
      }

      k.f  = func[ca1->data_type];
      k.n  = ca1->elements;
      k.m  = ( ca1->mask ) ? (boolean8_t *) ca1->mask->ptr : NULL;
      k.p1 = ca1->ptr; k.i1 = 1;
      k.p2 = p2;       k.i2 = s2;
      k.p3 = p3;       k.i3 = s3;
      k.p4 = ca1->ptr; k.i4 = 1;
      if ( ca_triop_may_raise(func, ca1->data_type) ) {
        held[0] = ca1;
        held[1] = attached2 ? ca2 : NULL;
        held[2] = attached3 ? ca3 : NULL;
        ca_op_guarded(ca_triop_call, &k, 3, held, "wrr", (CArray *[]){ ca1, ca2, ca3 });
      }
      else {
        ca_triop_call((VALUE) &k);
      }

      EAGER_RELEASE_INPUT(ca3, h3, attached3);
      EAGER_RELEASE_INPUT(ca2, h2, attached2);
    }
    else {
      /* CHUNKED PATH: both ca2 and ca3 non-alias arrays.  ca1 (= self =
         output) is attached; its ptr is contig (= ca_attach materialise +
         alias for entity, or full materialise for view).  Write to
         ca1->ptr + off*bytes in chunks; sync at end.  The run gathers
         per chunk, and any gather can raise, so the run is guarded
         whatever the kernel. */
      ca_attach(ca1);   /* window: the overlay detaches it if it raises; the
                           kernel runs through ca_op_guarded */
      ca_mask_overlay_attached(ca1, 3, ca1, ca2, ca3);
      {
        int8_t dt = ca1->data_type;
        ca_size_t chunk_n;
        ca_size_t n_total = ca1->elements;

        {
          ca_size_t inner = ca_chunk_inner_size(ca1);
          ca_size_t inn2 = ca_chunk_inner_size(ca2);
          ca_size_t inn3 = ca_chunk_inner_size(ca3);
          ca_size_t maxb = ca1->bytes;
          if ( ca2->bytes > maxb ) maxb = ca2->bytes;
          if ( ca3->bytes > maxb ) maxb = ca3->bytes;
          if ( inn2 > inner ) inner = inn2;
          if ( inn3 > inner ) inner = inn3;
          chunk_n = ca_chunk_compute_n(n_total, inner, maxb);
        }

        {
          ca_triop_chunk_t d;
          ca_chunked_run_t run;
          d.func = func; d.dt = dt; d.out = ca1; d.in_place = 1;
          ca_chunked_run_init(&run, n_total, chunk_n);
          ca_chunked_run_add(&run, ca2, s2);
          ca_chunked_run_add(&run, ca3, s3);
          run.kernel = ca_triop_chunk_kernel;
          run.data   = &d;
          ca_op_guarded(ca_triop_bang_chunked, &run, 1, &ca1, "w", NULL);
        }
      }
    }
  }

  ca_sync_detach(ca1);

  /* cast or broadcast views of the operands are reached only through
     ca2 and ca3 */
  RB_GC_GUARD(other2);
  RB_GC_GUARD(other3);
  return self;
}

/* moncmp driver.  ca1 input-only (EAGER_ACQUIRE/RELEASE fast/slow), ca2 =
   new boolean entity output (attach legit). */
VALUE
rb_ca_call_moncmp (VALUE self, ca_moncmp_func_t func[])
{
  volatile VALUE out;
  CArray *ca1, *ca2;    /* ca2 = ca1.op */

  TypedData_Get_Struct(self, CArray, &carray_data_type, ca1);
  if ( func[ca1->data_type] == ca_moncmp_not_implement ) {
    ca_op_refuse_unimplemented(self, ca1->data_type, rb_eCADataTypeError);
  }

  if ( ca_is_scalar(ca1) ) {
    out = rb_cscalar_new(CA_BOOLEAN, 0, NULL);
  }
  else {
    out = rb_carray_new(CA_BOOLEAN, ca1->ndim, ca1->dim, 0, NULL);
  }

  TypedData_Get_Struct(out, CArray, &carray_data_type, ca2);

  ca_mask_overlay_safe(ca2, 1, ca1);

  /* No cell to compute, as in the operators above. */
  if ( ca2->elements == 0 ) return out;

  /* The kernel's masked branch skips masked cells, so they would keep the
     uninitialised data from rb_carray_new.  Zero the output when a mask is
     present so masked cells read as 0 (matching binop's ca_template_safe
     convention) instead of exposing uninitialised memory. */
  if ( ca2->mask ) {
    MEMZERO(ca2->ptr, char, ca2->elements * ca2->bytes);
  }

  {
    volatile VALUE h1 = Qnil;
    char *p1 = NULL;
    int attached1;
    (void) h1;

    ca_moncmp_call_t k;
    EAGER_GATHER_INPUT(ca1, p1, h1);
    EAGER_ATTACH_INPUT(ca1, p1, attached1);
    k.f  = func[ca1->data_type];
    k.n  = ca1->elements;
    k.m  = ( ca2->mask ) ? (boolean8_t *) ca2->mask->ptr : NULL;
    k.p1 = p1; k.i1 = 1;
    k.p2 = (boolean8_t *) ca2->ptr; k.i2 = 1;
    if ( ca_moncmp_may_raise(func, ca1->data_type) ) {
      CArray *none[1] = { NULL };
      ca_op_guarded(ca_moncmp_call, &k, 1, attached1 ? &ca1 : none, "r", &ca1);
    }
    else {
      ca_moncmp_call((VALUE) &k);
    }
    EAGER_RELEASE_INPUT(ca1, h1, attached1);
  }

  return out;
}


/* ca_bincmp_eq / ca_bincmp_ne are declared (correctly typed) in
   ca_bincmp_dispatch.h, reached via the carray.h umbrella.  The
   UNDEF-comparison identity checks below cast to ca_bincmp_func_t
   explicitly. */

typedef struct {
  ca_bincmp_func_t *func;
  int8_t            dt;
  CArray           *out;
  ca_size_t         step_out;
  double            tol;
} ca_bincmp_chunk_t;

static void
ca_bincmp_chunk_kernel (ca_chunked_run_t *run, ca_size_t off, ca_size_t n,
                        char **p)
{
  ca_bincmp_chunk_t *d = (ca_bincmp_chunk_t *) run->data;
  ca_size_t o = d->step_out ? off : 0;
  d->func[d->dt](n,
                 d->out->mask ? ((boolean8_t *) d->out->mask->ptr) + o : NULL,
                 p[0], run->ca[0]->bytes, run->step[0],
                 p[1], run->ca[1]->bytes, run->step[1],
                 (char *) d->out->ptr + o * d->out->bytes, d->out->bytes,
                 d->step_out,
                 d->tol);
}

/* The six comparisons answer by value between integers.  Promotion takes
   uint64 against int64 (and uint8 against int8, ...) to the unsigned type,
   where -7 is 2**64 - 7 and 7 < -7 would be true; and an Integer outside an
   array's type has no cell of that type to stand in for it. */

static int
ca_is_unsigned_integer_dt (int8_t dt)
{
  return dt == CA_UINT8 || dt == CA_UINT16 || dt == CA_UINT32 ||
         dt == CA_UINT64;
}

static int
ca_is_signed_integer_dt (int8_t dt)
{
  return dt == CA_INT8 || dt == CA_INT16 || dt == CA_INT32 ||
         dt == CA_INT64;
}

/* The answer of `left op right` when every right is greater than every
   left (right_greater = 1), or every left greater than every right. */
static int
ca_bincmp_ordered_answer (int op_id, int right_greater)
{
  switch ( op_id ) {
  case CA_BINCMP_LT: case CA_BINCMP_LE: return right_greater;
  case CA_BINCMP_GT: case CA_BINCMP_GE: return ! right_greater;
  case CA_BINCMP_EQ: return 0;
  default:           return 1;   /* CA_BINCMP_NE */
  }
}

/* The answer at a cell whose signed operand is negative: the unsigned
   operand is then the greater.  signed_side is 1 (left) or 2 (right). */
int
ca_bincmp_answer_when_negative (int op_id, int signed_side)
{
  return ca_bincmp_ordered_answer(op_id, signed_side == 1);
}

static int
ca_bincmp_plain_integer_array (VALUE v, int8_t *dt)
{
  CArray *ca;
  if ( ! rb_obj_is_carray(v) ) return 0;
  TypedData_Get_Struct(v, CArray, &carray_data_type, ca);
  if ( ca_is_face(ca) ) return 0;
  *dt = ca->data_type;
  return ca_is_unsigned_integer_dt(*dt) || ca_is_signed_integer_dt(*dt);
}

/* An array an Integer is compared with by value: a plain integer array in
   its own type, and a boolean array as its 0 / 1 int64 numbers, so an
   Integer beyond int64 answers as it does beside an int64 array. */
static int
ca_bincmp_integer_scalar_reference (VALUE v, int8_t *dt)
{
  CArray *ca;
  if ( ca_bincmp_plain_integer_array(v, dt) ) return 1;
  if ( ! rb_obj_is_carray(v) ) return 0;
  TypedData_Get_Struct(v, CArray, &carray_data_type, ca);
  if ( ca_is_face(ca) || ca->data_type != CA_BOOLEAN ) return 0;
  *dt = CA_INT64;
  return 1;
}

/* Prepares the operands of comparison op_id (CA_BINCMP_*).  Returns
     0  nothing to do,
     1  every cell answers true,  2  every cell answers false
        (*self and *other are then both the array, whose mask the answer
        keeps),
     3  the operands are integers of mixed signedness that promote to the
        unsigned type; *signed_side is 1 or 2 for the signed one. */
int
ca_bincmp_integer_prepare (volatile VALUE *self, volatile VALUE *other,
                           int op_id, int *signed_side)
{
  int8_t dt1, dt2;
  int side;

  if ( op_id < CA_BINCMP_LT || op_id > CA_BINCMP_NE ) return 0;

  /* an integer CScalar compares by its value, as an Integer does */
  ca_scalar_operands_for_op(self, other, CA_SCALAR_FOR_COMPARE);

  if ( RB_INTEGER_TYPE_P(*other) &&
       ca_bincmp_integer_scalar_reference(*self, &dt1) ) {
    side = ca_integer_range_side(*other, dt1);
    if ( side == 0 ) return 0;
    *other = *self;
    return ca_bincmp_ordered_answer(op_id, side > 0) ? 1 : 2;
  }
  if ( RB_INTEGER_TYPE_P(*self) &&
       ca_bincmp_integer_scalar_reference(*other, &dt2) ) {
    side = ca_integer_range_side(*self, dt2);
    if ( side == 0 ) return 0;
    *self = *other;
    return ca_bincmp_ordered_answer(op_id, side < 0) ? 1 : 2;
  }

  if ( ! ca_bincmp_plain_integer_array(*self, &dt1) ||
       ! ca_bincmp_plain_integer_array(*other, &dt2) ) {
    return 0;
  }
  if ( ca_is_unsigned_integer_dt(dt1) == ca_is_unsigned_integer_dt(dt2) ) {
    return 0;
  }
  if ( ! ca_is_unsigned_integer_dt(ca_promote_type(dt1, dt2)) ) {
    return 0;
  }
  *signed_side = ca_is_signed_integer_dt(dt1) ? 1 : 2;
  return 3;
}

/* is_close / is_equiv between integers.  The kernel takes the difference
   of two cells of one integer type exactly; this finds the operands no
   common integer type holds.  Returns
     0  the kernel answers,
     1  the kernel answers once the arrays are taken to int64 (an Integer
        beyond a narrower array's type, or a signed array beside an
        unsigned one of 4 bytes or fewer),
     2  the answer is computed by value (is_close_by_value /
        is_equiv_by_value): an Integer beyond int64 or beside a uint64
        array, or a signed array beside a uint64 array.
   A boolean array beside an Integer is read as its 0 / 1 int64 numbers. */
int
ca_bincmp_tolerance_integer_prepare (VALUE self, VALUE other)
{
  int8_t dt1, dt2, dtu;

  if ( RB_INTEGER_TYPE_P(self) ) {
    VALUE tmp = self; self = other; other = tmp;
  }
  if ( RB_INTEGER_TYPE_P(other) ) {
    if ( ! ca_bincmp_integer_scalar_reference(self, &dt1) ) return 0;
    if ( ca_integer_range_side(other, dt1) == 0 ) return 0;
    return ( dt1 != CA_UINT64 && ca_integer_range_side(other, CA_INT64) == 0 )
           ? 1 : 2;
  }
  if ( ! ca_bincmp_plain_integer_array(self, &dt1) ||
       ! ca_bincmp_plain_integer_array(other, &dt2) ) {
    return 0;
  }
  if ( ca_is_unsigned_integer_dt(dt1) == ca_is_unsigned_integer_dt(dt2) ) {
    return 0;
  }
  if ( ! ca_is_unsigned_integer_dt(ca_promote_type(dt1, dt2)) ) {
    return 0;
  }
  dtu = ca_is_unsigned_integer_dt(dt1) ? dt1 : dt2;
  return ( dtu == CA_UINT64 ) ? 2 : 1;
}

/* The answer of is_close (is_equiv = 0) or is_equiv computed by value. */
VALUE
ca_bincmp_tolerance_by_value (VALUE self, VALUE other, int is_equiv,
                              double tol)
{
  if ( ! rb_obj_is_carray(self) ) {
    VALUE tmp = self; self = other; other = tmp;
  }
  return rb_funcall(self, rb_intern(is_equiv ? "is_equiv_by_value"
                                             : "is_close_by_value"),
                    2, other, rb_float_new(tol));
}

static int
ca_bincmp_op_id_of (ca_bincmp_func_t *func)
{
  if ( func == ca_bincmp_lt ) return CA_BINCMP_LT;
  if ( func == ca_bincmp_gt ) return CA_BINCMP_GT;
  if ( func == ca_bincmp_le ) return CA_BINCMP_LE;
  if ( func == ca_bincmp_ge ) return CA_BINCMP_GE;
  if ( func == ca_bincmp_eq ) return CA_BINCMP_EQ;
  if ( func == ca_bincmp_ne ) return CA_BINCMP_NE;
  return -1;
}

/* Compares the unsigned operand as uint64 with the signed one taken to
   uint64 modulo 2**64, then answers the cells where the signed operand is
   negative. */
static VALUE
ca_bincmp_mixed_sign (VALUE self, VALUE other, ca_bincmp_func_t func[],
                      int op_id, int signed_side)
{
  volatile VALUE l, r, su, out;
  CArray *cs, *co;
  int64_t *sp;
  boolean8_t *op, *m;
  ca_size_t i, step;
  int answer = ca_bincmp_answer_when_negative(op_id, signed_side);

  l = rb_funcall(self,  rb_intern("to_type"), 1,
                 rb_ca_data_type_to_sym(( signed_side == 1 ) ? CA_INT64 : CA_UINT64));
  r = rb_funcall(other, rb_intern("to_type"), 1,
                 rb_ca_data_type_to_sym(( signed_side == 2 ) ? CA_INT64 : CA_UINT64));
  ca_broadcast_pair(&l, &r);

  /* A fresh uint64 entity holding the signed operand modulo 2**64; read
     as int64 it still says which cells are negative. */
  su = rb_funcall(( signed_side == 1 ) ? l : r, rb_intern("to_type"), 1,
                  ID2SYM(ca_data_type_sym[CA_UINT64]));
  out = ( signed_side == 1 ) ? rb_ca_call_bincmp(su, r, func, 0.0)
                             : rb_ca_call_bincmp(l, su, func, 0.0);

  TypedData_Get_Struct(su,  CArray, &carray_data_type, cs);
  TypedData_Get_Struct(out, CArray, &carray_data_type, co);
  sp   = (int64_t *) cs->ptr;
  op   = (boolean8_t *) co->ptr;
  m    = co->mask ? (boolean8_t *) co->mask->ptr : NULL;
  step = ( cs->elements == 1 ) ? 0 : 1;
  for ( i = 0; i < co->elements; i++ ) {
    if ( ( ! m || ! m[i] ) && sp[i * step] < 0 ) {
      op[i] = (boolean8_t) answer;
    }
  }
  RB_GC_GUARD(l);
  RB_GC_GUARD(r);
  return out;
}

/* The answer of eq (ne = 0) or ne (ne = 1) when no cell can match: false
   (true for ne) in every cell, masked where `self` is masked. */
VALUE
ca_bincmp_no_match (VALUE self, int ne)
{
  volatile VALUE out;
  CArray *ca, *co;
  GetCArray(self, ca);
  out = RTEST(rb_obj_is_cscalar(self))
      ? rb_cscalar_new(CA_BOOLEAN, 0, NULL)
      : rb_carray_new(CA_BOOLEAN, ca->ndim, ca->dim, 0, NULL);
  TypedData_Get_Struct(out, CArray, &carray_data_type, co);
  ca_mask_overlay_safe(co, 1, ca);
  memset(co->ptr, ne ? 1 : 0, co->elements * co->bytes);
  return out;
}

VALUE
rb_ca_call_bincmp (volatile VALUE self, volatile VALUE other,
                                    ca_bincmp_func_t func[],
                                    double tol)
{
  volatile VALUE out = Qnil;
  CArray *ca1, *ca2, *ca3;  /* ca3 = ca1.op(ca2) */

  /* check for comparison with CA_UNDEF */
  if ( other == CA_UNDEF ) {
    if ( (ca_bincmp_func_t) func == (ca_bincmp_func_t) ca_bincmp_eq ) {  /* a.eq(UNDEF) -> a.is_masked */
      return rb_ca_is_masked(self);
    }
    else if ( (ca_bincmp_func_t) func == (ca_bincmp_func_t) ca_bincmp_ne ) { /* a.ne(UNDEF) -> a.is_not_masked */
      return rb_ca_is_not_masked(self);
    }
    else {
      rb_raise(rb_eArgError, "array can not be compared with UNDEF");
    }
  }

  /* eq and ne with a value the array can not hold (nil, a String): no cell
     matches. */
  if ( (ca_bincmp_func_t) func == (ca_bincmp_func_t) ca_bincmp_eq
       || (ca_bincmp_func_t) func == (ca_bincmp_func_t) ca_bincmp_ne ) {
    TypedData_Get_Struct(self, CArray, &carray_data_type, ca1);
    if ( ca_query_matches_nothing(self, ca1, other) ) {
      return ca_bincmp_no_match(self,
               (ca_bincmp_func_t) func == (ca_bincmp_func_t) ca_bincmp_ne);
    }
  }

  /* An ordering with a value the array can not hold is refused as Float#<
     refuses it.  An array that has no ordering at all (complex) keeps its
     own refusal below. */
  if ( ! rb_obj_is_carray(other) && ca_bincmp_op_id_of(func) <= CA_BINCMP_GE ) {
    TypedData_Get_Struct(self, CArray, &carray_data_type, ca1);
    if ( func[ca1->data_type] != ca_bincmp_not_implement ) {
      ca_refuse_foreign_order(other, self);
    }
  }

  /* Face gate: an ORDERABLE Face over numeric storage descends to storage
     (fixing the surface-fixlen memcmp mis-order) and reconciles a Face RHS
     via to_comparable (e.g. unit alignment).  No-op for non-Face self and
     for fixlen-storage Faces (memcmp is already correct there). */
  ca_face_reconcile_comparison(&self, &other);

  if ( func == ca_bincmp_is_close || func == ca_bincmp_is_equiv ) {
    switch ( ca_bincmp_tolerance_integer_prepare(self, other) ) {
    case 1:
      if ( rb_obj_is_carray(self) ) {
        self = rb_funcall(self, rb_intern("to_type"), 1,
                          ID2SYM(ca_data_type_sym[CA_INT64]));
      }
      if ( rb_obj_is_carray(other) ) {
        other = rb_funcall(other, rb_intern("to_type"), 1,
                           ID2SYM(ca_data_type_sym[CA_INT64]));
      }
      break;
    case 2:
      return ca_bincmp_tolerance_by_value(self, other,
                                          func == ca_bincmp_is_equiv, tol);
    }
  }

  {
    int op_id = ca_bincmp_op_id_of(func);
    int signed_side = 0;
    switch ( ca_bincmp_integer_prepare(&self, &other, op_id, &signed_side) ) {
    case 1: return rb_ca_call_bincmp(self, self, ca_bincmp_eq, 0.0);
    case 2: return rb_ca_call_bincmp(self, self, ca_bincmp_ne, 0.0);
    case 3: return ca_bincmp_mixed_sign(self, other, func, op_id, signed_side);
    }
  }

  /* do implicit casting */
  rb_ca_cast_self_or_other(&self, &other);

  TypedData_Get_Struct(self, CArray, &carray_data_type, ca1);
  TypedData_Get_Struct(other, CArray, &carray_data_type, ca2);
  if ( func[ca1->data_type] == ca_bincmp_not_implement ) {
    ca_op_refuse_unimplemented(ca_is_face(ca1) ? self : other, ca1->data_type,
                               rb_eTypeError);
  }

  /* Same fast/slow shape as rb_ca_call_binop, but the output data_type is
     fixed boolean (rb_ca_call_binop's output data_type matches its input). */
  {
    int self_is_scalar  = RTEST(rb_obj_is_cscalar(self));
    int other_is_scalar = RTEST(rb_obj_is_cscalar(other));
    ca_size_t n_kernel, i1, i2, i3;

    if ( self_is_scalar && other_is_scalar ) {
      out = rb_cscalar_new(CA_BOOLEAN, 0, NULL);
      n_kernel = ca1->elements; i1 = 0; i2 = 0; i3 = 0;
    }
    else if ( self_is_scalar /* && !other_is_scalar */ ) {
      out = rb_carray_new(CA_BOOLEAN, ca2->ndim, ca2->dim, 0, NULL);
      n_kernel = ca2->elements; i1 = 0; i2 = 1; i3 = 1;
    }
    else if ( other_is_scalar /* && !self_is_scalar */ ) {
      out = rb_carray_new(CA_BOOLEAN, ca1->ndim, ca1->dim, 0, NULL);
      n_kernel = ca1->elements; i1 = 1; i2 = 0; i3 = 1;
    }
    else {
      if ( ca1->elements != ca2->elements ) {
        rb_raise(rb_eRuntimeError, "elements mismatch in bincmp (%" PRId64 " <-> %" PRId64 ")",
                                   (ca_size_t) ca1->elements,
                                   (ca_size_t) ca2->elements);
      }
      out = rb_carray_new(CA_BOOLEAN, ca1->ndim, ca1->dim, 0, NULL);
      n_kernel = ca1->elements; i1 = 1; i2 = 1; i3 = 1;
    }
    TypedData_Get_Struct(out, CArray, &carray_data_type, ca3);

    ca_mask_overlay_safe(ca3, 2, ca1, ca2);

    /* No cell to compute, as in the operators above. */
    if ( ca3->elements == 0 ) return out;

    /* The kernel's masked branch skips masked cells, so they would keep the
       uninitialised data from rb_carray_new.  Zero the output when a mask is
       present so masked cells read as 0 (matching binop's ca_template_safe
       convention) instead of exposing uninitialised memory. */
    if ( ca3->mask ) {
      MEMZERO(ca3->ptr, char, ca3->elements * ca3->bytes);
    }

    /* SAME-OPERAND SHARING: prevents materialising the same view twice in
       cases like `view < view`. */
    if ( ca1 == ca2 && !ca_attach_is_alias(ca1) ) {
      volatile VALUE h_shared = Qnil;
      char *p_shared;
      (void) h_shared;
      p_shared = ALLOCV_N(char, h_shared, ca1->elements * ca1->bytes);
      ca_xfer_all(ca1, p_shared, CA_XFER_GET);
      {
        ca_bincmp_call_t k;
        CArray *none[2] = { NULL, NULL };
        k.f   = func[ca1->data_type];
        k.n   = n_kernel;
        k.m   = ( ca3->mask ) ? (boolean8_t *) ca3->mask->ptr : NULL;
        k.p1  = p_shared; k.b1 = ca1->bytes; k.i1 = i1;
        k.p2  = p_shared; k.b2 = ca2->bytes; k.i2 = i2;
        k.p3  = ca3->ptr; k.b3 = ca3->bytes; k.i3 = i3;
        k.tol = tol;
        if ( ca_bincmp_may_raise(func, ca1->data_type) ) {
          ca_op_guarded(ca_bincmp_call, &k, 2, none, "rr", (CArray *[]){ ca1, ca2 });
        }
        else {
          ca_bincmp_call((VALUE) &k);
        }
      }
      ALLOCV_END(h_shared);
    }
    else {
      /* Binop-style threshold dispatch + chunked path for bincmp: only
         when both operands need per-region gather (both non-alias array)
         do we use the chunked path; else 1-shot ALLOCV for the single
         non-alias operand. */
      int nonalias_arrays = 0;
      int use_chunked;
      if ( i1 == 1 && !ca_attach_is_alias(ca1) ) nonalias_arrays++;
      if ( i2 == 1 && !ca_attach_is_alias(ca2) ) nonalias_arrays++;
      use_chunked = (nonalias_arrays >= 2);

      if ( !use_chunked ) {
        volatile VALUE h1 = Qnil, h2 = Qnil;
        char *p1 = NULL, *p2 = NULL;
        int attached1, attached2;
        (void) h1; (void) h2;

        ca_bincmp_call_t k;
        CArray *held[2];
        EAGER_GATHER_INPUT(ca1, p1, h1);
        EAGER_GATHER_INPUT(ca2, p2, h2);
        EAGER_ATTACH_INPUT(ca1, p1, attached1);
        EAGER_ATTACH_INPUT(ca2, p2, attached2);

        k.f   = func[ca1->data_type];
        k.n   = n_kernel;
        k.m   = ( ca3->mask ) ? (boolean8_t *) ca3->mask->ptr : NULL;
        k.p1  = p1;       k.b1 = ca1->bytes; k.i1 = i1;
        k.p2  = p2;       k.b2 = ca2->bytes; k.i2 = i2;
        k.p3  = ca3->ptr; k.b3 = ca3->bytes; k.i3 = i3;
        k.tol = tol;
        if ( ca_bincmp_may_raise(func, ca1->data_type) ) {
          held[0] = attached1 ? ca1 : NULL;
          held[1] = attached2 ? ca2 : NULL;
          ca_op_guarded(ca_bincmp_call, &k, 2, held, "rr", (CArray *[]){ ca1, ca2 });
        }
        else {
          ca_bincmp_call((VALUE) &k);
        }

        EAGER_RELEASE_INPUT(ca2, h2, attached2);
        EAGER_RELEASE_INPUT(ca1, h1, attached1);
      }
      else {
        /* CHUNKED PATH (both operands non-alias array): per-chunk gather
           into arena scratch.  Mirrors the binop chunked branch. */
        ca_size_t b1 = ca1->bytes, b2 = ca2->bytes, b3 = ca3->bytes;
        int8_t dt = ca1->data_type;
        ca_size_t chunk_n;

        {
          ca_size_t inner1 = ca_chunk_inner_size(ca1);
          ca_size_t inner2 = ca_chunk_inner_size(ca2);
          ca_size_t inner = inner1 > inner2 ? inner1 : inner2;
          ca_size_t maxb = b1 > b2 ? b1 : b2;
          if ( b3 > maxb ) maxb = b3;
          chunk_n = ca_chunk_compute_n(n_kernel, inner, maxb);
        }

        {
          ca_bincmp_chunk_t d;
          ca_chunked_run_t run;
          d.func = func; d.dt = dt; d.out = ca3; d.step_out = i3; d.tol = tol;
          ca_chunked_run_init(&run, n_kernel, chunk_n);
          ca_chunked_run_add(&run, ca1, i1);
          ca_chunked_run_add(&run, ca2, i2);
          run.kernel = ca_bincmp_chunk_kernel;
          run.data   = &d;
          ca_chunked_run(&run);
        }
      }
    }
  }

  return out;
}

void
ca_monop_not_implement(ca_size_t n, boolean8_t *m, 
                                char *ptr1, ca_size_t i1, 
                                char *ptr2, ca_size_t i2)
{
  rb_raise(rb_eCADataTypeError,
           "invalid data type for monop (not implemented)");
}

void
ca_binop_not_implement(ca_size_t n, boolean8_t *m,
                                char *ptr1, ca_size_t i1,
                                char *ptr2, ca_size_t i2,
                                char *ptr3, ca_size_t i3)
{
  rb_raise(rb_eCADataTypeError,
           "invalid data_type for binop (not implemented)");
}

void
ca_triop_not_implement(ca_size_t n, boolean8_t *m,
                                char *ptr1, ca_size_t i1,
                                char *ptr2, ca_size_t i2,
                                char *ptr3, ca_size_t i3,
                                char *ptr4, ca_size_t i4)
{
  rb_raise(rb_eCADataTypeError,
           "invalid data_type for triop (not implemented)");
}

void
ca_moncmp_not_implement(ca_size_t n, boolean8_t *m, 
                                 char *ptr1, ca_size_t i1, 
                                 boolean8_t *ptr2, ca_size_t i2)
{
  rb_raise(rb_eCADataTypeError,
           "invalid data_type for moncmp (not implemented)");
}

void
ca_bincmp_not_implement (ca_size_t n, boolean8_t *m,
                                 char *ptr1, ca_size_t b1, ca_size_t i1,
                                 char *ptr2, ca_size_t b2, ca_size_t i2,
                                 char *ptr3, ca_size_t b3, ca_size_t i3,
                                 double tol)
{
  rb_raise(rb_eTypeError, "invalid data_type for bincmp (not implemented)");
}

VALUE
ca_math_call (VALUE mod, VALUE arg, ID id)
{
  if ( rb_obj_is_carray(arg) ) {
    return rb_funcall(arg, id, 0);
  }
#ifdef HAVE_COMPLEX_H
  else if ( RB_TYPE_P(arg, T_COMPLEX) ) {
    if ( rb_respond_to(arg, id) ) {
      return rb_funcall(arg, id, 0);
    }
    else if ( rb_respond_to(rb_mMath, id) ) {
      return rb_funcall(rb_mMath, id, 1, arg);
    }
    else {
      rb_raise(rb_eTypeError, "unknown method for Math");
    }
  }
#endif
  else {
    /* rb_funcall calls even for Math's private method -> infinite loop */
    if ( rb_respond_to(rb_mMath, id) ) {
      return rb_funcall(rb_mMath, id, 1, arg);
    }
    else {
      rb_raise(rb_eTypeError, "unknown method for Math");
    }
  }
}

/* @overload coerce (other)

[TBD]
*/

static VALUE
rb_ca_coerce (VALUE self, VALUE other)
{
  if ( rb_obj_is_carray(other) ) {
    return Qnil;
  }
  else if ( rb_respond_to(other, rb_intern("to_ca")) ) {
    return rb_ca_coerce(self, rb_funcall(other,rb_intern("to_ca"),0));
  }
  else {
    /* A boolean array beside an Integer on its left keeps its type, so the
       operator decides: 1 / 0 come as true / false, and any other Integer
       as an int64 the operator promotes the array to (+ - * ...) or
       refuses (& | ^). */
    if ( RB_INTEGER_TYPE_P(other) ) {
      CArray *cs;
      GetCArray(self, cs);
      if ( cs->data_type == CA_BOOLEAN && ! ca_is_face(cs) ) {
        if ( other == INT2FIX(0) || other == INT2FIX(1) ) {
          other = rb_ca_wrap_readonly(other == INT2FIX(1) ? Qtrue : Qfalse,
                                      INT2NUM(CA_BOOLEAN));
        }
        else {
          other = rb_ca_wrap_readonly(other, INT2NUM(CA_INT64));
        }
        return rb_assoc_new(other, self);
      }
    }
    /* do implicit casting; an Integer the array's type can not hold
       raises, and the coerce in lib/carray/lazy.rb takes it from there */
    rb_ca_cast_self_or_other(&self, &other);
    return rb_assoc_new(other, self);
  }
}


/* CArray#mul_add was retired in 3.0 — superseded by `wsum` (mkkernel
   array_arg reduction, ext/mkkernel.rb).  `wsum` is the strict superset:
     - f64 accumulator (overflow-safe for integer input)
     - per-axis (`a.wsum(w, axis)`)
     - kernel_iterator universal dispatch (= mask + lazy operand)
     - 3.0-unified min_count semantic ("min valid required").
   Migration:  a.mul_add(b)                    -> a.wsum(b)
               a.mul_add(b, mc, fill)          -> a.wsum(b, min_count: mc,
                                                         fill_value: fill)
*/

void
Init_carray_operator (void)
{
  rb_mCAMath = rb_define_module("CAMath");

  rb_define_method(rb_cCArray, "coerce", rb_ca_coerce, 1);
}



