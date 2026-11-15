/* ---------------------------------------------------------------------------

  ca_axis_descriptor.h

  Per-axis descriptor framework — shared C-level vocabulary that lets
  CASelectAxis, CAGrid, CASelect, CAWindow, CAShift, and future
  per-axis-mixed views describe each axis the same way so a common
  attach dispatch engine (ca_axis_dispatch.c) can drive them uniformly.

  This header is internal to carray and carries no contract: anything in
  it may change or go away in any release, 3.x patch releases included.
  ca_kernel_iterator.h and carray_internal.h include it only when carray
  itself is built, and it is not installed (see ext/extconf.rb
  $INSTALLFILES).  It ships in the gem's ext/ directory only because
  carray is built from it there; an extension that puts that directory on
  its include path must still not include it.  ca_iter_state, which carray's engine fills with these
  descriptors, shows an extension only its frozen fields.

  In-tree consumers (ca_obj_grid.c, ca_obj_select.c, ca_obj_select_axis.c,
  ca_obj_window.c, ca_iter_substrate.h, ca_kernel_iterator.c) pick this up
  transitively from carray.h without an explicit include.

  --------------------------------------------------------------------------- */

#ifndef CA_AXIS_DESCRIPTOR_H
#define CA_AXIS_DESCRIPTOR_H 1

/* Depends on int8_t / uint8_t / ca_size_t typedefs from carray.h.
   ca_kernel_iterator.h includes this header, after carray.h has declared
   those typedefs, because the engine's fields of ca_iter_state hold
   ca_axis_desc_t and ca_op_prefix_axis_t. */

/* ---- per-axis descriptor types --------------------------------------------

   STRIDE = linear stride axis: parent index = start + i*step,
            i in [0, count).  Subsumes nil / Integer / Range index args.
   INDEX  = integer index axis:  parent index = indices[i],
            i in [0, count).  Subsumes integer-array (CAGrid)
            and boolean-mask-after-snapshot (CASelectAxis) axes.
   SHIFT  = bound-aware stride axis (CAWindow/CAShift):
            parent index = start + i*step normalised by `policy`
            (CA_BOUNDS_FILL / PERIODIC / REFLECT / NEAREST / ...)
            against `size0` (= parent dim along this axis).  When
            normalisation fails (still out of range, e.g. FILL
            policy), the engine writes `bound_fill` to the gather
            buffer (or skips the parent write on scatter). */
typedef enum {
  CA_AXIS_KIND_STRIDE = 0,
  CA_AXIS_KIND_INDEX  = 1,
  CA_AXIS_KIND_SHIFT  = 2
} ca_axis_kind_t;

typedef struct {
  ca_axis_kind_t  kind;
  ca_size_t       count;     /* output size contributed by this axis */
  /* STRIDE / SHIFT fields (unused / undefined when kind == INDEX) */
  ca_size_t       start;
  ca_size_t       step;
  /* INDEX-only field (unused / NULL when kind != INDEX).
     Ownership: borrowed from the producer view; lifetime tied to
     the view that produced the descriptor array.  A consumer must not
     free or mutate it. */
  ca_size_t      *indices;
  /* SHIFT-only fields (unused / undefined when kind != SHIFT) */
  ca_size_t       size0;     /* parent dim along this axis (bounds check) */
  uint8_t         policy;    /* CA_BOUNDS_FILL / PERIODIC / REFLECT / ... */
} ca_axis_desc_t;

/* A prefix axis, classified once before the walk.

   Inner per-iteration offset contribution for prefix axis k:
     STRIDE: poff += byte_start + idx[k] * byte_step
     INDEX : poff += indices[idx[k]] * byte_pstride
     SHIFT : (bound-checked, see ca_axis_dispatch_prefix_offset)

   Quantities are pre-multiplied by pstrides[k] at setup time so the
   inner loop spends one multiply per axis. */

typedef enum {
  CA_OP_AXIS_STRIDE = 0,
  CA_OP_AXIS_INDEX  = 1,
  CA_OP_AXIS_SHIFT  = 2    /* bound-aware (CAWindow / CAShift) */
} ca_op_axis_kind_t;

typedef struct {
  ca_op_axis_kind_t  kind;
  ca_size_t          count;
  /* STRIDE / SHIFT modes */
  ca_size_t          byte_start;   /* = start * pstride */
  ca_size_t          byte_step;    /* = step  * pstride */
  /* INDEX-mode (kind == CA_OP_AXIS_INDEX) */
  const ca_size_t   *indices;
  ca_size_t          byte_pstride; /* = pstride */
  /* SHIFT-only fields */
  ca_size_t          shift_start;
  ca_size_t          shift_step;
  ca_size_t          size0;        /* parent dim along this axis */
  uint8_t            policy;       /* CA_BOUNDS_FILL / PERIODIC / ... */
} ca_op_prefix_axis_t;

