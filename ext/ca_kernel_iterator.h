/* ---------------------------------------------------------------------------

  ca_kernel_iterator.h -- the kernel iterator, for C extension authors

  A kernel written against this header receives the cells of any CArray
  -- an entity, a view of a view, a selection, a lazy expression -- one
  slab at a time, with the mask beside them, and on a write the cells it
  changes reach the array.  How the cells are delivered is the engine's
  business (ca_kernel_iterator.c); the kernel only names the axes it
  wants and walks what it is given.

  Where to start:
    - guides/devel/11_kernel_iterator.md: the surface and its contract,
      with worked kernels
    - docs/authoring/HOW_TO_WRITE_KERNEL.md: the reference, and which
      macro to pick for a reduction, a map, a scan or a whole-array walk
    - the block macros below (CA_FOR_EACH_SLAB / _FIBER / _WHOLE) are
      the usual way in; the raw entry points (ca_iter_state_init_l1 /
      init_l2 ...) are for kernels that handle the return codes
      themselves

  Freeze contract (3.0 onward).  The surface is split
  so the engine can be re-implemented across 3.x (the surface stays fixed)
  without breaking ext-gem kernels.  docs/authoring/HOW_TO_WRITE_KERNEL.md
  states the contract in prose; utils/check_kernel_surface_freeze.rb
  (rake kernel_surface_check) is the mechanical pin.

    FROZEN (do NOT rename / re-arity / change semantics; additions only):
      - the author macros: the CA_FOR_EACH_SLAB / _FIBER / _WHOLE
        families (including _FIBER_PAIR / _FIBER_PAIR_MASKED), the
        CA_SLAB_REDUCE_* / _MAP_* / _SCAN_* suites declared here,
        CA_L2_FOR_EACH, and the mask helper CA_FOR_EACH_UNMASKED
      - the raw-API entry points the macros expand to: ca_iter_state_
        init_l1 / next_slab / init_l2 / init_l2_paired / next_slab_axes /
        sync_slab / finish / close, ca_iter_check_init,
        ca_iter_check_same_shape
      - the author entry points beside them: ca_iter_ensure (a body that
        can raise) and ca_iter_register_source_kind (an externally
        installed view class)
      - the enum/status tokens authors write literally: CA_SLAB_AXES,
        CA_SLAB_WHOLE, CA_KERNEL_READ, CA_KERNEL_WRITE, CA_KERNEL_NO_MASK,
        CA_KERNEL_FIBER_CONTIG (a raw-API walk that wants the fiber
        contiguous), CA_ITER_SRC_ATTACH (the kind
        ca_iter_register_source_kind takes), CA_ITER_OK, CA_ITER_ERR_*
      - the slab-delivery representation = the ca_iter_state fields a
        kernel reads (marked "FROZEN author contract" at the struct):
        slab_ndim / slab_dims / slab_strides / slab_mask_strides /
        slab_elements / outer_ndim / outer_axes / outer_dims
      - the identifiers injected into REDUCE / MAP / STEP expressions:
        v, r, w, acc, idx, first

    Not frozen: the bodies of the state-machine functions (the engine),
    CA_SLAB_FREE (visible as a value of ca_slab_policy_t but not
    implemented), and the bytes of ca_iter_state after the frozen fields,
    which an extension sees as one opaque array; the struct's size stays
    CA_ITER_STATE_SIZE.

  carray's own parts of the iterator are not in this header.  The
  engine's fields of ca_iter_state are in ca_iter_state_fields.h, which
  this header includes inside the struct only when carray itself is
  built.  The reserved kernel flag, the alias modes and the routing
  source kinds, ca_iter_can_alias, the macros only the kernel generator
  (ext/mkkernel.rb) emits and Init_ca_kernel_iterator are in
  ca_kernel_iterator_internal.h, which carray_internal.h includes.
  Neither header is installed, and both are free to change across 3.x.

  Adding new author surface is fine and expected (new flag bit, new
  _EX macro variant + thin wrapper, new catalog macro) — that is how
  the surface evolves within 3.x.  Changing or removing a FROZEN name
  is a 3.x breaking change: update the doc contract AND the guard in
  the same commit.  The engine behind these names may be rewritten
  within 3.x; this contract is what keeps such a rewrite invisible to
  kernel authors.

  --------------------------------------------------------------------------- */

#ifndef CA_KERNEL_ITERATOR_H
#define CA_KERNEL_ITERATOR_H 1

#include "carray.h"
#ifdef CARRAY_BUILD
/* The engine's fields of ca_iter_state (ca_iter_state_fields.h, included
   inside the struct below) hold axis descriptors, so carray's own sources
   need their types before the struct. */
#include "ca_axis_descriptor.h"
#endif /* CARRAY_BUILD */

/* ---- slab policy ------------------------------------------------------ */
typedef enum {
  CA_SLAB_FREE  = 0,    /* reserved, not for extensions: not
                           implemented, init returns
                           CA_ITER_ERR_POLICY.                       */
  CA_SLAB_AXES  = 1,    /* user-pinned axes inside the slab (init_l2) */
  CA_SLAB_WHOLE = 2     /* whole array in one slab                    */
} ca_slab_policy_t;

/* ---- kernel flags ------------------------------------------------------ */
#define CA_KERNEL_READ        0x0
#define CA_KERNEL_WRITE       0x1    /* the kernel writes the slab back.
                                        The slab is read first (so a
                                        kernel may change only some cells),
                                        and a view that cannot be read --
                                        CAFake of an object array whose
                                        cells do not convert -- raises
                                        there, even for a kernel that
                                        writes every cell                */
#define CA_KERNEL_NO_MASK     0x2    /* the kernel cannot take a mask:
                                        a source that has a mask is
                                        refused, even with no cell
                                        masked (no cell is scanned)    */
#define CA_KERNEL_FIBER_CONTIG 0x8   /* with policy=CA_SLAB_AXES and
                                        naxes==1, next_slab_axes hands
                                        out every fiber contiguous
                                        (gathering a strided one into
                                        fiber_data_scratch).  Set by the
                                        CA_FOR_EACH_FIBER macro family.
                                        Direct callers that walk the
                                        slab with slab_strides[0]
                                        themselves leave it clear. */

/* ---- error codes ----------------------------------------------------- */
#define CA_ITER_OK              0
#define CA_ITER_ERR_NOT_CHEAP   1    /* the classifier does not recognise
                                        the source (a view with no attach
                                        slot; any other external obj_type
                                        is delivered by the transfer walk,
                                        through its xfer slots)          */
#define CA_ITER_ERR_POLICY      2    /* policy or axes refused: a policy
                                        not implemented, axes NULL / out
                                        of range / duplicated, AXES at
                                        L1, descriptor rank != view rank */
#define CA_ITER_ERR_FLAGS       3    /* flag combination unsupported;
                                        also returned for a NULL state
                                        or source                       */
#define CA_ITER_ERR_READONLY    4    /* WRITE on readonly view (CARepeat etc.) */
#define CA_ITER_ERR_MASK        5    /* reserved: no entry point returns
                                        it (masked sources are accepted) */
#define CA_ITER_ERR_MASK_NOT_ALLOWED 6  /* NO_MASK flag set on a masked source */
/* ---- source kind ------------------------------------------------------
   CA_ITER_SRC_ATTACH is the kind ca_iter_register_source_kind takes. */
#define CA_ITER_SRC_ATTACH     3     /* every other view the classifier
                                        knows (conversion views, CATile,
                                        CARoll, CAStack, CAMeld, CARemap,
                                        CAReduce, CAObject, the lazy
                                        views) and any
                                        registered external obj_type: the
                                        view's own transfer gathers it */

/* ---- source-kind registration for externally installed obj_types -----

   The classifier recognises the core's own view classes by comparing
   their operation table against a list compiled into the engine.  A view
   class installed by a companion gem through ca_install_obj_type matches
   nothing on that list; it is delivered as CA_ITER_SRC_ATTACH (gathered
   through the view's own transfer), and so is one that registers here,
   once, in the class's Init:

     ca_iter_register_source_kind(CA_OBJ_MY_VIEW, CA_ITER_SRC_ATTACH);

   Registering states the routing rather than changing it.
   CA_ITER_SRC_ATTACH is the only kind that may be registered.  It is the
   one whose contract an external class can meet on its own: the engine
   reads the cells with ca_xfer_all GET and, on a WRITE walk, sends back
   the changed cells with ca_xfer_addrs, so the view's transfer slots
   are all the iterator needs.  It does not call the view's attach / sync
   slots, which ca_install_obj_type requires all the same: the paths
   that take a view's buffer, such as a bang operator, call them.  The
   other kinds are not open to registration: SRC_CASTRIDE
   asserts the struct *is* a CAStride (the engine reads its strides
   directly, and a class that really is one is already classified by its
   inherited operation table), and SRC_DESCRIPTOR requires a
   describe_axes function the engine looks up in its own table, which an
   external type has no way to supply.  Passing anything else raises
   rather than accepting a routing the iterator cannot honour.  An
   obj_type carray installs for itself is refused too: its routing comes
   from its operation table.

   Registering is additive and does not override the two structural
   cases: the classifier still decides entity and CAStride-family sources
   first (both are read directly and would only be made slower by a
   materialising path), and consults this table before the built-in list.  */
void ca_iter_register_source_kind (int16_t obj_type, uint8_t kind);

/* ---- iter state ------------------------------------------------------- */
/* The state lives on the ext author's stack, so its size and the place of
   the fields a kernel reads are part of the C ABI:

     - the struct is exactly CA_ITER_STATE_SIZE bytes.
     - the FROZEN author contract fields come first and keep their
       offsets.  They end at CA_ITER_STATE_FROZEN_SIZE.
     - the bytes from CA_ITER_STATE_FROZEN_SIZE to the end belong to the
       engine.  An extension sees them as one opaque array (_carray_private)
       and does not read or write them; carray itself sees the engine's
       fields there, and a new internal field takes its bytes from what is
       still unused.

   ext/ca_kernel_iterator.c checks the size and the offsets when carray is
   built; spec/spec_ai/test_header_contract.rb checks them as an extension
   sees the struct. */
#define CA_ITER_STATE_SIZE 6144

/* The offset of the first byte after the frozen fields: two int8_t, the
   outer_axes array, then (aligned to ca_size_t) slab_elements and four
   arrays of CA_RANK_MAX ca_size_t.  544 on a 64-bit build. */
#define CA_ITER_STATE_FROZEN_SIZE                                           \
  ( ( ( 2 + CA_RANK_MAX + sizeof(ca_size_t) - 1 ) / sizeof(ca_size_t)       \
      + 1 + 4 * CA_RANK_MAX ) * sizeof(ca_size_t) )

