/* ---------------------------------------------------------------------------

  ca_iter_substrate.h

  Internal substrate shared between the descriptor framework
  (ca_axis_dispatch.c), the CAStride family (ca_obj_stride.c), and the
  kernel iterator (ca_kernel_iterator.c).

  This header is internal to carray and carries no contract: anything in
  it may change or go away in any release, 3.x patch releases included.
  carray_internal.h includes it, so carray's own sources get it from
  `#include "carray.h"`; it is not installed (see ext/extconf.rb
  $INSTALLFILES).  It ships in the gem's ext/ directory only because
  carray is built from it there; an extension that puts that directory on
  its include path must still not include it.  A kernel uses the author
  surface of ca_kernel_iterator.h instead.

  The helpers are defined in ca_axis_dispatch.c and ca_obj_stride.c and
  used by those files and by ca_kernel_iterator.c.  The inline helper is
  defined here so that it inlines into each translation unit that uses it.

  --------------------------------------------------------------------------- */

#ifndef CA_ITER_SUBSTRATE_H
#define CA_ITER_SUBSTRATE_H 1

#include "carray.h"

/* ==========================================================================
   ca_axis_dispatch.c substrate
   ========================================================================== */

/* Merges adjacent STRIDE axes in place when the outer axis's effective
   byte stride (step * pstride) equals the inner axis's count times its
   effective byte stride, and repeats until no pair merges.  axes,
   pstrides and mdim are rewritten together, and the merged ndim is
   written back to *ndim_inout. */
void ca_axis_dispatch_merge (ca_axis_desc_t *axes,
                             ca_size_t      *pstrides,
                             ca_size_t      *mdim,
                             int8_t         *ndim_inout);

/* Finds the innermost run of STRIDE axes with step 1 that is contiguous
   in the parent (the slab).  Sets *slab_start to the first axis of the
   run (ndim when there is none), *slab_bytes to the bytes the run spans,
   and *slab_base to the byte offset of its first cell. */
void ca_axis_dispatch_layout (ca_axis_desc_t  *axes,
                              const ca_size_t *pstrides,
                              const ca_size_t *mdim,
                              int8_t           ndim,
                              ca_size_t        bytes,
                              int8_t          *slab_start,
                              ca_size_t       *slab_bytes,
                              ca_size_t       *slab_base);

/* Copies axes into out_axes, builds the parent byte strides from
   parent_axis_dims, and merges adjacent axes with ca_axis_dispatch_merge.
   Each out_* array must hold CA_RANK_MAX entries.  The result is read
   from parent_axis_dims, not from parent->dim, so a view may describe
   its parent with a different number of axes than the parent has. */
void ca_axis_dispatch_prepare (const ca_size_t      *parent_axis_dims,
                               const ca_axis_desc_t *axes,
                               int8_t                ndim,
                               ca_size_t             bytes,
                               ca_axis_desc_t       *out_axes,
                               ca_size_t            *out_pstrides,
                               ca_size_t            *out_mdim,
                               int8_t               *out_ndim);

/* Fills prefix[0 .. slab_start-1] with the axes outside the slab, each
   classified once (STRIDE / INDEX / SHIFT) with its byte offsets
   precomputed.  axes and pstrides are the merged layout, and slab_start
   comes from ca_axis_dispatch_layout. */
void ca_axis_dispatch_classify_prefix (const ca_axis_desc_t *axes,
                                       const ca_size_t      *pstrides,
                                       int8_t                slab_start,
                                       ca_op_prefix_axis_t  *prefix);

/* Byte offset into the parent of the prefix position idx[0 ..
   slab_start-1], from the classified prefix.  It is static inline so
   that it inlines into each translation unit that uses it.  A SHIFT axis
   applies ca_bounds_normalize_index; when the normalised index is still
   out of bounds, *oob is set to 1 and 0 is returned, and the caller
   decides whether to skip the slab or fill it. */
