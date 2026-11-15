/* ---------------------------------------------------------------------------

  ca_bincmp_dispatch.h -- the comparison kernel tables and op ids

  carray.h includes this header through carray_math_kernel.h, which
  declares the kernel type ca_bincmp_func_t.

  A comparison writes CA_BOOLEAN output (one byte per cell).  Both
  operands are cast to their common data type before the kernel runs.

  For extensions, and fixed for the rest of 3.x: the op-id values
  (CA_BINCMP_*) and the per-operation kernel tables (ca_bincmp_lt[] ...).
  A table holds one kernel per data type, indexed by the data type code
  (CA_FLOAT64 ...) below CA_NTYPE, which is fixed within 3.x.  An extension
  may assign its own ca_bincmp_func_t to a slot at load time, e.g.
  `ca_bincmp_lt[CA_FLOAT64] = my_lt;`, and the operation then uses it for
  arrays of that data type.
  The lookup and promotion helpers are carray's own and are declared in
  carray_internal.h, which is not installed.

---------------------------------------------------------------------------- */

#ifndef CA_BINCMP_DISPATCH_H
#define CA_BINCMP_DISPATCH_H

#include "carray.h"

/* ------------------------------------------------------------------- */
/* op_id enum                                                           */
/* ------------------------------------------------------------------- */

enum {
  CA_BINCMP_LT       = 0,
  CA_BINCMP_GT       = 1,
  CA_BINCMP_LE       = 2,
  CA_BINCMP_GE       = 3,
  CA_BINCMP_EQ       = 4,
  CA_BINCMP_NE       = 5,
  CA_BINCMP_FEQ      = 6,   /* float ε-equal, eps stored in CABinCmp.tol tail */
  /* Tolerance-bearing predicates, tol stored in CABinCmp.tol tail */
  CA_BINCMP_IS_CLOSE = 7,   /* |a - b| <= tol (absolute) */
  CA_BINCMP_IS_EQUIV = 8,   /* |a - b| / max(|a|, |b|) <= tol (relative) */

  CA_BINCMP_COUNT
};

/* ------------------------------------------------------------------- */
/* Kernel dispatch tables (per-data_type)                               */
/* ------------------------------------------------------------------- */

/* The per-data_type bincmp kernel tables (mkkernel-generated, write
   boolean8_t output).  */
extern ca_bincmp_func_t ca_bincmp_lt       [CA_NTYPE];
extern ca_bincmp_func_t ca_bincmp_gt       [CA_NTYPE];
extern ca_bincmp_func_t ca_bincmp_le       [CA_NTYPE];
extern ca_bincmp_func_t ca_bincmp_ge       [CA_NTYPE];
extern ca_bincmp_func_t ca_bincmp_eq       [CA_NTYPE];
extern ca_bincmp_func_t ca_bincmp_ne       [CA_NTYPE];
extern ca_bincmp_func_t ca_bincmp_feq      [CA_NTYPE];
extern ca_bincmp_func_t ca_bincmp_is_close [CA_NTYPE];
extern ca_bincmp_func_t ca_bincmp_is_equiv [CA_NTYPE];

#endif /* CA_BINCMP_DISPATCH_H */
