/* ---------------------------------------------------------------------------

  CArray#count dispatcher (= value-comparison family entry point).
  Hand-routed because the dispatch decision depends on (self.data_type,
  v's runtime class), which the per-type mkkernel kernels can't see;
  the actual counting is delegated to the kernel-iterator helpers
  listed below.

  Future count_axis / count_where extensions belong here.

---------------------------------------------------------------------------- */

#include "ruby.h"
#include "carray.h"
#include "ca_obj_face.h"
#include <math.h>
#include <float.h>
#include <stdarg.h>

/* Forwardees from carray_kernels.c (mkkernel-generated).  rb_ca_count
   below picks one based on (self.data_type, v). */
VALUE rb_ca_count_equal_ki (int argc, VALUE *argv, VALUE self);
VALUE rb_ca_count_true_ki  (int argc, VALUE *argv, VALUE self);
VALUE rb_ca_count_false_ki (int argc, VALUE *argv, VALUE self);

/* Forwardees from carray_mask.c.  Public linkage for cross-TU dispatch:
   count(UNDEF) is mask-state vocabulary, not value vocabulary, so it
   routes through the mask-family entry; count with no value argument is
   present-cell cardinality, which routes through count_not_masked. */
VALUE rb_ca_count_masked (int argc, VALUE *argv, VALUE self);
VALUE rb_ca_count_not_masked (int argc, VALUE *argv, VALUE self);

/* CArray#count(v, axis: nil, min_count: K, fill_value: x) -- count
   cells of self that equal v, with mask-aware reduction along axis.

   Dispatch:
     - no argument               -> count_not_masked (present-cell count)
     - v == UNDEF                -> count_masked (mask-state count)
     - v is a CArray             -> broadcast: count each v[k] and stack
                                    (rejected for boolean self; see below)
     - self is boolean, v scalar -> v must be true/false literal
     - self is numeric or object, v scalar -> count_equal_ki (numeric ==
                                    for a number, Ruby == for an object)

     - self is fixlen, v scalar -> count_equal_ki (memcmp over the whole
                                    cell; a short String query is padded
                                    out to the cell width) */

static VALUE rb_ca_count (int argc, VALUE *argv, VALUE self);

/* count(v: CArray): the per-cell counts, run with v attached. */

typedef struct {
  VALUE          self;
  VALUE          rval;
  CArray        *cv;
  CArray        *cout;
  ca_size_t      base_elements;
  int            inner_argc;
  VALUE         *inner_axes;
  volatile VALUE opt_hash;
} ca_count_each_ctx_t;