typedef struct {
  /* >>> FROZEN author contract (see banner, two-tier freeze): the
     slab-delivery representation a kernel reads (how init fills them is
     described at the CA_SLAB_AXES policy fields in ca_iter_state_fields.h).
     Do NOT rename, repurpose or move these: hand-written kernels and the
     mkkernel-generated bodies read them by name and offset.  <<< */
  int8_t            slab_ndim;
  int8_t            outer_ndim;                   /* = src->ndim - slab_ndim */
  int8_t            outer_axes[CA_RANK_MAX];      /* complement of slab_axes_buf */
  ca_size_t         slab_elements;                /* Π slab_dims */
  ca_size_t         slab_dims[CA_RANK_MAX];       /* per-slab-axis dim */
  ca_size_t         slab_strides[CA_RANK_MAX];    /* per-slab-axis data byte stride */
  ca_size_t         slab_mask_strides[CA_RANK_MAX]; /* per-slab-axis mask element stride */
  ca_size_t         outer_dims[CA_RANK_MAX];      /* per-outer-axis dim */

#ifdef CARRAY_BUILD
  /* The engine's fields, declared in ca_iter_state_fields.h.  They share
     the bytes after the frozen fields with _carray_private, so the struct
     has the same size and the same frozen offsets whether or not carray
     itself is being built. */
  union {
  struct {
#include "ca_iter_state_fields.h"
  };
  unsigned char     _carray_private[CA_ITER_STATE_SIZE - CA_ITER_STATE_FROZEN_SIZE];
  };
#else
  /* The engine's bytes.  Not for kernels to read or write. */
  unsigned char     _carray_private[CA_ITER_STATE_SIZE - CA_ITER_STATE_FROZEN_SIZE];
#endif /* CARRAY_BUILD */
} ca_iter_state;

/* ---- state machine ------------------------------------------------------ */

/* Initialise `st` for an **L1 (contig kernel)** walk of `src`.

   Source routing:
     - entity / CAStride contig: alias path (single slab, alias_ptr =
       src->ptr, stride implicit = bytes)
     - CAStride family non-contig: scratch path (ca_copy_data
       compose-fold gather into a malloc'd buffer)
     - descriptor views (CAGrid / CASelect / CAWindow / CAShift /
       CASelectAxis): gathered into a scratch buffer
     - SRC_ATTACH views (overlays, lazy views, CAObject, CAStack, ...,
       and any other view with an attach slot): iterator-owned scratch
       filled through ca_xfer_all
     - a source with no attach slot: CA_ITER_ERR_NOT_CHEAP

   policy: CA_SLAB_WHOLE only (CA_SLAB_AXES and CA_SLAB_FREE return
           CA_ITER_ERR_POLICY).
   flags:  any of CA_KERNEL_WRITE / CA_KERNEL_NO_MASK /
           CA_KERNEL_FIBER_CONTIG; other bits return CA_ITER_ERR_FLAGS.

   On success returns CA_ITER_OK; on error returns CA_ITER_ERR_*
   without claiming resources (finish need not be called).

   Pair with ca_iter_state_next_slab. */
int  ca_iter_state_init_l1 (ca_iter_state    *st,
                            struct _CArray   *src,
                            ca_slab_policy_t  policy,
                            int8_t           *axes,
                            int8_t            naxes,
                            uint32_t          flags);

/* Initialise `st` for an **L2 (strided kernel)** walk of `src`.

   Source routing:
     - entity / CAStride contig: alias_mode = CONTIG, the slab reads
       the source's own memory
     - CAStride non-contig: alias_mode = STRIDED, the slab reads the
       root through the composed strides, without a scratch, when the
       root lends memory; over a root that does not (a conversion view,
       a CAObject, a CAStack, ...) the view is gathered into scratch
     - descriptor views: aliased when the innermost axis is a STRIDE
       axis, otherwise gathered into scratch (per slab when a slab axis
       is an INDEX or SHIFT axis)
     - SRC_ATTACH views: iterator-owned scratch filled through
       ca_xfer_all, written back with ki_scratch_push_changed (only the
       changed cells).  A CAStack may instead be walked through its
       parents.  On a READ walk with CA_KERNEL_FIBER_CONTIG along the
       innermost axis of a cast / byte-swap / single-cast lazy view, each
       fiber is fetched on its own through ca_xfer_stride
     - a source with no attach slot: CA_ITER_ERR_NOT_CHEAP

   policy: CA_SLAB_AXES only.  CA_SLAB_WHOLE and CA_SLAB_FREE return
           CA_ITER_ERR_POLICY, as do out-of-range or duplicate axes,
           and a descriptor view whose descriptor rank differs from the
           view's rank.  The whole array as one contiguous run is L1
           (init_l1 with CA_SLAB_WHOLE); one strided run per innermost
           row is CA_SLAB_AXES with the last axis.
   flags:  as init_l1.  A CA_KERNEL_WRITE walk over a descriptor view
           whose slab has an INDEX or SHIFT axis goes by the transfer
           walk.

   Pair with ca_iter_state_next_slab_axes. */
int  ca_iter_state_init_l2 (ca_iter_state    *st,
                            struct _CArray   *src,
                            ca_slab_policy_t  policy,
                            int8_t           *axes,
                            int8_t            naxes,
                            uint32_t          flags);

/* Pull the next L1 slab.  Returns 1 and writes *out_ptr / *out_mask /
   *out_n when a slab is yielded; returns 0 when the walk is complete.
   After a 0 return, subsequent calls also return 0.  Only valid when
   init_l1 was used.

   *out_mask is set to the per-slab boolean8_t mask pointer when the
   source carries a mask (= ca_has_mask(src)), or NULL otherwise.
   The mask layout matches the value layout (= same iteration order
   and same n).  Kernels use the CA_FOR_EACH_UNMASKED macro family
   (below, in this header) to skip masked cells.

   The mask is an input.  What it points at is a copy -- taken when the
   walk began, or, on the per-fiber fused path, gathered for each fiber
   -- so writing through it changes nothing -- not even under
   CA_KERNEL_WRITE, where the value half of the same yield is often a
   live alias.  It also cannot express the thing an author would most
   want it for: an unmasked source yields NULL, so there is nowhere to
   record that a cell has become undefined.  A kernel authors its
   output mask on its own output array instead:

       if ( op_mask == NULL ) {
         ca_create_mask(co);
         op_mask = (boolean8_t *) co->mask->ptr;
       }
       op_mask[out_i] = 1;

   which is what every kernel in carray does (carray_hold.c, and the
   reduction kernels mkkernel emits). */
int  ca_iter_state_next_slab (ca_iter_state *st,
                              char         **out_ptr,
                              boolean8_t   **out_mask,
                              ca_size_t     *out_n);

/* Pull the next CA_SLAB_AXES slab (K-D block).  Returns 1 with *out_ptr
   / *out_mask set to the slab base when a slab is yielded; returns 0
   when the walk is complete.  Only valid when init_l2 was called with
   policy = CA_SLAB_AXES.

   Slab shape and strides are constant across the walk (per-walk
   metadata) — the kernel reads them directly from the state struct:
     st->slab_ndim              (number of slab axes)
     st->slab_dims[k]           (size along slab axis k, k in [0..slab_ndim))
     st->slab_strides[k]        (data byte stride along slab axis k)
     st->slab_mask_strides[k]   (mask element stride along slab axis k)
     st->slab_elements          (Π slab_dims, total cells per slab)

   *out_mask is the per-slab mask base when ca_has_mask(src), NULL
   otherwise.  Mask uses 1-byte boolean8_t per element.  Data and mask
   strides are independent so kernels can handle masked CAStride
   non-contig sources correctly (= mask scratch is gathered in view
   row-major order via ca_copy_data, whereas data strides may walk the
   parent entity through a non-row-major composed path).

   The slab walk pattern in kernel code:
     while ( ca_iter_state_next_slab_axes(&st, &p, &m) ) {
       acc_t acc = 0;
       // K-D walk: for each (s0..s_{K-1}) in slab_dims:
       //   data_off = Σ s_k * slab_strides[k]
       //   mask_off = Σ s_k * slab_mask_strides[k]
       //   if (m == NULL || !m[mask_off]) acc += *(T *)(p + data_off)
       op[out_i++] = acc;
     } */
int  ca_iter_state_next_slab_axes (ca_iter_state *st,
                                   char         **out_ptr,
                                   boolean8_t   **out_mask);

/* Sync the just-yielded slab back to parent (WRITE path; READ no-op).

   Caller calls this **unconditionally** after each next_slab /
   next_slab_axes + kernel invocation; the alias_mode branch lives
   inside the state machine so the caller never has to inspect it.

   Behaviour:
     - !(flags & CA_KERNEL_WRITE): no-op (READ walk)
     - per-fiber gather (CA_KERNEL_FIBER_CONTIG on a strided fiber):
       the fiber is scattered back from its scratch first
     - CAStack walked through its parents: READ only, no-op
     - a fiber fetched on its own through ca_xfer_stride: only a READ
       walk fetches fibers this way, so a WRITE walk never has one
     - alias path (scratch_ptr == NULL): no-op — kernel wrote through
       alias_ptr.  When the alias is into a view root's own buffer, that
       buffer is written back once, by finish (ca_sync_detach)
     - scratch path, at L1 or L2: the cells the kernel changed are sent
       back through the source (ki_scratch_push_changed: ca_xfer_addrs);
       a write over a
       descriptor view takes this path, opened as a transfer walk

   A view that shows one root cell more than once (a repeated index, a
   tile, a stack or meld holding the same parent twice): which of the
   values written to its positions the root cell ends with is not
   specified.  It depends on the route, and a value equal to the one
   delivered is not sent back.  The same holds for a view that reads
   several root cells as one (the mask of a refer to a wider type, which
   is the OR of the cells under it): a cell written with the value it
   was delivered is not sent back, so what its root cells end with is
   not specified. */
void ca_iter_state_sync_slab (ca_iter_state *st);

/* Release any resources held by `st` and detach parent.  On a WRITE
   walk with a root, the root is synced before it is detached
   (ca_sync_detach); a slab still handed out from scratch is dropped, not
   written back (ca_iter_state_close writes it back first).  Idempotent:
   a second call is a no-op.  Also safe after a failed init, which holds
   nothing to release (the call is then not required). */
void ca_iter_state_finish (ca_iter_state *st);

/* Open `st` as the second state of a walk whose first state is already
   open -- an input and an output walked together.  Takes what
   ca_iter_state_init_l2 takes, plus `first`.

   The two are then finished together when either walk raises (a gather
   or a write-back through a source's slots): each is open in the
   caller's frame, and the raise would jump over the other's finish.  If
   opening `st` raises, or is declined (the code is returned), `first` is
   finished here, so the caller has nothing left to close.

   When `st` writes (CA_KERNEL_WRITE), `first` reads, both walk by
   CA_SLAB_AXES, and their arrays live in the same root, `first` is
   reopened on a copy of its array taken before anything is written, so
   the kernel reads the values the input held when the walk began.  Two
   walks opened separately with ca_iter_state_init_l2 know nothing of
   each other: a read walk over memory a write walk writes into must be
   given a copy by the caller. */
int  ca_iter_state_init_l2_paired (ca_iter_state    *st,
                                   ca_iter_state    *first,
                                   struct _CArray   *src,
                                   ca_slab_policy_t  policy,
                                   int8_t           *axes,
                                   int8_t            naxes,
                                   uint32_t          flags);

/* Finish a walk as the block macros leave it: when the body left a write
   walk with `break`, the slab it was in is written back before the walk is
   finished.  ca_iter_state_finish alone drops such a slab when it sits in
   scratch (writes through an alias are already in place). */
