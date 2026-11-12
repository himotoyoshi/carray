/* ---------------------------------------------------------------------------

  carray_integer_total.c

  The sum, the product and the weighted sum (integer weights) of an
  integer array.

  A signed array totals in int64 and an unsigned one in uint64.  Where the
  total is out of that range, the answer is the float64 total instead: it
  is not exact there, but it is close, where a wrapped integer would not be.
  `accumulate` is the fold that keeps the array's own type and wraps.
  cumsum and cumprod follow the same rule for their running values
  (ca_integer_scan): one float64 cell out of range makes the whole answer
  float64, as it does for an axis reduction.

  - A sum over cells of 4 bytes or fewer, fewer than 2**31 of them, cannot
    leave the range, so the integer fold alone answers, in one pass
    (sum_wrapping).
  - A sum over 8-byte cells, fewer than 2**31 of them, keeps the wrapping
    sum and the sum of the cells' high 32 bits, in one pass (sum_parts),
    which together give the exact total as its low 64 bits and the bits
    above them.  The total is in range or not, and is converted to float64
    where it is not.
  - A product takes the float64 fold first, which settles it where the
    product is small, zero or far out of range (ca_prod_from_float).
  - Anything else -- a product between 2**53 and the range's end, a sum
    over more cells -- takes two passes: the integer fold, which wraps at
    2**64 and so gives the true total modulo 2**64, and the float64 fold,
    which gives the true total up to a small relative error.  Where the
    true total is in range the two agree to well within 2**62; where it is
    not, they differ by a multiple of 2**64.  That difference is the test,
    cell by cell.

  fill_value: is taken off the call and applied to the answer.

--------------------------------------------------------------------------- */

#include "carray.h"
#include "carray_internal.h"
#include <math.h>
#include <string.h>

VALUE rb_ca_sum_parts_ki (int argc, VALUE *argv, VALUE self);

#define CA_TWO_POW_62 4611686018427387904.0

static int
ca_is_unsigned_type (int8_t data_type)
{
  return ( data_type == CA_UINT8 || data_type == CA_UINT16 ||
           data_type == CA_UINT32 || data_type == CA_UINT64 );
}

/* Whether the integer value `i` and the float64 value `f` of the same
   total agree, i.e. the integer did not wrap. */
static int
ca_integer_total_agrees (double i, double f)
{
  return isfinite(f) && fabs(i - f) < CA_TWO_POW_62;
}

/* Of an integer answer `iv` and a float64 answer `fv` of the same cells,
   the integer one where every cell agrees, else the float64 one. */
static VALUE
ca_integer_total_choose (VALUE iv, VALUE fv, int is_unsigned)
{
  CArray *ci, *cf;
  ca_size_t n, k;
  boolean8_t *mf;

  if ( ! rb_obj_is_carray(iv) ) {
    if ( iv == CA_UNDEF || fv == CA_UNDEF ) {
      return iv;
    }
    return ca_integer_total_agrees(is_unsigned ? (double) NUM2ULL(iv)
                                               : (double) NUM2LL(iv),
                                   NUM2DBL(fv)) ? iv : fv;
  }
  /* gc: iv and fv are held by the caller's frame */
  GetCArray(iv, ci);
  /* gc: held by the caller's frame */
  GetCArray(fv, cf);
  ca_update_mask(cf);
  mf = cf->mask ? (boolean8_t *) cf->mask->ptr : NULL;
  n = ci->elements;
  for (k = 0; k < n; k++) {
    double i;
    if ( mf && mf[k] ) {
      continue;
    }
    i = is_unsigned ? (double) ((uint64_t *) ci->ptr)[k]
                    : (double) ((int64_t *) ci->ptr)[k];
    if ( ! ca_integer_total_agrees(i, ((double *) cf->ptr)[k]) ) {
      return fv;
    }
  }
  return iv;
}

/* Whether the total top * 2**64 + low is in range: top is the sign
   extension of low, or 0 for an unsigned array. */
static int
ca_parts_in_range (int64_t low, int64_t top, int is_unsigned)
{
  return is_unsigned ? ( top == 0 ) : ( top == ( low >> 63 ) );
}

/* top * 2**64 + low as a float64, rounded once where a 128-bit integer is
   at hand. */
