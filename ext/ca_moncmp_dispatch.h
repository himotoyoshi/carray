/* ---------------------------------------------------------------------------

  ca_moncmp_dispatch.h -- the unary predicate kernel tables and op ids

  carray.h includes this header through carray_math_kernel.h, which
  declares the kernel type ca_moncmp_func_t.

  A predicate writes CA_BOOLEAN output (one byte per cell).  Integer data
  types have kernels too: is_nan / is_inf write false and is_finite writes
  true, leaving the masked cells to the output mask.

  For extensions, and fixed for the rest of 3.x: the op-id values
  (CA_MONCMP_*) and the per-operation kernel tables (ca_moncmp_is_nan[]
  ...).  A table holds one kernel per data type, indexed by the data type
  code (CA_FLOAT64 ...) below CA_NTYPE, which is fixed within 3.x.  An
  extension may assign its own ca_moncmp_func_t to a slot at load time,
  e.g. `ca_moncmp_is_nan[CA_FLOAT64] = my_is_nan;`, and the operation then
  uses it for arrays of that data type.
  The lookup and promotion helpers are carray's own and are declared in
  carray_internal.h, which is not installed.

---------------------------------------------------------------------------- */

#ifndef CA_MONCMP_DISPATCH_H
#define CA_MONCMP_DISPATCH_H

#include "carray.h"

/* ------------------------------------------------------------------- */
/* op_id enum                                                           */
/* ------------------------------------------------------------------- */

enum {
  CA_MONCMP_IS_NAN     = 0,
  CA_MONCMP_IS_INF     = 1,
  CA_MONCMP_IS_FINITE  = 2,
  CA_MONCMP_IS_INVALID = 3,
  CA_MONCMP_SIGNBIT    = 4,

  CA_MONCMP_COUNT
};

/* ------------------------------------------------------------------- */
/* Kernel dispatch tables (per-data_type)                               */
/* ------------------------------------------------------------------- */

/* The per-data_type moncmp kernel tables (mkkernel-generated, write
   boolean8_t output).  */
extern ca_moncmp_func_t ca_moncmp_is_nan     [CA_NTYPE];
extern ca_moncmp_func_t ca_moncmp_is_inf     [CA_NTYPE];
extern ca_moncmp_func_t ca_moncmp_is_finite  [CA_NTYPE];
extern ca_moncmp_func_t ca_moncmp_is_invalid [CA_NTYPE];
extern ca_moncmp_func_t ca_moncmp_signbit    [CA_NTYPE];

#endif /* CA_MONCMP_DISPATCH_H */