void ca_iter_state_close (ca_iter_state *st);

/* Raise unless rc is CA_ITER_OK.  The block macros call this on the value
   ca_iter_state_init_l2 / _l2_paired returned, so an author who never looks at a
   return code still hears about a request the iterator would not serve.
   Returns rc when there is nothing to report, so it composes inside the
   macros' comma expressions. */
int ca_iter_check_init (int rc);

/* Raise ArgumentError unless the two arrays have the same shape.  The
   INOUT, SLAB_INOUT and PAIR macros call this before opening either
   walk. */
int ca_iter_check_same_shape (struct _CArray *a, struct _CArray *b);

/* Run body(arg) so that the walks in states[0..n) are finished however the
   body leaves: by returning, by `break`, or by raising.

   A walk releases what it holds in ca_iter_state_finish, and a body that
   raises jumps over the finish -- the block macros put it in the `for`
   increment, and a hand-written walk has it after the loop.  A body that
   calls back into Ruby (an object-lane kernel) can raise at any cell, so
   it runs through this function.

   The states belong to the caller's frame, not to the body's: after a
   raise, the body's frame is gone, and the cleanup runs where it was.
   Pass them to the body inside `arg` and open each one there, with
   ca_iter_state_init_* or a block macro (`CA_FOR_EACH_SLAB(c->st, ...)`).
   A state declared inside the body is not covered.

   The states are marked unopened before the body runs, so one the body
   never opens costs nothing, and the body may finish a walk itself:
   finishing is idempotent.  Returns what the body returns; a raise propagates
   after the walks are finished. */
VALUE ca_iter_ensure (int32_t n, ca_iter_state *states,
                      VALUE (*body)(VALUE), VALUE arg);

/* ---- kernel author block macros -----------------------------------------

   Wrap init_l2 / next_slab_axes / [sync_slab] / finish in a single
   block scope so kernel authors don't write lifecycle plumbing.

   For a function in carray that uses each macro, see the catalog in
   docs/authoring/HOW_TO_WRITE_KERNEL.md §0.1.

   --- Constraints ---

   - Author must pre-declare `char *p` and `boolean8_t *m` (or names of
     their choice).  C99 doesn't permit two different-typed declarations
     in a `for` init clause, so the slab/mask cursors live in the
     surrounding scope.
   - `flags` arg propagates to init_l2 (= CA_KERNEL_WRITE supported).
     `sync_slab` is called automatically after each iteration; it's a
     no-op when WRITE flag is absent.  The mask cursor is an input even
     under WRITE -- see ca_iter_state_next_slab above for why, and for
     where an output mask is written instead.
   - Init failure (ca_iter_state_init_l2 returns CA_ITER_ERR_*) raises:
     the macro passes the code to ca_iter_check_init, which reports what
     the iterator declined to do.  The body does not run and finish is
     not reached, which is safe because a failed init allocates nothing.
     Kernels that want to handle a refusal rather than propagate it
     should drop down to the raw API and read the code themselves.
   - `break;` from inside the body exits the loop AND triggers finish
     correctly (= outer for's "increment" clause runs once on natural
     exit; `break` from the inner while breaks both).  In a write walk
     the macros close with ca_iter_state_close, which writes back the
     slab the body was in.  `return` inside
     the body LEAKS resources (scratch_ptr, parent attach) — drop to
     raw API if early return is needed.  A body that raises leaks the
     same way: the engine releases what it holds when the walk itself
     raises (a gather or a write-back through the source's slots), but
     the body runs in the caller's frame, where it has no hold on it.
     A body that can raise -- one that calls back into Ruby, as an
     object-lane kernel does -- runs through ca_iter_ensure, with the
     state in the caller's frame.
   - Macros are not statement-equivalent (= they expand to nested for
     constructs).  Don't follow them with `else` etc. */

/* ---- mask helper macro ---------------------------------------------------
   This macro lets a kernel handle masked sources
   uniformly: pass NULL for `mask` if the source has no mask (= treat
   all cells as unmasked), or a `boolean8_t *` of length n where
   non-zero entries indicate masked (= "skip this cell").
   --------------------------------------------------------------------- */

#define CA_FOR_EACH_UNMASKED(p, mask, n, body) do { \
    ca_size_t _ca_i; \
    if (mask) { \
        for (_ca_i = 0; _ca_i < (n); _ca_i++) if (!(mask)[_ca_i]) { body } \
    } else { \
        for (_ca_i = 0; _ca_i < (n); _ca_i++) { body } \
    } \
} while (0)

/* ---- L2 inner-loop macro ------------------------------------------------
   `CA_L2_FOR_EACH(T, ptr, n, stride, p, body)` wraps the strided
   callback signature `(ptr, n, stride_bytes)` with a
   `stride == sizeof(T)` fast-path branch.  When the runtime stride
   matches the element size, `body` runs against a `T *p` that the
   compiler can autovectorise; when it doesn't, `p` is recomputed per
   iteration with the runtime stride.

   The split is intentional: L2 strided callbacks are deliberately
   universal — they accept arbitrary stride and so the compiler cannot
   prove contig on the kernel-side loop.  When the iterator hands a
   contig scratch (a gathered view, stride == bytes), a loop written for
   any stride was measured 18-22% slower than a contiguous one.  This
   macro lets kernel authors recover the contig autovectorisation
   without giving up the L2 surface.

   This is the standard pattern for L2 kernels: write the body once,
   the macro picks the right loop shape.  The walk stays the same for
   every source; the loop shape is the kernel's knob for speed.

   Usage:
     CA_L2_FOR_EACH(double, ptr, n, stride, p, {
         *p = value;          // p is `double *`
     });

   Plain C99 (a do/while block with for-loop declarations). */

#define CA_L2_FOR_EACH(T, ptr, n, stride, p, body) do { \
    typedef T __ca_u_T CA_UNALIGNED; \
    ca_size_t   _l2_n = (n); \
    ca_size_t   _l2_s = (stride); \
    char       *_l2_b = (char *)(ptr); \
    if (_l2_s == sizeof(T)) { \
        __ca_u_T *p = (__ca_u_T *)_l2_b; \
        for (ca_size_t _l2_i = 0; _l2_i < _l2_n; _l2_i++) { \
            body \
            p++; \
        } \
    } else { \
        for (ca_size_t _l2_i = 0; _l2_i < _l2_n; _l2_i++) { \
            __ca_u_T *p = (__ca_u_T *)(_l2_b + _l2_i * _l2_s); \
            body \
        } \
    } \
} while (0)

/* The slab policy is fixed to CA_SLAB_AXES (the only policy compatible
   with next_slab_axes); it is hardcoded inside the macro rather than
   taken as an argument, so block-macro authors never type the policy
   enum (symmetry with the CA_FOR_EACH_FIBER family, and one less
   always-constant argument).  CA_SLAB_AXES is still FROZEN, because
   raw-API kernels pass it to ca_iter_state_init_l2 directly. */
#define CA_FOR_EACH_SLAB(st, ca, axes, naxes, flags, p, m)                    \
  for ( int __caf_init = (ca_iter_check_init(                                 \
                            ca_iter_state_init_l2(&(st), (ca), CA_SLAB_AXES,  \
                                                  (axes), (naxes), (flags))), \
                          1);                                                 \
        __caf_init;                                                           \
        __caf_init = 0, ca_iter_state_close(&(st)) )                          \
    for ( ; ca_iter_state_next_slab_axes(&(st), &(p), &(m));                  \
            ca_iter_state_sync_slab(&(st)) )

/* CA_FOR_EACH_SLAB_INOUT: parallel iter for map kernels (= input view
   + same-shape output view).  Author pre-declares two state structs,
   two slab cursors, two mask cursors.  Input iter runs READ-only,
   output iter runs WRITE; sync_slab is called on output after each
   body iteration.

   ca_in and ca_out must have the same shape (ndim and every dim[k]);
   ca_iter_check_same_shape raises ArgumentError before either walk is
   opened when they do not.  Init failure on either iter raises — see
   CA_FOR_EACH_SLAB above. */
/* Policy fixed to CA_SLAB_AXES internally — see CA_FOR_EACH_SLAB above. */
#define CA_FOR_EACH_SLAB_INOUT(st_in, st_out, ca_in, ca_out,                  \
                               axes, naxes,                                   \
                               p_in, p_out, m_in, m_out)                      \
  for ( int __cafi_init = (                                                   \
            ca_iter_check_same_shape((ca_in), (ca_out)),                      \
            ca_iter_check_init(                                               \
              ca_iter_state_init_l2(&(st_in),  (ca_in),  CA_SLAB_AXES,        \
                                    (axes), (naxes), 0)),                     \
            ca_iter_check_init(                                               \
              ca_iter_state_init_l2_paired(&(st_out), &(st_in), (ca_out), \
                                    CA_SLAB_AXES,                             \
                                    (axes), (naxes), CA_KERNEL_WRITE)),       \
            1);                                                               \
        __cafi_init;                                                          \
        __cafi_init = 0,                                                      \
          ca_iter_state_close(&(st_in)),                                      \
          ca_iter_state_close(&(st_out)) )                                    \
    for ( ; ca_iter_state_next_slab_axes(&(st_in),  &(p_in),  &(m_in)) &&     \
            ca_iter_state_next_slab_axes(&(st_out), &(p_out), &(m_out));      \
            ca_iter_state_sync_slab(&(st_out)) )

/* ---- per-axis fiber macros ----------------------------------------------

   Author-facing surface for "deliver one contig fiber along `axis` to
   the kernel".  Contig delivery is contract:
     - data: contig (= author writes p[i] / p_out[i] without stride math)
     - mask (MASKED forms): contig (= author writes m[i]; m is NULL for
       no-mask source, author NULL-checks before access)
     - output (INOUT forms): contig same as data; CA_KERNEL_WRITE auto-set

   The CA_KERNEL_FIBER_CONTIG flag is auto-set; engine gathers strided
   fibers into per-state scratch when slab_strides[0] != bytes.

   `axis`, `ca`, `ca_in` and `ca_out` may be evaluated more than once:
   pass variables, not expressions with side effects.  `n` is set to the
   fiber length (= slab_dims[0], constant per walk).

   The forms without MASKED in the name hand out no mask cursor: a masked
   source is walked with its masked cells read as values.  Pass
   CA_KERNEL_NO_MASK to have a masked source refused, or use a MASKED
   form to see the mask.

   Same constraints as CA_FOR_EACH_SLAB family:
     - `break;` from body exits cleanly (finish runs, and a write walk
       writes back the fiber it was in).
     - `return;` from body LEAKS scratch / parent attach -- use raw API.
     - Macros are NOT statement-equivalent (nested for); no trailing else.

   INOUT forms (form 2 / 4) require `ca_in` and `ca_out` to have the same
   shape (ndim and every dim[k]), and raise ArgumentError before opening
   either walk when they do not.  Authors that need broadcasting must
   drop to raw API. */

