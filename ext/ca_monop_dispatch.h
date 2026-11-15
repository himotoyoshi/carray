/* ---------------------------------------------------------------------------

  ca_monop_dispatch.h -- the monop kernel tables and op ids

  carray.h includes this header through carray_math_kernel.h, which
  declares the kernel type ca_monop_func_t.

  For extensions, and fixed for the rest of 3.x: the op-id values
  (CA_MONOP_*) and the per-operation kernel tables (ca_monop_sin[] ...).  A
  table holds one kernel per data type, indexed by the data type code
  (CA_FLOAT64 ...) below CA_NTYPE, which is fixed within 3.x.  An extension
  may assign its own ca_monop_func_t to a slot at load time, e.g.
  `ca_monop_sin[CA_FLOAT64] = my_vector_sin;`, and the operation then uses
  it for arrays of that data type.
  The lookup and promotion helpers are carray's own and are declared in
  carray_internal.h, which is not installed.

---------------------------------------------------------------------------- */

#ifndef CA_MONOP_DISPATCH_H
#define CA_MONOP_DISPATCH_H

#include "carray.h"

/* ------------------------------------------------------------------- */
/* op_id enum                                                           */
/* ------------------------------------------------------------------- */

/* Three contiguous segments of normal op_ids, followed by a CAST segment
   offset at CA_MONOP_CAST_BASE.

   Numeric assignments are stable — callers and Ruby constants reference
   them by name only.  */
enum {
  /* Preserve-data_type monop (8) */
  CA_MONOP_ZERO    =  0,
  CA_MONOP_ONE     =  1,
  CA_MONOP_FRAC    =  2,
  CA_MONOP_NEG     =  3,
  CA_MONOP_BIT_NEG =  4,
  CA_MONOP_ABS_I   =  5,
  CA_MONOP_CONJ    =  6,
  CA_MONOP_NOT     =  7,

  /* Preserve-data_type monfunc (4) */
  CA_MONOP_CEIL    =  8,
  CA_MONOP_FLOOR   =  9,
  CA_MONOP_ROUND   = 10,
  CA_MONOP_RCP     = 11,

  /* Widening monfunc (22) */
  CA_MONOP_WIDENING_BEGIN = 12,
  CA_MONOP_RAD     = 12,
  CA_MONOP_DEG     = 13,
  CA_MONOP_SQRT    = 14,
  CA_MONOP_EXP     = 15,
  CA_MONOP_EXP2    = 16,
  CA_MONOP_EXP10   = 17,
  CA_MONOP_LOG     = 18,
  CA_MONOP_LOG10   = 19,
  CA_MONOP_LOG2    = 20,
  CA_MONOP_LOGB    = 21,
  CA_MONOP_SIN     = 22,
  CA_MONOP_COS     = 23,
  CA_MONOP_TAN     = 24,
  CA_MONOP_ASIN    = 25,
  CA_MONOP_ACOS    = 26,
  CA_MONOP_ATAN    = 27,
  CA_MONOP_SINH    = 28,
  CA_MONOP_COSH    = 29,
  CA_MONOP_TANH    = 30,
  CA_MONOP_ASINH   = 31,
  CA_MONOP_ACOSH   = 32,
  CA_MONOP_ATANH   = 33,
  CA_MONOP_WIDENING_END = 34,    /* exclusive sentinel */

  /* byte_swap is a single op_id with a per-data_type kernel table
     (= data_type-preserving, output.bytes == input.bytes,
     CMPLX halves swapped independently inside the kernel).  Placed
     after WIDENING_END so the widening check (op_id < WIDENING_END)
     correctly classifies it as preserve.  kernel_lookup dispatches to
     ca_monop_byte_swap[in_data_type] (ext/ca_op_byte_swap.c).  */
  CA_MONOP_BYTE_SWAP = 35,

  /* imag_i (= cimag for complex stored into the same-data_type slot, 0 for
     numeric).  Same trick as abs_i: data_type-preserving kernel that puts
     the desired value in the real component so a downstream
     cast-to-float picks it up.  Powers the lazy `.imag` chain (= 2-node
     for complex parent, 1-node for non-complex).  */
  CA_MONOP_IMAG_I  = 36,

  /* More monop / monfunc ops, placed after IMAG_I so the ids of the
     12..33 widening segment stay as they are.  `ca_monop_is_widening`
     also recognises EXPM1 / LOG1P / RSQRT.  */
  CA_MONOP_EXPM1   = 37,    /* widening:  exp(x) - 1 */
  CA_MONOP_LOG1P   = 38,    /* widening:  log(1 + x) */
  CA_MONOP_RSQRT   = 39,    /* widening:  1 / sqrt(x) */
  CA_MONOP_TRUNC   = 40,    /* preserve:  toward-zero (int identity, float trunc) */
  CA_MONOP_SQUARE  = 41,    /* preserve:  x * x */

  /* Angle normalisation: widening monfunc — integer auto-casts to f64,
     float in / float out preserve.  */
  CA_MONOP_DEG_360 = 42,    /* widening:  fold into [0, 360)   */
  CA_MONOP_DEG_180 = 43,    /* widening:  fold into [-180, 180) */
  CA_MONOP_RAD_2PI = 44,    /* widening:  fold into [0, 2pi)    */
  CA_MONOP_RAD_PI  = 45,    /* widening:  fold into [-pi, pi)   */

