/* ---------------------------------------------------------------------------

  carray_internal.h -- carray's own declarations, for carray's own
  translation units only.

  carray.h is what an extension gets from `#include "carray.h"`, so
  everything it declares is a contract.  The declarations carray's own
  sources use besides those -- the structs, tags and classes of its views,
  the bodies of its Ruby methods, the parts its operation slots are built
  from -- are here instead.

  carray.h includes this header at its end, after carray_math_kernel.h
  and ca_kernel_iterator.h, when CARRAY_BUILD is defined, which it is for
  every source of carray, so those sources get these declarations from
  `#include "carray.h"`.  This header relies on everything carray.h
  declares, ca_iter_state included, and does not include carray.h
  itself.  An extension is built without CARRAY_BUILD and never reads it.

  It includes carray's other internal headers for the kernel iterator:
  ca_axis_descriptor.h (the per-axis descriptors; ca_kernel_iterator.h
  has already included it for the engine's fields of ca_iter_state),
  ca_iter_substrate.h and ca_kernel_iterator_internal.h.  Its Face section
  includes ca_obj_face.h for the hook types that section uses.

  This header carries no contract: anything in it may change or go away
  in any release, 3.x patch releases included.  It is not installed (see
  ext/extconf.rb $INSTALLFILES).  It ships in the gem's ext/ directory only
  because carray is built from it there; an extension that puts that
  directory on its include path must still not include it.

  Some internal clusters keep their own non-installed header rather than
  folding in (ca_sort_kernels.h, ca_op_powi.h, ca_composite_dispatch.h);
  what matters is only that they stay out of the installed headers.

---------------------------------------------------------------------------- */

#ifndef CARRAY_INTERNAL_H
#define CARRAY_INTERNAL_H

#include "ruby/thread_native.h"   /* rb_nativethread_lock_t */
#include <math.h>     /* isnan, for CA_OBJ_ISNAN */

/* ---- Cell types, limits, flag bits and enums ------------------------- */

/* Enumerator::ArithmeticSequence, cached for carray's index parsing.  An
   extension looks the class up with rb_const_get. */
#ifdef HAVE_RB_ARITHMETIC_SEQUENCE_EXTRACT
extern VALUE rb_cArithSeq;
#endif

/* The unaligned cell types carray's own kernels use, one for each cell
   type.  An extension declares its own with CA_UNALIGNED. */
typedef boolean8_t ca_u_boolean8_t;
typedef int8_t     ca_u_int8_t;
typedef uint8_t    ca_u_uint8_t;
typedef int16_t    ca_u_int16_t    CA_UNALIGNED;
typedef uint16_t   ca_u_uint16_t   CA_UNALIGNED;
typedef int32_t    ca_u_int32_t    CA_UNALIGNED;
typedef uint32_t   ca_u_uint32_t   CA_UNALIGNED;
typedef int64_t    ca_u_int64_t    CA_UNALIGNED;
typedef uint64_t   ca_u_uint64_t   CA_UNALIGNED;
typedef float32_t  ca_u_float32_t  CA_UNALIGNED;
typedef float64_t  ca_u_float64_t  CA_UNALIGNED;
typedef cmplx64_t  ca_u_cmplx64_t  CA_UNALIGNED;
typedef cmplx128_t ca_u_cmplx128_t CA_UNALIGNED;
typedef VALUE      ca_u_VALUE      CA_UNALIGNED;

typedef ca_u_float32_t ca_u_float;
typedef ca_u_float64_t ca_u_double;

/* CA_U(float64_t) is ca_u_float64_t (and CA_U(double) ca_u_double): for a
   macro that takes the cell type. */
#define CA_U(type) ca_u_##type

/* The limit on a view's attach count, and an optimizer hint, both for
   carray's own sources. */
#define CA_ATTACH_MAX    0x80000000

/* Assert an invariant to the optimizer (zero runtime cost).  Used to teach
   GCC's value-range propagation facts it cannot derive itself -- chiefly
   `ndim <= CA_RANK_MAX`, which bounds loops and allocations over fixed
   [CA_RANK_MAX] stack arrays.  Without this, GCC (11.x) emits false-positive
   -Wstringop-overflow / -Wmaybe-uninitialized / -Walloc-size-larger-than on
   those loops because `int8_t ndim` ranges up to 127 as far as it can see.
   The asserted conditions are hard invariants (CA_CHECK_RANK enforces them at
   array creation); a violation is genuinely unreachable. */
#if defined(__GNUC__) || defined(__clang__)
# define CA_ASSUME(cond)  do { if ( !(cond) ) __builtin_unreachable(); } while (0)
#else
# define CA_ASSUME(cond)  ((void)0)
#endif

/* CALazyMarker.  A marker layers "read this as the leaf of a lazy chain"
   over storage that is identical to its parent's — the same premise as
   CA_FLAG_IS_FACE — so the two are asked about together wherever a
   storage-identical wrapper has to be seen through.  Kept as its own bit
   rather than folded into CA_FLAG_IS_FACE: ca_is_face is read in ~100
   places that mean the Face mechanism specifically.  The marker is carray's
   own; an extension does not test this bit. */
#define CA_FLAG_IS_LAZY_MARKER 1024

/* The values of ca_endian, the host's byte order, for carray's own sources.
   An extension that needs the byte order tests it itself. */
enum {
  CA_LITTLE_ENDIAN = 0,
  CA_BIG_ENDIAN = 1
};

/* The boundary rules of CAWindow and the axis descriptors, for carray's own
   views. */
enum {
  CA_BOUNDS_RUBY = 1,
  CA_BOUNDS_STRICT,
  CA_BOUNDS_NEAREST,
  CA_BOUNDS_PERIODIC,
  CA_BOUNDS_REFLECT,
  CA_BOUNDS_FILL,
  CA_BOUNDS_MASK,
}; /* CA_BOUNDS_TYPE for CAWindow */

/* Per-axis descriptor framework: types, producer interface, and common
   attach engine.  ca_kernel_iterator.h has already included it, for the
   engine's fields of ca_iter_state. */
#include "ca_axis_descriptor.h"

/* ---- The entity's operation slots and the structs of carray's views ---- */

/* The entity's operation slots.  An extension starts its own table from a
   copy of the entity's, ca_operation_table_copy(CA_OBJ_ARRAY, ...), and
   replaces slots in it; it does not call these slots by name. */
void * ca_array_func_clone        (void *ap);
void   ca_array_func_allocate     (void *ap);
void   ca_array_func_attach       (void *ap);
void   ca_array_func_sync         (void *ap);
void   ca_array_func_detach       (void *ap);
void   ca_array_func_xfer_index   (void *ap, ca_size_t *idx, void *data, int dir);
void   ca_array_func_xfer_addrs   (void *ap, ca_size_t n, ca_size_t *addrs,
                                   void *data, int dir);
void   ca_array_func_xfer_all     (void *ap, void *data, int dir);
void   ca_array_func_fill_data    (void *ap, void *val);
void   ca_array_func_create_mask  (void *ap);

/* The struct of CScalar; an extension makes one with rb_cscalar_new and
   reads it as a CArray. */
typedef struct {
  CA_ARRAY_HEADER
  ca_size_t  _dim;
} CScalar;

/* CABlock: CAStride prefix + native-spec tail.
   The tail (offset, start, step, count, size0) describes the block in the
   parent's terms and serves:
     - the Ruby accessors #offset, #start, #step and #size0
     - #idx2addr0 / #addr2addr0
   Code that changes `start[]` must recompute base_offset
   (ca_block_sync_base_offset) to keep the CAStride prefix consistent:
   the transfer slots, taken from CAStride, read only the prefix. */
typedef struct {
  CA_ARRAY_HEADER
  CArray   *parent;
  uint32_t  attach;
  uint8_t   nosync;
  /* --- CAStride prefix continues --- */
  ca_size_t  *strides;
  ca_size_t   base_offset;
  /* --- CABlock tail (native spec) --- */
  ca_size_t   offset;
  ca_size_t  *start;
  ca_size_t  *step;
  ca_size_t  *count;
  ca_size_t  *size0;
} CABlock;

/* The structs of the views carray itself defines.  An extension does not
   define a view of these kinds or read their tails, so only sources built
   with carray see them. */
typedef struct {
  CA_ARRAY_HEADER
  CArray   *parent;
  uint32_t  attach;
  uint8_t   nosync;
  /* ---------- */
  uint8_t   *bounds;       /* [ndim] per-axis policy.  Per-axis so that
                              CAShift (per-axis roll[]) can be expressed as
                              a CAWindow specialisation. */
  ca_size_t  *start;
  ca_size_t  *count;
  ca_size_t  *size0;
  char     *fill;
  /* Embed model: the window as one alias rectangle inside the parent plus
     its fill complement.  Computed by ca_window_recompute_embed when the
     window is set up.  Attach and sync use it to copy the rectangle and
     fill the rest with no per-element bound check. */
  ca_size_t  *embed_parent_start;   /* [ndim] parent-side alias rectangle start */
  ca_size_t  *embed_count;          /* [ndim] alias rectangle size per axis */
  ca_size_t  *embed_output_offset;  /* [ndim] output-side alias rectangle start */
  uint8_t     embed_is_empty;       /* 1 = fully out of parent, alias is empty */
  uint8_t     embed_covers_all;     /* 1 = interior-only, fill is unused */
  uint8_t     embed_eligible;       /* 1 = all bounds in {FILL, MASK}, attach
                                       takes the embed fast path.  Other
                                       policies (PERIODIC/REFLECT/...) fall
                                       back to the ca_axis_dispatch_* engine. */
  uint8_t     embed_alias_eligible; /* 1 = direct ca_attach(window) can alias
                                       to parent->ptr without copy.
                                       Condition: embed_eligible
                                       + embed_covers_all + inner axes full
                                       (count[k] == parent->dim[k] && start[k]
                                       == 0 for k >= 1).  Embedded region
                                       must be contig in parent storage. */
  /* A window over a parent that has no mask: the all-false mask its own
     mask reads instead, so that masking the out-of-bounds cells gives the
     parent no mask.  Owned by this window; NULL otherwise. */
  CArray     *mask_standin;
  /* On the mask of a window: the window whose mask it is, which holds the
     stand-in and the parent whose mask replaces it.  NULL otherwise. */
  CArray     *mask_owner;
} CAWindow;                /* 56 + 16*(ndim) + 1*(bytes) + 1*ndim + 24*ndim (bytes) */

/* CAShift is a pure typedef of CAWindow.  CAShift construction maps (shift[], roll[], fill,
   fill_mask) onto CAWindow's (start = -shift, count = parent->dim,
   bounds = roll ? PERIODIC : (fill_mask ? MASK : FILL), fill).  The
   two views share the operation table (ca_window_func); only obj_type
   differs (CA_OBJ_SHIFT vs CA_OBJ_WINDOW) to preserve user-facing class
   distinction. */
typedef CAWindow CAShift;

/* CATile: N-region expansion view (tiled repetition of the parent).
   Output shape = parent.dim * reps per axis; total tiles = product(reps).
   Each tile is a full-parent alias at output offset
   (i_0 * parent.dim[0], i_1 * parent.dim[1], ...).  Attach iterates
   total_tiles regions, calling ca_composite_region_gather for each.

   CARoll is a typedef of CATile, as CAShift is of CAWindow: the C struct
   layout is shared, and CARoll reads `reps[]` as its per-axis shift.  Its
   operation table is a copy of CATile's with the slots that depend on
   the shift overridden (ext/ca_obj_roll.c). */
typedef struct {
  CA_ARRAY_HEADER
  CArray   *parent;
  uint32_t  attach;
  uint8_t   nosync;
  /* ---------- */
  ca_size_t  *reps;        /* [ndim] number of tiles per axis.
                              Total tiles = product(reps).
                              dim[k] = parent->dim[k] * reps[k]. */
} CATile;                /* 56 + 8*(ndim) (bytes) */

typedef CATile CARoll;   /* same layout as CATile, its own obj_type
                            CA_OBJ_ROLL (ext/ca_obj_roll.c) */

/* CAStack: stack view of K uniform-shape parents.  The K axis sits at
   k_axis in the view's shape (0 by default: shape = (K, *parent_shape));
   the other axes are the parents' own.
   - parents stored as Ruby Array @parents on the wrapper object (= GC
     anchor); C-side tail `parents[]` is alias pointer array.
   - CAView.parent points to parents[0] (= legacy compat for paths that
     deref ca->parent without CAStack awareness).
   - dim[k_axis] = n_parents; the other dims are parents[0]->dim in order. */
typedef struct {
  CA_ARRAY_HEADER
  CArray   *parent;        /* = parents[0] (legacy CAView field) */
  uint32_t  attach;
  uint8_t   nosync;
  /* ---- CAStack tail ---- */
  int32_t   n_parents;     /* K = axis-0 size */
  CArray  **parents;       /* ALLOC_N(CArray*, n_parents); aliases, not owned */
  int8_t    k_axis;        /* K axis insertion position in view shape, [0, parent_ndim].
                              0 = outer-axis stack (the default).
                              parent_ndim = K innermost.
                              Set by ca_stack_setup_with_axis / preserved on clone. */
  CArray  **mask_standins; /* NULL, or ALLOC_N(CArray*, n_parents) once the mask is
                              built: the all-false masks standing in for parents that
                              have none (owned, freed with the view) */
  CArray   *mask_owner;    /* on the mask of a CAStack: that CAStack, whose stand-ins
                              this mask reads until they give way to the parents'
                              own masks (ca_multi_parent_mask_refresh); else NULL */
} CAStack;

/* CAMeld (ragged concatenate view along an existing axis).  Unlike CAStack
   which introduces a new K axis, CAMeld welds K parents along one of their
   existing axes and may have uneven segment lengths there.
     shape[a]         = parents[0]->dim[a]      for a != meld_axis
     shape[meld_axis] = sum_k parents[k]->dim[meld_axis]
   All other axes must match across parents (uniform check at constructor).

   meld_axis may be any axis. */