#define CA_FOR_EACH_FIBER(st, ca, axis, flags, p, n)                          \
  for ( int __cff_init = (                                                    \
            ca_iter_check_init(                                               \
              ca_iter_state_init_l2(&(st), (ca), CA_SLAB_AXES,                \
                                    (int8_t[]){(int8_t)(axis)}, 1,            \
                                    (flags) | CA_KERNEL_FIBER_CONTIG)),       \
            (n) = (st).slab_dims[0],                                          \
            1);                                                               \
        __cff_init;                                                           \
        __cff_init = 0, ca_iter_state_close(&(st)) )                          \
    for ( ; ca_iter_state_next_slab_axes(&(st), &(p), NULL);                  \
            ca_iter_state_sync_slab(&(st)) )

#define CA_FOR_EACH_FIBER_MASKED(st, ca, axis, flags, p, n, m)                \
  for ( int __cffm_init = (                                                   \
            ca_iter_check_init(                                               \
              ca_iter_state_init_l2(&(st), (ca), CA_SLAB_AXES,                \
                                    (int8_t[]){(int8_t)(axis)}, 1,            \
                                    (flags) | CA_KERNEL_FIBER_CONTIG)),       \
            (n) = (st).slab_dims[0],                                          \
            1);                                                               \
        __cffm_init;                                                          \
        __cffm_init = 0, ca_iter_state_close(&(st)) )                         \
    for ( ; ca_iter_state_next_slab_axes(&(st), &(p), &(m));                  \
            ca_iter_state_sync_slab(&(st)) )

/* INOUT form 2.  Output gets CA_KERNEL_WRITE auto-set.  The shapes are
   checked first (ca_iter_check_same_shape). */
#define CA_FOR_EACH_FIBER_INOUT(st_in, st_out, ca_in, ca_out, axis,           \
                                flags, p_in, p_out, n)                        \
  for ( int __cffi_init = (                                                   \
            ca_iter_check_same_shape((ca_in), (ca_out)),                      \
            ca_iter_check_init(                                               \
              ca_iter_state_init_l2(&(st_in),  (ca_in),  CA_SLAB_AXES,        \
                                    (int8_t[]){(int8_t)(axis)}, 1,            \
                                    (flags) | CA_KERNEL_FIBER_CONTIG)),       \
            ca_iter_check_init(                                               \
              ca_iter_state_init_l2_paired(&(st_out), &(st_in), (ca_out), \
                                    CA_SLAB_AXES,                             \
                                    (int8_t[]){(int8_t)(axis)}, 1,            \
                                    ((flags) | CA_KERNEL_FIBER_CONTIG         \
                                             | CA_KERNEL_WRITE))),            \
            (n) = (st_in).slab_dims[0],                                       \
            1);                                                               \
        __cffi_init;                                                          \
        __cffi_init = 0,                                                      \
          ca_iter_state_close(&(st_in)),                                      \
          ca_iter_state_close(&(st_out)) )                                    \
    for ( ; ca_iter_state_next_slab_axes(&(st_in),  &(p_in),  NULL)           \
         && ca_iter_state_next_slab_axes(&(st_out), &(p_out), NULL);          \
            ca_iter_state_sync_slab(&(st_in)),                                \
            ca_iter_state_sync_slab(&(st_out)) )

#define CA_FOR_EACH_FIBER_INOUT_MASKED(st_in, st_out, ca_in, ca_out, axis,    \
                                       flags, p_in, p_out, n, m)              \
  for ( int __cffim_init = (                                                  \
            ca_iter_check_same_shape((ca_in), (ca_out)),                      \
            ca_iter_check_init(                                               \
              ca_iter_state_init_l2(&(st_in),  (ca_in),  CA_SLAB_AXES,        \
                                    (int8_t[]){(int8_t)(axis)}, 1,            \
                                    (flags) | CA_KERNEL_FIBER_CONTIG)),       \
            ca_iter_check_init(                                               \
              ca_iter_state_init_l2_paired(&(st_out), &(st_in), (ca_out), \
                                    CA_SLAB_AXES,                             \
                                    (int8_t[]){(int8_t)(axis)}, 1,            \
                                    ((flags) | CA_KERNEL_FIBER_CONTIG         \
                                             | CA_KERNEL_WRITE))),            \
            (n) = (st_in).slab_dims[0],                                       \
            1);                                                               \
        __cffim_init;                                                         \
        __cffim_init = 0,                                                     \
          ca_iter_state_close(&(st_in)),                                      \
          ca_iter_state_close(&(st_out)) )                                    \
    for ( ; ca_iter_state_next_slab_axes(&(st_in),  &(p_in),  &(m))           \
         && ca_iter_state_next_slab_axes(&(st_out), &(p_out), NULL);          \
            ca_iter_state_sync_slab(&(st_in)),                                \
            ca_iter_state_sync_slab(&(st_out)) )

/* PAIR forms: two sources read together along the same axis.

   The INOUT forms cover input + output.  These cover input + input, which
   is what a routine taking two vectors of the same length wants -- a
   correlation, a dot product, a distance.  Neither state gets
   CA_KERNEL_WRITE, and `flags` must not carry it (it is refused with
   CA_ITER_ERR_FLAGS): use the INOUT forms to write.

   Both fibers are contig-delivered, so the pair may be handed straight to
   a C routine that walks it itself.  The MASKED form yields BOTH mask
   cursors: which cells a pair of fibers may be used at is a question about
   both of them, and the INOUT forms answer only about the input.

   The two sources must have the same shape, as for the INOUT forms:
   ca_iter_check_same_shape raises ArgumentError before either walk is
   opened.  The two sources may be the same array.  The second state is
   opened paired with the first, so a refusal or a raise on either side
   closes both. */

#define CA_FOR_EACH_FIBER_PAIR(st_a, st_b, ca_a, ca_b, axis,                  \
                               flags, p_a, p_b, n)                            \
  for ( int __cffp_init = (                                                   \
            ca_iter_check_init(((flags) & CA_KERNEL_WRITE)                    \
                               ? CA_ITER_ERR_FLAGS : CA_ITER_OK),             \
            ca_iter_check_same_shape((ca_a), (ca_b)),                         \
            ca_iter_check_init(                                               \
              ca_iter_state_init_l2(&(st_a), (ca_a), CA_SLAB_AXES,            \
                                    (int8_t[]){(int8_t)(axis)}, 1,            \
                                    (flags) | CA_KERNEL_FIBER_CONTIG)),       \
            ca_iter_check_init(                                               \
              ca_iter_state_init_l2_paired(&(st_b), &(st_a), (ca_b),          \
                                    CA_SLAB_AXES,                             \
                                    (int8_t[]){(int8_t)(axis)}, 1,            \
                                    (flags) | CA_KERNEL_FIBER_CONTIG)),       \
            (n) = (st_a).slab_dims[0],                                        \
            1);                                                               \
        __cffp_init;                                                          \
        __cffp_init = 0,                                                      \
          ca_iter_state_close(&(st_a)),                                       \
          ca_iter_state_close(&(st_b)) )                                      \
    for ( ; ca_iter_state_next_slab_axes(&(st_a), &(p_a), NULL)               \
         && ca_iter_state_next_slab_axes(&(st_b), &(p_b), NULL);              \
            ca_iter_state_sync_slab(&(st_a)),                                 \
            ca_iter_state_sync_slab(&(st_b)) )

#define CA_FOR_EACH_FIBER_PAIR_MASKED(st_a, st_b, ca_a, ca_b, axis,           \
                                      flags, p_a, p_b, n, m_a, m_b)           \
  for ( int __cffpm_init = (                                                  \
            ca_iter_check_init(((flags) & CA_KERNEL_WRITE)                    \
                               ? CA_ITER_ERR_FLAGS : CA_ITER_OK),             \
            ca_iter_check_same_shape((ca_a), (ca_b)),                         \
            ca_iter_check_init(                                               \
              ca_iter_state_init_l2(&(st_a), (ca_a), CA_SLAB_AXES,            \
                                    (int8_t[]){(int8_t)(axis)}, 1,            \
                                    (flags) | CA_KERNEL_FIBER_CONTIG)),       \
            ca_iter_check_init(                                               \
              ca_iter_state_init_l2_paired(&(st_b), &(st_a), (ca_b),          \
                                    CA_SLAB_AXES,                             \
                                    (int8_t[]){(int8_t)(axis)}, 1,            \
                                    (flags) | CA_KERNEL_FIBER_CONTIG)),       \
            (n) = (st_a).slab_dims[0],                                        \
            1);                                                               \
        __cffpm_init;                                                         \
        __cffpm_init = 0,                                                     \
          ca_iter_state_close(&(st_a)),                                       \
          ca_iter_state_close(&(st_b)) )                                      \
    for ( ; ca_iter_state_next_slab_axes(&(st_a), &(p_a), &(m_a))             \
         && ca_iter_state_next_slab_axes(&(st_b), &(p_b), &(m_b));            \
            ca_iter_state_sync_slab(&(st_a)),                                 \
            ca_iter_state_sync_slab(&(st_b)) )

/* ---- whole-array block macros -------------------------------------------

   Hand the kernel the whole array as one contiguous run of cells in
   row-major order: `p` is the first cell and `n` is the number of cells
   (src->elements).  The body runs once.

     CA_FOR_EACH_WHOLE       (st, ca, flags, p, n)      data only
     CA_FOR_EACH_WHOLE_MASKED(st, ca, flags, p, n, m)   + mask m[0..n-1],
                                                        NULL when the
                                                        source has none

   Use them for a kernel that wants every cell in order and no axes: a
   whole-array scan, a hash of the values, a copy into a library buffer.
   A reduction that also runs per axis is better written once with
   CA_FOR_EACH_SLAB over the chosen axes (every axis for the whole array).

   Contiguity is the promise, and it is kept by copying when it has to be:
   a contiguous array lends its memory, any other source is gathered into
   the walk's scratch first (a transpose, a strided block, a selection, a
   converting view).  A kernel that can take strides and wants to avoid
   that copy uses CA_FOR_EACH_SLAB over every axis instead.

   Same rules as CA_FOR_EACH_SLAB and the CA_FOR_EACH_FIBER family:
     - `p` and the mask cursor are declared by the caller; `n` receives the
       cell count.  `ca` may be evaluated more than once.
     - Init failure raises (ca_iter_check_init); the body does not run.
     - The form without MASKED hands out no mask cursor: masked cells are
       read as values.  Pass CA_KERNEL_NO_MASK to refuse a masked source.
       The mask cursor of the MASKED form is a copy; writing it reaches
       nothing.
     - With CA_KERNEL_WRITE the cells the kernel changed are written back
       when the body ends, including by `break`.
     - `return` from the body leaks what the walk holds.  So does a body
       that raises: one that can raise -- one that calls back into Ruby --
       opens the macro inside ca_iter_ensure, with the state in the
       caller's frame.  A write that raises keeps the cells already
       written where the walk lends the array's memory, and none of them
       where it gathered a copy.
     - Not statement-equivalent (nested `for`); no trailing `else`. */

#define CA_FOR_EACH_WHOLE(st, ca, flags, p, n)                                \
  for ( int __cfw_init = (ca_iter_check_init(                                 \
                            ca_iter_state_init_l1(&(st), (ca), CA_SLAB_WHOLE, \
                                                  NULL, 0, (flags))),         \
                          1);                                                 \
        __cfw_init;                                                           \
        __cfw_init = 0, ca_iter_state_close(&(st)) )                          \
    for ( ; ca_iter_state_next_slab(&(st), &(p), NULL, &(n));                 \
            ca_iter_state_sync_slab(&(st)) )

