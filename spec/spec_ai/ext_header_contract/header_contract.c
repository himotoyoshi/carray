/* header_contract: calls the public C surface of carray.h as a companion
   gem does (built without CARRAY_BUILD), so that what the header promises
   can be checked from Ruby. */

#include "ruby.h"
#include "carray.h"
#include <stddef.h>

static CArray *
get (VALUE v)
{
  CArray *ca;
  GetCArray(v, ca);
  return ca;
}

static VALUE
hc_overlay_safe (VALUE self, VALUE out, VALUE src)
{
  ca_mask_overlay_safe(get(out), 1, get(src));
  return out;
}

static VALUE
hc_setup_mask (VALUE self, VALUE a, VALUE mask)
{
  ca_setup_mask(get(a), NIL_P(mask) ? NULL : get(mask));
  return a;
}

static VALUE
hc_create_mask (VALUE self, VALUE a)
{
  ca_create_mask(get(a));
  return a;
}

static VALUE
hc_unmask_copy (VALUE self, VALUE a)
{
  return ca_wrap_struct(ca_unmask_copy(get(a), NULL));
}

static VALUE
hc_attach (VALUE self, VALUE a)
{
  ca_attach(get(a));
  return a;
}

static VALUE
hc_detach (VALUE self, VALUE a)
{
  ca_detach(get(a));
  return a;
}

/* The attach level of a view (nil for an entity). */
static VALUE
hc_attach_level (VALUE self, VALUE a)
{
  CArray *ca = get(a);
  return ca_is_view(ca) ? UINT2NUM(CAVIEW(ca)->attach) : Qnil;
}

static VALUE hc_klass;

/* Installs a copy of the entity's operation table, passing func_size. */
static VALUE
hc_install (VALUE self, VALUE vsize)
{
  ca_operation_function_t f;
  ca_operation_table_copy(CA_OBJ_ARRAY, &f, sizeof(f));
  int16_t t = ca_install_obj_type(hc_klass, ca_typeddata[CA_OBJ_ARRAY],
                                  ca_mask_class[CA_OBJ_ARRAY],
                                  ca_mask_typeddata[CA_OBJ_ARRAY],
                                  &f, NUM2SIZET(vsize));
  return INT2NUM(t);
}

/* CA_CHECK_DATA_TYPE with an expression argument. */
static VALUE
hc_check_data_type (VALUE self, VALUE flag, VALUE dt)
{
  int d = FIXNUM_P(dt) ? NUM2INT(dt) : rb_ca_guess_type(dt);
  CA_CHECK_DATA_TYPE(RTEST(flag) ? d : CA_INT32);
  CA_CHECK_DATA_TYPE_NUMERIC(RTEST(flag) ? d : CA_INT32);
  return Qtrue;
}

static VALUE
hc_check_same_data_type (VALUE self, VALUE a, VALUE b)
{
  ca_check_same_data_type(get(a), get(b));
  return Qtrue;
}

static VALUE
hc_promote_type (VALUE self, VALUE a, VALUE b)
{
  return INT2NUM(ca_promote_type((int8_t) NUM2INT(a), (int8_t) NUM2INT(b)));
}

static VALUE
hc_unmask_without_fill (VALUE self, VALUE a)
{
  ca_unmask(get(a), NULL);
  return a;
}

/* The base TypedData tags an extension sees; returns the names of those
   the array's tag derives from. */
static VALUE
hc_base_tags (VALUE self, VALUE a)
{
  static const struct { const char *name; const rb_data_type_t *tag; } tags[] = {
    { "carray",      &carray_data_type },
    { "caview",      &caview_data_type },
    { "castride",    &castride_data_type },
    { "caface",      &caface_data_type },
    { "casource",    &casource_data_type },
    { "carray_mask", &carray_mask_data_type },
    { "castride_mask", &castride_mask_data_type },
  };
  VALUE out = rb_ary_new();
  size_t i;
  for (i = 0; i < sizeof(tags) / sizeof(tags[0]); i++) {
    if ( rb_typeddata_is_kind_of(a, tags[i].tag) ) {
      rb_ary_push(out, ID2SYM(rb_intern(tags[i].name)));
    }
  }
  return out;
}