typedef struct {
  CA_ARRAY_HEADER
  CArray   *parent;        /* = parents[0] (legacy CAView field) */
  uint32_t  attach;
  uint8_t   nosync;
  /* ---- CAMeld tail (n_parents / parents kept adjacent to header for
         CAMultiParent layout convention) ---- */
  int32_t   n_parents;     /* K = number of segments */
  CArray  **parents;       /* ALLOC_N(CArray*, K); aliases, not owned */
  int8_t    meld_axis;     /* existing axis being welded, [0, parent_ndim) */
  ca_size_t *seg_offset;   /* ALLOC_N(ca_size_t, K+1); prefix sum along meld_axis.
                              seg_offset[0]=0, seg_offset[k+1]=seg_offset[k]+parents[k]->dim[meld_axis],
                              seg_offset[K]=dim[meld_axis]. */
  CArray  **mask_standins; /* as CAStack's: stand-in masks this view owns, or NULL */
  CArray   *mask_owner;    /* as CAStack's */
} CAMeld;

/* Multi-parent view layout convention (CA_FLAG_MULTI_PARENTS).  A view that
   fans out to K parents must place `n_parents` + `parents[]` immediately after
   the CAView header (exactly as CAStack does) so generic routines that would
   otherwise walk a single ->parent can fold over all parents without knowing
   the concrete view type.  Cast `(CAMultiParent *) ca` only when the flag is
   set.  CAStack is the first conforming type (layout-checked in
   Init_ca_obj_stack via offsetof). */
typedef struct {
  CAView    header;        /* common view prefix (obj_type .. nosync) */
  int32_t   n_parents;
  CArray  **parents;
} CAMultiParent;

typedef struct {
  CA_ARRAY_HEADER
  CArray   *parent;
  uint32_t  attach;
  uint8_t   nosync;
  /* -------------*/
  CArray   *data;
  VALUE     self;
} CAObject;

/*
  CAObjectMask is an internal class used only as the mask array of a
  CAObject.  Its bits live in the CAObject's mask hooks (mask_copy_data,
  mask_fetch_addr, ...) when it has them, and in `cache` -- the mask
  buffer of the CAObject's internal data array -- always.  Like the mask
  of any view it is cold at rest: ptr is NULL, and every read and write
  goes through its slots to the hooks.  An attach publishes the cache in
  ptr, and `holds` counts the attaches not yet detached.
*/

typedef struct {
  CA_ARRAY_HEADER
  /* -------------*/
  VALUE     array;
  char     *cache;
  long      holds;
} CAObjectMask;

/* CARepeat: structurally identical to CAStride.
   The "repeat" axes are encoded as strides[k] == 0. */
typedef CAStride CARepeat;

/* 
   CAReduce is an internal class 
   used only in ca_obj_refer.c.
*/

typedef struct {
  CA_ARRAY_HEADER
  CArray   *parent;
  uint32_t  attach;
  uint8_t   nosync;
  /* ---- */
  ca_size_t   count;
  ca_size_t   offset;
} CAReduce;

/* ---- Tables, TypedData tags and classes ------------------------------ */

/* The host's byte order and the promotion tables behind ca_promote_type,
   for carray's own sources.  An extension asks ca_promote_type for the
   common data type of two. */
extern const int ca_endian;
extern const int ca_cast_table[CA_NTYPE][CA_NTYPE];
extern const int ca_cast_table2[CA_NTYPE][CA_NTYPE];

/* Symbol cache for data_type code → Symbol lookup.  Initialized in
   Init_carray_class.  Indexed by data_type code (0 = CA_FIXLEN ...
   CA_NTYPE-1 = CA_OBJECT).  An extension converts with
   rb_ca_data_type_to_sym. */
extern ID ca_data_type_sym[CA_NTYPE];

/* ca_func[] is indexed with sizeof(ca_operation_function_t) as its
   stride, which grows when a slot is added, so only sources built with
   carray see it.  An extension installs its table with
   ca_install_obj_type and keeps its own copy. */
extern ca_operation_function_t ca_func[CA_OBJ_TYPE_MAX];
/* The count of installed obj_types; an extension keeps the number
   ca_install_obj_type returns. */
extern int ca_obj_num;

/* The tags of the views carray itself defines.  An extension takes any
   array through carray_data_type (GetCArray) and derives its own tags
   from the ones carray.h declares, so these are seen only by sources built with
   carray. */
extern const rb_data_type_t cawrap_data_type;
extern const rb_data_type_t cscalar_data_type;
extern const rb_data_type_t cabitarray_data_type;
extern const rb_data_type_t cabitfield_data_type;
extern const rb_data_type_t cablock_data_type;
extern const rb_data_type_t cafake_data_type;
extern const rb_data_type_t cabyteswap_data_type;
extern const rb_data_type_t cagrid_data_type;
extern const rb_data_type_t caobject_data_type;
extern const rb_data_type_t careduce_data_type;
extern const rb_data_type_t carefer_data_type;
extern const rb_data_type_t caselect_data_type;
extern const rb_data_type_t cashift_data_type;
extern const rb_data_type_t cawindow_data_type;

extern const rb_data_type_t cablock_mask_data_type;
extern const rb_data_type_t cagrid_mask_data_type;
extern const rb_data_type_t careduce_mask_data_type;
extern const rb_data_type_t carefer_mask_data_type;
extern const rb_data_type_t caselect_mask_data_type;
extern const rb_data_type_t cashift_mask_data_type;
extern const rb_data_type_t cawindow_mask_data_type;

/* The classes of the views and iterators carray itself defines.  An
   extension tests an array with rb_obj_is_kind_of against the classes
   carray.h declares and does not need these. */
extern VALUE rb_cCScalar;
extern VALUE rb_cCAWrap;
extern VALUE rb_cCARefer;
extern VALUE rb_cCABlock;
extern VALUE rb_cCAField;
extern VALUE rb_cCAByteSwap;
extern VALUE rb_cCAStrideMask;
extern VALUE rb_cCASelect;
extern VALUE rb_cCAObject;
extern VALUE rb_cCARepeat;
extern VALUE rb_cCAIterator;

extern VALUE rb_cCAReferMask;
extern VALUE rb_cCABlockMask;
extern VALUE rb_cCAFieldMask;
extern VALUE rb_cCASelectMask;
extern VALUE rb_cCAObjectMask;
extern VALUE rb_cCARepeatMask;

/* The CAMath module, for carray's own sources.  An extension looks it up
   with rb_const_get(rb_cObject, rb_intern("CAMath")). */
extern VALUE rb_mCAMath;

/* ---- The cast loop's parsers and index parsing ----------------------- */

/* Mask-aware object->numeric parsers: return 1 with *out set on success, or
   0 (no value; caller masks the cell) on parse failure.  Used by the
   object->int/float cast loop so an unparseable cell becomes UNDEF instead
   of a silent 0.0 (float) or a raise (int).  An Integer wider than the C
   type gives its low bytes (two's complement), as a narrowing C cast does;
   these parsers do not raise.  See ext/carray_cast.c.  They are parts of
   carray's cast loop; an extension converts an object array with
   rb_ca_to_type. */
int   ca_obj2dbl_ok   (VALUE v, double *out);
int   ca_obj2cmplx_ok (VALUE v, double complex *out);
int   rb_obj2long_ok  (VALUE v, long *out);
int   rb_obj2ulong_ok (VALUE v, unsigned long *out);
int   rb_obj2ll_ok    (VALUE v, long long *out);
int   rb_obj2ull_ok   (VALUE v, unsigned long long *out);

/* index parsing (carray's own; not part of the extension surface) */


enum {
  CA_REG_NONE,
  CA_REG_ALL,
  CA_REG_ADDRESS,
  CA_REG_FLATTEN,
  CA_REG_ADDRESS_COMPLEX,
  CA_REG_POINT,
  CA_REG_BLOCK,
  CA_REG_SELECT,
  CA_REG_ITERATOR,
  CA_REG_REPEAT,
  CA_REG_GRID,
  CA_REG_ADDRESS_ARRAY,
  CA_REG_METHOD_CALL,
  CA_REG_MEMBER,
  CA_REG_ATTRIBUTE,
}; /* CA_REGION_TYPE */

enum {
  CA_IDX_SCALAR,
  CA_IDX_ALL,
  CA_IDX_BLOCK,
  CA_IDX_SYMBOL
}; /* CA_INDEX_TYPE */

typedef union {
  ca_size_t scalar;
  struct {
    ca_size_t start;
    ca_size_t step;
    ca_size_t count;
  } block;
  struct {
    ID id;
    VALUE spec;
  } symbol;
} CAIndex;

typedef struct {
  int16_t  type;
  int16_t  ndim;
  int32_t  index_type[CA_RANK_MAX];
  CAIndex  index[CA_RANK_MAX];
  CArray  *select;
  VALUE    block;
  VALUE    symbol;
  int8_t   range_check;
} CAIndexInfo;

/* ---- Constructors, and the bodies of the view-making methods --------- */

/* The setup and the free_object slot of the entity and of CAWrap, for
   carray's own sources.  An extension makes an entity with carray_new or
   rb_carray_new, and frees an array through ca_free. */
int  carray_setup (CArray *ca,
                   int8_t data_type, int8_t ndim, ca_size_t *dim,
                   ca_size_t bytes, CArray *mask);

int  carray_safe_setup (CArray *ca,
                   int8_t data_type, int8_t ndim, ca_size_t *dim,
                   ca_size_t bytes, CArray *mask);

void free_carray (void *ap);
void free_ca_wrap (void *ap);

/* rb_ca_new_reduced's shape computation, with the output byte width
   passed explicitly so a runtime-width output data_type (CA_FIXLEN) can
   be allocated.  Only carray's own reductions make such an output; an
   extension allocates its reduction output with rb_ca_new_reduced. */
VALUE    rb_ca_new_reduced_bytes (VALUE self, int8_t *slab_axes, int8_t naxes,
                                  int32_t data_type, ca_size_t bytes, int keep_axis);

/* The other CScalar constructors, for carray's own sources.  An extension
   makes a CScalar with rb_cscalar_new. */
CScalar *cscalar_new (int8_t data_type, ca_size_t bytes, CArray *ma);
CScalar *cscalar_new2 (int8_t data_type, ca_size_t bytes, char *val);
VALUE    rb_cscalar_new_with_value (int8_t data_type, ca_size_t bytes, VALUE rval);

/* The Ruby-level builder of a CARefer, used by carray's indexing.  An
   extension makes a reinterpreting view with ca_refer_new, or a
   strided view with ca_stride_new / rb_ca_stride_new. */
VALUE    rb_ca_refer_new (VALUE self,
                       int8_t data_type, int8_t ndim, ca_size_t *dim,
                       ca_size_t bytes, ca_size_t offset);

/* --- ca_obj_farray.c --- */

/* The body of CArray#farray; an extension calls the method with
   rb_funcall. */
VALUE    rb_ca_farray (VALUE self);

/* one stride-composition hop: express leaf (in parent's byte space) into
   parent->parent's byte space.  Non-static so carray's sometimes-fold views
   (e.g. CAWindow::fold_stride) can compose through a synthetic stride
   layer; an extension composes a whole chain with ca_stride_compose_to_root. */
int       ca_stride_compose_through (CAStride *leaf, CAStride *parent,
                                     ca_size_t *out_strides, ca_size_t *out_base);

/* The bodies of the view-making methods below (CArray#grid, #field,
   #fake, #repeat and the indexing behind them).  An extension makes these
   views by calling the methods with rb_funcall. */

/* --- ca_obj_grid.c --- */

VALUE   rb_ca_grid (int argc, VALUE *argv, VALUE self);
int     rb_ca_select_axis_eligible_p (int argc, VALUE *argv, VALUE self);
VALUE   rb_ca_select_axis (int argc, VALUE *argv, VALUE self);

/* --- ca_obj_mapping.c --- */

VALUE   rb_ca_mapping (int argc, VALUE *argv, VALUE self);

/* --- ca_obj_field.c --- */

VALUE   rb_ca_field (int argc, VALUE *argv, VALUE self);

/* --- ca_obj_fake.c --- */

VALUE   rb_ca_fake_type (VALUE self, VALUE rtype, VALUE rbytes);

/* --- ca_obj_repeat.c --- */

VALUE   rb_ca_repeat (int argc, VALUE *argv, VALUE self);

/* --- carray_broadcast.c --- */

/* The shape matching of the binary operators and the lazy builders, for
   carray's own sources.  An extension combines two arrays by calling the
   operator with rb_funcall. */
VALUE   ca_broadcast_view (VALUE src, int8_t ndim, ca_size_t *target_dim);
void    ca_broadcast_pair (volatile VALUE *self, volatile VALUE *other);

/* ---- Queries, checks, copying, transfer and fill --------------------- */

/* True for a CALazyMarker. */
#define ca_is_lazy_marker(ca) ( ca_test_flag((ca), CA_FLAG_IS_LAZY_MARKER) )

/* The checks at the entry of carray's own view constructors (initialize /
   initialize_copy) and of its data_class arguments. */
void    ca_check_uninitialized (void *ap);  /* initialize / initialize_copy entry */
void    ca_check_data_class (VALUE rtype);

/* The clone slot's dispatcher, for carray's own sources; an extension
   clones an array with rb_obj_clone(). */
void   *ca_clone (void *ap);

/* ca_fill_data with the read-only check done twice, for carray's own
   sources.  An extension calls ca_fill_data. */
void    ca_fill (void *ap, void *ptr);

/* The shortcuts carray's own xfer_addrs slots take, for carray's own
   sources.  An extension's slot hands its addresses on with ca_xfer_addrs. */
/* Shared predicate: detect if addrs[] is a sequential run
   (addrs[i] == addrs[0]+i for all i).  Used by ca_xfer_addrs_dispatch and
   by view xfer_addrs slots for whole-view / sub-region run detection ->
   opportunistic engine dispatch. */
int     ca_xfer_addrs_is_sequential_run (ca_size_t n, ca_size_t *addrs,
                                         ca_size_t *base_out);