#define CA_FOR_EACH_WHOLE_MASKED(st, ca, flags, p, n, m)                      \
  for ( int __cfwm_init = (ca_iter_check_init(                                \
                             ca_iter_state_init_l1(&(st), (ca), CA_SLAB_WHOLE,\
                                                   NULL, 0, (flags))),        \
                           1);                                                \
        __cfwm_init;                                                          \
        __cfwm_init = 0, ca_iter_state_close(&(st)) )                         \
    for ( ; ca_iter_state_next_slab(&(st), &(p), &(m), &(n));                 \
            ca_iter_state_sync_slab(&(st)) )

/* ---- per-data_type reduction macro suite ------------------------------- */

/* Whether the stride table `strides` walks the current slab of `st` in
   row-major order with no gap: the innermost axis steps `elem_bytes`, and
   each outer axis steps the whole of the axis inside it.  A slab that does
   can be read as one flat run of slab_elements cells.  A length-1 axis whose
   stride does not fit is answered "no", which only costs the flat loop. */
static inline int
ca_slab_strides_are_flat (const ca_iter_state *st, const ca_size_t *strides,
                          ca_size_t elem_bytes)
{
  int8_t k = (int8_t) (st->slab_ndim - 1);
  if ( strides[k] != elem_bytes ) {
    return 0;
  }
  for ( k = (int8_t) (k - 1); k >= 0; k-- ) {
    if ( strides[k] != st->slab_dims[k + 1] * strides[k + 1] ) {
      return 0;
    }
  }
  return 1;
}

/* Whether the slab reductions may fold all slab axes of `st` into one flat
   loop: the data strides and, when the slab has a mask, the mask strides
   (one byte per cell) are row-major with no gap. */
static inline int
ca_slab_is_flat (const ca_iter_state *st, const ca_size_t *strides,
                 ca_size_t elem_bytes, int has_mask)
{
  return ca_slab_strides_are_flat(st, strides, elem_bytes)
         && ( ! has_mask || ca_slab_strides_are_flat(st, st->slab_mask_strides, 1) );
}

/* CA_SLAB_REDUCE_T(T, ...): generic per-data_type slab reduction.  T is the
   element load type (`double`, `float`, `int32_t`, `int64_t`, ...).
   The accumulator `acc` is supplied by the caller and may be a wider
   type — the macro binds `v` as T and lets REDUCE handle implicit
   widening (e.g., int32 source → int64 acc via `acc += v`).

   Canonical inner walk: outer K-1 carry + innermost SIMD-friendly
   inner loop, with mask + contig-stride dispatch hoisted out of the
   inner iteration.

   Author-supplied:
     - T:          element C type (load type).  `sizeof(T)` is used
                   for the contig-stride check.
     - acc:        lvalue (any numeric type) — receives the result;
                   initialised to (INIT) at macro entry.
     - INIT:       initial value expression (e.g., 0, 0.0, -INFINITY).
     - REDUCE:     statement folding `v` (the current element, type T)
                   into `acc`.  Example: `acc += v` for sum,
                   `if (v > acc) acc = v` for max.

   Engine-supplied (from CA_FOR_EACH_SLAB / ca_iter_state_next_slab_axes):
     - st:         ca_iter_state, already positioned on the current slab.
     - p:          slab data pointer (char *).
     - m:          slab mask pointer (boolean8_t *, may be NULL).

   T is the load type: double, float, int32_t, int64_t, or any other
   element type (boolean8_t, int8_t, uint16_t, ...).

   Mask semantics: when m != NULL, masked cells are skipped (REDUCE is
   not invoked).  When m == NULL, every cell contributes.

   For slab_ndim == 1 this collapses to a single inner loop.  For
   slab_ndim >= 2 the outer K-1 axes carry-walk row-major and the
   innermost axis stays the SIMD leaf.

   `idx` (ca_size_t) is exposed to the REDUCE expression as the
   flat slab-row-major index of the current cell (0 .. slab_elements-1).
   It increments per cell regardless of mask state, so REDUCE can use
   it for position-sensitive reductions like argmin / argmax even when
   some cells are masked out.  Kernels that don't reference `idx` get
   it dead-code-eliminated; the trailing `(void) idx;` silences any
   set-but-not-used warnings. */
#define CA_SLAB_REDUCE_T_EX(T, st, p, m, acc, INIT, REDUCE, masked_cnt) do { \
    typedef T __ca_u_T CA_UNALIGNED;                                         \
    (acc) = (INIT);                                                          \
    int8_t    __srK       = (st).slab_ndim;                                  \
    int8_t    __srOuterK  = __srK - 1;                                       \
    ca_size_t __srInnerN  = (st).slab_dims[__srK - 1];                       \
    ca_size_t __srInnerS  = (st).slab_strides[__srK - 1];                    \
    ca_size_t __srInnerMS = (st).slab_mask_strides[__srK - 1];               \
    int       __srContig  = (__srInnerS == (ca_size_t) sizeof(T));           \
    int       __srMaskU   = (__srInnerMS == 1);                              \
    ca_size_t __srOC      = 1;                                               \
    for ( int8_t __sk = 0; __sk < __srOuterK; __sk++ )                       \
      __srOC *= (st).slab_dims[__sk];                                        \
    /* fold all slab axes into one flat loop when the slab is row-major      \
       contiguous (ca_slab_is_flat) */                                       \
    if ( ca_slab_is_flat(&(st), (st).slab_strides, sizeof(T), (m) != NULL) ) { \
      __srInnerN = (st).slab_elements;                                       \
      __srOC     = 1;                                                        \
    }                                                                        \
    ca_size_t __srIdx[CA_RANK_MAX] = { 0 };                                  \
    ca_size_t idx         = 0;                                               \
    for ( ca_size_t __so = 0; __so < __srOC; __so++ ) {                      \
      ca_size_t __srDoff = 0, __srMoff = 0;                                  \
      for ( int8_t __sk = 0; __sk < __srOuterK; __sk++ ) {                   \
        __srDoff += __srIdx[__sk] * (st).slab_strides[__sk];                 \
        __srMoff += __srIdx[__sk] * (st).slab_mask_strides[__sk];            \
      }                                                                      \
      const char *__srQ = (const char *)(p) + __srDoff;                      \
      if ( (m) == NULL ) {                                                   \
        if ( __srContig ) {                                                  \
          const __ca_u_T *__srSrc = (const __ca_u_T *) __srQ;                              \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            T v = __srSrc[__sj];                                             \
            REDUCE;                                                          \
            idx++;                                                           \
          }                                                                  \
        } else {                                                             \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            T v = *(const __ca_u_T *)(__srQ + __sj * __srInnerS);                   \
            REDUCE;                                                          \
            idx++;                                                           \
          }                                                                  \
        }                                                                    \
      } else {                                                               \
        const boolean8_t *__srMM = (const boolean8_t *)(m) + __srMoff;       \
        if ( __srContig && __srMaskU ) {                                     \
          const __ca_u_T *__srSrc = (const __ca_u_T *) __srQ;                              \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            if ( ! __srMM[__sj] ) {                                          \
              T v = __srSrc[__sj];                                           \
              REDUCE;                                                        \
            } else {                                                         \
              (masked_cnt)++;                                                \
            }                                                                \
            idx++;                                                           \
          }                                                                  \
        } else {                                                             \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            if ( ! __srMM[__sj * __srInnerMS] ) {                            \
              T v = *(const __ca_u_T *)(__srQ + __sj * __srInnerS);                 \
              REDUCE;                                                        \
            } else {                                                         \
              (masked_cnt)++;                                                \
            }                                                                \
            idx++;                                                           \
          }                                                                  \
        }                                                                    \
      }                                                                      \
      for ( int8_t __sk = __srOuterK - 1; __sk >= 0; __sk-- ) {               \
        if ( ++__srIdx[__sk] < (st).slab_dims[__sk] ) break;                  \
        __srIdx[__sk] = 0;                                                    \
      }                                                                      \
    }                                                                        \
    (void) idx;                                                              \
  } while (0)

/* Backward-compatible wrapper that hides masked_cnt from kernels that
   don't need it.  The generated reductions use the _EX forms (or their
   SIMD / 8-way variants); CA_SLAB_REDUCE_T is for hand-written kernels
   that do not need the masked count. */
#define CA_SLAB_REDUCE_T(T, st, p, m, acc, INIT, REDUCE) do {                \
    ca_size_t __sr_throwaway_mc = 0;                                         \
    CA_SLAB_REDUCE_T_EX(T, st, p, m, acc, INIT, REDUCE, __sr_throwaway_mc);  \
    (void) __sr_throwaway_mc;                                                \
  } while (0)

/* ----------------------------------------------------------------------
 * SIMD-licensed reduction variants
 *
 * The PLUS/MIN/MAX/STAR _EX variants below carry, in their contiguous
 * no-mask branch, `#pragma omp simd reduction(<kind>:acc)`, which
 * licenses the compiler to reassociate the reduction (results are
 * epsilon-close, not bit-exact).  VAR_EX forwards to PLUS_EX and has no
 * caller.  The pragma is emitted via the
 * _Pragma + _CA_XSTR substitution helpers below so the acc lvalue
 * can be parameterised.
 *
 * The pragma is a no-op on compilers that don't support `-fopenmp-simd`
 * (extconf.rb probe — graceful degradation, code stays correct).
 * --------------------------------------------------------------------*/

#define _CA_STR(x)        #x
#define _CA_XSTR(x)       _CA_STR(x)
#define _CA_SIMD_PLUS(var)  _Pragma(_CA_XSTR(omp simd reduction(+:var)))

/* CA_SLAB_REDUCE_T_PLUS_EX:
 *   Same structure as CA_SLAB_REDUCE_T_EX, but the **no-mask + contig**
 *   inner loop carries `#pragma omp simd reduction(+:acc)` so clang/gcc
 *   are licensed to reassoc the accumulator and emit SIMD reduction
 *   sequences.  All other branches (masked-contig, non-contig, masked-
 *   non-contig) are byte-identical to _EX: a SIMD reduction there would
 *   need an output-buffered loop interchange.
 *
 *   Measured: N=1M f64 sum 906 us -> 116 us (= 7.8x, 68.8 GB/s).
 *   Parity: ε-close (relative error < 2e-16 for f64 sum), bit-exact
 *   not guaranteed (= the SIMD license; see guides/devel/11_kernel_iterator.md).
 *
 *   Other state vars referenced inside REDUCE (induction counters
 *   like `cnt`, position counters like `idx`) are auto-vectorised
 *   by the compiler when their update is a simple ++ pattern.
 */