/* The base classes an extension sees. */
static VALUE
hc_base_classes (VALUE self)
{
  return rb_ary_new_from_args(6, rb_cCArray, rb_cCAView, rb_cCAStride,
                              rb_cCAFace, rb_cCASource, rb_cCArrayMask);
}

/* A CScalar made through rb_cscalar_new and read as a CArray. */
static VALUE
hc_scalar (VALUE self)
{
  VALUE v = rb_cscalar_new(CA_INT32, 4, NULL);
  CArray *ca = get(v);
  *(int32_t *) ca->ptr = 7;
  return v;
}

/* The base_offset of a CAStride-family view, read through the CAStride
   struct (CARefer and CAStride share its prefix). */
static VALUE
hc_stride_base_offset (VALUE self, VALUE a)
{
  CArray *ca = get(a);
  CAStride *st;
  if ( ! rb_obj_is_kind_of(a, rb_cCAStride) ) {
    rb_raise(rb_eTypeError, "not a CAStride");
  }
  st = (CAStride *) ca;
  return SIZET2NUM((size_t) st->base_offset);
}

/* The C forms of often-used Ruby methods, called from an extension. */
static VALUE
hc_is_masked (VALUE self, VALUE a)
{
  return rb_ca_is_masked(a);
}

static VALUE
hc_reshape (int argc, VALUE *argv, VALUE self)
{
  rb_check_arity(argc, 1, UNLIMITED_ARGUMENTS);
  return rb_ca_reshape(argc - 1, argv + 1, argv[0]);
}

static VALUE
hc_flatten (VALUE self, VALUE a)
{
  return rb_ca_flatten(a);
}

static VALUE
hc_fetch2 (VALUE self, VALUE a, VALUE idx)
{
  Check_Type(idx, T_ARRAY);
  return rb_ca_fetch2(a, (int) RARRAY_LEN(idx), (VALUE *) RARRAY_CONST_PTR(idx));
}

static VALUE
hc_store2 (VALUE self, VALUE a, VALUE idx, VALUE val)
{
  Check_Type(idx, T_ARRAY);
  return rb_ca_store2(a, (int) RARRAY_LEN(idx), (VALUE *) RARRAY_CONST_PTR(idx), val);
}

/* ca_iter_state as an extension sees it: the frozen fields, then the
   engine's bytes as one opaque array.  carray, built with CARRAY_BUILD,
   checks the same size and offsets in ext/ca_kernel_iterator.c. */
_Static_assert(sizeof(ca_iter_state) == CA_ITER_STATE_SIZE,
               "ca_iter_state: an extension sees another size");
_Static_assert(offsetof(ca_iter_state, _carray_private) == CA_ITER_STATE_FROZEN_SIZE,
               "ca_iter_state: the opaque bytes do not start where the frozen fields end");

static VALUE
hc_iter_state_layout (VALUE self)
{
  VALUE h = rb_hash_new();
#define HC_OFF(f) rb_hash_aset(h, ID2SYM(rb_intern(#f)), \
                               SIZET2NUM(offsetof(ca_iter_state, f)))
  HC_OFF(slab_ndim);
  HC_OFF(outer_ndim);
  HC_OFF(outer_axes);
  HC_OFF(slab_elements);
  HC_OFF(slab_dims);
  HC_OFF(slab_strides);
  HC_OFF(slab_mask_strides);
  HC_OFF(outer_dims);
  HC_OFF(_carray_private);
#undef HC_OFF
  rb_hash_aset(h, ID2SYM(rb_intern("size")), SIZET2NUM(sizeof(ca_iter_state)));
  rb_hash_aset(h, ID2SYM(rb_intern("state_size")), SIZET2NUM(CA_ITER_STATE_SIZE));
  rb_hash_aset(h, ID2SYM(rb_intern("frozen_size")), SIZET2NUM(CA_ITER_STATE_FROZEN_SIZE));
  rb_hash_aset(h, ID2SYM(rb_intern("size_t_bytes")), SIZET2NUM(sizeof(ca_size_t)));
  return h;
}

/* A math backend replaces a slot of a kernel table at load time.  This
   kernel writes 2 * x + 1, so a test sees that `sin` ran it; the test
   puts the original kernel back before it returns. */
static ca_monop_func_t hc_saved_sin = NULL;