/* Resolve cand through identity CAStride compose-fold to find an
   attached root.  Returns cand if cand->ptr is set, cand is not CAStride
   family, or no identity compose-fold path exists (the cells differ from
   the root's in data type, width or position); otherwise returns the
   resolved root (which has ptr).  Used by view xfer_addrs slots to lift
   parent->ptr gate through view CAStride layers (= chain pattern). */
CArray *ca_resolve_attached_root_via_identity (CArray *cand);

/* The parts carray's own fill_stride and fill_addrs slots are built from,
   for carray's own sources.  An extension that has no faster way to fill a
   region leaves the slot NULL and gets the per-cell default. */
/* The per-cell walk, to stand in for regions this view cannot pass on. */
void    ca_fill_stride_default (void *ap, ca_size_t base, int8_t ndim,
                                ca_size_t *counts, ca_size_t *steps, void *ptr);
void    ca_fill_addrs_default (void *ap, ca_size_t n, ca_size_t *addrs, void *ptr);

/* For a view whose fill is a read-modify-write of its parent and so has no
   region to pass down: walk the region and feed its addresses to the batched
   address slot in windows, rather than descending the chain per cell. */
void    ca_fill_stride_via_addrs (void *ap, ca_size_t base, int8_t ndim,
                                  ca_size_t *counts, ca_size_t *steps,
                                  void *ptr);

/* The test for the one region a view can always pass on: all of itself. */
int     ca_fill_stride_is_whole (void *ap, ca_size_t base, int8_t ndim,
                                 ca_size_t *counts, ca_size_t *steps);

/* Fill the whole of `ca` by handing its own extent to ca_fill_stride: the
   region every caller means when it says "all of me".  Views use it to route
   a full-coverage fill_data into the region path. */
void    ca_fill_stride_whole (void *ap, void *ptr);

/* ---- Casts, helpers, options and the bodies of Ruby methods ---------- */

/* The cast table and the cast between a cell and a Ruby object without
   the Face's conversion, for carray's own sources.  An extension casts
   with ca_cast_block and converts a cell with rb_ca_ptr2obj and
   rb_ca_obj2ptr. */
typedef void (*ca_cast_func_t)(ca_size_t, CArray *, void *, CArray *, void *, boolean8_t *);
extern  ca_cast_func_t ca_cast_func_table[CA_NTYPE][CA_NTYPE];
VALUE   ca_ptr2obj (void *ap, void *ptr);
void    ca_obj2ptr (void *ap, VALUE obj, void *ptr);

/* Helpers of carray's own operators, views and comparisons, for carray's
   own sources.  An extension parses a Range with ca_parse_range and
   compares arrays with rb_funcall (==, eql?). */
ca_size_t ca_get_loop_count (int n, ...);
ca_size_t ca_set_iterator (int n, ...);
void    ca_swap_bytes (char *p, ca_size_t bytes, ca_size_t elements);
void    ca_parse_range_without_check (VALUE arg, ca_size_t size,
                        ca_size_t *offset, ca_size_t *count, ca_size_t *step);
int     ca_equal (void *ap, void *bp);
int     ca_eql_storage (void *ap, void *bp);
ca_size_t ca_bounds_normalize_index (int8_t bounds, ca_size_t size0, ca_size_t k);

/* rb_ca_parse_reduce_axes_kw with the method name for its error messages
   given by the caller.  An extension uses rb_ca_parse_reduce_axes_kw,
   whose messages name the Ruby method that called it. */
int8_t  rb_ca_parse_reduce_axes_kw_ctx (VALUE axis_val, CArray *ca,
                                        int8_t *out_axes, const char *ctx);

/* carray's own parsing of a type and byte-width argument pair.  An
   extension reads the type with rb_ca_guess_type and compares data_type
   codes. */
void    rb_ca_guess_type_and_bytes (VALUE rtype, VALUE rbytes,
                                    int8_t *data_type, ca_size_t *bytes);
int     rb_ca_is_type (VALUE arg, int type);

/* scan index.  info->range_check is read, not written: set it (1 to check
   each index against ca_dim) before the call. */
void    rb_ca_scan_index (int ca_ndim, ca_size_t *ca_dim, ca_size_t elements,
                          long argc, VALUE *argv, CAIndexInfo *info);

/* The operand handling of carray's binary operators.  An extension brings
   two operands to one type with rb_ca_cast_self_or_other. */
int     rb_ca_test_castable (VALUE other);
VALUE   rb_ca_binop_pass_to_other (VALUE self, VALUE other, ID method);
void    rb_ca_cast_other (volatile VALUE *self, volatile VALUE *other);

/* data class access (struct), for carray's own sources */
VALUE   rb_obj_is_data_class (VALUE rtype);

/* The bodies of the Ruby methods that freeze an array, report its
   attributes and its type, and read its data class.  An extension reads
   the attributes from the struct (ca->obj_type, ca->data_type, ca->ndim,
   ca->bytes, ca->flags, ca->elements, ca->dim), tests the data type with
   the ca_is_*_type functions and the kind of array with ca_is_entity,
   ca_is_view, ca_is_attached, ca_is_empty, ca_is_readonly,
   ca_is_mask_array, ca_is_value_array and ca_is_scalar, and calls the
   other methods (freeze, set_read_only_flag, data_class, members,
   fields, ...) with rb_funcall. */
VALUE   rb_ca_freeze (VALUE self);
VALUE   rb_ca_set_read_only_flag (VALUE self);

VALUE   rb_ca_obj_type (VALUE self);
VALUE   rb_ca_data_type (VALUE self);
VALUE   rb_ca_ndim (VALUE self);
VALUE   rb_ca_bytes (VALUE self);
VALUE   rb_ca_flags (VALUE self);
VALUE   rb_ca_elements (VALUE self);
VALUE   rb_ca_dim (VALUE self);
VALUE   rb_ca_dim0 (VALUE self);
VALUE   rb_ca_dim1 (VALUE self);
VALUE   rb_ca_dim2 (VALUE self);
VALUE   rb_ca_dim3 (VALUE self);
VALUE   rb_ca_data_type_name (VALUE self);

VALUE   rb_ca_is_fixlen_type (VALUE self);
VALUE   rb_ca_is_boolean_type (VALUE self);
VALUE   rb_ca_is_integer_type (VALUE self);
VALUE   rb_ca_is_float_type (VALUE self);
VALUE   rb_ca_is_complex_type (VALUE self);
VALUE   rb_ca_is_object_type (VALUE self);

VALUE   rb_ca_is_entity (VALUE self);
VALUE   rb_ca_is_virtual (VALUE self);
VALUE   rb_ca_is_attached (VALUE self);
VALUE   rb_ca_is_empty (VALUE self);
VALUE   rb_ca_is_read_only (VALUE self);
VALUE   rb_ca_is_mask_array (VALUE self);
VALUE   rb_ca_is_value_array (VALUE self);

VALUE   rb_ca_is_scalar (VALUE self);

VALUE   rb_ca_has_data_class (VALUE self);
VALUE   rb_ca_data_class (VALUE self);
/* CArray#data_class= raises ArgumentError and points to CARecord.new /
   CARecord.wrap; its function (rb_ca_set_data_class) is defined in
   carray_attribute.c and not declared here. */
VALUE   rb_ca_data_class_decode (VALUE self, VALUE str);
VALUE   rb_ca_data_class_encode (VALUE self, VALUE obj);
VALUE   rb_ca_members (VALUE self);
VALUE   rb_ca_face_field (VALUE self, VALUE sym);
VALUE   rb_ca_fields_at (int argc, VALUE *argv, VALUE self);
VALUE   rb_ca_fields (VALUE self);

/* The bodies of has_mask?, any_masked?, all_masked?, inherit_mask and
   inherit_mask_replace.  An extension tests the mask with ca_has_mask,
   ca_is_any_masked and ca_is_all_masked, and gives an output the mask of
   its operands with ca_copy_mask_overlay or ca_mask_overlay_safe. */
VALUE   rb_ca_has_mask (VALUE self);
VALUE   rb_ca_is_any_masked (VALUE self);
VALUE   rb_ca_is_all_masked (VALUE self);
VALUE   rb_ca_inherit_mask_replace_n (VALUE self, int argc, VALUE *argv);
VALUE   rb_ca_inherit_mask_replace (VALUE self, int n, ...);
VALUE   rb_ca_inherit_mask_n (VALUE self, int argc, VALUE *argv);
VALUE   rb_ca_inherit_mask (VALUE self, int n, ...);

/* The bodies of the Ruby methods to_ca, addr2index, the elem_* family,
   the conversions named by a data type (int8, float64, object, ...),
   to_a, seq, seq!, where and swap_bytes, with the helpers behind them.
   An extension calls these methods with rb_funcall, or uses the C
   functions for the same work: ca_addr2index, ca_fetch_index /
   ca_store_index or rb_ca_fetch_index / rb_ca_store_index for single
   cells, rb_ca_ptr2obj and rb_ca_obj2ptr for a cell's bytes, ca_ptr2ptr
   and ca_cast_block to convert cells, and rb_ca_to_type to convert an
   array.

   rb_ca_store_all is the body behind self[] = val that carray's own
   sources call; an extension stores val in every cell with
   rb_ca_store2(self, 0, NULL, val). */
VALUE   rb_ca_store_all (VALUE self, VALUE val);

VALUE   rb_ca_to_ca (int argc, VALUE *argv, VALUE self);

/* address calculation */
VALUE   rb_ca_addr2index (VALUE self, VALUE raddr);

#define rb_ca_fetch_ptr(self, ptr) rb_ca_ptr2obj(self, ptr)
#define rb_ca_store_ptr(self, ptr, val) rb_ca_obj2ptr(self, val, ptr)

/* elemental operations */
VALUE   rb_ca_elem_swap (VALUE self, VALUE vidx1, VALUE vidx2);
VALUE   rb_ca_elem_copy (VALUE self, VALUE vidx1, VALUE vidx2);
VALUE   rb_ca_elem_store (VALUE self, VALUE vidx, VALUE obj);
VALUE   rb_ca_elem_fetch (VALUE self, VALUE vidx);
VALUE   rb_ca_elem_incr (VALUE self, VALUE vidx1);
VALUE   rb_ca_elem_decr (VALUE self, VALUE vidx1);
VALUE   rb_ca_elem_test_masked (VALUE self, VALUE vidx1);

/* data type conversion */
VALUE   rb_ca_ptr2ptr (VALUE ra1, void *ptr1, VALUE ra2, void *ptr2);
VALUE   rb_ca_cast_block (ca_size_t n, VALUE ra1, void *ptr1,
                          VALUE ra2, void *ptr2);

VALUE   rb_ca_to_boolean (VALUE self);
VALUE   rb_ca_to_int8 (VALUE self);
VALUE   rb_ca_to_uint8 (VALUE self);
VALUE   rb_ca_to_int16 (VALUE self);
VALUE   rb_ca_to_uint16 (VALUE self);
VALUE   rb_ca_to_int32 (VALUE self);
VALUE   rb_ca_to_uint32 (VALUE self);
VALUE   rb_ca_to_int64 (VALUE self);
VALUE   rb_ca_to_uint64 (VALUE self);
VALUE   rb_ca_to_float32 (VALUE self);
VALUE   rb_ca_to_float64 (VALUE self);
VALUE   rb_ca_to_cmplx64 (VALUE self);
VALUE   rb_ca_to_cmplx128 (VALUE self);
VALUE   rb_ca_to_VALUE (VALUE self);
#define rb_ca_to_object(self) rb_ca_to_VALUE(self)

/* to ruby's array */
VALUE   rb_ca_to_a (VALUE self);

/* generation */
VALUE   rb_ca_seq_bang (VALUE self, VALUE offset, VALUE step);
VALUE   rb_ca_seq_bang2 (VALUE self, int n, VALUE *args);
VALUE   rb_ca_seq (VALUE self, VALUE offset, VALUE step);
VALUE   rb_ca_seq2 (VALUE self, int n, VALUE *args);
VALUE   rb_ca_where (VALUE self);

/* elemental byte swap */
VALUE   rb_ca_swap_bytes_bang (VALUE self);
VALUE   rb_ca_swap_bytes (VALUE self);

/* ---- The index walk and the debug hook ------------------------------- */

/* carray_loop.c — unified multi-dimensional index walk shared by
   each_index / each_with_index / map_index! / map_with_index! and by
   the construction-block sugar in rb_ca_initialize. */
#define CA_LOOP_WITH_VALUE 1
#define CA_LOOP_STORE      2

VALUE rb_ca_index_walk (VALUE self, CArray *ca, int8_t level,
                        ca_size_t *idx, VALUE ridx, int mode);

/* An empty function, for carray's own sources. */
void ca_debug ();

/* The kernel iterator's internal parts: the substrate the engine shares
   with the descriptor framework and the CAStride family, and the
   iterator's own declarations.  The substrate's inline helpers use
   ca_bounds_normalize_index, declared above. */
#include "ca_iter_substrate.h"
#include "ca_kernel_iterator_internal.h"

/* ---- properties a copy or a folded view must carry (ca_obj_refer.c) -------

   Copies VALUE_ARRAY (dropping any mask), READ_ONLY and MASK_ARRAY from
   `src` onto `view` when `src` has them, for arrays whose C parent chain
   does not pass through `src`.  Used by the folded reshape / flatten and by
   CArray#initialize_dup / #initialize_clone. */
void ca_keep_chain_flags (CArray *view, CArray *src);

/* A reshape / flatten folded onto the root of its source (CA_FLAG_FOLDED,
   ca_obj_refer.c).  The source is not on the view's C parent chain, so a
   read-only flag it takes after the view is made would not be seen by
   ca_is_readonly.  The view records its source here; ca_is_readonly asks the
   source of a view that carries the flag.  The source stays alive while the
   view does (the view's @parent).  ca_fold_source answers NULL for a view
   with no record; ca_fold_forget drops the record when the view is freed. */
#define CA_FLAG_FOLDED 8192
void    ca_fold_note_source (CArray *view, CArray *src);
CArray *ca_fold_source (CArray *view);
void    ca_fold_forget (CArray *view);

