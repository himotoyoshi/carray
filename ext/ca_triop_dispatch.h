/* ---------------------------------------------------------------------------

  ca_triop_dispatch.h -- the triop kernel tables and op ids

  carray.h includes this header through carray_math_kernel.h, which
  declares the kernel type ca_triop_func_t.

  Kernel signature: fn(n, mask, src1, i1, src2, i2, src3, i3, dst, i4).
  All three operands are cast to their common data type before the kernel
  runs, and the output has that data type.  The operations are fma / fms
  / clip / select (see ext/mkkernel.rb); none of them traps on an integer
  zero divisor.

  For extensions, and fixed for the rest of 3.x: the op-id values
  (CA_TRIOP_*) and the per-operation kernel tables (ca_triop_fma[] ...).  A
  table holds one kernel per data type, indexed by the data type code
  (CA_FLOAT64 ...) below CA_NTYPE, which is fixed within 3.x.  An extension
  may assign its own ca_triop_func_t to a slot at load time, e.g.
  `ca_triop_fma[CA_FLOAT64] = my_fma;`, and the operation then uses it for
  arrays of that data type.
  The lookup and promotion helpers are carray's own and are declared in
  carray_internal.h, which is not installed.

---------------------------------------------------------------------------- */

#ifndef CA_TRIOP_DISPATCH_H
#define CA_TRIOP_DISPATCH_H

#include "carray.h"

/* ------------------------------------------------------------------- */
/* op_id enum                                                           */
/* ------------------------------------------------------------------- */

enum {
  CA_TRIOP_FMA  = 0,   /* a * b + c  (single-rounding on float)     */
  CA_TRIOP_FMS  = 1,   /* a * b - c  (single-rounding on float)     */
  CA_TRIOP_CLIP = 2,   /* min(max(a, lo), hi), NaN-preserving        */
  CA_TRIOP_SELECT = 3, /* a ? b : c  (lazy then_else)                 */

  CA_TRIOP_COUNT
};

/* ------------------------------------------------------------------- */
/* Kernel dispatch tables (per-data_type)                               */
/* ------------------------------------------------------------------- */

extern ca_triop_func_t ca_triop_fma        [CA_NTYPE];
extern ca_triop_func_t ca_triop_fms        [CA_NTYPE];
extern ca_triop_func_t ca_triop_clip       [CA_NTYPE];
extern ca_triop_func_t ca_triop_select     [CA_NTYPE];

#endif /* CA_TRIOP_DISPATCH_H */