#define CA_SLAB_REDUCE_T_PLUS_EX(T, st, p, m, acc, INIT, REDUCE, masked_cnt) do { \
    typedef T __ca_u_T CA_UNALIGNED;                                         \
    (acc) = (INIT);                                                          \
    int8_t    __srK       = (st).slab_ndim;                                  \
    int8_t    __srOuterK  = __srK - 1;                                       \
    ca_size_t __srInnerN  = (st).slab_dims[__srK - 1];                       \
    ca_size_t __srInnerS  = (st).slab_strides[__srK - 1];                    \
    ca_size_t __srInnerMS = (st).slab_mask_strides[__srK - 1];               \
    int       __srContig  = (__srInnerS == (ca_size_t) sizeof(T));           \
    int       __srMaskU   = (__srInnerMS == 1);                              \
    ca_size_t __srOC      = 1;                                               \
    for ( int8_t __sk = 0; __sk < __srOuterK; __sk++ )                       \
      __srOC *= (st).slab_dims[__sk];                                        \
    /* fold all slab axes into one flat loop when the slab is row-major      \
       contiguous (ca_slab_is_flat) */                                       \
    if ( ca_slab_is_flat(&(st), (st).slab_strides, sizeof(T), (m) != NULL) ) { \
      __srInnerN = (st).slab_elements;                                       \
      __srOC     = 1;                                                        \
    }                                                                        \
    ca_size_t __srIdx[CA_RANK_MAX] = { 0 };                                  \
    ca_size_t idx         = 0;                                               \
    for ( ca_size_t __so = 0; __so < __srOC; __so++ ) {                      \
      ca_size_t __srDoff = 0, __srMoff = 0;                                  \
      for ( int8_t __sk = 0; __sk < __srOuterK; __sk++ ) {                   \
        __srDoff += __srIdx[__sk] * (st).slab_strides[__sk];                 \
        __srMoff += __srIdx[__sk] * (st).slab_mask_strides[__sk];            \
      }                                                                      \
      const char *__srQ = (const char *)(p) + __srDoff;                      \
      if ( (m) == NULL ) {                                                   \
        if ( __srContig ) {                                                  \
          const __ca_u_T *__srSrc = (const __ca_u_T *) __srQ;                              \
          _CA_SIMD_PLUS(acc)                                                 \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            T v = __srSrc[__sj];                                             \
            REDUCE;                                                          \
            idx++;                                                           \
          }                                                                  \
        } else {                                                             \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            T v = *(const __ca_u_T *)(__srQ + __sj * __srInnerS);                   \
            REDUCE;                                                          \
            idx++;                                                           \
          }                                                                  \
        }                                                                    \
      } else {                                                               \
        const boolean8_t *__srMM = (const boolean8_t *)(m) + __srMoff;       \
        if ( __srContig && __srMaskU ) {                                     \
          const __ca_u_T *__srSrc = (const __ca_u_T *) __srQ;                              \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            if ( ! __srMM[__sj] ) {                                          \
              T v = __srSrc[__sj];                                           \
              REDUCE;                                                        \
            } else {                                                         \
              (masked_cnt)++;                                                \
            }                                                                \
            idx++;                                                           \
          }                                                                  \
        } else {                                                             \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            if ( ! __srMM[__sj * __srInnerMS] ) {                            \
              T v = *(const __ca_u_T *)(__srQ + __sj * __srInnerS);                 \
              REDUCE;                                                        \
            } else {                                                         \
              (masked_cnt)++;                                                \
            }                                                                \
            idx++;                                                           \
          }                                                                  \
        }                                                                    \
      }                                                                      \
      for ( int8_t __sk = __srOuterK - 1; __sk >= 0; __sk-- ) {               \
        if ( ++__srIdx[__sk] < (st).slab_dims[__sk] ) break;                  \
        __srIdx[__sk] = 0;                                                    \
      }                                                                      \
    }                                                                        \
    (void) idx;                                                              \
  } while (0)

/* CA_SLAB_REDUCE_ARRAY_T_EX(T, T_W, ...): reduction with a parallel
   second-array operand (the "weights" or "right-hand operand").  Used by
   weighted reduction kernels (wsum, wmean, future wvariance/wstddev) that
   take a same-shape second CArray argument.

   The two operands are driven by **two parallel kernel_iterator state
   machines** (= st_src and st_w), each initialised on the same slab_axes.
   They yield slab pointers in lockstep — same logical slab, possibly
   different physical layout (e.g. self is a transpose view and weights
   is a fresh entity).  Each side carries its own slab_strides /
   slab_dims; only slab_dims need to match (= same shape invariant
   enforced by ca_check_same_shape at dispatcher).

   Author-supplied (additional to CA_SLAB_REDUCE_T_EX):
     - T_W:        second-operand element C type (load type).  The
                   production kernels read the weight as double
                   (mkkernel array_arg: data_type: :promote), so T_W need
                   not match T.  Kept separate in the
                   macro signature so future heterogeneous-data_type variants
                   can plug in without macro change.
     - st_w:       second-operand ca_iter_state, positioned on the
                   currently-active weights slab (caller iterates st_w
                   alongside st_src — see mkkernel array_arg emit).
     - p_w:        second-operand slab data pointer (char *) yielded by
                   ca_iter_state_next_slab_axes(&st_w, &p_w, NULL).

   REDUCE expression binds BOTH `v` (source cell, type T) AND `w` (weights
   cell, type T_W), in addition to `acc` and `idx` from the base macro.
   The mask `m` applies to the SOURCE only (weights mask is overlaid onto
   source mask by the dispatcher). */
#define CA_SLAB_REDUCE_ARRAY_T_EX(T, T_W, st, p, m, st_w, p_w, acc, INIT, REDUCE, masked_cnt) do { \
    typedef T_W __ca_u_T_W CA_UNALIGNED;                                     \
    typedef T __ca_u_T CA_UNALIGNED;                                         \
    (acc) = (INIT);                                                          \
    int8_t    __sraK       = (st).slab_ndim;                                 \
    int8_t    __sraOuterK  = __sraK - 1;                                     \
    ca_size_t __sraInnerN  = (st).slab_dims[__sraK - 1];                     \
    ca_size_t __sraInnerS  = (st).slab_strides[__sraK - 1];                  \
    ca_size_t __sraInnerWS = (st_w).slab_strides[__sraK - 1];                \
    ca_size_t __sraInnerMS = (st).slab_mask_strides[__sraK - 1];             \
    int       __sraContig  = (__sraInnerS  == (ca_size_t) sizeof(T));        \
    int       __sraContigW = (__sraInnerWS == (ca_size_t) sizeof(T_W));      \
    int       __sraMaskU   = (__sraInnerMS == 1);                            \
    ca_size_t __sraOC      = 1;                                              \
    for ( int8_t __sak = 0; __sak < __sraOuterK; __sak++ )                   \
      __sraOC *= (st).slab_dims[__sak];                                      \
    /* fold all slab axes into one flat loop when the slab is row-major      \
       contiguous (ca_slab_is_flat) */                                       \
    if ( ca_slab_is_flat(&(st), (st).slab_strides, sizeof(T), (m) != NULL)   \
         && ca_slab_strides_are_flat(&(st), (st_w).slab_strides, sizeof(T_W)) ) { \
      __sraInnerN = (st).slab_elements;                                      \
      __sraOC     = 1;                                                       \
    }                                                                        \
    ca_size_t __sraIdx[CA_RANK_MAX] = { 0 };                                 \
    ca_size_t idx          = 0;                                              \
    for ( ca_size_t __sao = 0; __sao < __sraOC; __sao++ ) {                  \
      ca_size_t __sraDoff = 0, __sraWoff = 0, __sraMoff = 0;                 \
      for ( int8_t __sak = 0; __sak < __sraOuterK; __sak++ ) {               \
        __sraDoff += __sraIdx[__sak] * (st).slab_strides[__sak];             \
        __sraWoff += __sraIdx[__sak] * (st_w).slab_strides[__sak];           \
        __sraMoff += __sraIdx[__sak] * (st).slab_mask_strides[__sak];        \
      }                                                                      \
      const char *__sraQ  = (const char *)(p)   + __sraDoff;                 \
      const char *__sraWQ = (const char *)(p_w) + __sraWoff;                 \
      if ( (m) == NULL ) {                                                   \
        if ( __sraContig && __sraContigW ) {                                 \
          const __ca_u_T   *__sraSrc = (const __ca_u_T *) __sraQ;                        \
          const __ca_u_T_W *__sraWgt = (const __ca_u_T_W *) __sraWQ;                       \
          for ( ca_size_t __saj = 0; __saj < __sraInnerN; __saj++ ) {        \
            T   v = __sraSrc[__saj];                                         \
            T_W w = __sraWgt[__saj];                                         \
            REDUCE;                                                          \
            idx++;                                                           \
          }                                                                  \
        } else {                                                             \
          for ( ca_size_t __saj = 0; __saj < __sraInnerN; __saj++ ) {        \
            T   v = *(const __ca_u_T *)(__sraQ  + __saj * __sraInnerS);           \
            T_W w = *(const __ca_u_T_W *)(__sraWQ + __saj * __sraInnerWS);          \
            REDUCE;                                                          \
            idx++;                                                           \
          }                                                                  \
        }                                                                    \
      } else {                                                               \
        const boolean8_t *__sraMM = (const boolean8_t *)(m) + __sraMoff;     \
        if ( __sraContig && __sraContigW && __sraMaskU ) {                   \
          const __ca_u_T   *__sraSrc = (const __ca_u_T *) __sraQ;                        \
          const __ca_u_T_W *__sraWgt = (const __ca_u_T_W *) __sraWQ;                       \
          for ( ca_size_t __saj = 0; __saj < __sraInnerN; __saj++ ) {        \
            if ( ! __sraMM[__saj] ) {                                        \
              T   v = __sraSrc[__saj];                                       \
              T_W w = __sraWgt[__saj];                                       \
              REDUCE;                                                        \
            } else {                                                         \
              (masked_cnt)++;                                                \
            }                                                                \
            idx++;                                                           \
          }                                                                  \
        } else {                                                             \
          for ( ca_size_t __saj = 0; __saj < __sraInnerN; __saj++ ) {        \
            if ( ! __sraMM[__saj * __sraInnerMS] ) {                         \
              T   v = *(const __ca_u_T *)(__sraQ  + __saj * __sraInnerS);         \
              T_W w = *(const __ca_u_T_W *)(__sraWQ + __saj * __sraInnerWS);        \
              REDUCE;                                                        \
            } else {                                                         \
              (masked_cnt)++;                                                \
            }                                                                \
            idx++;                                                           \
          }                                                                  \
        }                                                                    \
      }                                                                      \
      for ( int8_t __sak = __sraOuterK - 1; __sak >= 0; __sak-- ) {           \
        if ( ++__sraIdx[__sak] < (st).slab_dims[__sak] ) break;               \
        __sraIdx[__sak] = 0;                                                  \
      }                                                                      \
    }                                                                        \
    (void) idx;                                                              \
  } while (0)

/* CA_SLAB_REDUCE_ARRAY_T_PLUS_EX:
 *   Parallel-array PLUS variant of CA_SLAB_REDUCE_ARRAY_T_EX.
 *   no-mask + both-contig inner loop carries `#pragma omp simd
 *   reduction(+:acc)`.  Used by :wsum / :wmean — author REDUCE
 *   expression is `acc += (double) v * (double) w`, which clang +
 *   `-fopenmp-simd` lowers to NEON `fmla.2d` (interleave-4) with
 *   reduction-tree merge.  Other branches (masked, non-contig)
 *   stay identical to _EX.
 *
 *   Measured:
 *     wsum  f64 N=1M: 908 us -> ~150 us   (= the expected 50-60 GB/s)
 *     wmean f64 N=1M: 1212 us -> ~150 us  (same path + 1 extra acc)
 */