/* ---- bulk bit pack / unpack (ca_obj_bitarray.c) --------------------------

   Drive the CABitarray whole-view xfer_all / xfer_addrs fast paths, which
   read or write every bit of the parent in one pass instead of going
   through per-element fetch.

   multibyte_byteswap = 1 walks the bytes within each parent element in
   reverse (big-endian network byte order); pbytes = 1 ignores the flag
   (the walk is linear either way).  Bit order within a byte is LSB-first
   and is NOT configurable -- both directions assume it, so changing one
   without the other silently transposes every bit. */

void ca_bit_unpack (const uint8_t *src, ca_size_t elements, ca_size_t pbytes,
                    int multibyte_byteswap, boolean8_t *dst);
void ca_bit_pack   (const boolean8_t *src, ca_size_t elements, ca_size_t pbytes,
                    int multibyte_byteswap, uint8_t *dst);

/* ---- lazy arena (carray_lazy.c) ------------------------------------------

   Slot-pool scratch reuse for the CAMonOp / CABinOp materialise paths, so a
   chain of lazy views does not xmalloc a fresh buffer per link.  _enter and
   _exit bracket a region in which _acquire may hand back a pooled buffer;
   outside such a region _acquire falls back to a plain allocation.  See
   ext/carray_lazy.c for the pool semantics.

   The pool is global static state, so this is single-owner by construction.
   Thread-safety is a non-goal: operating on one array family from more than
   one thread is the caller's responsibility, not something this pool guards
   against.

   A region that can raise -- one that transfers from a view, or calls Ruby
   through an object lane -- goes through ca_lazy_arena_protect, never a
   bare _enter / _exit pair: a skipped _exit is process-wide. */

void    ca_lazy_arena_enter   (void);
void    ca_lazy_arena_exit    (void);
void   *ca_lazy_arena_acquire (ca_size_t bytes);
void   *ca_lazy_arena_acquire_object (ca_size_t n_elements);
void         ca_lazy_arena_untag_objects (void *ptr);
void    ca_lazy_arena_release (void *ptr);
VALUE   ca_lazy_arena_protect (VALUE (*body)(VALUE),
                               VALUE (*cleanup)(VALUE), VALUE arg);
VALUE   ca_lazy_arena_release_held (VALUE arg);

/* ---- CA_OBJECT GC guard (carray_lazy.c) ----------------------------------

   A CA_OBJECT cell is a VALUE, and a materialise writes those cells into a
   buffer no Ruby object owns.  Object-lane kernels call rb_funcall per cell,
   so a collection can happen halfway through and free what has been written
   so far.  Hold the buffer while it is exposed like that, and after the
   materialise until a Ruby object takes ownership of it.

   The cells must already be valid VALUEs, so a fresh buffer is Qnil-filled
   before it is held.  ca_gc_hold_push returns the depth to hand back to
   ca_gc_hold_pop_to, so nested holds unwind in order. */

int     ca_gc_hold_push   (void *ptr, ca_size_t n_elements);
void    ca_gc_hold_pop_to (int depth);

/* A buffer of object cells whose lifetime is not nested in the others' --
   a kernel iterator's scratch lives from init to finish, and two walks
   opened together may close in either order.  Registered buffers are
   marked until released, in any order; releasing one that was never
   registered does nothing.  The cells must be valid VALUEs when it is
   registered. */
void    ca_gc_hold_buffer    (void *ptr, ca_size_t n_elements);
void    ca_gc_release_buffer (void *ptr);

/* Object cells are marked strictly (rb_gc_mark, which trusts what it is
   given) as soon as anything can see their buffer: a view's ca->ptr from
   the moment it is set (ca_mark), a held buffer from the moment it is held.
   A fresh buffer that will carry object cells is therefore filled with
   valid VALUEs before it is published, whether or not the code that fills
   it can call Ruby.  A buffer for an array's cells is allocated with
   ca_alloc_cells; other fresh VALUE buffers are cleared with
   ca_object_cells_clear before they are held.  utils/check_cell_buffers.rb
   finds a ptr allocated any other way. */
static inline void
ca_object_cells_clear (void *ptr, ca_size_t n_elements)
{
  VALUE *p = (VALUE *) ptr;
  while ( n_elements-- > 0 ) {
    *p++ = Qnil;
  }
}

/* A boolean cell holds 0 or 1.  Bytes copied in from outside (a String or
   an IO through load_binary, a MemoryView) are read as true when non-zero,
   so every reader of the array sees one value; an array that shares
   another's bytes cannot be held to this, and is refused instead. */
static inline void
ca_boolean_normalize_bytes (void *ptr, ca_size_t n)
{
  uint8_t *p = (uint8_t *) ptr;
  for ( ca_size_t i = 0; i < n; i++ ) {
    p[i] = ( p[i] != 0 );
  }
}

/* A buffer for n cells of data_type, each bytes long: object cells start
   as nil. */
static inline char *
ca_alloc_cells_of (int8_t data_type, ca_size_t elements, ca_size_t bytes)
{
  char *p = (char *) xmalloc(elements > 0 ? elements * bytes : 1);
  if ( data_type == CA_OBJECT ) {
    ca_object_cells_clear(p, elements);
  }
  return p;
}

static inline char *
ca_alloc_cells (const CArray *ca)
{
  char *p = (char *) xmalloc(ca_length(ca));
  if ( ca->data_type == CA_OBJECT ) {
    ca_object_cells_clear(p, ca->elements);
  }
  return p;
}

/* Copy the attributes src shows onto dst (a new entity with src's values). */
void    rb_ca_inherit_attr (VALUE dst, VALUE src);

/* Give a dup / clone its own attribute Hash. */
void    rb_ca_own_attr (VALUE self);

/* Record the Face a lifted view was taken from, for the attribute walk. */
void    rb_ca_set_lifted_from (VALUE lifted, VALUE face);

/* A String read as a decimal number of an integer or float data_type
   (carray_cast.c): _to answers 1 / 0 (UNDEF), _store raises. */
int     ca_decimal_string_to (VALUE str, int8_t data_type, void *out);
void    ca_decimal_string_store (VALUE str, int8_t data_type, void *out);
/* A boolean cell read from an object: a String by its words (1 / 0 /
   true / false), else true / false / 0 / 1; _to answers 0 for a cell that
   becomes UNDEF, _store raises (carray_cast.c). */
int     ca_boolean_value_to (VALUE v, void *out);
void    ca_boolean_value_store (VALUE v, void *out);

/* Give `ca` a mask holding `m` (one byte per cell) when any cell is set,
   and leave it without one otherwise. */
static inline void
ca_mask_from_bytes (CArray *ca, const boolean8_t *m)
{
  ca_size_t i;
  for (i = 0; i < ca->elements; i++) {
    if ( m[i] ) {
      ca_create_mask(ca);
      memcpy(ca->mask->ptr, m, ca->elements);
      return;
    }
  }
}

/* ---- Attaching several parents (carray_core.c) ---------------------------

   ca_attach_all attaches all of list[0..n-1] or none: if one attach raises,
   those already attached are detached before the raise propagates.

   ca_sync_all syncs every one of list[0..n-1], carrying on past one that
   raises so that the others still receive what was written, and raises
   the first exception once all have been tried.

   ca_attach_window opens list[0..n-1] ('r' attach, 'w' attach + sync,
   'a' allocate + sync), runs body(arg), and closes every array however body
   leaves.  Any window inside which Ruby runs or something raises goes
   through it; see the definition for what a raise does to 'w' and 'a'. */

void    ca_attach_all (CArray **list, int32_t n);
void    ca_sync_all   (CArray **list, int32_t n);
void    ca_sync_carry_on (CArray *ca, volatile VALUE *error);
VALUE   ca_attach_window (int32_t n, CArray **list, const char *modes,
                          VALUE (*body)(VALUE), VALUE arg);

/* A window that yields to a block can be left open for good: Ruby does not
   run the ensure of a suspended Fiber that is collected (an Enumerator
   stopped with #next and dropped).  ca_window_guard_arm makes a guard that
   runs cleanup(arg) from a finalizer when that happens; the window disarms
   it when it closes normally (on Ruby 3.x only in the main Ractor, whose
   finalizer table is safe to change; the sentinel is then nil).  arg is
   heap memory the guard frees, and
   mark marks the VALUEs it holds.  ca_attach_window_yielding is
   ca_attach_window with such a guard; owners keeps the arrays alive. */
VALUE   ca_window_guard_arm (void (*cleanup)(void *), void (*mark)(void *),
                             void *arg, VALUE *sentinel);
void    ca_window_guard_disarm (VALUE guard, VALUE sentinel);
VALUE   ca_attach_window_yielding (VALUE owners, int32_t n, CArray **list,
                                   const char *modes, VALUE (*body)(VALUE),
                                   VALUE arg);

/* ---- Filling a result Ruby does not own yet (carray_copy.c) ---------------

   A C builder that allocates its result with carray_new / ca_template and
   then reads the source into it holds a struct no Ruby object owns until
   ca_wrap_struct.  A read that raises (a lazy conversion) would leave it
   behind.  ca_fill_or_free runs fill(arg) under rb_protect and, if it
   raises, frees `co` before the raise propagates. */

void    ca_fill_or_free (CArray *co, VALUE (*fill)(VALUE), VALUE arg);

/* The same for what else a step that can raise leaves behind: a buffer
   that belongs to nothing yet (freed with xfree), or arrays the caller
   attached for the step (each detached once).  A hand-written rb_protect
   outside the files that implement these parts says why it is not one
   of them; utils/check_protect_parts.rb finds one that does not. */

void    ca_fill_or_xfree  (void *buf, VALUE (*fill)(VALUE), VALUE arg);
void    ca_fill_or_detach (int n, CArray **list, VALUE (*fill)(VALUE), VALUE arg);

/* The buffer of a view's own cells, for an attach or allocate slot that
   attaches parents[0..n-1] and then works in a buffer of its own.  The
   buffer is allocated before the parents are attached, and freed if
   attaching them raises: a slot that raises before it publishes ca->ptr
   gives ca_attach no detach slot to call, and a parent left attached keeps
   reading and writing the copy it materialised instead of its root.  The
   caller publishes the result as ca->ptr.  utils/check_attach_then_alloc.rb
   finds a slot that allocates after attaching. */

char   *ca_alloc_cells_then_attach (CArray *ca, int32_t n, CArray **parents);

/* A view takes its parent's mask by asking the parent whether it has one,
   and a parent that is a CAObject answers in Ruby and can raise.  A view's
   setup therefore does not ask: its constructor calls this under
   ca_fill_or_free once the struct holds everything the setup allocated,
   and an initialize_copy, whose struct Ruby already owns, calls it
   directly.  `view` is the CArray * cast to VALUE. */

VALUE   ca_view_inherit_mask (VALUE view);

/* Whether a CAGrid has a hole: a position whose index cell was masked,
   which selects no parent cell.  The descriptor engine has no hole, so
   such a grid is delivered through its own transfers. */
int     ca_grid_has_holes (void *ap);

/* The same for the mask a CAWindow / CAShift with an axis of MASK bounds
   makes for itself (ca_obj_window.c). */

VALUE   ca_window_create_bounds_mask (VALUE view);

/* ca_stride_setup without asking the parent for its mask; see
   ca_view_inherit_mask.  The in-tree subclasses use this. */

int     ca_stride_setup_view (CAStride *ca, int16_t obj_type, CArray *parent,
                              int8_t data_type, ca_size_t bytes,
                              int8_t ndim, ca_size_t *dim,
                              ca_size_t *strides, ca_size_t base_offset);

/* Non-zero iff the object is an element-wise lazy view (CAMonOp / CABinOp /
   CABinCmp / CAMonCmp / CALazyMarker).  The streaming branch of the
   mkkernel-generated reduction kernels tests this to decide whether it can
   consume the source without materialising it. */

int     ca_is_lazy_view (void *ap);

/* The mask of an element-wise lazy operation over several operands
   (CABinOp, CABinCmp, CATriOp), computed from the operands' masks on each
   read so that it follows them as the values do; NULL when no operand has
   a mask yet.  `mode` is CA_LAZY_MASK_OR, one of the KLEENE modes for
   the boolean `|` and `&`, whose masked cells an unmasked operand can
   decide, or CA_LAZY_MASK_SELECT for select, masked where its condition
   is or where the branch the condition chooses is (carray_lazy.c). */

#define CA_LAZY_MASK_OR           0
#define CA_LAZY_MASK_KLEENE_OR    1
#define CA_LAZY_MASK_KLEENE_AND   2
#define CA_LAZY_MASK_SELECT       3

CArray *ca_lazy_operation_mask (CArray *operation, int mode);

/* The array whose memory a view's cells live in: the entity at the end of
   its parent chain, or the first view that has several parents
   (carray_attribute.c). */
CArray *ca_root_array (void *ap);

/* Whether two arrays' cells live in the same root (carray_attribute.c). */
int ca_shares_root (void *ap, void *aq);

/* The create_mask slot of a view whose cells map one-to-one onto its
   parent's in address order: the mask is the parent's mask seen in the
   view's shape (carray_mask.c).  Installed directly in operation tables. */

void    ca_view_func_create_mask (void *ap);
void    ca_view_sync_mask_after_parent (void *ap);
void    ca_view_pass_mask_to_parent (void *ap);

/* Running count of the present cells of any data type along axis (Qnil:
   the flattened array), read off the mask alone (carray_mask.c).  The
   cumcount kernel answers with it for a data type it does not load. */

VALUE   rb_ca_scan_mask_count (VALUE self, VALUE axis);

/* The registered expression evaluator's answer for a lazy expression the
   caller is about to compute whole, or Qnil to go on with self (see
   carray_lazy.c). */

VALUE   ca_lazy_evaluated (VALUE self);

/* A request to an element-wise lazy view (CAMonOp, CABinOp, CAMonCmp,
   CABinCmp, CATriOp): either a region of the view's addresses -- the
   xfer_stride form, strides in bytes of the view's cells -- or a list of
   addresses.  The view answers either with one evaluation: it pulls each
   operand over the same cells with ca_lazy_req_pull and runs its kernel
   once over the n cells (carray_lazy.c). */

