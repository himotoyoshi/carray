/* ---------------------------------------------------------------------------

  Float/Complex ** Integer: the exponent stays an int64 (no cast of the
  array to a wider type), and each cell is computed exactly as `a ** b`
  computes it when b is an array of that integer: the exponents -2 .. 4
  by at most two multiplications or divisions, the rest by pow / powf /
  cpow.

  Contents:
    (1) LAZY kernel table `ca_binop_ipower[CA_NTYPE]` — CABinOp dispatch
        entry taken when lazy `**` sees an Integer exponent on a
        Float / Complex receiver.  Called from ca_binop_dispatch.c.
    (2) EAGER kernels + Ruby surface `pow` / `pow!` (alias `**`).
        `rb_ca_pow{,_bang}` dispatch between ipower (Float/Complex **
        Integer) and mkkernel-generated `rb_ca_power` (general pow).

  Both paths share `ca_ipow_<type>` below.  The exponent is converted
  the way an int64 cell is converted to the base's type (through double
  for float32 / cmplx64), so the answer is the one the general power
  kernel gives for the same exponent held in an array.

---------------------------------------------------------------------------- */

#include "carray.h"
#include "ca_binop_dispatch.h"
#include <math.h>
#include <complex.h>

/* The exponents -2 .. 4 take at most two roundings, as in the power
   kernel (MkKernel.pow_short). */
#define CA_IPOW_SHORT(x, p) do {                \
    switch ( p ) {                              \
    case 2:  return (x) * (x);                  \
    case 3:  return (x) * (x) * (x);            \
    case 4:  return ((x) * (x)) * ((x) * (x));  \
    case 1:  return (x);                        \
    case 0:  return 1;                          \
    case -1: return 1 / (x);                    \
    case -2: return 1 / ((x) * (x));            \
    }                                           \
  } while (0)

static inline float32_t
ca_ipow_float32_t (float32_t x, int64_t p)
{
  CA_IPOW_SHORT(x, p);
  return powf(x, (float) (double) p);
}

static inline float64_t
ca_ipow_float64_t (float64_t x, int64_t p)
{
  CA_IPOW_SHORT(x, p);
  return pow(x, (double) p);
}

static inline cmplx64_t
ca_ipow_cmplx64_t (cmplx64_t x, int64_t p)
{
  CA_IPOW_SHORT(x, p);
  return cpow(x, (float) (double) p);
}

static inline cmplx128_t
ca_ipow_cmplx128_t (cmplx128_t x, int64_t p)
{
  CA_IPOW_SHORT(x, p);
  return cpow(x, (double) p);
}

/* Defined in ext/carray_kernels.c (mkkernel-generated general pow /
   cpow binop).  Called by rb_ca_pow{,_bang} when the fast path does
   not apply (rhs not Integer, or lhs not Float/Complex). */
extern VALUE rb_ca_power (VALUE self, VALUE other);
extern VALUE rb_ca_power_bang (VALUE self, VALUE other);

/* ========================================================================== */
/* (1) LAZY kernel table — CABinOp ipower dispatch                            */
/* ========================================================================== */

/* Kernel template: T = source/output data_type; right operand is
   int64_t.  Signature (n, m, ptr1, i1, ptr2, i2, ptr3, i3) mirrors
   the mkkernel binop kernels so the CABinOp xfer_stride dispatcher
   calls it uniformly.

   Heterogeneous binop:
     ptr1 = left  (float32/float64/cmplx64/cmplx128, vector)
     ptr2 = right (int64,                            scalar via i2=0)
     ptr3 = dst   (same data_type as left,           vector)

   Output data_type preserves the left data_type (= no cast-before
   promotion).  CAREFUL: cast-before / promo are overridden for
   CA_BINOP_IPOWER in ca_binop_dispatch.c; changing this file's
   dispatch table shape without matching that override leaks integer
   promotion into the output.

   Non-Float / non-Complex slots are NULL: lazy `**` routes only
   Float / Complex parents through IPOWER; Integer parents stay on
   the general CA_BINOP_POW path. */