#define CA_SLAB_REDUCE_ARRAY_T_PLUS_EX(T, T_W, st, p, m, st_w, p_w, acc,     \
                                       INIT, REDUCE, masked_cnt) do {        \
    typedef T_W __ca_u_T_W CA_UNALIGNED;                                     \
    typedef T __ca_u_T CA_UNALIGNED;                                         \
    (acc) = (INIT);                                                          \
    int8_t    __sraK       = (st).slab_ndim;                                 \
    int8_t    __sraOuterK  = __sraK - 1;                                     \
    ca_size_t __sraInnerN  = (st).slab_dims[__sraK - 1];                     \
    ca_size_t __sraInnerS  = (st).slab_strides[__sraK - 1];                  \
    ca_size_t __sraInnerWS = (st_w).slab_strides[__sraK - 1];                \
    ca_size_t __sraInnerMS = (st).slab_mask_strides[__sraK - 1];             \
    int       __sraContig  = (__sraInnerS  == (ca_size_t) sizeof(T));        \
    int       __sraContigW = (__sraInnerWS == (ca_size_t) sizeof(T_W));      \
    int       __sraMaskU   = (__sraInnerMS == 1);                            \
    ca_size_t __sraOC      = 1;                                              \
    for ( int8_t __sak = 0; __sak < __sraOuterK; __sak++ )                   \
      __sraOC *= (st).slab_dims[__sak];                                      \
    /* fold all slab axes into one flat loop when the slab is row-major      \
       contiguous (ca_slab_is_flat) */                                       \
    if ( ca_slab_is_flat(&(st), (st).slab_strides, sizeof(T), (m) != NULL)   \
         && ca_slab_strides_are_flat(&(st), (st_w).slab_strides, sizeof(T_W)) ) { \
      __sraInnerN = (st).slab_elements;                                      \
      __sraOC     = 1;                                                       \
    }                                                                        \
    ca_size_t __sraIdx[CA_RANK_MAX] = { 0 };                                 \
    ca_size_t idx          = 0;                                              \
    for ( ca_size_t __sao = 0; __sao < __sraOC; __sao++ ) {                  \
      ca_size_t __sraDoff = 0, __sraWoff = 0, __sraMoff = 0;                 \
      for ( int8_t __sak = 0; __sak < __sraOuterK; __sak++ ) {               \
        __sraDoff += __sraIdx[__sak] * (st).slab_strides[__sak];             \
        __sraWoff += __sraIdx[__sak] * (st_w).slab_strides[__sak];           \
        __sraMoff += __sraIdx[__sak] * (st).slab_mask_strides[__sak];        \
      }                                                                      \
      const char *__sraQ  = (const char *)(p)   + __sraDoff;                 \
      const char *__sraWQ = (const char *)(p_w) + __sraWoff;                 \
      if ( (m) == NULL ) {                                                   \
        if ( __sraContig && __sraContigW ) {                                 \
          const __ca_u_T   *__sraSrc = (const __ca_u_T *) __sraQ;                        \
          const __ca_u_T_W *__sraWgt = (const __ca_u_T_W *) __sraWQ;                       \
          _CA_SIMD_PLUS(acc)                                                 \
          for ( ca_size_t __saj = 0; __saj < __sraInnerN; __saj++ ) {        \
            T   v = __sraSrc[__saj];                                         \
            T_W w = __sraWgt[__saj];                                         \
            REDUCE;                                                          \
            idx++;                                                           \
          }                                                                  \
        } else {                                                             \
          for ( ca_size_t __saj = 0; __saj < __sraInnerN; __saj++ ) {        \
            T   v = *(const __ca_u_T *)(__sraQ  + __saj * __sraInnerS);           \
            T_W w = *(const __ca_u_T_W *)(__sraWQ + __saj * __sraInnerWS);          \
            REDUCE;                                                          \
            idx++;                                                           \
          }                                                                  \
        }                                                                    \
      } else {                                                               \
        const boolean8_t *__sraMM = (const boolean8_t *)(m) + __sraMoff;     \
        if ( __sraContig && __sraContigW && __sraMaskU ) {                   \
          const __ca_u_T   *__sraSrc = (const __ca_u_T *) __sraQ;                        \
          const __ca_u_T_W *__sraWgt = (const __ca_u_T_W *) __sraWQ;                       \
          for ( ca_size_t __saj = 0; __saj < __sraInnerN; __saj++ ) {        \
            if ( ! __sraMM[__saj] ) {                                        \
              T   v = __sraSrc[__saj];                                       \
              T_W w = __sraWgt[__saj];                                       \
              REDUCE;                                                        \
            } else {                                                         \
              (masked_cnt)++;                                                \
            }                                                                \
            idx++;                                                           \
          }                                                                  \
        } else {                                                             \
          for ( ca_size_t __saj = 0; __saj < __sraInnerN; __saj++ ) {        \
            if ( ! __sraMM[__saj * __sraInnerMS] ) {                         \
              T   v = *(const __ca_u_T *)(__sraQ  + __saj * __sraInnerS);         \
              T_W w = *(const __ca_u_T_W *)(__sraWQ + __saj * __sraInnerWS);        \
              REDUCE;                                                        \
            } else {                                                         \
              (masked_cnt)++;                                                \
            }                                                                \
            idx++;                                                           \
          }                                                                  \
        }                                                                    \
      }                                                                      \
      for ( int8_t __sak = __sraOuterK - 1; __sak >= 0; __sak-- ) {           \
        if ( ++__sraIdx[__sak] < (st).slab_dims[__sak] ) break;               \
        __sraIdx[__sak] = 0;                                                  \
      }                                                                      \
    }                                                                        \
    (void) idx;                                                              \
  } while (0)

/* CA_SLAB_MAP_T(T_IN, T_OUT, ...): generic per-cell transform from
   input slab to output slab, walking both in lockstep.  T_IN is the
   input element load type, T_OUT is the output element store type.
   Same outer K-1 carry + innermost SIMD inner shape as
   CA_SLAB_REDUCE_T, with contig hoist on both sides.

   Author-supplied:
     - T_IN / T_OUT: element C types (load / store).
     - MAP_EXPR:     statement binding `r` (T_OUT, output lvalue)
                     given `v` (T_IN, current input element).
                     Example: `r = sqrt(v)`, `r = (T_OUT)(v * v + 1)`.

   Engine-supplied:
     - st_in / p_in:   input  ca_iter_state + slab data ptr.
     - st_out / p_out: output ca_iter_state + slab data ptr.

   Both states must share slab geometry (= same slab_ndim and slab_dims),
   typically by initialising both with the same policy + axes on
   shape-equal CArrays.  Mask handling is **not** done by this macro —
   if your input is masked, see §8 Mask handling in
   docs/authoring/HOW_TO_WRITE_KERNEL.md.  Caller is responsible for invoking
   ca_iter_state_sync_slab on the output state after each slab. */
#define CA_SLAB_MAP_T(T_IN, T_OUT, st_in, p_in, st_out, p_out, MAP_EXPR) do { \
    typedef T_OUT __ca_u_T_OUT CA_UNALIGNED;                                 \
    typedef T_IN __ca_u_T_IN CA_UNALIGNED;                                   \
    int8_t    __mK       = (st_in).slab_ndim;                                \
    int8_t    __mOuterK  = __mK - 1;                                         \
    ca_size_t __mInN     = (st_in).slab_dims[__mK - 1];                      \
    ca_size_t __mInS     = (st_in).slab_strides[__mK - 1];                   \
    ca_size_t __mOutS    = (st_out).slab_strides[__mK - 1];                  \
    int       __mIContig = (__mInS  == (ca_size_t) sizeof(T_IN));            \
    int       __mOContig = (__mOutS == (ca_size_t) sizeof(T_OUT));           \
    ca_size_t __mOC      = 1;                                                \
    for ( int8_t __mk = 0; __mk < __mOuterK; __mk++ )                        \
      __mOC *= (st_in).slab_dims[__mk];                                      \
    ca_size_t __mIdx[CA_RANK_MAX] = { 0 };                                   \
    for ( ca_size_t __mo = 0; __mo < __mOC; __mo++ ) {                       \
      ca_size_t __mIOff = 0, __mOOff = 0;                                    \
      for ( int8_t __mk = 0; __mk < __mOuterK; __mk++ ) {                    \
        __mIOff += __mIdx[__mk] * (st_in).slab_strides[__mk];                \
        __mOOff += __mIdx[__mk] * (st_out).slab_strides[__mk];               \
      }                                                                      \
      const char *__mQi = (const char *)(p_in)  + __mIOff;                   \
      char       *__mQo = (char *)      (p_out) + __mOOff;                   \
      if ( __mIContig && __mOContig ) {                                      \
        const __ca_u_T_IN  *__mSi = (const __ca_u_T_IN *) __mQi;                          \
        __ca_u_T_OUT       *__mSo = (__ca_u_T_OUT *)       __mQo;                          \
        for ( ca_size_t __mj = 0; __mj < __mInN; __mj++ ) {                  \
          T_IN  v = __mSi[__mj];                                             \
          T_OUT r;                                                           \
          MAP_EXPR;                                                          \
          __mSo[__mj] = r;                                                   \
        }                                                                    \
      } else {                                                               \
        for ( ca_size_t __mj = 0; __mj < __mInN; __mj++ ) {                  \
          T_IN  v = *(const __ca_u_T_IN *)(__mQi + __mj * __mInS);                  \
          T_OUT r;                                                           \
          MAP_EXPR;                                                          \
          *(__ca_u_T_OUT *)(__mQo + __mj * __mOutS) = r;                            \
        }                                                                    \
      }                                                                      \
      for ( int8_t __mk = __mOuterK - 1; __mk >= 0; __mk-- ) {               \
        if ( ++__mIdx[__mk] < (st_in).slab_dims[__mk] ) break;               \
        __mIdx[__mk] = 0;                                                    \
      }                                                                      \
    }                                                                        \
  } while (0)

/* CA_SLAB_SCAN_T(T_LOAD, T_OUT, ...): cumulative / prefix-scan walk
   that combines a reduction (running accumulator) with a map (per-cell
   output write).  Walks input and output slabs in lockstep; the
   accumulator `acc` is reset to INIT at the start of each macro call
   (= once per outer next_slab_axes iteration, so per "fiber" along the
   scan axis).

   Author-supplied:
     - T_LOAD / T_OUT: input load type / output store type.
     - INIT:           initial value for `acc` (e.g., "0", "1",
                       "T_LIMIT_HI" -- but the latter is resolved by
                       the generator, not the macro itself).
     - STEP:           statement binding `v` (input element, T_LOAD),
                       `r` (output lvalue, T_OUT), and `acc` (running
                       accumulator, T_OUT).  Example:
                         cumsum:  `acc += v; r = acc`
                         cummax:  `if (v > acc) acc = v; r = acc`
                         cumcount: `(void) v; r = ++acc`

   Engine-supplied:
     - st_in / p_in / m_in:   input  ca_iter_state + slab + mask.
     - st_out / p_out:        output ca_iter_state + slab pointer.

   Mask semantics: when m_in != NULL, masked input cells skip the STEP
   (acc preserved) and write the *current* `acc` to the output, so the
   output at a masked position is the running aggregate up to, and
   excluding, this cell.  The
   "write acc, not 0" choice keeps the output value continuous for the
   common scan semantics (sum / count / product / max / min) and avoids
   silent breaks of "running aggregate" downstream.  Output mask
   propagation is NOT done here -- if needed, the caller writes to
   op_mask separately.

   For the common 1-axis scan case (the only one the generator emits),
   slab_ndim is 1 so the macro's outer K-1 carry collapses to a single
   inner walk.  K-D slab support follows the same row-major shape as
   CA_SLAB_REDUCE_T / CA_SLAB_MAP_T. */