typedef struct {
  ca_size_t  n;
  ca_size_t *addrs;                       /* list form when non-NULL */
  ca_size_t *starts, *counts, *strides;   /* region form */
  ca_size_t  bytes;                       /* cell width the strides use */
  int8_t     ndim;
} ca_lazy_req_t;

void    ca_lazy_req_region (ca_lazy_req_t *req, void *view, ca_size_t *starts,
                            ca_size_t *counts, ca_size_t *strides);
void    ca_lazy_req_addrs  (ca_lazy_req_t *req, ca_size_t n, ca_size_t *addrs);
int     ca_lazy_req_is_packed (const ca_lazy_req_t *req, void *view);
void    ca_lazy_req_pull   (void *operand, const ca_lazy_req_t *req,
                            void *buf, int dir);
boolean8_t *ca_lazy_req_mask (const ca_lazy_req_t *req, int n, CArray **ops);

/* Runs eval(node, req, data, dir), the evaluation of a lazy node over the
   cells req names.  When the node or one of its operands ops[0..n) is an
   object array, the evaluation calls Ruby on each cell, and a cell holding
   an expression over the node comes back into it: the node, and the nodes
   of its chain in chain[0..nchain), are then recorded as computed over
   (ca_computing_run_nodes), so coming back is refused as cyclic.  The
   operands are not recorded: an expression over the same operand that does
   not need the node is no cycle.  Otherwise eval runs as it is. */
typedef void (*ca_lazy_eval_fn) (void *node, const ca_lazy_req_t *req,
                                 void *data, int dir);
void    ca_lazy_eval_recorded (void *node, int n, CArray **ops,
                               int nchain, CArray **chain,
                               ca_lazy_eval_fn eval, const ca_lazy_req_t *req,
                               void *data, int dir);
VALUE   ca_lazy_settle_scalar (VALUE operand, int was_scalar);

/* Non-zero iff the array a view's cells come from -- the parent, or the
   root a CAStride-family parent folds to -- computes them rather than
   lending memory (ca_obj_stride.c).  Depends only on what the arrays are,
   never on whether they are attached, so the attach / sync / detach slots
   of one view all take the same branch. */

int     ca_parent_lends_no_memory (void *ap);
void    rb_ca_cast_three (volatile VALUE *v1, volatile VALUE *v2, volatile VALUE *v3);

/* Transfers of the descriptor views (CAGrid, CASelect, CASelectAxis,
   CAWindow) whose parent holds no ptr (ca_axis_dispatch.c).

   ca_axis_view_xfer_all serves an xfer_all slot: `fast` is the view's
   transfer against parent->ptr, and region_ok says whether the view's
   xfer_stride answers a whole-view request without going cell by cell.
   ca_axis_view_attach_owned / ca_axis_view_sync_owned are the attach and
   sync of such a view over a parent with no memory to lend: the view owns
   its buffer and the parent is never attached.  attach_owned also serves
   any view that owns its buffer and fills it through its own transfers
   (CARemap, CAStack, CAMeld): it publishes the buffer only once filled. */

typedef void (*ca_axis_view_fast_t) (void *ap, char *data, int dir);

void    ca_axis_view_xfer_all     (void *ap, ca_axis_view_fast_t fast,
                                   int region_ok, void *data, int dir);
void    ca_axis_view_attach_owned (void *ap);
void    ca_axis_view_sync_owned   (void *ap);

/* ---- per-obj_type view constructors --------------------------------------

   Constructors for view types that only carray itself builds.  Ruby-side
   construction goes through the indexer and the view methods, and no ext
   author has been given a reason to reach for these from C.

   The constructors that DO belong to the ext-author surface stay in
   carray.h and are not repeated here: ca_wrap_new / rb_ca_wrap_new (adopt
   external memory), ca_stride_setup / ca_stride_new / rb_ca_stride_new
   (author a strided view -- see devel/CAStride.md), and ca_refer_new /
   rb_ca_refer_new (reinterpret / re-mask, which a bridge gem does use). */

/* ca_obj_block.c */
CABlock *ca_block_new (CArray *carray,
                       int8_t ndim, ca_size_t *dim,
                       ca_size_t *start, ca_size_t *step, ca_size_t *count,
                       ca_size_t offset);
VALUE    rb_ca_block_new (VALUE cary, int8_t ndim, ca_size_t *dim,
                       ca_size_t *start, ca_size_t *step, ca_size_t *count,
                       ca_size_t offset);
/* Recompute base_offset from offset/start/size0/bytes after a caller has
   mutated start[] in place; the prefix goes stale otherwise and the view
   silently reads the wrong cells. */
void     ca_block_sync_base_offset (CABlock *cb);

/* ca_obj_select.c */
VALUE    rb_ca_select_new (VALUE cary, VALUE select);
VALUE    rb_ca_select_new_share (VALUE cary, VALUE select);
/* An owned, unmasked copy of a boolean selector: a masked cell becomes
   false.  Shared by CASelect and CASelectAxis. */
CArray  *ca_select_snapshot (CArray *select);

/* ca_obj_mapping.c */
VALUE    rb_ca_mapping_new (VALUE cary, CArray *mapper);

/* ca_obj_field.c */
VALUE    rb_ca_field_new (VALUE cary,
                          ca_size_t offset, int8_t data_type, ca_size_t bytes);

/* ca_obj_fake.c */
VALUE    rb_ca_fake_new (VALUE cary, int8_t data_type, ca_size_t bytes);

/* ca_obj_repeat.c */
CARepeat *ca_repeat_new (CArray *carray, int8_t ndim, ca_size_t *count);
VALUE     rb_ca_repeat_new (VALUE cary, int8_t ndim, ca_size_t *count);

/* ca_obj_reduce.c */
CAReduce *ca_reduce_new (CArray *carray, ca_size_t count, ca_size_t offset);

/* carray_broadcast.c */
void     ca_broadcast_to_destination (VALUE dst, volatile VALUE *src);
VALUE    rb_ary_flatten_for_elements (VALUE ary, ca_size_t elements, void *ap);

/* carray_access.c */
void ca_refuse_complex_into_real (CArray *ca, CArray *cv);

/* carray_cast.c */
void ca_cast_block_skip_masked (ca_size_t n, void *ap1, void *ptr1,
                                void *ap2, void *ptr2, boolean8_t *m);

/* carray_utils.c */
const char *ca_calling_method_name (void);

/* The tolerance of is_close / is_equiv: a number, zero or positive.  A
   negative or NaN tolerance is refused (ArgumentError) under the name
   `name` (carray_utils.c). */
double ca_tolerance_arg (VALUE tol, const char *name);

/* Refuse a Ruby Array read as one value of a cell; kind is "an integer",
   "a float" or "a boolean" (carray_cast.c). */
NORETURN(void ca_refuse_array_value (const char *kind));

/* Refuse nil read as one value of a cell (carray_cast.c). */
NORETURN(void ca_refuse_nil_value (const char *kind));
void ca_refuse_type_number (VALUE rtype);
VALUE ca_record_view_of (VALUE obj, VALUE data_class, const char *method);
void  ca_refuse_data_class (VALUE rtype, const char *method);

/* Refuse v when it is a Ruby Array given where an array with a data type
   is expected; role names what it would have been (carray_cast.c). */
void    ca_refuse_ruby_array (VALUE v, const char *role);
VALUE       ca_answer_as_caller (VALUE (*body)(VALUE), VALUE arg);
long        ca_integer_arg (VALUE v, const char *arg, const char *name);
/* A Ruby value for a number cell is a Numeric or UNDEF; a String or another
   object (a Time) is refused (TypeError).  The second form checks the
   elements of a Ruby Array. */
void        ca_refuse_non_number_value (int8_t data_type, VALUE v);
void        ca_refuse_non_number_elements (int8_t data_type, VALUE ary);
/* A true / false keyword: true, false or nil (nil reads as false), else
   ArgumentError "<method>: <arg>: must be true or false (got v)". */
int         ca_bool_arg (VALUE v, const char *arg);
/* 1 with the position of an index key (an Integer, or a Float with no
   fraction while exact), 2 for an Integer past int64, 0 otherwise. */
int         ca_index_key_position (VALUE v, ca_size_t *out);
ca_size_t   ca_index_key_value (VALUE v);
void        ca_refuse_without_common_type (VALUE self, VALUE other);
ca_size_t   ca_shape_elements (int8_t ndim, const ca_size_t *dim, ca_size_t bytes);
void        ca_check_index_array (VALUE v);
VALUE       ca_order_key (VALUE v, const char *name);
void        ca_check_integer_fits (VALUE v, int8_t data_type);
VALUE       ca_obj2integer_fitting (VALUE v, int8_t data_type);
/* A Ruby value stored into an integer cell of `dst`: refused when it does
   not fit (ca_obj2integer_fitting), except into the cells of a bit field
   view (ca_bitfield_beneath), which keep it modulo 2 ** bits
   (ca_integer_wrap_bits). */
VALUE       ca_obj2integer_store (CArray *dst, VALUE v, int8_t data_type);
CArray     *ca_bitfield_beneath (CArray *ca);
VALUE       ca_bitfield_wrap_integer (CArray *ca, VALUE v);
/* v as an Integer modulo 2 ** bits; with sign_extend, in
   -2 ** (bits - 1) ... 2 ** (bits - 1) - 1.  A String is read as a
   decimal integer, any other value through Integer() (1.5 is 1). */
VALUE       ca_integer_wrap_bits (VALUE v, int bits, int sign_extend);
int         ca_integer_range_side (VALUE v, int8_t data_type);
VALUE       ca_integer_wrap_to_type (VALUE v, int8_t data_type);
enum {
  CA_SCALAR_FOR_RING,
  CA_SCALAR_FOR_MIN,
  CA_SCALAR_FOR_MAX,
  CA_SCALAR_FOR_ORDER,
  CA_SCALAR_FOR_COMPARE
};
void        ca_scalar_operand_for_op (volatile VALUE *scalar, VALUE array,
                                      int how);
void        ca_scalar_operands_for_op (volatile VALUE *self,
                                       volatile VALUE *other, int how);

/* fma / fms operands beside the receiver taken as + and * take a scalar
   (carray_operator.c). */
void        ca_triop_ring_scalar_operands (volatile VALUE *self,
                                           volatile VALUE *other2,
                                           volatile VALUE *other3);
int         ca_obj_number_fits_integer (VALUE v, int8_t data_type);
int         ca_bincmp_integer_prepare (volatile VALUE *self, volatile VALUE *other,
                                       int op_id, int *signed_side);
int         ca_bincmp_answer_when_negative (int op_id, int signed_side);
int         ca_bincmp_tolerance_integer_prepare (VALUE self, VALUE other);
VALUE       ca_bincmp_tolerance_by_value (VALUE self, VALUE other,
                                          int is_equiv, double tol);
long        ca_axis_integer (VALUE raxis, const char *name);
/* Refuse a write into a read-only array that is not frozen (carray_test.c);
   every guard calls this rather than raising its own. */
NORETURN(void ca_refuse_read_only (void));
/* Refuse an operator with no kernel for `data_type`, naming the method and
   the type (carray_operator.c); the eager operators and the lazy builders. */
NORETURN(void ca_op_refuse_unimplemented (VALUE operand, int8_t data_type,
                                          VALUE eclass));
/* Refuse a rank above CA_RANK_MAX before any dim is written (carray_utils.c). */
void        ca_check_rank_fits (long ndim, const char *name);
/* The checks of carray.h inside the library, each naming the method the
   user called; the public ones stay as they are for extensions. */
/* A wrap of a caller's buffer lent to a CAObject hook (CA_FLAG_LENT), and
   the mark that a view was taken of it while it was lent
   (CA_FLAG_LENT_VIEWED).  rb_ca_set_parent sets the second; the hook's
   caller reads both when it takes the buffer back (ca_obj_object.c). */
#define CA_FLAG_LENT        2048
#define CA_FLAG_LENT_VIEWED 4096

/* A computation over object arrays.  A cell whose value is the array
   itself or a view of it makes the kernel call back into a computation
   over the same cells; entering an array that the same method is already
   computing over, in this thread and fiber, is refused as cyclic, as
   reading such a cell is (ca_test_cyclic_check).  ca_computing_run runs
   body(arg) with the object arrays among ops[0..n) recorded
   (rb_exec_recursive, carray_core.c); nothing is written to the arrays. */
VALUE ca_computing_run (int n, CArray **ops, VALUE (*body)(VALUE), VALUE arg);
VALUE ca_computing_run_nodes (int n, CArray **ops, VALUE (*body)(VALUE), VALUE arg);
/* Refuses as cyclic a cell among cells[0..n) that is an array reaching a
   lazy node being evaluated: computing it would come back into the node. */
void  ca_refuse_cells_reaching_evaluation (ca_size_t n, const VALUE *cells);
/* Runs body(arg), a walk into the cells of an object array, one level deeper
   in this fiber; past the limit it raises ArgumentError.  A cell can give a
   new array each time it is opened, which the records above never meet
   twice. */
VALUE ca_cell_walk_run (VALUE (*body)(VALUE), VALUE arg);

/* Registers a view type whose transfers only move cells between its parents
   and the caller (an index view: CAGrid, CASelect, CAWindow, CAStack, ...),
   calling no Ruby.  A transfer through such views down to entities cannot
   come back into an array, and is not recorded (ca_with_cyclic_check). */
void ca_register_cell_moving_view (int16_t obj_type);
VALUE ca_iter_ensure_computing (CArray *ca, int32_t n, ca_iter_state *states,
                                VALUE (*body)(VALUE), VALUE arg);

#define CA_CHECK_DATA_TYPE_GIVEN(data_type) \
  do { \
    int ca_dt_ = (data_type); \
    if ( ca_dt_ <= CA_NONE || ca_dt_ >= CA_NTYPE ) { \
      rb_raise(rb_eArgError, "%s: invalid data_type id %i", \
               ca_calling_method_name(), ca_dt_); \
    } \
    if ( ! ca_valid[ca_dt_] ) { \
      rb_raise(rb_eCADataTypeError, "%s: data_type %s is disabled", \
               ca_calling_method_name(), ca_type_name[ca_dt_]); \
    } \
  } while (0)