static void
hc_double_plus_one (ca_size_t n, boolean8_t *m,
                    char *ptr1, ca_size_t i1, char *ptr2, ca_size_t i2)
{
  ca_size_t k;
  for (k = 0; k < n; k++) {
    if ( m && m[k] ) continue;
    ((double *) ptr2)[k * i2] = 2.0 * ((double *) ptr1)[k * i1] + 1.0;
  }
}

static VALUE
hc_replace_sin (VALUE self)
{
  if ( hc_saved_sin == NULL ) {
    hc_saved_sin = ca_monop_sin[CA_FLOAT64];
    ca_monop_sin[CA_FLOAT64] = hc_double_plus_one;
  }
  return Qnil;
}

static VALUE
hc_restore_sin (VALUE self)
{
  if ( hc_saved_sin != NULL ) {
    ca_monop_sin[CA_FLOAT64] = hc_saved_sin;
    hc_saved_sin = NULL;
  }
  return Qnil;
}

/* Whether the int32 and float64 slots of sin hold what the generated
   tables hold where an operation has no kernel for a data type. */
static VALUE
hc_sin_slots_not_implement (VALUE self)
{
  return rb_ary_new_from_args(2,
           ca_monop_sin[CA_INT32] == ca_monop_not_implement ? Qtrue : Qfalse,
           ca_monop_sin[CA_FLOAT64] == ca_monop_not_implement ? Qtrue : Qfalse);
}

void
Init_header_contract (void)
{
  VALUE m = rb_define_module("HeaderContract");
  hc_klass = rb_define_class_under(m, "Installed", rb_cCArray);
  rb_define_module_function(m, "overlay_safe", hc_overlay_safe, 2);
  rb_define_module_function(m, "setup_mask", hc_setup_mask, 2);
  rb_define_module_function(m, "create_mask", hc_create_mask, 1);
  rb_define_module_function(m, "unmask_copy", hc_unmask_copy, 1);
  rb_define_module_function(m, "attach", hc_attach, 1);
  rb_define_module_function(m, "detach", hc_detach, 1);
  rb_define_module_function(m, "attach_level", hc_attach_level, 1);
  rb_define_module_function(m, "install", hc_install, 1);
  rb_define_module_function(m, "check_data_type", hc_check_data_type, 2);
  rb_define_module_function(m, "check_same_data_type", hc_check_same_data_type, 2);
  rb_define_module_function(m, "promote_type", hc_promote_type, 2);
  rb_define_module_function(m, "unmask_without_fill", hc_unmask_without_fill, 1);
  rb_define_module_function(m, "base_tags", hc_base_tags, 1);
  rb_define_module_function(m, "base_classes", hc_base_classes, 0);
  rb_define_module_function(m, "scalar", hc_scalar, 0);
  rb_define_module_function(m, "stride_base_offset", hc_stride_base_offset, 1);
  rb_define_module_function(m, "is_masked", hc_is_masked, 1);
  rb_define_module_function(m, "reshape", hc_reshape, -1);
  rb_define_module_function(m, "flatten", hc_flatten, 1);
  rb_define_module_function(m, "fetch2", hc_fetch2, 2);
  rb_define_module_function(m, "store2", hc_store2, 3);
  rb_define_module_function(m, "iter_state_layout", hc_iter_state_layout, 0);
  rb_define_module_function(m, "replace_sin", hc_replace_sin, 0);
  rb_define_module_function(m, "restore_sin", hc_restore_sin, 0);
  rb_define_module_function(m, "sin_slots_not_implement", hc_sin_slots_not_implement, 0);
  rb_define_const(m, "REFER_SIZE", SIZET2NUM(sizeof(CARefer)));
  rb_define_const(m, "FUNC_SIZE", SIZET2NUM(sizeof(ca_operation_function_t)));
  rb_define_const(m, "OBJ_TYPE_MAX", INT2NUM(CA_OBJ_TYPE_MAX));
  rb_define_const(m, "XFER_INDEX_OFFSET",
                  SIZET2NUM(offsetof(ca_operation_function_t, xfer_index)));
  rb_define_const(m, "XFER_ALL_END",
                  SIZET2NUM(offsetof(ca_operation_function_t, xfer_all) +
                            sizeof(((ca_operation_function_t *) 0)->xfer_all)));
}