static VALUE
ca_count_each_body (VALUE arg)
{
  ca_count_each_ctx_t *c = (ca_count_each_ctx_t *) arg;
  CArray    *cout = c->cout;
  int64_t   *out_ptr = (int64_t *) cout->ptr;
  boolean8_t *out_mask = NULL;
  ca_size_t  v_elements = c->cv->elements;
  ca_size_t  base_elements = c->base_elements;
  /* inner_argv layout: [vk_scalar, axis..., axis..., [opt_hash]]
     inner_call_argc = 1 (vk) + inner_argc (axes) + (opt_hash ? 1 : 0). */
  int inner_call_argc = 1 + c->inner_argc + (NIL_P(c->opt_hash) ? 0 : 1);
  VALUE inner_argv[CA_RANK_MAX + 2];
  for (int j = 0; j < c->inner_argc; j++) inner_argv[1 + j] = c->inner_axes[j];
  if ( ! NIL_P(c->opt_hash) ) inner_argv[1 + c->inner_argc] = c->opt_hash;

  for (ca_size_t k = 0; k < v_elements; k++) {
    /* Extract vk as a scalar VALUE via flat addr.  rb_ca_fetch_addr
       takes a ca_size_t addr (not a Ruby VALUE). */
    VALUE vk = rb_ca_fetch_addr(c->rval, k);
    volatile VALUE sub;
    /* A masked query cell asks nothing: its count is masked.  Passing it
       on would ask count(UNDEF), the count of self's masked cells. */
    if ( vk == CA_UNDEF ) {
      sub = CA_UNDEF;
    }
    else {
      inner_argv[0] = vk;
      sub = rb_ca_count(inner_call_argc, inner_argv, c->self);
    }

    /* Place sub into output[..., k] slot.
       Output stride for v-axis = 1, base stride = v_elements. */
    if ( sub == CA_UNDEF ) {
      if ( ! out_mask ) {
        ca_create_mask(cout);
        out_mask = (boolean8_t *) cout->mask->ptr;
      }
      for (ca_size_t i = 0; i < base_elements; i++) {
        out_ptr[i * v_elements + k] = 0;
        out_mask[i * v_elements + k] = 1;
      }
    } else if ( rb_obj_is_kind_of(sub, rb_cInteger) ) {
      /* Full reduction: sub is a single integer. */
      out_ptr[k] = NUM2LL(sub);
    } else if ( rb_obj_is_kind_of(sub, rb_cCArray) ) {
      CArray *csub;
      GetCArray(sub, csub);
      ca_attach(csub);   /* attach: the inner count answered an entity; nothing raises before the detach */
      int64_t *sub_ptr = (int64_t *) csub->ptr;
      boolean8_t *sub_mask = (csub->mask) ? (boolean8_t *) csub->mask->ptr : NULL;
      for (ca_size_t i = 0; i < base_elements; i++) {
        out_ptr[i * v_elements + k] = sub_ptr[i];
        if ( sub_mask && sub_mask[i] ) {
          if ( ! out_mask ) {
            ca_create_mask(cout);
            out_mask = (boolean8_t *) cout->mask->ptr;
          }
          out_mask[i * v_elements + k] = 1;
        }
      }
      ca_detach(csub);
    } else {
      rb_raise(rb_eRuntimeError,
               "count(v: CArray): unexpected sub-result type");
    }
  }
  return Qnil;
}