#define CA_CHECK_DIM_GIVEN(ndim, dim) \
  do { \
    int8_t i_; \
    for (i_ = 0; i_ < (ndim); i_++) { \
      if ( (dim)[i_] < 0 ) { \
        rb_raise(rb_eArgError, "%s: negative size dimension at %i-dim", \
                 ca_calling_method_name(), i_); \
      } \
    } \
  } while (0)

#define CA_CHECK_BYTES_GIVEN(data_type, bytes) \
  do { \
    if ( (data_type) == CA_FIXLEN ) { \
      if ( (bytes) <= 0 ) { \
        rb_raise(rb_eArgError, \
                 "%s: invalid bytes (a fixlen needs bytes: of 1 or more)", \
                 ca_calling_method_name()); \
      } \
    } \
    else { \
      (bytes) = ca_sizeof[(data_type)]; \
      if ( (bytes) <= 0 ) { \
        rb_raise(rb_eArgError, "%s: invalid bytes", ca_calling_method_name()); \
      } \
    } \
  } while (0)

/* CA_CHECK_RANK inside the library: no axes at all is no shape, and above
   CA_RANK_MAX goes to the part, which names the method.  The public macro
   stays as it is for extensions. */
#define CA_CHECK_RANK_GIVEN(ndim) \
  do { \
    long ca_nd_ = (long) (ndim); \
    if ( ca_nd_ <= 0 ) { \
      rb_raise(rb_eArgError, "invalid ndim"); \
    } \
    ca_check_rank_fits(ca_nd_, NULL); \
  } while (0)
/* An `axis` argument as an axis in [0, ndim): the rule every entry taking
   an axis from Ruby calls (carray_utils.c). */
int         ca_normalize_axis_arg (VALUE raxis, int ndim, const char *name);
VALUE       ca_fill_as (VALUE fill, int8_t data_type);
/* ---- Face MemoryView export (ca_obj_face.c) -------------------------------

   A Face registers 1 when its storage bytes carry its values without the
   Face (CARecord, CAFixlenString); the MemoryView producer refuses every
   other Face.  Unregistered Faces are refused. */

void    ca_face_register_memory_view (int16_t obj_type, int exportable);
int     ca_face_memory_view_exportable (CArray *ca);

/* The reference and the operand of a comparison brought into one space (see
   ca_obj_face.c).  *pref may be replaced by a converted copy and stays a
   Face; the caller strips it. */
void    ca_face_reconcile_pair (volatile VALUE *pref, volatile VALUE *poperand,
                                const char *name);

/* ---- Empty regions ---------------------------------------------------------

   A region with a zero count on some axis has no cells.  The per-cell walks
   visit their first cell before they test the counts, so every region
   transfer returns on an empty region before it walks: a zero-cell caller
   buffer has no room for that first cell. */

static inline int
ca_region_is_empty (int8_t ndim, const ca_size_t *counts)
{
  int8_t k;
  for ( k = 0; k < ndim; k++ ) {
    if ( counts[k] <= 0 ) return 1;
  }
  return 0;
}

/* ---- An index into n places ----------------------------------------------

   A negative index counts from the end; one outside 0...n after that raises
   IndexError, naming the method the user called, `what` the index is (an
   "index", an "address") and the value given.  Every index door decides
   this here. */

/* ca_index_out_of_range is declared in carray.h (CA_CHECK_INDEX uses it). */

static inline ca_size_t
ca_index_in_range (ca_size_t idx, ca_size_t n, const char *what)
{
  ca_size_t i = ( idx < 0 ) ? idx + n : idx;
  if ( i < 0 || i >= n ) {
    ca_index_out_of_range(idx, n, what);
  }
  return i;
}

/* The same for an index on axis `axis` of a multi-axis index. */
NORETURN(void ca_index_out_of_range_at (ca_size_t idx, ca_size_t n, int axis));

static inline ca_size_t
ca_index_in_range_at (ca_size_t idx, ca_size_t n, int axis)
{
  ca_size_t i = ( idx < 0 ) ? idx + n : idx;
  if ( i < 0 || i >= n ) {
    ca_index_out_of_range_at(idx, n, axis);
  }
  return i;
}

/* ---- How many cells a result cell needs ---------------------------------

   A reduction's result cell is UNDEF when fewer cells contribute to it than
   it needs.  It needs `least` cells -- 0 for an operation with an identity
   (sum, prod, accumulate, count, wsum: an empty cell is the identity), 1 for
   one without (mean, min, max, median, ...), 2 for a sample variance -- or
   `min_count` cells when that is given and asks for more.  A min_count below
   zero means it was not given.  Every reduction decides this here. */

static inline int
ca_too_few_present (ca_size_t present, ca_size_t min_count, ca_size_t least)
{
  return present < ( min_count > least ? min_count : least );
}

long        ca_min_count_arg (VALUE v, const char *name);

/* The sum, the product and the weighted sum (integer weights) of an
   integer array: the exact int64 / uint64 total, or the float64 one where
   that is out of range
   (carray_integer_total.c).  The generated sum / prod dispatchers call it
   with their float64 fold (`general`) and their wrapping integer fold. */
enum { CA_INTEGER_TOTAL_SUM, CA_INTEGER_TOTAL_PROD, CA_INTEGER_TOTAL_WSUM };
VALUE       ca_integer_total (int argc, VALUE *argv, VALUE self,
                              VALUE (*general) (int, VALUE *, VALUE),
                              VALUE (*wrapping) (int, VALUE *, VALUE),
                              int kind);
/* The running sum and product of an integer array (cumsum / cumprod), by
   the same rule: the int64 / uint64 running values, or the float64 scan
   where one of them is out of range. */
VALUE       ca_integer_scan (int argc, VALUE *argv, VALUE self,
                             VALUE (*general) (int, VALUE *, VALUE),
                             VALUE (*wrapping) (int, VALUE *, VALUE),
                             int kind);
VALUE       ca_reduce_fill (VALUE result, VALUE fill, int whole);
VALUE       ca_reduce_fill_widening (VALUE result, VALUE fill, int whole,
                                     const char *name);
int         ca_symbol_choice (VALUE v, const char *arg, const char *c0,
                              const char *c1, const char *name);

/* Return the value of `call`, keeping the array `v` reachable until the call
   has returned.  A kernel reads its source through the CArray pointer only,
   so a view made just to be passed in (a flattened or common-type view)
   would otherwise be left to a garbage collection that runs while its
   cells are read: `return kernel(v, ...)` lets the compiler drop `v`. */
#define CA_RETURN_KEEPING(v, call) do {  \
    VALUE ca_kept_result_ = (call);      \
    RB_GC_GUARD(v);                      \
    return ca_kept_result_;              \
  } while (0)

/* A NaN loses every contest of an extremum (min / max / minmax / the
   positions / the running cummin / cummax / pmin / pmax): it never displaces
   another value, the first number displaces it, and nothing but NaN answers
   NaN.  The two tests below are that rule for a typed cell and for an object
   cell (a stored Float NaN); each says whether `v` takes the place of the
   running `acc`.  CMP / op is `>` for a maximum, `<` for a minimum.  On an
   integer type `v == v` is always true and folds away. */

#define CA_EXTREMUM_REPLACES(v, acc, CMP) \
  ( (v) == (v) && ( !((acc) == (acc)) || (v) CMP (acc) ) )

#ifndef CA_OBJ_ISNAN
#define CA_OBJ_ISNAN(v) (RB_FLOAT_TYPE_P(v) && isnan(RFLOAT_VALUE(v)))
#endif

/* A pair `<=>` cannot order: ArgumentError "<method>: comparison of A with
   B failed", naming the method the user called.  Every object comparison
   that refuses a pair raises through here. */
NORETURN(void ca_obj_compare_refused (VALUE a, VALUE b));

/* The order of two object cells, by `<=>` as Array#min and #sort take it. */
static inline int
ca_obj_cmp (VALUE a, VALUE b)
{
  VALUE r = rb_funcall(a, rb_intern("<=>"), 1, b);
  if ( NIL_P(r) ) {
    ca_obj_compare_refused(a, b);
  }
  return rb_cmpint(r, a, b);
}

/* The order sort and every order statistic (partition, median,
   percentile, rank, nlargest, the search family) put cells in: a NaN
   after every number, NaN ties NaN.  Three-way (-1, 0, 1), ties not
   broken.  A descending order keeps NaN after the numbers too, so it
   negates only the comparison of two numbers.  ca_partition_nan_*
   (ca_sort_kernels.h) moves the NaN of a float buffer to its tail by
   the same rule; a new order kernel uses these and nothing of its own. */
#define CA_FLOAT_ORDER_CMP(a, b)                                     \
  ( isnan(a) ? ( isnan(b) ? 0 : 1 )                                  \
             : ( isnan(b) ? -1 : ( ( (a) > (b) ) - ( (a) < (b) ) ) ) )

/* The same order for object cells: a Float NaN after every other value,
   other pairs by `<=>` (ca_obj_cmp, which refuses a pair it cannot
   order). */
static inline int
ca_obj_order_cmp (VALUE a, VALUE b)
{
  int nan_a = CA_OBJ_ISNAN(a), nan_b = CA_OBJ_ISNAN(b);
  if ( nan_a || nan_b ) return nan_a - nan_b;
  return ca_obj_cmp(a, b);
}

/* op names the contest: `<` for a minimum, `>` for a maximum. */
static inline int
ca_obj_extremum_replaces (VALUE v, VALUE acc, ID op)
{
  int c;
  if ( CA_OBJ_ISNAN(v) ) return 0;
  if ( CA_OBJ_ISNAN(acc) ) return 1;
  c = ca_obj_cmp(v, acc);
  return ( op == rb_intern("<") ) ? ( c < 0 ) : ( c > 0 );
}

/* Mask stand-ins.  A view whose mask covers a parent that has no mask
   reads an all-false stand-in there instead of giving the parent one:
   asking about the mask, or writing nothing but false into it, gives the
   parent no mask.  The stand-in gives way to the parent's own mask once
   the parent has one, or once a true has been written into it.  A grid
   with holes, a window or shift that masks its out-of-range cells, and a
   stack or meld with parts that have no mask read their masks this way;
   a new view that does should use these three and nothing of its own.

   Every entry into the cells of such a mask (each transfer, fill, attach
   and allocate slot, and any walk that reads its parents directly) first
   asks ca_mask_standin_current what to read; every write that may have
   put a true into the stand-in ends with ca_mask_standin_settle. */

/* A new stand-in for `parent`: all false, read-only when the parent is. */
CArray     *ca_mask_standin_new (CArray *parent);

/* What `mask_view`, now reading `reading` in place of `parent`'s mask,
   should read: the parent's own mask once the parent has one, otherwise
   `reading` unchanged.  Also unchanged while mask_view is attached with
   its buffer out. */
CArray     *ca_mask_standin_current (CArray *mask_view, CArray *reading,
                                     CArray *parent, CArray *standin);

/* After a write into `standin`: add any true it now holds to the parent's
   mask (made for it) and clear the stand-in.  A parent that can never
   have a mask (a value array, a mask array) refuses a true with
   TypeError, the stand-in cleared.  Nothing for a read-only stand-in. */
void        ca_mask_standin_settle (CArray *parent, CArray *standin);

/* Whether any of n boolean cells at data is true: whether a write of
   them can have put a true into a stand-in. */
static inline int
ca_mask_any_true (const void *data, ca_size_t n)
{
  const boolean8_t *b = (const boolean8_t *) data;
  ca_size_t i;
  for ( i = 0; i < n; i++ ) {
    if ( b[i] ) return 1;
  }
  return 0;
}

/* The mask a multi-parent view (CAStack, CAMeld) composes for parent `p`:
   p's own mask when it has one, otherwise a stand-in
   (ca_mask_standin_new) stored in *standin for the view to free.  The
   stand-in of a value array or a mask array, which can never carry a
   mask, stays in place for good. */
CArray     *ca_multi_parent_mask (CArray *p, CArray **standin);

/* ca_mask_standin_current for each part of a multi-parent view's mask.
   `mask` is the view's mask (a CAStack or CAMeld over the parents'
   masks), `parents` / `standins` the view's. */
void        ca_multi_parent_mask_refresh (CArray *mask, CArray **parents,
                                          CArray **standins, int32_t n);

void        ca_multi_parent_check_part (CArray *part, const char *name);

/* A write to a stack or meld goes to its parts one after another, and a
   part that converts the value on its way (a writable cast) can refuse it
   after the parts before it were written.  ca_multi_parent_value_trial
   gives a stack or meld laid out as `ca` over scratch arrays standing for
   its parts (held by `keep`), to run the write against first, when
   ca_multi_parent_value_needs_trial says such a part is there. */
int         ca_multi_parent_value_needs_trial (CArray *ca);
CArray     *ca_multi_parent_value_trial (CArray *ca, VALUE keep);

/* A write through the view `ca` that reaches a stack or meld needing the
   trial, in pieces: ca_multi_parent_value_trial_below gives the stack or
   meld, and ca_multi_parent_value_trial_through runs the write against its
   stand-ins first. */
CArray     *ca_multi_parent_value_trial_below (CArray *ca);
void        ca_multi_parent_value_trial_through (CArray *m, VALUE (*body)(VALUE),
                                                 VALUE arg);

#define CA_MULTI_PARENT_VALUE_TRIAL(ap, t, call) \
  do { \
    if ( ca_multi_parent_value_needs_trial((CArray *) (ap)) ) { \
      volatile VALUE keep_ = rb_ary_new(); \
      CArray *t = ca_multi_parent_value_trial((CArray *) (ap), keep_); \
      call; \
      RB_GC_GUARD(keep_); \
    } \
  } while (0)
int         ca_monop_writable_cast_target (CArray *ca, int8_t *target);

void        ca_multi_parent_mask_adopt (CArray *mask, CArray **parents,
                                        CArray **standins, int32_t n);

/* ca_mask_standin_settle for each part of a multi-parent view's mask
   still reading its stand-in. */
void        ca_multi_parent_mask_settle (CArray *mask, CArray **parents,
                                         CArray **standins, int32_t n);