#define DEFINE_LAZY_IPOWER_KERNEL(T)                                    \
static void                                                             \
ca_binop_ipower_##T (ca_size_t n, boolean8_t *m,                        \
                     char *ptr1, ca_size_t i1,                          \
                     char *ptr2, ca_size_t i2,                          \
                     char *ptr3, ca_size_t i3)                          \
{                                                                       \
  T       *q1 = (T *) ptr1, *q3 = (T *) ptr3;                           \
  int64_t *q2 = (int64_t *) ptr2;                                       \
  T       *p1, *p3;                                                     \
  int64_t *p2;                                                          \
  ca_size_t k;                                                          \
  (void) i2;  /* right is scalar broadcast (i2 == 0), q2 stays put */   \
  if ( m ) {                                                            \
    boolean8_t *pm;                                                     \
    for (k = 0; k < n; k++) {                                           \
      pm = m + k;                                                       \
      if ( ! *pm ) {                                                    \
        p1 = q1 + k*i1;                                                 \
        p2 = q2 + k*i2;                                                 \
        p3 = q3 + k*i3;                                                 \
        *p3 = ca_ipow_##T(*p1, *p2);                                    \
      }                                                                 \
    }                                                                   \
  } else {                                                              \
    for (k = 0; k < n; k++) {                                           \
      p1 = q1 + k*i1;                                                   \
      p2 = q2 + k*i2;                                                   \
      p3 = q3 + k*i3;                                                   \
      *p3 = ca_ipow_##T(*p1, *p2);                                      \
    }                                                                   \
  }                                                                     \
}

DEFINE_LAZY_IPOWER_KERNEL(float32_t)
DEFINE_LAZY_IPOWER_KERNEL(float64_t)
DEFINE_LAZY_IPOWER_KERNEL(cmplx64_t)
DEFINE_LAZY_IPOWER_KERNEL(cmplx128_t)

#undef DEFINE_LAZY_IPOWER_KERNEL

/* Per-data_type dispatch table — NULL for slots not covered (= integer /
   bool / object / fixlen / VL).  Indexed by CA_FLOAT32 .. CA_CMPLX128. */
ca_binop_func_t ca_binop_ipower[CA_NTYPE] = {
  [CA_FLOAT32]  = ca_binop_ipower_float32_t,
  [CA_FLOAT64]  = ca_binop_ipower_float64_t,
  [CA_CMPLX64]  = ca_binop_ipower_cmplx64_t,
  [CA_CMPLX128] = ca_binop_ipower_cmplx128_t,
};

/* ========================================================================== */
/* (2) EAGER kernels + Ruby surface                                            */
/* ========================================================================== */

/* Per-data_type eager kernel: writes ipower(p1[k], ipow) → p2[k] for each
   unmasked cell, using stride 1 on both input and output (= eager
   driver materialises inputs to contig before calling). */

static void
ca_ipower_float32_t (ca_size_t n, boolean8_t *m,
                     char *ptr1, int64_t ipow, char *ptr2)
{
  ca_u_float32_t *p1 = (ca_u_float32_t *) ptr1, *p2 = (ca_u_float32_t *) ptr2;
  if ( m ) {
    while (n--) {
      if ( ! *m++ ) { *p2 = ca_ipow_float32_t(*p1, ipow); }
      p1++; p2++;
    }
  }
  else
    while (n--) { (*p2) = ca_ipow_float32_t(*p1, ipow); p1++; p2++; }
}

static void
ca_ipower_float64_t (ca_size_t n, boolean8_t *m,
                     char *ptr1, int64_t ipow, char *ptr2)
{
  ca_u_float64_t *p1 = (ca_u_float64_t *) ptr1, *p2 = (ca_u_float64_t *) ptr2;
  if ( m ) {
    while (n--) {
      if ( ! *m++ ) { *p2 = ca_ipow_float64_t(*p1, ipow); }
      p1++; p2++;
    }
  }
  else
    while (n--) { (*p2) = ca_ipow_float64_t(*p1, ipow); p1++; p2++; }
}