static double
ca_parts_to_float (int64_t low, int64_t top)
{
#ifdef __SIZEOF_INT128__
  return (double) ( (__int128) top * ((__int128) 1 << 64) + (__int128) (uint64_t) low );
#else
  return (double) top * 18446744073709551616.0 + (double) (uint64_t) low;
#endif
}

/* The sum of 8-byte cells from the [low, top] answer of sum_parts: the low
   array where every total is in range (it already has the answer's type
   and mask), else a float64 one. */
static VALUE
ca_integer_total_from_parts (VALUE pair, int is_unsigned)
{
  volatile VALUE vlow = RARRAY_AREF(pair, 0), vtop = RARRAY_AREF(pair, 1);
  volatile VALUE out;
  CArray *cl, *ct, *co;
  ca_size_t n, k;
  boolean8_t *ml;
  int64_t *low, *top;
  int in_range = 1;

  if ( ! rb_obj_is_carray(vlow) ) {
    int64_t l, t;
    if ( vlow == CA_UNDEF ) {
      return CA_UNDEF;
    }
    l = is_unsigned ? (int64_t) NUM2ULL(vlow) : NUM2LL(vlow);
    t = is_unsigned ? (int64_t) NUM2ULL(vtop) : NUM2LL(vtop);
    return ca_parts_in_range(l, t, is_unsigned) ? vlow
                                                : rb_float_new(ca_parts_to_float(l, t));
  }

  /* gc: vlow and vtop are held by this frame */
  GetCArray(vlow, cl);
  /* gc: held by this frame */
  GetCArray(vtop, ct);
  ca_update_mask(cl);
  ml = cl->mask ? (boolean8_t *) cl->mask->ptr : NULL;
  low = (int64_t *) cl->ptr;
  top = (int64_t *) ct->ptr;
  n = cl->elements;
  if ( ml ) {
    for (k = 0; k < n; k++) {
      in_range &= ml[k] | ca_parts_in_range(low[k], top[k], is_unsigned);
    }
  }
  else {
    for (k = 0; k < n; k++) {
      in_range &= ca_parts_in_range(low[k], top[k], is_unsigned);
    }
  }
  if ( in_range ) {
    return vlow;
  }

  out = rb_carray_new(CA_FLOAT64, cl->ndim, cl->dim, 0, NULL);
  /* gc: out is held by this frame */
  GetCArray(out, co);
  for (k = 0; k < n; k++) {
    ((double *) co->ptr)[k] = ( ml && ml[k] ) ? 0.0 : ca_parts_to_float(low[k], top[k]);
  }
  if ( ml ) {
    ca_create_mask(co);
    memcpy(co->mask->ptr, ml, (size_t) n);
  }
  RB_GC_GUARD(vlow);
  RB_GC_GUARD(vtop);
  return out;
}

/* A product from its float64 answer alone, where that settles it:
   - a product of nonzero integers grows in magnitude with each factor, so
     where the float64 answer is below 2**53 every partial product was an
     exact integer and the answer is exact; a zero factor gives 0 exactly;
   - where it is at or above 2**65 the true product is out of range;
   - NaN is an infinite partial product times a zero factor: the true
     product is 0.
   Qundef where some cell lies between, and the integer fold is needed. */
#define CA_TWO_POW_53 9007199254740992.0
#define CA_TWO_POW_65 36893488147419103232.0

static VALUE
ca_prod_from_float (VALUE fv, int is_unsigned)
{
  volatile VALUE out;
  CArray *cf, *co;
  ca_size_t n, k;
  boolean8_t *mf;
  int big = 0;

  if ( ! rb_obj_is_carray(fv) ) {
    double f;
    if ( fv == CA_UNDEF ) {
      return fv;
    }
    f = NUM2DBL(fv);
    if ( isnan(f) ) {
      f = 0.0;
    }
    if ( fabs(f) < CA_TWO_POW_53 ) {
      return is_unsigned ? ULL2NUM((uint64_t) f) : LL2NUM((int64_t) f);
    }
    return ( fabs(f) >= CA_TWO_POW_65 ) ? fv : Qundef;
  }
  /* gc: fv is held by the caller's frame */
  GetCArray(fv, cf);
  ca_update_mask(cf);
  mf = cf->mask ? (boolean8_t *) cf->mask->ptr : NULL;
  n = cf->elements;
  for (k = 0; k < n; k++) {      /* fv is the fold's own new array */
    if ( isnan(((double *) cf->ptr)[k]) ) {
      ((double *) cf->ptr)[k] = 0.0;
    }
  }
  for (k = 0; k < n; k++) {
    double f;
    if ( mf && mf[k] ) {
      continue;
    }
    f = fabs(((double *) cf->ptr)[k]);
    if ( f >= CA_TWO_POW_65 ) {
      big = 1;
    }
    else if ( f >= CA_TWO_POW_53 ) {
      return Qundef;
    }
  }
  if ( big ) {
    return fv;
  }
  out = rb_carray_new(is_unsigned ? CA_UINT64 : CA_INT64, cf->ndim, cf->dim, 0, NULL);
  GetCArray(out, co);
  for (k = 0; k < n; k++) {
    double f = ( mf && mf[k] ) ? 0.0 : ((double *) cf->ptr)[k];
    if ( is_unsigned ) {
      ((uint64_t *) co->ptr)[k] = (uint64_t) f;
    }
    else {
      ((int64_t *) co->ptr)[k] = (int64_t) f;
    }
  }
  if ( mf ) {
    ca_create_mask(co);
    memcpy(co->mask->ptr, mf, (size_t) n);
  }
  return out;
}