/* ---- producer interface --------------------------------------------------

   A producer writes one entry per descriptor axis into `out`
   (caller-allocated) and `out_parent_dims` (caller-allocated, sized
   CA_RANK_MAX).  The producers declared here are CASelectAxis and CAGrid;
   CASelect and CAWindow have their own (ca_select_describe_axes /
   ca_window_describe_axes).

   `out_parent_dims[k]` is the **effective** parent dim along descriptor
   axis k — for CASelectAxis / CAGrid this is just `parent->dim[k]`, but
   for a flat-index view (CASelect) it is
   `{parent->elements}` (a single-axis flat view of parent).  This
   decouples descriptor.ndim from parent.ndim so the engine can drive
   views whose iteration axes don't match the parent's physical shape.

   Pointer arguments are typed `void *` here to avoid pulling the
   private CASelectAxis / CAGrid struct definitions (which live in
   their respective .c files) into this header.  Each implementation
   casts to its concrete type inside the .c file.

   An INDEX axis has no way to say "no cell": a CAGrid index that is
   masked (a hole) is written as index 0, so a caller driving a holed grid
   through the engine reads and writes parent cell 0 there. */
void ca_select_axis_describe_axes (void *ca, ca_axis_desc_t *out,
                                   ca_size_t *out_parent_dims);
void ca_grid_describe_axes        (void *ca, ca_axis_desc_t *out,
                                   ca_size_t *out_parent_dims);

/* ---- common attach engine -------------------------------------------------

   Drives gather from `parent` into an output buffer driven by the
   per-axis descriptor array.  Caller must have parent attached before
   invoking.

   `parent_axis_dims[ndim]` carries the effective parent dim per
   descriptor axis (see producer interface above).  The engine never
   reads `parent->dim` directly — it only reads `parent->ptr` for
   data access — which is what allows flat-index views to lie about
   parent's apparent shape.

   `bound_fill` is the bytes-wide value written into gather output
   cells whose SHIFT axes resolve to an out-of-bounds parent index.
   Pass NULL when no SHIFT axis is present (CASelectAxis / CAGrid /
   CASelect); the engine ignores it.  On scatter, the engine simply skips
   parent writes for OOB cells regardless of bound_fill.  A SHIFT axis
   under the RUBY or STRICT policy raises IndexError part way through the
   walk for an index outside the parent.

   _gather — caller provides out_buf (must be sized total_elements*bytes)
   _attach — wrapper that mallocs the buffer; caller xfrees

   Returns a 1-byte placeholder when total_elements == 0 (the
   _attach variant); _gather becomes a no-op in that case.

   Forward-declare struct _CArray so these declarations can sit in a
   stand-alone header without dragging in the full CArray definition. */
struct _CArray;
void  ca_axis_dispatch_gather  (struct _CArray  *parent,
                                const ca_size_t *parent_axis_dims,
                                ca_axis_desc_t  *axes,
                                int8_t           ndim,
                                ca_size_t        bytes,
                                ca_size_t        total_elements,
                                const void      *bound_fill,
                                char            *out_buf);
char *ca_axis_dispatch_attach  (struct _CArray  *parent,
                                const ca_size_t *parent_axis_dims,
                                ca_axis_desc_t  *axes,
                                int8_t           ndim,
                                ca_size_t        bytes,
                                ca_size_t        total_elements,
                                const void      *bound_fill);
void  ca_axis_dispatch_scatter (struct _CArray  *parent,
                                const ca_size_t *parent_axis_dims,
                                ca_axis_desc_t  *axes,
                                int8_t           ndim,
                                ca_size_t        bytes,
                                ca_size_t        total_elements,
                                const char      *in_buf);
/* Broadcast scatter: write the single value `val` (bytes wide) into
   every selected parent cell.
   (SHIFT axis OOB cells are skipped — fill semantics aren't
   meaningful for broadcast-write since the destination value already
   IS the broadcast value.) */
void  ca_axis_dispatch_fill_value (struct _CArray  *parent,
                                   const ca_size_t *parent_axis_dims,
                                   ca_axis_desc_t  *axes,
                                   int8_t           ndim,
                                   ca_size_t        bytes,
                                   ca_size_t        total_elements,
                                   const void      *val);

/* As above, but each slab is handed to the parent as a region of its own via
   ca_fill_stride, so a parent that has to be materialised to be addressed is
   never gathered and written back whole to set the cells this view selected. */
void  ca_axis_dispatch_fill_value_via_parent (struct _CArray  *parent,
                                              const ca_size_t *parent_axis_dims,
                                              ca_axis_desc_t  *axes,
                                              int8_t           ndim,
                                              ca_size_t        bytes,
                                              ca_size_t        total_elements,
                                              const void      *val);

#endif /* CA_AXIS_DESCRIPTOR_H */