/* The common-type rules the operators, result_type and the search family
   share (ext/carray_cast.c): the type a scalar `obj` of type `st` takes
   beside an array of type `at`, and the type two types are matched for
   equality in (a mixed-sign integer pair widened so that each value is
   kept). */
int8_t      ca_promote_scalar_type (int8_t at, VALUE obj, int8_t st);
int8_t      ca_value_match_type (int8_t t, int8_t a, int8_t b);

/* Whether a kernel can raise on a cell of type `dt`, so that a masked cell
   must be skipped rather than computed: any op on an object cell (it calls
   Ruby), an integer division, remainder or reciprocal by zero, and an
   integer power of zero to a negative exponent.  The eager operators and
   the lazy views (and the plans CArray::Fusion hands an evaluator) ask
   this alone.  `op_id` is the kind's op number, or -1 when not known. */
enum { CA_OP_KIND_MONOP, CA_OP_KIND_BINOP, CA_OP_KIND_TRIOP,
       CA_OP_KIND_MONCMP, CA_OP_KIND_BINCMP };
int         ca_op_raises_on_cell (int kind, int op_id, int8_t dt);

/* The type a value query (a Ruby value or a CArray) and a reference of
   type `ref` are compared in, as `eq` compares them: count(v) and the
   search family read the reference through a view of that type.  An
   Integer that does not fit `ref` takes the type its value needs, where it
   matches nothing.  count(v) and the search family ask it for a numeric
   reference (ca_query_match_applies): a Face query is answered by the Face
   gate first, and a string reference compares in its own type, padding
   included. */
int8_t      ca_query_match_type (int8_t ref, VALUE query);
VALUE       ca_fixlen_widen_for_query (VALUE self, VALUE query);

static inline int
ca_query_match_applies (CArray *ref, VALUE query)
{
  if ( ! ( ca_is_integer_type(ref) || ca_is_float_type(ref)
           || ref->data_type == CA_BOOLEAN ) ) {
    return 0;
  }
  if ( rb_obj_is_carray(query) ) {
    CArray *q;
    TypedData_Get_Struct(query, CArray, &carray_data_type, q);
    if ( ca_is_face(q) ) {
      return 0;
    }
  }
  return 1;
}

/* A Ruby value an integer, float, complex or boolean array can not hold:
   anything but a Numeric, true, false and UNDEF that does not make an
   array (an Array, a #to_ca, a memory view).  nil, a String, a Symbol and
   other objects are foreign.  An object or fixlen array and a Face hold or
   read such values, so nothing is foreign to them (ca_cast.c). */
int     ca_value_foreign_to (CArray *ca, VALUE v);

/* An operator refuses a foreign value as Float#+ does (TypeError), and an
   ordering refuses it as Float#< does (ArgumentError).  `array` is the
   CArray operand (ca_cast.c). */
void    ca_refuse_foreign_operand (VALUE v, VALUE array);
void    ca_refuse_foreign_order (VALUE v, VALUE array);

/* true and false as the numbers 1 and 0 for a value query on an integer,
   float or complex array; any other value, or array, is returned as is
   (ca_cast.c). */
VALUE   ca_truth_as_number (CArray *ca, VALUE v);

/* eq / ne when no cell can match (carray_operator.c). */
VALUE   ca_bincmp_no_match (VALUE self, int ne);

/* A value a Face says none of its cells can be (its private method
   foreign_value?, asked when the Face defines it) (ca_cast.c). */
int     ca_face_value_foreign (VALUE self, VALUE v);

/* A value an array can not hold matches no cell as a value query: eq, ne,
   count and search answer as they do for an Integer outside the array's
   type.  nil is such a value for every array but an object one, which
   holds nil and is asked.  A Face answers for itself (ca_face_value_foreign):
   a time array, for one, is asked about a time and a time written as a
   String, and a Symbol or a Float is no time. */
static inline int
ca_query_matches_nothing (VALUE self, CArray *ca, VALUE query)
{
  if ( NIL_P(query) ) {
    return ca->data_type != CA_OBJECT;
  }
  if ( ca_is_face(ca) ) {
    return ca_face_value_foreign(self, query);
  }
  /* a Complex with an imaginary part is no value of a real cell (one whose
     imaginary part is 0 is its real part, as eq reads it) */
  if ( RB_TYPE_P(query, T_COMPLEX) &&
       ( ca_is_integer_type(ca) || ca_is_float_type(ca) ) &&
       ! RTEST(rb_equal(rb_complex_imag(query), INT2FIX(0))) ) {
    return 1;
  }
  return ca_value_foreign_to(ca, query);
}

/* Equality of two object cells, as the float lanes answer it: Ruby's `==`,
   except that a Float NaN equals nothing, itself included.  rb_equal alone
   answers true for the same object, so whether two NaN cells matched would
   depend on whether they held one Float or two.  (The value-hash family --
   unique / is_in / the set operations -- folds every NaN into one value
   instead, in its own hash.) */
static inline int
ca_obj_equal (VALUE a, VALUE b)
{
  if ( CA_OBJ_ISNAN(a) ) return 0;
  return RTEST(rb_equal(a, b));
}

/* ---- fast paths (carray_core.c) --------------------------------------------

   A fast path answers what a general path also answers, by a different
   algorithm.  Each one tests ca_fast_path(CA_SC_name) alongside its own
   condition, so a development build run with CARRAY_GENERAL_PATH=1 in the
   environment takes the general path everywhere and the test suite
   compares the two.  A release build has no switch: the test is the
   constant 1 and costs nothing.

   A branch that only lends a pointer, or drops to memcpy when the data is
   contiguous, runs the same code either way and does not test this.

   CARRAY_GENERAL_PATH=2 goes one step further for the kernel iterator.
   Besides switching the fast paths off, it makes the iterator deliver
   every source the way it delivers a view it knows nothing about: the
   whole view gathered into scratch through the view's own transfer
   (ca_xfer_all), and on WRITE the changed cells sent back through it.
   That walk keeps no promise of its own -- the view's transfer keeps
   them -- so a run with 2 checks the iterator's other routes against
   it.  ca_iter_by_transfer_only() is constant 0 in a release build.

---------------------------------------------------------------------------- */

/* The number of obj_types carray installs for itself (carray_core.c). */
extern int ca_obj_num_builtin;

/* Each fast path has a name, so that a development build can switch it off
   alone: CARRAY_SHORTCUTS_OFF=stack,stack_outer_k in the environment turns
   off the ones named, CARRAY_GENERAL_PATH=1 all of them.  A fast path tests
   ca_fast_path(CA_SC_name) alongside its own condition.  The names are in
   ca_shortcut_names (carray_core.c) in this order; the Ruby ones are asked
   through CArray.__fast_paths_enabled__(:name). */
enum ca_shortcut {
  CA_SC_SHIFT_WHOLE_VIEW,
  CA_SC_STACK,
  CA_SC_STACK_OUTER_K,
  CA_SC_FIBER_FUSED_CONVERSION,
  CA_SC_PER_SLAB_HOIST,
  CA_SC_PROTECT_ONLY_MAY_RAISE,
  CA_SC_STACK_ADDRS_K0,
  CA_SC_STACK_STRIDE_BOX,
  CA_SC_STACK_STRIDE_RELOC,
  CA_SC_STACK_PARENTS_K0,
  CA_SC_STACK_FOLD,
  CA_SC_MELD_STRIDE_BOX,
  CA_SC_MELD_PARENTS_AXIS0,
  CA_SC_MEDIAN_PARTITION,
  CA_SC_PERCENTILE_PARTITION,
  CA_SC_LOOP_INTERCHANGE,
  CA_SC_STACK_LOOP_INTERCHANGE,
  CA_SC_LAZY_STREAMING_REDUCE,
  CA_SC_SHORT_FIBER_REDUCE,
  /* asked from lib/carray */
  CA_SC_MELD_REDUCE,
  CA_SC_SEGMENT_NUNIQUE,
  CA_SC_SEGMENT_SCAN_KERNEL,
  CA_SC_SEGMENT_EDGE_KERNEL,
  CA_SC_SEGMENT_REDUCE_KERNEL,
  CA_SC_SEGMENT_ALL_ANY_KERNEL,
  CA_SC_CATEGORICAL_GROUP_BY_INDEX,
  CA_SC_AXIS_GROUP_COUNT_KERNEL,
  CA_SC_AXIS_GROUP_WHOLE_BLOCK,
  CA_SC_AXIS_GROUP_REDUCE_KERNEL,
  CA_SC_AXIS_GROUP_SCAN_KERNEL,
  CA_SC_WINDOW_FOLD_BY_OFFSET,
  CA_SC_COUNT
};

#ifdef CARRAY_DEV_BUILD
extern int ca_fast_paths_on;
extern int ca_iter_transfer_only_on;
extern unsigned char ca_shortcut_off[CA_SC_COUNT];
#define ca_fast_paths_enabled()    (ca_fast_paths_on)
#define ca_fast_path(id)           (ca_fast_paths_on && ! ca_shortcut_off[id])
#define ca_iter_by_transfer_only() (ca_iter_transfer_only_on)
#else
#define ca_fast_paths_enabled()    (1)
#define ca_fast_path(id)           (1)
#define ca_iter_by_transfer_only() (0)
#endif

/* A logical operator between a boolean array and an object array reads the
   boolean cells as true / false (carray_operator.c).  Shared by the eager
   binop and the lazy builder. */
void ca_binop_read_boolean_as_truth (int logical, volatile VALUE *pa,
                                     volatile VALUE *pb);

/* The :linear percentile between the k-th and (k+1)-th of n sorted values,
   lo and hi, at fraction r past the k-th: lo itself when r is 0 or there is
   no (k+1)-th, else lo * (1 - r) + hi * r.  A NaN sorts last, so a hi in the
   NaN tail makes the answer NaN unless r is 0.  The core's percentile and the
   iterators' per-segment kernels answer through this one expression. */
static inline double
ca_percentile_linear (double lo, double hi, double r, ca_size_t k, ca_size_t n)
{
  if ( r == 0.0 || k + 1 >= n ) return lo;
  return lo * (1.0 - r) + hi * r;
}

/* rb_ca_ptr2obj without the Face decode and the boolean true/false: a
   boolean is 0 or 1 and a Face cell is its storage value.  For the element
   readers, which check the mask first and decode after (carray_cast.c). */
VALUE rb_ca_ptr2obj_storage (VALUE self, void *ptr);

/* Wrap a MemoryView producer without copying (carray_memory_view.c).
   explicit_data_type must agree with a typed producer's format and names
   a typeless one's type; typeless_data_type names only a typeless one's
   (-1: none).  writable asks the producer for a writable view and raises
   when the source is read-only.  wrap_readonly / wrap_writable take
   their operand through this. */
VALUE ca_mv_wrap (VALUE obj, VALUE mask_obj, VALUE target_class,
                  int8_t explicit_data_type, int8_t typeless_data_type,
                  int writable);

/* The indexer's reading of one non-CArray key along an axis, and of the
   rubber marker (carray_index_classifier.c).  grid and CASelectAxis read
   their keys through these, so a key means the same cells on every path. */
int  ca_index_axis_key (VALUE arg, ca_size_t dim, int axis,
                        ca_size_t *start, ca_size_t *count, ca_size_t *step);
long ca_index_expand_rubber (int ndim, long argc, const VALUE *argv, VALUE *out);
/* Whether a key is a scalar one (an Integer or a Float), which picks one
   cell and drops its axis.  Whether it names a cell is checked when the
   key is read. */
int  ca_index_key_is_scalar (VALUE arg);

/* Whether this runs in the main Ractor (carray_utils.c). */
int ca_in_main_ractor (void);

/* Take a native lock that guards a table shared by every Ractor, waiting
   without the GVL (carray_utils.c).  A Ractor that waits for the lock while
   it holds its GVL cannot stop for a GC, so one that holds the lock and
   allocates (a GC) would wait for it, and it for the lock.  The lock is only
   ever taken outside the wait, so an interrupt that raises there leaves it
   free.  The lock must not be held across a call that can raise. */
void ca_native_lock_without_gvl (rb_nativethread_lock_t *lock);

/* ---- The kernel drivers (carray_operator.c) -------------------------- */

/* carray's own drivers, which run a table over arrays.  An extension
   calls the Ruby method instead (rb_funcall), which reaches the table
   through them. */
VALUE rb_ca_call_monop (VALUE self, ca_monop_func_t func[]);
VALUE rb_ca_call_monop_bang (VALUE self, ca_monop_func_t func[]);
/* Dtype-changing monop dispatch: out_data_types[in_data_type] gives the output
   data_type for each input data_type (= -1 if not implemented).  Used by
   monops with output: { numeric: ..., complex: ... } Hash form (e.g. abs
   cmplx128 -> f64).  Allocates output array of out_data_types[in_data_type]. */
VALUE rb_ca_call_monop_typed (VALUE self, ca_monop_func_t func[], int8_t out_data_types[]);
VALUE rb_ca_call_binop (VALUE self, VALUE other, ca_binop_func_t func[]);
VALUE rb_ca_call_binop_bang (VALUE self, VALUE other, ca_binop_func_t func[]);

/* Kleene three-valued mask fixup for boolean AND (is_or=0) / OR (is_or=1),
   applied by the generated `&`/`|` wrappers after rb_ca_call_binop.  No-op
   unless the output is boolean with a mask. */
VALUE ca_kleene_bool_fixup (VALUE vout, VALUE vself, VALUE vother, int is_or);

/* Triop driver: applies a 3-input / 1-output kernel.  Operand 1 = self,
   operands 2/3 are passed in.  Common data_type promotion via
   rb_ca_cast_self_or_other applied pairwise.  Scalar / array
   combinations (= 2^3 = 8 cases) are handled uniformly via
   ca_set_iterator(3, ...) which collapses scalar operands to stride 0.  */
VALUE rb_ca_call_triop (VALUE self, VALUE other2, VALUE other3,
                        ca_triop_func_t func[]);
VALUE rb_ca_call_triop_bang (VALUE self, VALUE other2, VALUE other3,
                             ca_triop_func_t func[]);