/* The weighted sum with integer weights.  Each product is taken modulo
   2**64 by the wrapping fold, so its total is exact modulo 2**64, and the
   float64 fold settles which multiple of 2**64 it is, as for a sum.  That
   test needs every product below 2**64 in magnitude (the float64 total is
   then off by far less than 2**62); where a product may be larger, the
   total is taken exactly over object (Ruby Integer) cells instead.  Where
   the largest value times the largest weight times the cells is below
   2**63, no total can leave the range and the integer fold alone answers.

   The weights, argv[0], are integer where they are an Integer, or an
   integer or boolean array; any other weight leaves the float64 fold
   alone to answer (Qundef). */

/* Whether `w` is an integer weight; *is_unsigned and *bytes describe it. */
static int
ca_wsum_integer_weight (VALUE w, int *is_unsigned, int *bytes)
{
  if ( RB_INTEGER_TYPE_P(w) ) {
    *is_unsigned = ! RTEST(rb_funcall(w, rb_intern("negative?"), 0));
    *bytes = 8;
    return 1;
  }
  if ( rb_obj_is_carray(w) ) {
    CArray *cw;
    GetCArray(w, cw);
    if ( ca_is_face(cw) ) {
      return 0;
    }
    if ( cw->data_type == CA_BOOLEAN ) {
      *is_unsigned = 1;
      *bytes = 1;
      return 1;
    }
    if ( ca_is_integer_type(cw) ) {
      *is_unsigned = ca_is_unsigned_type(cw->data_type);
      *bytes = (int) cw->bytes;
      return 1;
    }
  }
  return 0;
}

/* The largest magnitude of the present cells of `v` (an Integer or an
   integer or boolean array), as a Ruby Integer; 0 where no cell is
   present. */
static VALUE
ca_wsum_magnitude (VALUE v)
{
  ID id_abs = rb_intern("abs");
  volatile VALUE mm, lo, hi;
  if ( RB_INTEGER_TYPE_P(v) ) {
    return rb_funcall(v, id_abs, 0);
  }
  mm = rb_funcall(v, rb_intern("minmax"), 0);
  lo = RARRAY_AREF(mm, 0);
  hi = RARRAY_AREF(mm, 1);
  if ( lo == CA_UNDEF || hi == CA_UNDEF ) {
    return INT2FIX(0);
  }
  lo = rb_funcall(lo, id_abs, 0);
  hi = rb_funcall(hi, id_abs, 0);
  return RTEST(rb_funcall(lo, '>', 1, hi)) ? lo : hi;
}

/* An object-cell total (an Integer or an object array, or UNDEF) as the
   answer: int64 / uint64 where every value is in range, else float64. */
static VALUE
ca_wsum_from_objects (VALUE res, int8_t type)
{
  CArray *cr;
  ca_size_t k;
  boolean8_t *m;
  int in_range = 1;

  if ( ! rb_obj_is_carray(res) ) {
    if ( res == CA_UNDEF ) {
      return res;
    }
    return ( ca_integer_range_side(res, type) == 0 )
           ? res : rb_funcall(res, rb_intern("to_f"), 0);
  }
  /* gc: res is held by the caller's frame */
  GetCArray(res, cr);
  ca_update_mask(cr);
  m = cr->mask ? (boolean8_t *) cr->mask->ptr : NULL;
  for (k = 0; k < cr->elements && in_range; k++) {
    if ( m && m[k] ) {
      continue;
    }
    in_range = ( ca_integer_range_side(((VALUE *) cr->ptr)[k], type) == 0 );
  }
  return rb_funcall(res, rb_intern("to_type"), 1,
                    rb_ca_data_type_to_sym(in_range ? type : CA_FLOAT64));
}