  CA_MONOP_SIGN    = 46,    /* preserve:  sign function (-1/0/1 for real,
                               unit vector for complex, 0/1 for uint/bool) */
  CA_MONOP_ARG_I   = 47,    /* preserve:  writes carg(z) into the slot
                               (float in-place, complex real component).
                               A chain cast_<float> extracts the real part
                               for the user-facing `arg` result — same
                               pattern as abs_i / imag_i. */

  /* Cast ops live in a separate range so they cannot collide with the
     normal ops.  cast-to-data_type-X has op_id = CA_MONOP_CAST_BASE + X.  */
  CA_MONOP_CAST_BASE = 100,
};

/* ------------------------------------------------------------------- */
/* Kernel dispatch tables (per-data_type)                               */
/* ------------------------------------------------------------------- */

/* The per-data_type monop kernel tables, generated by ext/mkkernel.rb
   except byte_swap (ext/ca_op_byte_swap.c).  */

/* Preserve-data_type monop (8) */
extern ca_monop_func_t ca_monop_zero[CA_NTYPE];
extern ca_monop_func_t ca_monop_one[CA_NTYPE];
extern ca_monop_func_t ca_monop_frac[CA_NTYPE];
extern ca_monop_func_t ca_monop_neg[CA_NTYPE];
extern ca_monop_func_t ca_monop_bit_neg[CA_NTYPE];
extern ca_monop_func_t ca_monop_abs_i[CA_NTYPE];
extern ca_monop_func_t ca_monop_conj[CA_NTYPE];
extern ca_monop_func_t ca_monop_not[CA_NTYPE];

/* Preserve-data_type monfunc (4) */
extern ca_monop_func_t ca_monop_ceil[CA_NTYPE];
extern ca_monop_func_t ca_monop_floor[CA_NTYPE];
extern ca_monop_func_t ca_monop_round[CA_NTYPE];
extern ca_monop_func_t ca_monop_rcp[CA_NTYPE];

/* Widening monfunc (22) */
extern ca_monop_func_t ca_monop_rad[CA_NTYPE];
extern ca_monop_func_t ca_monop_deg[CA_NTYPE];
extern ca_monop_func_t ca_monop_sqrt[CA_NTYPE];
extern ca_monop_func_t ca_monop_exp[CA_NTYPE];
extern ca_monop_func_t ca_monop_exp2[CA_NTYPE];
extern ca_monop_func_t ca_monop_exp10[CA_NTYPE];
extern ca_monop_func_t ca_monop_log[CA_NTYPE];
extern ca_monop_func_t ca_monop_log10[CA_NTYPE];
extern ca_monop_func_t ca_monop_log2[CA_NTYPE];
extern ca_monop_func_t ca_monop_logb[CA_NTYPE];
extern ca_monop_func_t ca_monop_sin[CA_NTYPE];
extern ca_monop_func_t ca_monop_cos[CA_NTYPE];
extern ca_monop_func_t ca_monop_tan[CA_NTYPE];
extern ca_monop_func_t ca_monop_asin[CA_NTYPE];
extern ca_monop_func_t ca_monop_acos[CA_NTYPE];
extern ca_monop_func_t ca_monop_atan[CA_NTYPE];
extern ca_monop_func_t ca_monop_sinh[CA_NTYPE];
extern ca_monop_func_t ca_monop_cosh[CA_NTYPE];
extern ca_monop_func_t ca_monop_tanh[CA_NTYPE];
extern ca_monop_func_t ca_monop_asinh[CA_NTYPE];
extern ca_monop_func_t ca_monop_acosh[CA_NTYPE];
extern ca_monop_func_t ca_monop_atanh[CA_NTYPE];

/* byte_swap (hand-written, ext/ca_op_byte_swap.c) */
extern ca_monop_func_t ca_monop_byte_swap[CA_NTYPE];

/* imag_i: cimag for complex, 0 for numeric (mkkernel-generated) */
extern ca_monop_func_t ca_monop_imag_i[CA_NTYPE];

/* expm1 / log1p / rsqrt / trunc / square (mkkernel-generated) */
extern ca_monop_func_t ca_monop_expm1 [CA_NTYPE];
extern ca_monop_func_t ca_monop_log1p [CA_NTYPE];
extern ca_monop_func_t ca_monop_rsqrt [CA_NTYPE];
extern ca_monop_func_t ca_monop_trunc [CA_NTYPE];
extern ca_monop_func_t ca_monop_square[CA_NTYPE];

/* Angle normalisation (mkkernel-generated) */
extern ca_monop_func_t ca_monop_deg_360[CA_NTYPE];
extern ca_monop_func_t ca_monop_deg_180[CA_NTYPE];
extern ca_monop_func_t ca_monop_rad_2pi[CA_NTYPE];
extern ca_monop_func_t ca_monop_rad_pi [CA_NTYPE];

/* Preserve-data_type sign and arg_i (mkkernel-generated)               */
extern ca_monop_func_t ca_monop_sign   [CA_NTYPE];
extern ca_monop_func_t ca_monop_arg_i  [CA_NTYPE];

#endif /* CA_MONOP_DISPATCH_H */
