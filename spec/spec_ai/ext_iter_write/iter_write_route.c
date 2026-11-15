/* The state a walk opens, read field by field: iw_route and iw_state.

   The rest of the fixture stands for an extension and sees only the
   frozen fields of ca_iter_state.  These two entry points read the
   engine's own fields (src_kind, alias_mode, the scratch and descriptor
   bookkeeping), which carray declares only when carray itself is built,
   so this file is compiled as carray's own sources are, with
   CARRAY_BUILD.  ca_iter_state has the same size and the same frozen
   offsets either way, so a state opened here may be handed to the walks
   in iter_write.c and back.

   They are the maintainer's view of a route (docs/internal/
   KernelIteratorEngine.md); a kernel never reads these fields. */

#define CARRAY_BUILD 1
#include <string.h>
#include "ruby.h"
#include "carray.h"
#include "ca_kernel_iterator.h"

int iw_open (ca_iter_state *st, CArray *ca, int mode, int8_t axis,
             uint32_t flags);
int iw_next (ca_iter_state *st, int mode, ca_size_t bytes, char **p,
             boolean8_t **m, ca_size_t *n, ca_size_t *s, ca_size_t *ms);

/* The route a walk takes, read from the state after its first slab:
   src_kind, alias_mode, whether it attached a root, whether it gathered a
   whole-view scratch, and whether the first fiber was gathered into the
   fiber scratch.  mode as in iw_read_cells; write selects CA_KERNEL_WRITE. */
static VALUE
iw_route (VALUE klass, VALUE vsrc, VALUE vmode, VALUE vaxis, VALUE vwrite)
{
  CArray       *src;
  int           mode  = NUM2INT(vmode);
  int8_t        axis  = (int8_t) NUM2INT(vaxis);
  uint32_t      flags = RTEST(vwrite) ? CA_KERNEL_WRITE : 0;
  ca_iter_state st;
  char         *p;
  boolean8_t   *m;
  ca_size_t     n, s, ms;
  VALUE         out = rb_hash_new();
  int           got;

  (void) klass;
  TypedData_Get_Struct(vsrc, CArray, &carray_data_type, src);

  ca_iter_check_init(iw_open(&st, src, mode, axis, flags));
  got = iw_next(&st, mode, src->bytes, &p, &m, &n, &s, &ms);
  rb_hash_aset(out, ID2SYM(rb_intern("src_kind")),   INT2NUM(st.src_kind));
  rb_hash_aset(out, ID2SYM(rb_intern("alias_mode")), INT2NUM(st.alias_mode));
  rb_hash_aset(out, ID2SYM(rb_intern("root")),       st.root ? Qtrue : Qfalse);
  rb_hash_aset(out, ID2SYM(rb_intern("scratch")),    st.scratch_ptr ? Qtrue : Qfalse);
  rb_hash_aset(out, ID2SYM(rb_intern("fiber_scratch")),
               ( got && st.fiber_data_scratch && p == st.fiber_data_scratch ) ? Qtrue : Qfalse);
  ca_iter_state_close(&st);
  return out;
}

/* The layout fields of the state a walk opens (mode and axis as in
   iw_route), so that a refactoring of init can be checked to leave every
   field as it was.  Pointers are reported only as present or absent. */
static VALUE
iw_state (VALUE klass, VALUE vsrc, VALUE vmode, VALUE vaxis, VALUE vwrite)
{
  CArray       *src;
  int           mode  = NUM2INT(vmode);
  int8_t        axis  = (int8_t) NUM2INT(vaxis);
  uint32_t      flags = RTEST(vwrite) ? CA_KERNEL_WRITE : 0;
  ca_iter_state st;
  VALUE         out = rb_hash_new();
  VALUE         a;
  int8_t        k;

  (void) klass;
  TypedData_Get_Struct(vsrc, CArray, &carray_data_type, src);
  ca_iter_check_init(iw_open(&st, src, mode, axis, flags));
#define IW_SET(name, v) rb_hash_aset(out, ID2SYM(rb_intern(name)), (v))
  IW_SET("src_kind",      INT2NUM(st.src_kind));
  IW_SET("alias_mode",    INT2NUM(st.alias_mode));
  IW_SET("level",         INT2NUM(st.level));
  IW_SET("ndim",          INT2NUM(st.ndim));
  IW_SET("naxes",         INT2NUM(st.naxes));
  IW_SET("bytes",         SIZET2NUM(st.bytes));
  IW_SET("desc_ndim",     INT2NUM(st.desc_ndim));
  IW_SET("slab_elements", SIZET2NUM(st.slab_elements));
  IW_SET("slab_n",        SIZET2NUM(st.slab_n));
  IW_SET("total_slabs",   SIZET2NUM(st.total_slabs));
  IW_SET("chunk_size",    SIZET2NUM(st.chunk_size));
  IW_SET("composed_base", SIZET2NUM(st.composed_base));
  IW_SET("scratch_cap",   SIZET2NUM(st.scratch_cap));
  IW_SET("fiber_axis",    INT2NUM(st.fiber_axis));
  IW_SET("stack_k_outer_pos", INT2NUM(st.stack_k_outer_pos));
  IW_SET("root",          st.root ? Qtrue : Qfalse);
  IW_SET("scratch",       st.scratch_ptr ? Qtrue : Qfalse);
  IW_SET("alias_ptr",     st.alias_ptr ? Qtrue : Qfalse);
  IW_SET("alias_mask",    st.alias_mask ? Qtrue : Qfalse);
  IW_SET("outer_idx",     st.outer_idx ? Qtrue : Qfalse);
  IW_SET("stack_parent_mask_ptrs", st.stack_parent_mask_ptrs ? Qtrue : Qfalse);
  a = rb_ary_new();
  for ( k = 0; k < st.slab_ndim; k++ ) {
    rb_ary_push(a, rb_ary_new_from_args(4, INT2NUM(st.slab_axes_buf[k]),
                SIZET2NUM(st.slab_dims[k]), SIZET2NUM(st.slab_strides[k]),
                SIZET2NUM(st.slab_mask_strides[k])));
  }
  IW_SET("slab", a);
  a = rb_ary_new();
  for ( k = 0; k < st.outer_ndim; k++ ) {
    rb_ary_push(a, rb_ary_new_from_args(4, INT2NUM(st.outer_axes[k]),
                SIZET2NUM(st.outer_dims[k]), SIZET2NUM(st.outer_strides[k]),
                SIZET2NUM(st.outer_mask_strides[k])));
  }
  IW_SET("outer", a);
  a = rb_ary_new();
  for ( k = 0; k < st.desc_ndim; k++ ) {
    rb_ary_push(a, rb_ary_new_from_args(3, INT2NUM(st.descs[k].kind),
                SIZET2NUM(st.pstrides[k]), SIZET2NUM(st.parent_axis_dims[k])));
  }
  IW_SET("descs", a);
  a = rb_ary_new();
  if ( st.alias_mode == CA_ITER_ALIAS_PER_FIBER_FUSED ) {
    for ( k = 0; k < st.ndim; k++ ) rb_ary_push(a, SIZET2NUM(st.fiber_native_strides[k]));
  }
  IW_SET("fiber_native_strides", a);
#undef IW_SET
  ca_iter_state_close(&st);
  return out;
}

void
iw_define_route_methods (void)
{
  rb_define_singleton_method(rb_cCArray, "iw_route", iw_route, 4);
  rb_define_singleton_method(rb_cCArray, "iw_state", iw_state, 4);
}