static VALUE
ca_wsum_integer (int argc, VALUE *argv, VALUE self, CArray *src,
                 VALUE (*general) (int, VALUE *, VALUE),
                 VALUE (*integer_fold) (int, VALUE *, VALUE))
{
  volatile VALUE w, receiver = self, iv, fv;
  int w_unsigned, w_bytes, is_unsigned, exact = 0, fold_only = 0;

  if ( argc < 1 ) {
    return Qundef;
  }
  w = argv[0];
  if ( ! ca_wsum_integer_weight(w, &w_unsigned, &w_bytes) ) {
    return Qundef;
  }
  is_unsigned = ca_is_unsigned_type(src->data_type) && w_unsigned;

  /* Products of 2-byte cells are below 2**32, and fewer than 2**31 of them
     cannot leave the range: the integer fold alone answers. */
  if ( src->bytes <= 2 && w_bytes <= 2 && src->elements < ( (ca_size_t) 1 << 31 ) ) {
    fold_only = 1;
  }
  else if ( RB_INTEGER_TYPE_P(w) && ca_integer_range_side(w, CA_INT64) != 0 ) {
    exact = 1;          /* the fold reads its weights as int64 */
  }
  else {
    /* bound = the largest product in magnitude.  Where the cells times
       bound stay below 2**63, no total can leave the range and the
       integer fold alone answers; where bound passes 2**64, the float64
       test cannot be trusted. */
    volatile VALUE bound = rb_funcall(ca_wsum_magnitude(self), '*', 1,
                                      ca_wsum_magnitude(w));
    volatile VALUE limit = rb_funcall(INT2FIX(2), rb_intern("**"), 1, INT2FIX(63));
    volatile VALUE total = rb_funcall(bound, '*', 1, SIZE2NUM(src->elements));
    if ( RTEST(rb_funcall(total, '<', 1, limit)) ) {
      fold_only = 1;
    }
    else {
      exact = RTEST(rb_funcall(bound, '>', 1, rb_funcall(limit, '*', 1, INT2FIX(2))));
    }
  }

  if ( exact ) {
    volatile VALUE args = rb_ary_new_from_values(argc, argv), res;
    VALUE sym_object = ID2SYM(rb_intern("object"));
    if ( rb_obj_is_carray(w) ) {
      rb_ary_store(args, 0, rb_funcall(w, rb_intern("to_type"), 1, sym_object));
    }
    res = rb_funcallv(rb_funcall(self, rb_intern("to_type"), 1, sym_object),
                      rb_intern("wsum"), argc, (VALUE *) RARRAY_CONST_PTR(args));
    RB_GC_GUARD(args);
    return ca_wsum_from_objects(res, is_unsigned ? CA_UINT64 : CA_INT64);
  }

  /* A signed total of an unsigned array: the fold reads it as int64,
     which keeps its bits. */
  if ( ! is_unsigned && ca_is_unsigned_type(src->data_type) ) {
    receiver = rb_ca_wrap_readonly(self, INT2NUM(CA_INT64));
  }
  if ( fold_only ) {
    return integer_fold(argc, argv, receiver);
  }
  iv = integer_fold(argc, argv, receiver);
  fv = general(argc, argv, self);
  return ca_integer_total_choose(iv, fv, is_unsigned);
}

/* The total without fill_value: (the caller fills the undefined cells
   afterwards, see ca_integer_total). */