/* recursion: re-enters once or twice, with the arguments rewritten */
static VALUE
rb_ca_count (int argc, VALUE *argv, volatile VALUE self)
{
  CArray *src;
  GetCArray(self, src);

  /* count (no value argument) == count_not_masked: present-cell
     cardinality ("how many are there"), the arity-0 case of dispatch by
     arity.  kwargs reach a -1 C method as a trailing options hash, so a
     bare `count(axis: k)` arrives as argc==1 with argv[0] a Hash; discount
     that trailing hash (same convention as the CArray-broadcast branch
     below) before deciding there is no positional value.  A Hash passed
     positionally is the value to count.  argv is forwarded verbatim so the
     axis: kwarg passes through. */
  {
    int has_opts = ( argc >= 1 && rb_keyword_given_p() &&
                     rb_obj_is_kind_of(argv[argc - 1], rb_cHash) );
    if ( argc - (has_opts ? 1 : 0) < 1 ) {
      return rb_ca_count_not_masked(argc, argv, self);
    }
  }

  /* true and false count the cells holding 1 and 0 of a numeric array */
  volatile VALUE rval = ca_truth_as_number(src, argv[0]);
  if ( rval != argv[0] ) {
    VALUE *nargv = ALLOCA_N(VALUE, argc);
    MEMCPY(nargv, argv, VALUE, argc);
    nargv[0] = rval;
    argv = nargv;
  }

  /* count(UNDEF) == count_masked: UNDEF is mask-state vocabulary, not a
     value to compare against.  Forward, dropping the UNDEF from argv. */
  if ( rval == CA_UNDEF ) {
    return rb_ca_count_masked(argc - 1, argv + 1, self);
  }

  /* A Ruby Array is not one value to count (a CArray v counts cell by
     cell); an object array holds Arrays and counts them as values. */
  if ( RB_TYPE_P(rval, T_ARRAY) && ! ca_is_object_type(src) &&
       ! ca_is_fixlen_type(src) && ! ca_is_face(src) ) {
    ca_refuse_array_value(ca_is_boolean_type(src) ? "a boolean" :
                          ca_is_integer_type(src) ? "an integer" :
                          ca_is_complex_type(src) ? "a complex" : "a float");
  }

  /* An array that can not hold the value (nil, a String) counts no cell
     for it: the cells that matched, none, are counted the way count(true)
     counts a mask.  A complex array, which has no count kernel, counts the
     cells eq finds the same way. */
  if ( ( ca_is_complex_type(src) && ! rb_obj_is_carray(rval) ) ||
       ca_query_matches_nothing(self, src, rval) ) {
    VALUE *nargv = ALLOCA_N(VALUE, argc);
    MEMCPY(nargv, argv, VALUE, argc);
    nargv[0] = Qtrue;
    return rb_ca_count(argc, nargv,
                       rb_funcall(self, rb_intern("eq"), 1, rval));
  }

  /* Face gate, mirroring the search / linear family (ext/carray_order.c):
     descend an ORDERABLE Face to its storage so the equality runs on the
     numeric storage, and let the reference reconcile the query into its own
     space (ca_face_reconcile_operand).  A Face that counts
     by other means never arrives here: CACategorical / CAConstString define
     their own #count in Ruby.  Placed after the mask-state branches above,
     which read the mask the Face already shares with its storage, and before
     the broadcast branch, so a reconciled query array recurses as storage. */
  if ( ca_is_face(src) ) {
    int query_was_scalar = ! rb_obj_is_carray(rval);
    if ( src->obj_type == CA_OBJ_RECORD && query_was_scalar ) {
      /* A record is its bytes: a struct element counts as its encoding. */
      rval = ca_face_element_to_storage(self, src, rval);
    }
    else {
      if ( src->obj_type != CA_OBJ_RECORD ) {
        ca_face_require_orderable(self, "count(v)", "count");
      }
      {
        volatile VALUE ref = self, query = rval;
        ca_face_reconcile_pair(&ref, &query, "count(v)");
        self = ref;
        rval = query;
      }
      /* The reconcile lifts a scalar query to a length-1 array; unwrap it so
         a scalar query still answers with a count rather than a length-1
         array from the broadcast branch below.  A Ruby Array is a list of
         queries and stays one, like a CArray query. */
      if ( query_was_scalar && ! RB_TYPE_P(argv[0], T_ARRAY)
           && rb_obj_is_carray(rval) ) {
        rval = rb_ca_fetch_addr(rval, 0);
      }
    }
    self = rb_ca_strip_face_value(self);
    GetCArray(self, src);
    /* Hand the reconciled query down in argv (count_equal_ki pops argv[0],
       the broadcast branch reads rval). */
    {
      VALUE *nargv = ALLOCA_N(VALUE, argc);
      MEMCPY(nargv, argv, VALUE, argc);
      nargv[0] = rval;
      argv = nargv;
    }
  }

  /* count(v: CArray) -- broadcast: v.shape is appended to the trailing
     axes of the output (same shape rule as SEARCH_AXIS / LINEAR_INTERP).
     Each v[k] is counted independently and stacked.  Boolean self is
     rejected here because the per-scalar dispatch below requires v to
     be a true/false literal, which an array cannot guarantee per-cell.
     Implementation iterates v in flat order and recursively calls
     self.count(vk, *axes, **opts) for each v[k]. */
  if ( rb_obj_is_kind_of(rval, rb_cCArray) ) {
    if ( src->data_type == CA_BOOLEAN ) {
      rb_raise(rb_eTypeError,
               "count(v: CArray) on boolean array: not supported "
               "(use scalar true/false; broadcast is numeric-only)");
    }

    CArray *cv;
    GetCArray(rval, cv);

    /* The array is counted in the type it and v match in, as `eq` compares
       (ca_query_match_type): each v[k] below is then a value of that type,
       not one cut to the array's. */
    if ( ca_query_match_applies(src, rval) ) {
      int8_t qt = ca_query_match_type(src->data_type, rval);
      if ( qt != src->data_type ) {
        self = rb_ca_wrap_readonly(self, INT2NUM(qt));
        GetCArray(self, src);
      }
    }

    /* Pop trailing options hash (min_count / fill_value) before axes
       parsing so parse_reduce_axes only sees Integer axes.  The opts
       are forwarded verbatim via inner_argv to the recursive count(). */
    int    inner_argc = argc - 1;
    VALUE *inner_axes = argv + 1;
    volatile VALUE opt_hash = Qnil;
    if ( inner_argc > 0 && rb_keyword_given_p() &&
         rb_obj_is_kind_of(inner_axes[inner_argc - 1], rb_cHash) ) {
      opt_hash = inner_axes[inner_argc - 1];
      inner_argc--;
    }

    /* axis comes via kwarg (axis:) in opt_hash, not positional;
       extract before computing slab_axes. */
    int8_t  slab_axes[CA_RANK_MAX];
    int8_t  naxes;
    VALUE   axis_val = Qnil;
    int     keep_axis = 0;
    if ( ! NIL_P(opt_hash) ) {
      axis_val = rb_hash_lookup2(opt_hash, ID2SYM(rb_intern("axis")), Qnil);
      keep_axis = ca_bool_arg(rb_hash_lookup2(opt_hash, ID2SYM(rb_intern("keep_axis")), Qfalse), "keep_axis");
    }
    naxes = rb_ca_parse_reduce_axes_kw(axis_val, src, slab_axes);
    (void) inner_axes;  /* axes no longer parsed from inner_axes */
    int     out_ndim;
    ca_size_t out_dim[CA_RANK_MAX];
    ca_size_t base_elements = 1;
    {
      /* base_reduced: self.shape minus slab_axes */
      int8_t is_slab[CA_RANK_MAX] = {0};
      for (int k = 0; k < naxes; k++) is_slab[slab_axes[k]] = 1;
      out_ndim = 0;
      for (int k = 0; k < src->ndim; k++) {
        if ( ! is_slab[k] ) {
          out_dim[out_ndim++] = src->dim[k];
          base_elements *= src->dim[k];
        }
        else if ( keep_axis ) {
          out_dim[out_ndim++] = 1;   /* the reduced axis kept at length 1 */
        }
      }
      /* Full reduction (naxes == ndim): base_elements = 1, no base axes. */
      /* Append v.shape. */
      for (int k = 0; k < cv->ndim; k++) {
        out_dim[out_ndim++] = cv->dim[k];
      }
    }

    /* Allocate output i64 CArray. */
    volatile VALUE vout = rb_funcall(rb_cCArray, rb_intern("new"), 2,
                            ID2SYM(ca_data_type_sym[CA_INT64]),
                            rb_ary_new_from_values(out_ndim,
                                                   ({ VALUE *tmp = ALLOCA_N(VALUE, out_ndim);
                                                      for (int k = 0; k < out_ndim; k++)
                                                        tmp[k] = SIZE2NUM(out_dim[k]);
                                                      tmp; })));
    CArray *cout;
    GetCArray(vout, cout);

    /* The options are checked by the recursive count() below, which an
       empty v never reaches: check them once with a stand-in query, so a
       misspelt keyword raises whatever v holds. */
    if ( cv->elements == 0 && ! NIL_P(opt_hash) &&
         src->data_type != CA_FIXLEN ) {
      VALUE probe_argv[CA_RANK_MAX + 2];
      int   j;
      probe_argv[0] = INT2FIX(0);
      for (j = 0; j < inner_argc; j++) probe_argv[1 + j] = inner_axes[j];
      probe_argv[1 + inner_argc] = opt_hash;
      rb_ca_count(inner_argc + 2, probe_argv, self);
    }

    /* Iterate v in flat order, call self.count(vk, *axes, **opts)
       recursively, place result at output[..., k].  v is held attached
       for the fetches while Ruby runs, so the loop runs through
       ca_attach_window. */
    {
      ca_count_each_ctx_t c;
      c.self          = self;
      c.rval          = rval;
      c.cv            = cv;
      c.cout          = cout;
      c.base_elements = base_elements;
      c.inner_argc    = inner_argc;
      c.inner_axes    = inner_axes;
      c.opt_hash      = opt_hash;
      ca_attach_window(1, &cv, "r", ca_count_each_body, (VALUE) &c);
    }
    return vout;
  }

  /* Scalar v: strict (self.data_type, v) validation, then forward. */
  if ( src->data_type == CA_BOOLEAN ) {
    if ( rval == Qtrue ) {
      return rb_ca_count_true_ki(argc - 1, argv + 1, self);
    } else if ( rval == Qfalse ) {
      return rb_ca_count_false_ki(argc - 1, argv + 1, self);
    } else if ( FIXNUM_P(rval) ) {
      /* Boolean stores 0/1; accept the integer literals 1 (= true) and
         0 (= false) as the query, matching boolean-as-0/1-numeric.  Any
         other integer is outside the boolean domain and rejected.  (A
         Bignum / Float / other type falls through to the raise below --
         only true / false / 1 / 0 are accepted.) */
      long iv = FIX2LONG(rval);
      if ( iv == 1 ) {
        return rb_ca_count_true_ki(argc - 1, argv + 1, self);
      } else if ( iv == 0 ) {
        return rb_ca_count_false_ki(argc - 1, argv + 1, self);
      }
      rb_raise(rb_eTypeError,
               "count(v) on boolean array: v must be true / false / 1 / 0, got %ld",
               iv);
    } else {
      rb_raise(rb_eTypeError,
               "count(v) on boolean array: v must be true / false / 1 / 0, got %"PRIsVALUE"",
               rb_obj_class(rval));
    }
  } else {
    /* An integer, float or complex array has read true / false as 1 / 0
       above (ca_truth_as_number); an object array stores them as values.
       Any other array that reaches here can not count them. */
    if ( ( rval == Qtrue || rval == Qfalse ) && src->data_type != CA_OBJECT ) {
      rb_raise(rb_eTypeError,
               "count(v) on numeric array: v must be numeric, got %"PRIsVALUE"",
               rb_obj_class(rval));
    }
    /* The query is compared in the type it and the array match in, as `eq`
       compares (ca_query_match_type): 1.5 does not match 1, and an Integer
       the array's type cannot hold matches nothing. */
    if ( ca_is_integer_type(src) && ! RB_INTEGER_TYPE_P(rval)
         && ! RB_FLOAT_TYPE_P(rval) && ! RB_TYPE_P(rval, T_COMPLEX)
         && rb_obj_is_kind_of(rval, rb_cNumeric) ) {
      /* A Rational or BigDecimal query: an integral one is the Integer it
         equals; any other is compared as a float, like a Float query,
         rather than cut to the array's type. */
      VALUE ival = rb_funcall(rval, rb_intern("to_i"), 0);
      VALUE *nargv = ALLOCA_N(VALUE, argc);
      MEMCPY(nargv, argv, VALUE, argc);
      nargv[0] = RTEST(rb_funcall(rval, rb_intern("=="), 1, ival))
               ? ival : rb_funcall(rval, rb_intern("to_f"), 0);
      argv = nargv;
      rval = nargv[0];
    }
    if ( ca_query_match_applies(src, rval) ) {
      int8_t qt = ca_query_match_type(src->data_type, rval);
      if ( qt != src->data_type ) {
        self = rb_ca_wrap_readonly(self, INT2NUM(qt));
      }
    }
    self = ca_fixlen_widen_for_query(self, rval);
    /* Pass full argv; count_equal_ki pops argv[0] as value_arg. */
    return rb_ca_count_equal_ki(argc, argv, self);
  }
}

void
Init_carray_count (void)
{
  /* CArray#count is the sole value-comparison entry.  Replaces the
     pre-3.0 count_equal / count_equiv / count_close / count_true /
     count_false (no aliases retained; see NEWS for migration). */
  rb_define_method(rb_cCArray,  "count",       rb_ca_count,        -1);
}