static inline ca_size_t
ca_axis_dispatch_prefix_offset (const ca_op_prefix_axis_t *prefix,
                                const ca_size_t           *idx,
                                int8_t                     slab_start,
                                int                       *oob)
{
  ca_size_t off = 0;
  int8_t    k;
  *oob = 0;
  for ( k = 0; k < slab_start; k++ ) {
    if ( prefix[k].kind == CA_OP_AXIS_STRIDE ) {
      off += prefix[k].byte_start + idx[k] * prefix[k].byte_step;
    } else if ( prefix[k].kind == CA_OP_AXIS_INDEX ) {
      off += prefix[k].indices[idx[k]] * prefix[k].byte_pstride;
    } else {  /* SHIFT */
      ca_size_t pi = prefix[k].shift_start + idx[k] * prefix[k].shift_step;
      if ( pi < 0 || pi >= prefix[k].size0 ) {
        pi = ca_bounds_normalize_index(prefix[k].policy,
                                       prefix[k].size0, pi);
        if ( pi < 0 || pi >= prefix[k].size0 ) {
          *oob = 1;
          return 0;
        }
      }
      off += pi * prefix[k].byte_pstride;
    }
  }
  return off;
}

/* Per-slab callback driver.  ca_axis_dispatch_for_each_slab merges and
   lays out the axes, walks the prefix axes in row-major order, and calls
   cb once for each slab with:
     slab_off  = the slab's byte offset into the parent
     oob       = 1 when a SHIFT axis puts the slab out of bounds, else 0
     slab_n    = the slab's span in bytes (the same for every slab)
     ctx       = the caller's cookie; the callback advances its own
                 buffer position through it
   When the whole view is one slab, cb is called once with oob = 0; an
   empty view (total_elements == 0) gets no call.  The gather, scatter and
   fill of the descriptor engine are callbacks on this driver.

   slab_off is an offset, not a pointer into the parent: a fill that
   writes through the parent's own slots rather than a borrowed buffer has
   no parent->ptr to offset from.  A callback that needs the pointer adds
   parent->ptr itself, from its own ctx. */
typedef void (*ca_slab_cb_t) (ca_size_t   slab_off,
                              int         oob,
                              ca_size_t   slab_n,
                              void       *ctx);

void ca_axis_dispatch_for_each_slab (CArray          *parent,
                                     const ca_size_t *parent_axis_dims,
                                     ca_axis_desc_t  *axes,
                                     int8_t           ndim,
                                     ca_size_t        bytes,
                                     ca_size_t        total_elements,
                                     ca_slab_cb_t     cb,
                                     void            *ctx);

/* ==========================================================================
   ca_obj_stride.c substrate
   ========================================================================== */

/* Strided gather (scatter = 0) or scatter (scatter = 1) of the cells of
   ca between ca's own buffer (ca->ptr, row-major) and the memory at
   base, walked with the caller's byte strides instead of ca's.  The copy
   and sync paths pass the root's buffer plus the offset composed from a
   CAStride chain. */
void ca_stride_xfer_with_layout (CAStride *ca, int scatter, char *base,
                                 const ca_size_t *strides);

/* Shared strided-region walker for ca_xfer_stride_dispatch (carray_core.c)
   and ca_stride_func_xfer_stride (ca_obj_stride.c).  Caller computes any
   base offset into src_base and supplies byte strides in src_strides[];
   the helper applies slab merge, 2-D tile-block transpose at the inner
   pair, and a general outer-prefix odometer with per-iter slab memcpy.
   `data` is the contig side (row-major over counts in `bytes` per cell).
   `dir` is CA_XFER_GET (src -> data) or CA_XFER_PUT (data -> src). */
void ca_xfer_strided_walk (char            *src_base,
                           ca_size_t        bytes,
                           int8_t           ndim,
                           const ca_size_t *counts,
                           const ca_size_t *src_strides,
                           char            *data,
                           int              dir);

/* Rewrites a CAStride layout in place: drops the axes of dim 1 and
   merges adjacent axes whose strides compose to a single run (the outer
   stride equals the inner stride times the inner dim), keeping at least
   one axis.  The merged ndim is written back to *ndim_inout. */
void ca_stride_merge_axes (ca_size_t *strides,
                           ca_size_t *dim,
                           int8_t    *ndim_inout);

/* Typed strided gather/scatter for one row of n cells of `bytes` width.
   strided_step is a byte stride and may be negative.  The helpers are
   static inline so that the typed inner loops inline at every call site
   (ca_obj_stride.c, ca_transform_common.c, ca_kernel_iterator.c and
   carray_core.c call them on hot paths). */
#define CA_STRIDE_GATHER_TYPED(T)                                     \
  do {                                                                \
    T *dp = (T *) contig;                                             \
    const char *sp = strided;                                         \
    ca_size_t i;                                                      \
    for (i = 0; i < n; i++) {                                         \
      T v;                                                            \
      memcpy(&v, sp, sizeof(T));                                      \
      *dp++ = v;                                                      \
      sp += strided_step;                                             \
    }                                                                 \
  } while (0)