static VALUE
ca_integer_total_unfilled (int argc, VALUE *argv, VALUE self, CArray *src,
                           VALUE (*general) (int, VALUE *, VALUE),
                           VALUE (*integer_fold) (int, VALUE *, VALUE), int kind)
{
  volatile VALUE iv, fv;
  int is_unsigned = ca_is_unsigned_type(src->data_type);

  if ( kind == CA_INTEGER_TOTAL_WSUM ) {
    volatile VALUE r = ca_wsum_integer(argc, argv, self, src, general, integer_fold);
    return ( r == Qundef ) ? general(argc, argv, self) : r;
  }
  if ( kind == CA_INTEGER_TOTAL_SUM ) {
    if ( src->bytes <= 4 && src->elements < ( (ca_size_t) 1 << 31 ) ) {
      return integer_fold(argc, argv, self);   /* sum_wrapping: cannot wrap */
    }
    if ( src->bytes == 8 && src->elements < ( (ca_size_t) 1 << 31 ) ) {
      return ca_integer_total_from_parts(rb_ca_sum_parts_ki(argc, argv, self),
                                         is_unsigned);
    }
  }
  else {
    volatile VALUE pv;
    fv = general(argc, argv, self);
    pv = ca_prod_from_float(fv, is_unsigned);
    if ( pv != Qundef ) {
      return pv;
    }
    iv = integer_fold(argc, argv, self);
    return ca_integer_total_choose(iv, fv, is_unsigned);
  }
  iv = integer_fold(argc, argv, self);
  fv = general(argc, argv, self);
  return ca_integer_total_choose(iv, fv, is_unsigned);
}

VALUE
ca_integer_total (int argc, VALUE *argv, VALUE self,
                  VALUE (*general) (int, VALUE *, VALUE),
                  VALUE (*integer_fold) (int, VALUE *, VALUE), int kind)
{
  volatile VALUE opt, args, result;
  VALUE fill = Qnil, key_fill = ID2SYM(rb_intern("fill_value"));
  CArray *src;
  int whole = 0;

  GetCArray(self, src);

  /* fill_value: is taken off and applied to the answer, as the reduction
     dispatchers do (ca_reduce_fill): the answer is not known until both
     folds, or both part sums, are in. */
  if ( argc > 0 && RB_TYPE_P(argv[argc-1], T_HASH) &&
       rb_hash_lookup2(argv[argc-1], key_fill, Qundef) != Qundef ) {
    opt  = rb_hash_dup(argv[argc-1]);
    fill = rb_hash_delete(opt, key_fill);
    if ( fill == CA_UNDEF ) {
      fill = Qnil;
    }
    if ( ! NIL_P(fill) ) {
      int8_t axes[CA_RANK_MAX];
      VALUE key_keep = ID2SYM(rb_intern("keep_axis"));
      int8_t naxes = rb_ca_parse_reduce_axes_kw(rb_hash_lookup2(opt, ID2SYM(rb_intern("axis")), Qnil),
                                                src, axes);
      if ( naxes == src->ndim && ! RTEST(rb_hash_lookup2(opt, key_keep, Qnil)) ) {
        whole = 1;
        rb_hash_aset(opt, key_keep, Qtrue);
      }
    }
    args = rb_ary_new_from_values(argc, argv);
    rb_ary_store(args, argc - 1, opt);
    result = ca_integer_total_unfilled(argc, (VALUE *) RARRAY_CONST_PTR(args), self, src,
                                       general, integer_fold, kind);
    RB_GC_GUARD(args);
    RB_GC_GUARD(opt);
    return NIL_P(fill) ? result
                       : ca_reduce_fill_widening(result, fill, whole,
                                                 kind == CA_INTEGER_TOTAL_SUM  ? "sum"
                                                 : kind == CA_INTEGER_TOTAL_PROD ? "prod" : "wsum");
  }
  return ca_integer_total_unfilled(argc, argv, self, src, general, integer_fold, kind);
}

/* The running sum or product of an integer array.  A running sum over
   cells of 4 bytes or fewer, fewer than 2**31 of them, cannot leave the
   int64 / uint64 range, so the integer scan alone answers; otherwise the
   integer scan (which wraps) and the float64 scan both run, and the
   integer one is the answer where every cell agrees with the float64 one,
   as ca_integer_total_choose decides for an axis sum. */
VALUE
ca_integer_scan (int argc, VALUE *argv, VALUE self,
                 VALUE (*general) (int, VALUE *, VALUE),
                 VALUE (*integer_scan) (int, VALUE *, VALUE), int kind)
{
  volatile VALUE iv, fv;
  CArray *src;

  GetCArray(self, src);
  if ( kind == CA_INTEGER_TOTAL_SUM && src->bytes <= 4 &&
       src->elements < ( (ca_size_t) 1 << 31 ) ) {
    return integer_scan(argc, argv, self);
  }
  iv = integer_scan(argc, argv, self);
  fv = general(argc, argv, self);
  return ca_integer_total_choose(iv, fv, ca_is_unsigned_type(src->data_type));
}