VALUE rb_ca_call_moncmp (VALUE self, ca_moncmp_func_t func[]);
VALUE rb_ca_call_bincmp (VALUE self, VALUE other, ca_bincmp_func_t func[], double tol);

VALUE ca_math_call (VALUE mod, VALUE arg, ID id);

/* ---- The monop dispatch lookups (ca_monop_dispatch.c, ca_obj_monop.c) */

/* Look up the per-data_type kernel for a normal monop op_id.  Returns NULL
   for cast op_ids (caller handles cast via ca_cast_block).  */
ca_monop_func_t ca_monop_kernel_lookup (uint16_t op_id, int8_t in_data_type);
int ca_monop_op_id_of_table (ca_monop_func_t table[]);

/* Returns true iff op_id encodes a cast operation.  */
int ca_monop_is_cast (uint16_t op_id);

/* Returns true iff op_id widens an integer parent to CA_FLOAT64 (the
   math functions: sqrt, sin, exp, ...).  */
int ca_monop_is_widening (uint16_t op_id);

/* Returns true iff op_id is a "writable view" op
   (= cast or byte_swap).  These ops:
     - support writable view lifecycle (CA_FLAG_READ_ONLY not set)
     - have an inverse mapping for write-back (cast = reverse cast;
       byte_swap = involution = same op applied twice)
     - use CAFake-style attach/sync/detach lifecycle in CAMonOp
       (ca_attach(parent) in allocate/attach, op apply to fill ca.ptr,
       inverse op + memcpy to parent.ptr in sync, ca_detach(parent))
   Non-cast / non-byte_swap monop / monfunc remain read-only with
   chain materialise lifecycle.  */
int ca_monop_is_writable_view (uint16_t op_id);

/* Returns true iff `view` is a single-node CAMonOp with a cast op_id
   (= no further CAMonOp in the parent chain).  The kernel iterator's
   per-fiber fused path takes such a view.

   For chain CAMonOp (= depth ≥ 2, e.g. `a.lazy.sqrt.cast`), returns 0
   so the existing chain materialise path (= arena-pooled scratches)
   continues to handle the chain end-to-end.

   `view` must be a non-NULL CArray*.  Returns 0 for non-CAMonOp views.
   Defined in ca_obj_monop.c so it can access the CAMonOp struct internals
   (op_id tail field, parent pointer).  */
int ca_monop_view_is_single_cast (CArray *view);

/* Compute the output data_type for (op_id, parent_data_type).  Mirrors existing
   eager mkmath rules.  */
int8_t ca_lazy_promote_monop (uint16_t op_id, int8_t parent_data_type);

/* Compute the data_type the kernel expects as input.  When != parent_data_type,
   a CAMonOp(:cast_<data_type>) node must be inserted between this op and
   its parent (finding #1, cast-before).  For cast op_ids, returns
   parent_data_type unchanged.  */
int8_t ca_monop_kernel_input_data_type (uint16_t op_id, int8_t parent_data_type);

/* ---- The binop dispatch lookups (ca_binop_dispatch.c) ---------------- */

/* Look up the same-type vv kernel for (op_id, common_dt).  Returns NULL
   if not implemented.  */
ca_binop_func_t ca_binop_kernel_lookup_vv (uint16_t op_id, int8_t common_dt);

/* Compute output (= common) data_type via the existing eager promotion rule
   (ca_promote_type).  */
int8_t ca_lazy_promote_binop (uint16_t op_id, int8_t l_dt, int8_t r_dt);

/* What data_type does each operand need to be cast to before reaching the
   kernel?  Returns common data_type for both (= cast-before route).  When
   common != operand.data_type, caller inserts CAMonOp(:cast_<common>).      */
void ca_binop_kernel_input_data_types (uint16_t op_id, int8_t l_dt, int8_t r_dt,
                                    int8_t *out_l_in_dt, int8_t *out_r_in_dt);

/* The op id of a kernel table, and properties of an op id.  */
int ca_binop_op_id_of_table (ca_binop_func_t table[]);
int ca_binop_picks_by_order (int op_id);
int ca_binop_is_ring (int op_id);
int ca_binop_scalar_operand_mode (int op_id);

/* ---- The triop dispatch lookups (ca_triop_dispatch.c) ---------------- */

/* Look up the triop kernel for (op_id, common_dt).  Returns NULL if
   not implemented at the requested data_type. */
ca_triop_func_t ca_triop_kernel_lookup_vvv (uint16_t op_id, int8_t common_dt);

/* 3-way promotion: common data_type of (dt1, dt2, dt3).  For select it is
   that of the two branches (dt2, dt3); the condition is converted to it. */
int8_t ca_lazy_promote_triop (uint16_t op_id, int8_t dt1, int8_t dt2, int8_t dt3);

/* Each operand's cast-target data_type (= common data_type for all three,
   the cast-before invariant).                                           */
void ca_triop_kernel_input_data_types (uint16_t op_id,
                                       int8_t dt1, int8_t dt2, int8_t dt3,
                                       int8_t *out_dt1, int8_t *out_dt2,
                                       int8_t *out_dt3);

/* ---- The bincmp dispatch lookups (ca_bincmp_dispatch.c) -------------- */

/* Look up the bincmp kernel for (op_id, common_dt).  Returns NULL if
   not implemented at the requested data_type.  All bincmp kernels write
   boolean8_t to ptr3.                                                  */
ca_bincmp_func_t ca_bincmp_kernel_lookup (uint16_t op_id, int8_t common_dt);

/* Compute input common data_type via ca_promote_type.  Output data_type is
   always CA_BOOLEAN (NOT returned here; CABinCmp.data_type is set
   directly).                                                           */
int8_t ca_lazy_bincmp_promote (uint16_t op_id, int8_t l_dt, int8_t r_dt);

/* What data_type does each operand need to be cast to before reaching the
   kernel?  Returns common data_type for both (= cast-before route, same as
   CABinOp).                                                    */
void ca_bincmp_kernel_input_data_types (uint16_t op_id, int8_t l_dt, int8_t r_dt,
                                     int8_t *out_l_in_dt, int8_t *out_r_in_dt);

/* ---- The moncmp dispatch lookup (ca_moncmp_dispatch.c) --------------- */

/* Look up the moncmp kernel for (op_id, in_dt).  Returns NULL if not
   implemented at the requested data_type.  All moncmp kernels write
   boolean8_t to ptr2.  No cast insertion needed (= kernel exists for
   all numeric data_types including integer, where it const-folds inside
   the kernel + preserves mask via skip semantics).                    */
ca_moncmp_func_t ca_moncmp_kernel_lookup (uint16_t op_id, int8_t in_dt);

/* ---- carray's own Face parts (ca_obj_face.c) ------------------------- */

#include "ca_obj_face.h"   /* the Face hook types the parts below use */

/* -- wrapper lift (Face or CALazyMarker) --

   For carray's own view-making methods.  An extension's view-making
   method lifts a Face with CA_FACE_LIFT_IF_FACE.

   A Face and a CALazyMarker are both storage-identical wrappers: they add
   an interpretation over their parent's bytes without changing them.  Both
   want the same invariant at a view-creating method -- the wrapper stays on
   top, and the view is built against what the wrapper wraps.  For a Face
   that keeps `dt.shift(1)` a CATime; for a marker it keeps a fuse block's
   expression lazy instead of dropping out of the chain.

   The flag test comes first and covers both bits in one mask, so an
   ordinary array leaves through a single AND.  That matters: `[]` is the
   hottest method this is deployed on.

   NOT interchangeable with CA_FACE_LIFT_IF_FACE.  Face is lifted at ~24
   sites, including ones a marker must not follow it through -- `copy` owns
   its data, `sort` reorders values, `value` and `strip_mask` change what
   the mask means.  Deploy this only where the result is a view whose shape
   was fixed at construction and which only moves positions. */
#define CA_WRAPPER_LIFT(obj, self, ca) do {                          \
  if ( ca_test_flag((ca), CA_FLAG_IS_FACE | CA_FLAG_IS_LAZY_MARKER)  \
       && rb_obj_is_kind_of((obj), rb_cCArray) ) {                   \
    (obj) = ca_wrapper_lift((obj), (self), (ca));                    \
  }                                                                  \
} while (0)

VALUE ca_wrapper_lift (VALUE view, VALUE wrapper, void *wrapper_ca);

/* -- carray's own Face parts --

   These parts are for carray's own sources.  An extension lifts a view
   with CA_FACE_LIFT_IF_FACE, converts through the hooks it registers, and
   gates its ordering and search kernels with the parts in ca_obj_face.h. */

/* Struct duplicate + parent + shape swap.  The primitive under
   ca_face_lift; also called directly where a result is re-wrapped under
   a Face without going through a view (partition, generated reduce). */
VALUE   rb_ca_face_template (VALUE original_face, CArray *new_parent,
                              ca_size_t *new_dim);

/* Lift a fresh array `result` (one a reduction, a scan or a partition built
   from the Face's storage) into the Face `face`: the same Face class over
   `result`, carrying the subclass tail, `result`'s mask and the state
   copy_state carries.  `result` stays reachable through the new Face. */
VALUE   ca_face_relift_entity (VALUE face, VALUE result);

/* Face gate for the element-wise comparison operators (< <= > >=, eq, ne).
   When self is a Face over numeric storage, descends both operands to
   storage (ORDERABLE required) and reconciles a Face RHS via to_comparable;
   a fixlen-storage Face or a non-Face self is left untouched.  Called from
   rb_ca_call_bincmp.  See ca_obj_face.c for the full contract. */
void    ca_face_reconcile_comparison (volatile VALUE *pself,
                                      volatile VALUE *pother);

/* CAFace abstract base class init.
   Called from ruby_carray.c's Init after rb_cCAView is defined, before
   CATime / CATimedelta Init. */
void Init_ca_face (void);

/* Composite Face data_class dispatch.  Extern for direct C access from
   `rb_ca_data_class` (carray_attribute.c) into the CARecord tail.
   CA_OBJ_RECORD identifies the obj_type (assigned at runtime by
   ca_install_obj_type).  A further composite Face follows the same
   pattern: an extern here and one case in the switch in
   carray_attribute.c. */
extern int16_t CA_OBJ_RECORD;
VALUE   rb_ca_record_get_data_class (CArray *ca);

/* CA_OBJ_STRING identifies CAString, read by the store path
   (carray_access.c) to send an array source through the write hook. */
extern int16_t CA_OBJ_STRING;

/* Single source of truth for the surface -> storage-domain conversion.
   Returns `obj` unchanged when `ca` is not a Face or when no hook is
   registered / defined (so a bare Integer / String passes through to the
   existing storage cast).  Otherwise returns the storage-domain value the
   Face produced.  Called from rb_ca_obj2ptr (single-cell / fill / masked /
   range stores) and from the Array-of-scalars bulk store branch. */
VALUE ca_face_element_to_storage (VALUE self, CArray *ca, VALUE obj);

/* The tables the registration functions write, one entry per obj_type. */
extern ca_face_element_to_storage_fn ca_face_element_to_storage_table[];
extern ca_face_state_compatible_fn ca_face_state_compatible_table[];
extern int8_t ca_face_state_portable_table[];

/* Dispatch order:
     1. C hook registered for a->obj_type → call hook, return its result
     2. Else if the Ruby class of `va` defines `face_state_compatible?`
        on a Face subclass (= overrides CArray's default) → invoke with
        `vb`, return RTEST of result
     3. Else → 1 (= default compatible, class identity only)
   Caller must pre-check a->obj_type == b->obj_type. `va` / `vb` are
   the Ruby VALUEs of the same instances (used only for the Ruby fallback
   path). */
int ca_face_state_compatible (VALUE va, CArray *a, VALUE vb, CArray *b);

/* Dispatch:
     1. C table entry registered for obj_type → return that value
     2. Else if the Ruby class `klass` defines a singleton method
        `face_state_portable?` (= subclass owns it) → invoke and RTEST
     3. Else → 1 (= default portable)
   `klass` is the Ruby class of the Face instance (used for the Ruby
   fallback path).  Pass Qnil when the class is unknown / unavailable
   (= falls through to default). */
int ca_face_state_portable (int16_t obj_type, VALUE klass);

/* Check a list of arrays about to be combined into one (CAStack, CAMeld,
   promote_list).  Returns the Face class every element shares, or Qnil
   when none of them is a Face; the combined array is then lifted into
   that class.  Raises ArgumentError for a mix of Face and non-Face arrays
   or of two Face classes, for two or more of a Face whose state is not
   portable, and for elements whose state differs from the first one's.
   `who` names the caller at the head of the message. */
VALUE ca_face_list_class (VALUE list, const char *who);

/* A Face array's storage-side parent, one level down; any other array
   as it is. */
VALUE ca_face_strip_one (VALUE v);

/* CArray#parent: for a Face, a read-only view of its storage; for any other
   array, its parent as it is. */
VALUE rb_ca_parent_method (VALUE self);

/* The conversion a refusal of a Face whose cells encode its values points
   at (#to_string for a string Face, to_type(:object) for any other). */
const char *ca_face_conversion_hint (VALUE face);

/* The method that gives the storage under a Face (#ticks, #codes), or NULL
   when the Face has none of those. */
const char *ca_face_storage_method (VALUE face);

/* Raise eclass naming a Face that does not define the numeric operation
   `name`; returns when self is not a Face.  See ca_obj_face.c. */
void ca_face_refuse_numeric (VALUE self, const char *name, VALUE eclass);

/* Bring a Face operand into the reference's storage space, or refuse.  A
   Face passes only if it declares COMPARABLE_STORAGE, i.e. its storage
   cells are the values it shows; anything else (a byte range, a code, a
   tick) is refused rather than compared as bytes.  Non-Face operands are
   returned untouched.  `name` opens the message. */
VALUE ca_face_operand_descend (VALUE operand, const char *name);

/* `==` (strict = 0) / `eql?` (strict = 1) when an operand is a Face other
   than a record array.  See ca_obj_face.c. */
int ca_face_equal (VALUE va, VALUE vb, int strict);


#endif /* CARRAY_INTERNAL_H */