#define CA_STRIDE_SCATTER_TYPED(T)                                    \
  do {                                                                \
    char *dp = strided;                                               \
    const T *sp = (const T *) contig;                                 \
    ca_size_t i;                                                      \
    for (i = 0; i < n; i++) {                                         \
      T v = *sp++;                                                    \
      memcpy(dp, &v, sizeof(T));                                      \
      dp += strided_step;                                             \
    }                                                                 \
  } while (0)

static inline void
ca_stride_gather_run (char *contig, const char *strided,
                      ca_size_t bytes, ca_size_t n, ca_size_t strided_step)
{
  if (strided_step == bytes) {
    memcpy(contig, strided, n * bytes);
    return;
  }
  switch (bytes) {
  case 1:  CA_STRIDE_GATHER_TYPED(int8_t);  return;
  case 2:  CA_STRIDE_GATHER_TYPED(int16_t); return;
  case 4:  CA_STRIDE_GATHER_TYPED(int32_t); return;
  case 8:  CA_STRIDE_GATHER_TYPED(int64_t); return;
  default: break;
  }
  ca_size_t i;
  for (i = 0; i < n; i++) {
    memcpy(contig, strided, bytes);
    contig += bytes;
    strided += strided_step;
  }
}

static inline void
ca_stride_scatter_run (char *strided, const char *contig,
                       ca_size_t bytes, ca_size_t n, ca_size_t strided_step)
{
  if (strided_step == bytes) {
    memcpy(strided, contig, n * bytes);
    return;
  }
  switch (bytes) {
  case 1:  CA_STRIDE_SCATTER_TYPED(int8_t);  return;
  case 2:  CA_STRIDE_SCATTER_TYPED(int16_t); return;
  case 4:  CA_STRIDE_SCATTER_TYPED(int32_t); return;
  case 8:  CA_STRIDE_SCATTER_TYPED(int64_t); return;
  default: break;
  }
  ca_size_t i;
  for (i = 0; i < n; i++) {
    memcpy(strided, contig, bytes);
    strided += strided_step;
    contig += bytes;
  }
}

/* ==========================================================================
   ca_transform_common.c substrate
   ========================================================================== */

/* Per-view transform callback for a contig row of n cells (GET or PUT).
   `src` is parent_bytes per cell, `dst` is view_bytes per cell (or swapped
   for PUT).  Used by ca_xfer_stride_transform_fused. */
typedef void (*ca_transform_row_fn)(
    ca_size_t n,
    CArray *src_arr, char *src_row,
    CArray *dst_arr, char *dst_row);

/* Fused walk for a view that converts each cell (CAFake, CAByteSwap):
   composes the request down to the root, then for each inner row gathers
   and converts (GET) or converts and scatters (PUT).  It uses no
   whole-view scratch buffer and does not attach the view.  Returns 1
   when it did the transfer, and 0 when the request does not qualify;
   the caller then takes its own path. */
int ca_xfer_stride_transform_fused (
    CArray   *view,
    CArray   *parent,
    ca_size_t *starts,
    ca_size_t *counts,
    ca_size_t *strides,
    char     *data,
    int       dir,
    ca_transform_row_fn xform_get,
    ca_transform_row_fn xform_put);

/* ==========================================================================
   Innermost-STRIDE strided alias for descriptor-routed views
   ========================================================================== */

/* Whether the innermost axis (descs[ndim-1]) is of STRIDE kind.  This is
   the minimum requirement for the kernel iterator to hand a strided
   alias of a descriptor-routed view (CAWindow, CAShift, CASelectAxis,
   CAGrid) to a kernel.  The outer axes may be of any kind (STRIDE /
   INDEX / SHIFT); the walk visits them as a prefix and computes the
   offset of each position from them. */
int ca_axis_dispatch_is_innermost_stride (const ca_axis_desc_t *descs,
                                          int8_t                ndim);

/* Whether any outer axis (descs[0 .. ndim-2]) is of SHIFT kind.  When it
   is, a walk that aliases the parent needs a scratch fill slab, so that
   an out-of-bounds position of the outer axes yields a contiguous slab
   of the fill value instead of a pointer outside the parent.  When it is
   not, every outer position can yield parent->ptr + offset directly. */
int ca_axis_dispatch_outer_has_shift (const ca_axis_desc_t *descs,
                                      int8_t                ndim);

#endif /* CA_ITER_SUBSTRATE_H */
