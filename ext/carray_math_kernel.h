/* ---------------------------------------------------------------------------

  carray_math_kernel.h -- the element-wise kernel types, for an extension
                          that replaces a slot of a kernel table

  carray.h includes this header, and this header includes the five
  per-family dispatch headers (ca_monop_dispatch.h ...), which declare the
  per-operation kernel tables (ca_monop_sin[CA_NTYPE], ...).  An extension
  may assign its own kernel to a slot of a table at load time, e.g.
  `ca_monop_sin[CA_FLOAT64] = my_vector_sin;`.

  For extensions, and fixed for the rest of 3.x: the five kernel function
  types (ca_monop_func_t, ca_binop_func_t, ca_triop_func_t,
  ca_moncmp_func_t, ca_bincmp_func_t) and the five *_not_implement
  functions, which the generated tables hold where an operation has no
  kernel for a data type.  The drivers that run a table over arrays
  (rb_ca_call_monop ...) are carray's own and are declared in
  carray_internal.h, which is not installed.

  The function types must precede the dispatch-header includes: the tables
  are typed with them.

---------------------------------------------------------------------------- */

#ifndef CARRAY_MATH_KERNEL_H
#define CARRAY_MATH_KERNEL_H

#include "carray.h"

/* -------------------------------------------------------------------- */
/* Element-wise kernel calling-convention typedefs                      */
/* -------------------------------------------------------------------- */

typedef void (*ca_monop_func_t)(ca_size_t n, boolean8_t *m,
                                char *ptr1, ca_size_t i1,
                                char *ptr2, ca_size_t i2);
typedef void (*ca_binop_func_t)(ca_size_t n, boolean8_t *m,
                                char *ptr1, ca_size_t i1,
                                char *ptr2, ca_size_t i2,
                                char *ptr3, ca_size_t i3);
typedef void (*ca_triop_func_t)(ca_size_t n, boolean8_t *m,
                                char *ptr1, ca_size_t i1,
                                char *ptr2, ca_size_t i2,
                                char *ptr3, ca_size_t i3,
                                char *ptr4, ca_size_t i4);
typedef void (*ca_moncmp_func_t)(ca_size_t n, boolean8_t *m,
                                 char *ptr1, ca_size_t i1,
                                 boolean8_t *ptr2, ca_size_t i2);
/* Every bincmp kernel takes the runtime tolerance `tol`.  The kernels of
   the tolerance-free comparisons (eq / ne / lt / gt / le / ge / feq ...)
   ignore it; is_close and is_equiv read it in the comparison. */
typedef void (*ca_bincmp_func_t)(ca_size_t n, boolean8_t *m,
                                 char *ptr1, ca_size_t b1, ca_size_t i1,
                                 char *ptr2, ca_size_t b2, ca_size_t i2,
                                 char *ptr3, ca_size_t b3, ca_size_t i3,
                                 double tol);

/* -------------------------------------------------------------------- */
/* Placeholder kernels for a data type without an implementation         */
/* -------------------------------------------------------------------- */

/* What the generated tables hold where an operation has no kernel for a
   data type.  Each raises. */
void  ca_monop_not_implement(ca_size_t n, boolean8_t *m,
                                char *ptr1, ca_size_t i1,
                                char *ptr2, ca_size_t i2) __attribute__((noreturn));
void  ca_binop_not_implement(ca_size_t n, boolean8_t *m,
                                char *ptr1, ca_size_t i1,
                                char *ptr2, ca_size_t i2,
                                char *ptr3, ca_size_t i3) __attribute__((noreturn));
void  ca_triop_not_implement(ca_size_t n, boolean8_t *m,
                                char *ptr1, ca_size_t i1,
                                char *ptr2, ca_size_t i2,
                                char *ptr3, ca_size_t i3,
                                char *ptr4, ca_size_t i4) __attribute__((noreturn));
void  ca_moncmp_not_implement(ca_size_t n, boolean8_t *m,
                                 char *ptr1, ca_size_t i1,
                                 boolean8_t *ptr2, ca_size_t i2) __attribute__((noreturn));
void  ca_bincmp_not_implement(ca_size_t n, boolean8_t *m,
                                 char *ptr1, ca_size_t b1, ca_size_t i1,
                                 char *ptr2, ca_size_t b2, ca_size_t i2,
                                 char *ptr3, ca_size_t b3, ca_size_t i3,
                                 double tol) __attribute__((noreturn));

/* -------------------------------------------------------------------- */
/* Per-data_type kernel dispatch tables + op_id enums                   */
/* (must come after the func typedefs above — the tables are typed       */
/* with them).                                                           */
/* -------------------------------------------------------------------- */

#include "ca_monop_dispatch.h"
#include "ca_binop_dispatch.h"
#include "ca_triop_dispatch.h"
#include "ca_bincmp_dispatch.h"
#include "ca_moncmp_dispatch.h"

#endif /* CARRAY_MATH_KERNEL_H */