#define CA_SLAB_SCAN_T(T_LOAD, T_OUT, st_in, p_in, m_in,                      \
                       st_out, p_out, INIT, STEP) do {                        \
    typedef T_LOAD __ca_u_T_LOAD CA_UNALIGNED;                               \
    typedef T_OUT __ca_u_T_OUT CA_UNALIGNED;                                 \
    T_OUT     acc          = (INIT);                                          \
    int8_t    __ssK        = (st_in).slab_ndim;                               \
    int8_t    __ssOuterK   = __ssK - 1;                                       \
    ca_size_t __ssInnerN   = (st_in).slab_dims[__ssK - 1];                    \
    ca_size_t __ssInS      = (st_in).slab_strides[__ssK - 1];                 \
    ca_size_t __ssOutS     = (st_out).slab_strides[__ssK - 1];                \
    ca_size_t __ssInMS     = (st_in).slab_mask_strides[__ssK - 1];            \
    int       __ssIContig  = (__ssInS  == (ca_size_t) sizeof(T_LOAD));        \
    int       __ssOContig  = (__ssOutS == (ca_size_t) sizeof(T_OUT));         \
    int       __ssMaskU    = (__ssInMS == 1);                                 \
    ca_size_t __ssOC       = 1;                                               \
    for ( int8_t __sk = 0; __sk < __ssOuterK; __sk++ )                        \
      __ssOC *= (st_in).slab_dims[__sk];                                      \
    ca_size_t __ssIdx[CA_RANK_MAX] = { 0 };                                   \
    for ( ca_size_t __so = 0; __so < __ssOC; __so++ ) {                       \
      ca_size_t __ssDoff = 0, __ssOOff = 0, __ssMoff = 0;                     \
      for ( int8_t __sk = 0; __sk < __ssOuterK; __sk++ ) {                    \
        __ssDoff += __ssIdx[__sk] * (st_in).slab_strides[__sk];               \
        __ssOOff += __ssIdx[__sk] * (st_out).slab_strides[__sk];              \
        __ssMoff += __ssIdx[__sk] * (st_in).slab_mask_strides[__sk];          \
      }                                                                       \
      const char *__ssQi = (const char *)(p_in)  + __ssDoff;                  \
      char       *__ssQo = (char *)      (p_out) + __ssOOff;                  \
      if ( (m_in) == NULL ) {                                                 \
        if ( __ssIContig && __ssOContig ) {                                   \
          const __ca_u_T_LOAD *__ssSi = (const __ca_u_T_LOAD *) __ssQi;                     \
          __ca_u_T_OUT *__ssSo = (__ca_u_T_OUT *) __ssQo;                                   \
          for ( ca_size_t __sj = 0; __sj < __ssInnerN; __sj++ ) {              \
            T_LOAD v = __ssSi[__sj];                                          \
            T_OUT  r;                                                         \
            STEP;                                                             \
            __ssSo[__sj] = r;                                                 \
          }                                                                   \
        } else {                                                              \
          for ( ca_size_t __sj = 0; __sj < __ssInnerN; __sj++ ) {              \
            T_LOAD v = *(const __ca_u_T_LOAD *)(__ssQi + __sj * __ssInS);            \
            T_OUT  r;                                                         \
            STEP;                                                             \
            *(__ca_u_T_OUT *)(__ssQo + __sj * __ssOutS) = r;                         \
          }                                                                   \
        }                                                                     \
      } else {                                                                \
        const boolean8_t *__ssMM = (const boolean8_t *)(m_in) + __ssMoff;     \
        for ( ca_size_t __sj = 0; __sj < __ssInnerN; __sj++ ) {                \
          T_OUT r;                                                            \
          if ( ! __ssMM[__ssMaskU ? __sj : __sj * __ssInMS] ) {               \
            T_LOAD v = __ssIContig                                            \
              ? ((const __ca_u_T_LOAD *) __ssQi)[__sj]                               \
              : *(const __ca_u_T_LOAD *)(__ssQi + __sj * __ssInS);                   \
            STEP;                                                             \
          } else {                                                            \
            r = acc;   /* masked: write current running aggregate (legacy parity) */ \
          }                                                                   \
          if ( __ssOContig )                                                  \
            ((__ca_u_T_OUT *) __ssQo)[__sj] = r;                                     \
          else                                                                \
            *(__ca_u_T_OUT *)(__ssQo + __sj * __ssOutS) = r;                         \
        }                                                                     \
      }                                                                       \
      for ( int8_t __sk = __ssOuterK - 1; __sk >= 0; __sk-- ) {                \
        if ( ++__ssIdx[__sk] < (st_in).slab_dims[__sk] ) break;                \
        __ssIdx[__sk] = 0;                                                    \
      }                                                                       \
    }                                                                         \
  } while (0)

/* CA_SLAB_SCAN_TA(T_LOAD, T_OUT, T_ACC, ...): variant of CA_SLAB_SCAN_T
   that decouples the accumulator type T_ACC from the output type T_OUT
   and additionally exposes a `first` flag to STEP marking the first
   live (unmasked) cell of each fiber.

   Use case: "adjacent-compare" scans like uniq_scan, where the
   accumulator holds the last seen INPUT value (T_LOAD) while the output
   is a per-cell boolean flag (T_OUT = boolean8_t).  STEP can branch on
   `first` to special-case the first unmasked cell of each fiber.

   STEP sees: v (T_LOAD, current input), r (T_OUT lvalue, output), acc
   (T_ACC, running accumulator), first (int, 1 if this is the first
   unmasked cell of this fiber else 0).

   Masked input cells skip STEP entirely and write r = 0 to the output
   (a neutral value safe for downstream `mask |= r` scatter).  The
   accumulator is preserved across masked cells so STEP sees a coherent
   "last live value" trail.  */
#define CA_SLAB_SCAN_TA(T_LOAD, T_OUT, T_ACC, st_in, p_in, m_in,              \
                        st_out, p_out, INIT, STEP) do {                       \
    typedef T_LOAD __ca_u_T_LOAD CA_UNALIGNED;                               \
    typedef T_OUT __ca_u_T_OUT CA_UNALIGNED;                                 \
    T_ACC     acc          = (INIT);                                          \
    int8_t    __ssK        = (st_in).slab_ndim;                               \
    int8_t    __ssOuterK   = __ssK - 1;                                       \
    ca_size_t __ssInnerN   = (st_in).slab_dims[__ssK - 1];                    \
    ca_size_t __ssInS      = (st_in).slab_strides[__ssK - 1];                 \
    ca_size_t __ssOutS     = (st_out).slab_strides[__ssK - 1];                \
    ca_size_t __ssInMS     = (st_in).slab_mask_strides[__ssK - 1];            \
    int       __ssIContig  = (__ssInS  == (ca_size_t) sizeof(T_LOAD));        \
    int       __ssOContig  = (__ssOutS == (ca_size_t) sizeof(T_OUT));         \
    int       __ssMaskU    = (__ssInMS == 1);                                 \
    ca_size_t __ssOC       = 1;                                               \
    for ( int8_t __sk = 0; __sk < __ssOuterK; __sk++ )                        \
      __ssOC *= (st_in).slab_dims[__sk];                                      \
    ca_size_t __ssIdx[CA_RANK_MAX] = { 0 };                                   \
    for ( ca_size_t __so = 0; __so < __ssOC; __so++ ) {                       \
      ca_size_t __ssDoff = 0, __ssOOff = 0, __ssMoff = 0;                     \
      for ( int8_t __sk = 0; __sk < __ssOuterK; __sk++ ) {                    \
        __ssDoff += __ssIdx[__sk] * (st_in).slab_strides[__sk];               \
        __ssOOff += __ssIdx[__sk] * (st_out).slab_strides[__sk];              \
        __ssMoff += __ssIdx[__sk] * (st_in).slab_mask_strides[__sk];          \
      }                                                                       \
      const char *__ssQi = (const char *)(p_in)  + __ssDoff;                  \
      char       *__ssQo = (char *)      (p_out) + __ssOOff;                  \
      int __ssFirst = 1;                                                      \
      if ( (m_in) == NULL ) {                                                 \
        for ( ca_size_t __sj = 0; __sj < __ssInnerN; __sj++ ) {               \
          T_LOAD v = __ssIContig                                              \
            ? ((const __ca_u_T_LOAD *) __ssQi)[__sj]                                 \
            : *(const __ca_u_T_LOAD *)(__ssQi + __sj * __ssInS);                     \
          T_OUT  r;                                                           \
          int first = __ssFirst;                                              \
          STEP;                                                               \
          __ssFirst = 0;                                                      \
          if ( __ssOContig )                                                  \
            ((__ca_u_T_OUT *) __ssQo)[__sj] = r;                                     \
          else                                                                \
            *(__ca_u_T_OUT *)(__ssQo + __sj * __ssOutS) = r;                         \
        }                                                                     \
      } else {                                                                \
        const boolean8_t *__ssMM = (const boolean8_t *)(m_in) + __ssMoff;     \
        for ( ca_size_t __sj = 0; __sj < __ssInnerN; __sj++ ) {               \
          T_OUT r;                                                            \
          if ( ! __ssMM[__ssMaskU ? __sj : __sj * __ssInMS] ) {               \
            T_LOAD v = __ssIContig                                            \
              ? ((const __ca_u_T_LOAD *) __ssQi)[__sj]                               \
              : *(const __ca_u_T_LOAD *)(__ssQi + __sj * __ssInS);                   \
            int first = __ssFirst;                                            \
            STEP;                                                             \
            __ssFirst = 0;                                                    \
          } else {                                                            \
            r = (T_OUT) 0;   /* masked: neutral output for downstream OR */   \
          }                                                                   \
          if ( __ssOContig )                                                  \
            ((__ca_u_T_OUT *) __ssQo)[__sj] = r;                                     \
          else                                                                \
            *(__ca_u_T_OUT *)(__ssQo + __sj * __ssOutS) = r;                         \
        }                                                                     \
      }                                                                       \
      for ( int8_t __sk = __ssOuterK - 1; __sk >= 0; __sk-- ) {                \
        if ( ++__ssIdx[__sk] < (st_in).slab_dims[__sk] ) break;                \
        __ssIdx[__sk] = 0;                                                    \
      }                                                                       \
    }                                                                         \
  } while (0)

#endif /* CA_KERNEL_ITERATOR_H */