static void
ca_ipower_cmplx64_t (ca_size_t n, boolean8_t *m,
                     char *ptr1, int64_t ipow, char *ptr2)
{
  ca_u_cmplx64_t *p1 = (ca_u_cmplx64_t *) ptr1, *p2 = (ca_u_cmplx64_t *) ptr2;
  if ( m ) {
    while (n--) {
      if ( ! *m++ ) { *p2 = ca_ipow_cmplx64_t(*p1, ipow); }
      p1++; p2++;
    }
  }
  else
    while (n--) { (*p2) = ca_ipow_cmplx64_t(*p1, ipow); p1++; p2++; }
}

static void
ca_ipower_cmplx128_t (ca_size_t n, boolean8_t *m,
                     char *ptr1, int64_t ipow, char *ptr2)
{
  ca_u_cmplx128_t *p1 = (ca_u_cmplx128_t *) ptr1, *p2 = (ca_u_cmplx128_t *) ptr2;
  if ( m ) {
    while (n--) {
      if ( ! *m++ ) { *p2 = ca_ipow_cmplx128_t(*p1, ipow); }
      p1++; p2++;
    }
  }
  else
    while (n--) { (*p2) = ca_ipow_cmplx128_t(*p1, ipow); p1++; p2++; }
}

/* The data types the ipower kernels cover; checked before any window
   opens, so the switches inside cannot fall through to a raise. */
static int
ca_ipower_type_ok (CArray *ca)
{
  switch ( ca->data_type ) {
  case CA_FLOAT32: case CA_FLOAT64: case CA_CMPLX64: case CA_CMPLX128:
    return 1;
  default:
    return 0;
  }
}

/* Eager Float/Complex ** Integer producing a fresh entity output.
 * ca is input-only, co is the write target.  Mirrors rb_ca_call_monop
 * (see carray_math* / carray_kernels.c) so operand attach is elided:
 *   alias-cheap ca -> 1-shot ca_attach, use ca->ptr directly
 *   otherwise     -> ALLOCV + ca_xfer_all(CA_XFER_GET) into a scratch
 *                    buffer, no operand attach
 * Mask goes through ca_mask_overlay_safe (also without an operand
 * mask attach).  Called by rb_ca_pow when the fast-path predicate
 * matches. */
static VALUE
rb_ca_ipower (VALUE self, VALUE other)
{
  volatile VALUE obj;
  CArray *ca, *co;
  int64_t ipow;
  boolean8_t *m;

  ipow = NUM2LL(other);

  TypedData_Get_Struct(self, CArray, &carray_data_type, ca);

  if ( ! ca_ipower_type_ok(ca) ) {
    rb_raise(rb_eCADataTypeError, "invalid data type for ipower");
  }

  co = ca_has_mask(ca) ? ca_template_safe(ca) : ca_template(ca);
  obj = ca_wrap_struct(co);

  ca_mask_overlay_safe(co, 1, ca);
  m = ( co->mask ) ? (boolean8_t *)co->mask->ptr : NULL;

  if ( ca_attach_is_alias(ca) ) {
    ca_attach(ca);   /* window: nothing raises inside */
    switch ( ca->data_type ) {
    case CA_FLOAT32:
      ca_ipower_float32_t(ca->elements, m, ca->ptr, ipow, co->ptr);  break;
    case CA_FLOAT64:
      ca_ipower_float64_t(ca->elements, m, ca->ptr, ipow, co->ptr);  break;
    case CA_CMPLX64:
      ca_ipower_cmplx64_t(ca->elements, m, ca->ptr, ipow, co->ptr);  break;
    case CA_CMPLX128:
      ca_ipower_cmplx128_t(ca->elements, m, ca->ptr, ipow, co->ptr); break;
    }
    ca_detach(ca);
  }
  else {
    volatile VALUE h1 = Qnil;
    char *p1;
    (void) h1;
    p1 = ALLOCV_N(char, h1, ca->elements * ca->bytes);
    ca_xfer_all(ca, p1, CA_XFER_GET);
    switch ( ca->data_type ) {
    case CA_FLOAT32:
      ca_ipower_float32_t(ca->elements, m, p1, ipow, co->ptr);  break;
    case CA_FLOAT64:
      ca_ipower_float64_t(ca->elements, m, p1, ipow, co->ptr);  break;
    case CA_CMPLX64:
      ca_ipower_cmplx64_t(ca->elements, m, p1, ipow, co->ptr);  break;
    case CA_CMPLX128:
      ca_ipower_cmplx128_t(ca->elements, m, p1, ipow, co->ptr); break;
    }
    ALLOCV_END(h1);
  }

  return obj;
}

static VALUE
rb_ca_ipower_bang (VALUE self, VALUE other)
{
  CArray *ca;
  int64_t ipow;
  boolean8_t *m;

  ipow = NUM2LL(other);

  TypedData_Get_Struct(self, CArray, &carray_data_type, ca);

  if ( ! ca_ipower_type_ok(ca) ) {
    rb_raise(rb_eRuntimeError, "invalid data type for ipower");
  }

  ca_attach(ca);   /* window: nothing raises inside until ca_sync_detach */

  m = ( ca->mask ) ? (boolean8_t *)ca->mask->ptr : NULL;

  switch ( ca->data_type ) {
  case CA_FLOAT32:
    ca_ipower_float32_t(ca->elements, m, ca->ptr, ipow, ca->ptr);  break;
  case CA_FLOAT64:
    ca_ipower_float64_t(ca->elements, m, ca->ptr, ipow, ca->ptr);  break;
  case CA_CMPLX64:
    ca_ipower_cmplx64_t(ca->elements, m, ca->ptr, ipow, ca->ptr);  break;
  case CA_CMPLX128:
    ca_ipower_cmplx128_t(ca->elements, m, ca->ptr, ipow, ca->ptr); break;
  }

  ca_sync_detach(ca);

  return self;
}

/* An Integer exponent beyond int64 is taken as a Float: the power is then
 * 0, 1, an infinity or NaN, as for the same exponent written as a Float.
 * Within int64 it stays an Integer for the ipower kernels. */
static VALUE
ca_pow_wide_exponent (VALUE other)
{
  if ( RB_TYPE_P(other, T_BIGNUM) &&
       ( RTEST(rb_funcall(other, rb_intern(">"), 1, LL2NUM(INT64_MAX))) ||
         RTEST(rb_funcall(other, rb_intern("<"), 1, LL2NUM(INT64_MIN))) ) ) {
    return DBL2NUM(rb_big2dbl(other));
  }
  return other;
}

/* CArray#pow(other) (alias `**`) — Float/Complex ** Integer takes the
 * ipower fast path in this file; everything else falls through to the
 * mkkernel-generated general pow/cpow (rb_ca_power in
 * ext/carray_kernels.c). */
static VALUE rb_ca_pow (VALUE self, VALUE other)
{
  volatile VALUE obj;
  CArray *ca;

  TypedData_Get_Struct(self, CArray, &carray_data_type, ca);
  if ( ca_is_float_type(ca) || ca_is_complex_type(ca) ) {
    other = ca_pow_wide_exponent(other);
  }
  if ( ( ca_is_float_type(ca) || ca_is_complex_type(ca) ) &&
       rb_obj_is_kind_of(other, rb_cInteger) ) {
    return rb_ca_ipower(self, other);
  }
  else {
    obj = rb_ca_power(self, other);
    return obj;
  }
}

/* CArray#pow!(other) — in-place variant of #pow.  Dispatch mirrors
 * rb_ca_pow (fast path for Float/Complex ** Integer, otherwise
 * general rb_ca_power_bang). */
static VALUE rb_ca_pow_bang (VALUE self, VALUE other)
{
  CArray *ca;
  TypedData_Get_Struct(self, CArray, &carray_data_type, ca);
  if ( ca_is_float_type(ca) || ca_is_complex_type(ca) ) {
    other = ca_pow_wide_exponent(other);
  }
  if ( ( ca_is_float_type(ca) || ca_is_complex_type(ca) ) &&
       rb_obj_is_kind_of(other, rb_cInteger) ) {
    return rb_ca_ipower_bang(self, other);
  }
  else {
    return rb_ca_power_bang(self, other);
  }
}

void
Init_ca_op_ipower (void)
{
  rb_define_method(rb_cCArray, "pow",  rb_ca_pow,      1);
  rb_define_method(rb_cCArray, "pow!", rb_ca_pow_bang, 1);
  rb_define_alias(rb_cCArray, "**", "pow");
}
