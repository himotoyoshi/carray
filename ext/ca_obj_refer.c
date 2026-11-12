/* ---------------------------------------------------------------------------

  CARefer view: strided reinterpretation of the parent (`#refer`)
  plus the two shape-only rewrites `#reshape` and `#flatten`.
  Byte-level reinterpret (a different `data_type` / `bytes`) that
  CAStride cannot express is what makes CARefer distinct — plain
  same-shape reshape usually rewrites to CAStride directly through
  ca_reshape_try_strides.

  Sibling of ca_obj_stride.c (CARefer's operation table is
  ca_stride_func with `free_object` / `clone` / `create_mask`
  overridden for the byte-reinterpret mask paths).

---------------------------------------------------------------------------- */

#include "carray.h"
#include "carray_internal.h"   /* per-obj_type view constructors */
#include "ca_obj_face.h"  /* CA_FACE_LIFT_IF_FACE for CARecord parent */
#include "ruby/thread_native.h"

extern ca_operation_function_t ca_stride_func;

VALUE rb_cCARefer;
VALUE rb_cCAReferMask;

/* CARefer ops: ca_stride_func + custom free + custom create_mask.
   Filled in at Init time so the function pointers are valid before
   carray_core's baseline registration is overridden. */
static ca_operation_function_t ca_refer_func;

static size_t
ca_refer_dsize (const void *ap)
{
  const CARefer *ca = (const CARefer *) ap;
  return sizeof(CARefer) + 2 * ca->ndim * sizeof(ca_size_t);
}

/* TypedData parent chain: carefer -> castride -> caview -> carray.
   Inheriting from castride_data_type lets CAStride accessor methods
   (#strides, #byte_offset) accept CARefer instances. */
const rb_data_type_t carefer_data_type = {
    .parent = &castride_data_type,
    .wrap_struct_name = "CARefer",
    .function = {
        .dmark = ca_mark,
        .dfree = ca_free,
        .dsize = ca_refer_dsize,
        .dcompact = NULL
    },
    .flags = RUBY_TYPED_FREE_IMMEDIATELY
};

const rb_data_type_t carefer_mask_data_type = {
    .parent = &carefer_data_type,
    .wrap_struct_name = "CARefer::Mask",
    .function = {
        .dmark = NULL,
        .dfree = ca_free_nop,
        .dsize = ca_refer_dsize,
        .dcompact = NULL
    },
    .flags = RUBY_TYPED_FREE_IMMEDIATELY
};

/* ------------------------------------------------------------------- */

int
ca_refer_setup (CARefer *ca, CArray *parent,
                int8_t data_type, int8_t ndim, ca_size_t *dim, ca_size_t bytes,
                ca_size_t offset)
{
  ca_size_t elements, strides[CA_RANK_MAX];
  ca_size_t parent_bytes = parent->bytes;
  ca_size_t base_offset;
  ca_size_t s;
  int8_t i;

  CA_CHECK_DATA_TYPE_GIVEN(data_type);
  CA_CHECK_RANK_GIVEN(ndim);
  CA_CHECK_DIM_GIVEN(ndim, dim);
  CA_CHECK_BYTES_GIVEN(data_type, bytes);

  /* An object cell is a VALUE the GC marks: reading other bytes as one
     marks garbage, and reading one as bytes exposes an address. */
  if (ca_is_object_type(parent) && data_type != CA_OBJECT) {
    rb_raise(rb_eCADataTypeError,
             "object array can't be referred by other data type");
  }
  if (! ca_is_object_type(parent) && data_type == CA_OBJECT) {
    rb_raise(rb_eCADataTypeError,
             "non-object array can't be referred as object data type");
  }
  /* A boolean cell holds 0 or 1, and a view that reads other bytes as
     boolean cannot keep them so: the parent is written as what it is. */
  if (data_type == CA_BOOLEAN && parent->data_type != CA_BOOLEAN) {
    rb_raise(rb_eCADataTypeError,
             "%s: a %s array can't be referred as boolean (its bytes need not "
             "be 0 or 1); compare it instead, e.g. ne(0)",
             ca_calling_method_name(), ca_type_name[parent->data_type]);
  }
  if (parent->elements && bytes > parent_bytes * parent->elements) {
    rb_raise(rb_eArgError, "bytes exceeds the data size of referent");
  }
  if (bytes < parent_bytes && parent_bytes % bytes != 0) {
    rb_raise(rb_eArgError,
             "bytes of reference array must be a multiple of that of referent");
  }
  if (bytes > parent_bytes && bytes % parent_bytes != 0) {
    rb_raise(rb_eArgError,
             "bytes of reference array must be a multiple of that of referent");
  }
  if (offset < 0) {
    rb_raise(rb_eArgError, "negative offset is not permitted for CARefer");
  }
  elements = ca_shape_elements(ndim, dim, bytes);
  if (offset > parent->elements) {
    rb_raise(rb_eArgError,
             "data size of reference array must not exceed that of referent");
  }
  if ((bytes * elements + parent_bytes * offset) >
      (parent_bytes * parent->elements)) {
    rb_raise(rb_eArgError,
             "data size of reference array must not exceed that of referent");
  }

  /* strides: row-major contiguous over the view's own dim, in view bytes */
  s = bytes;
  for (i = ndim - 1; i >= 0; i--) {
    strides[i] = s;
    s *= dim[i];
  }
  /* base_offset is in bytes: `offset` is in parent-element units. */
  base_offset = offset * parent_bytes;

  /* ca == NULL asks for the checks above only, so that a constructor can
     run them before it allocates. */
  if ( ca == NULL ) {
    return 0;
  }

  /* mask0 is written by ca_refer_func_create_mask when the constructor
     takes the parent's mask, and freed on error unwind, so it starts
     NULL. */
  ca->mask0 = NULL;

  ca_stride_setup_view((CAStride *) ca, CA_OBJ_REFER, parent,
                       data_type, bytes, ndim, dim, strides, base_offset);

  /* A refer of a scalar stays one only while it is one cell along one
     axis, as a scalar is: read as narrower elements it is an array of
     several, and read under another shape it is an array of that shape. */
  if (ca_is_scalar(parent) && ca->elements == 1 && ca->ndim == 1) {
    ca_set_flag(ca, CA_FLAG_SCALAR);
  }
  return 0;
}

CARefer *
ca_refer_new (CArray *parent,
              int8_t data_type, int8_t ndim, ca_size_t *dim, ca_size_t bytes,
              ca_size_t offset)
{
  CARefer *ca;
  ca_refer_setup(NULL, parent, data_type, ndim, dim, bytes, offset);
  ca = (CARefer *) ca_array_alloc(CA_OBJ_REFER, ndim);
  ca_refer_setup(ca, parent, data_type, ndim, dim, bytes, offset);
  ca_fill_or_free((CArray *) ca, ca_view_inherit_mask, (VALUE) ca);
  return ca;
}

static void
free_ca_refer (void *ap)
{
  CARefer *ca = (CARefer *) ap;
  if (ca == NULL) return;
  /* Free the byte-reinterpret intermediate mask, if any. */
  ca_free(ca->mask0);
  /* The rest mirrors free_ca_stride. */
  ca_free(ca->mask);
  if (ca->_pool) {
    ca_array_free(ca);
  } else {
    xfree(ca->strides);
    xfree(ca->dim);
    xfree(ca);
  }
}

static void *
ca_refer_func_clone (void *ap)
{
  CARefer *ca = (CARefer *) ap;
  return ca_refer_new(ca->parent, ca->data_type, ca->ndim, ca->dim,
                      ca->bytes, ca->base_offset / ca->parent->bytes);
}

static void
ca_refer_func_create_mask (void *ap)
{
  CARefer *ca = (CARefer *) ap;
  ca_size_t parent_bytes = ca->parent->bytes;
  ca_size_t parent_offset;

  ca_create_mask(ca->parent);

  parent_offset = ca->base_offset / parent_bytes;

  if (ca->bytes == parent_bytes) {
    /* Same-width reinterpret / reshape.  Mask is a CARefer over
       the parent's mask with the same logical shape and offset. */
    ca->mask =
      (CArray *) ca_refer_new(ca->parent->mask,
                              CA_BOOLEAN, ca->ndim, ca->dim, 0, parent_offset);
  }
  else if (ca->bytes < parent_bytes) {
    /* Divided reinterpret: one parent element splits into
       ratio = parent_bytes / bytes view elements.  Build a
       repeat of two axes, (parent elements, ratio), that broadcasts
       each parent mask bit across the ratio sub-positions, then
       refer-reshape it to the view's actual shape.  Two axes whatever
       the parent's rank, so a parent at CA_RANK_MAX needs no extra
       one. */
    ca_size_t ratio = parent_bytes / ca->bytes;
    ca_size_t mdim[2], mstrides[2];
    mdim[0]     = ca->parent->elements;
    mdim[1]     = ratio;
    mstrides[0] = 1;
    mstrides[1] = 0;
    ca->mask0 =
      (CArray *) ca_stride_new(CA_OBJ_REPEAT, ca->parent->mask, CA_BOOLEAN, 1,
                               2, mdim, mstrides, 0);
    ca_unset_flag(ca->mask0, CA_FLAG_READ_ONLY);
    /* mask0 has ratio cells per parent element, so the offset is counted
       in those. */
    ca->mask =
      (CArray *) ca_refer_new(ca->mask0,
                              CA_BOOLEAN, ca->ndim, ca->dim, 0,
                              parent_offset * ratio);
  }
  else {
    /* Spanned reinterpret: ratio = bytes / parent_bytes parent
       elements fold into one view element.  Build a CAReduce that
       OR-reduces the ratio adjacent parent mask bits into one
       mask bit, then refer-reshape to the view's shape. */
    ca_size_t ratio = ca->bytes / parent_bytes;
    ca->mask0 =
      (CArray *) ca_reduce_new(ca->parent->mask, ratio, parent_offset);
    ca->mask =
      (CArray *) ca_refer_new(ca->mask0,
                              CA_BOOLEAN, ca->ndim, ca->dim, 0, 0);
  }
}

/* ------------------------------------------------------------------- */

static VALUE
rb_ca_refer_s_allocate (VALUE klass)
{
  CARefer *ca;
  return TypedData_Make_Struct(klass, CARefer, &carefer_data_type, ca);
}

static VALUE
rb_ca_refer_initialize_copy (VALUE self, VALUE other)
{
  CARefer *ca, *cs;
  TypedData_Get_Struct(self,  CARefer, &carefer_data_type, ca);
  ca_check_uninitialized(ca);
  TypedData_Get_Struct(other, CARefer, &carefer_data_type, cs);
  if ( ca_func[CA_OBJ_REFER].pool_init ) {
    ca_array_pool_alloc(ca, CA_OBJ_REFER, cs->ndim);
  }
  /* CAREFUL: rebuild through ca_refer_setup's (data_type, ndim,
     dim, bytes, offset) form.  The CAStride (strides, base_offset)
     form would lose the parent-element offset semantics on
     unusual mod-bytes alignments. */
  ca_refer_setup(ca, cs->parent, cs->data_type, cs->ndim, cs->dim,
                 cs->bytes, cs->base_offset / cs->parent->bytes);
  ca_view_inherit_mask((VALUE) ca);
  return self;
}

/* Reshape-stride rewrite.
 *
 * Try to express `parent` reshaped to `new_dim` as a CAStride over
 * the deepest non-CAStride ancestor (returned in *out_root) with
 * explicit strides + base_offset in that root's byte coord.  Used
 * by rb_ca_reshape and rb_ca_flatten before falling back to
 * ca_refer_new.
 *
 * Pre-conditions (contract from the callers):
 *   - product of new_dim == parent->elements
 *   - bytes (== parent->bytes) and data_type (== parent->data_type)
 *     unchanged, offset == 0 implicit
 *
 * Returns 1 on success with *out_root, out_strides[0..new_ndim-1]
 * and *out_base filled.  The caller then constructs
 *   ca_stride_new(CA_OBJ_STRIDE, *out_root, ..., out_strides, *out_base);
 * the CAStride's parent is *out_root (not the immediate caller
 * parent), which lets compose-fold treat the whole reshape as a
 * single-step gather from the entity.
 *
 * Returns 0 on failure: the caller must fall back to ca_refer_new.
 *
 * Algorithm:
 *   1. Resolve parent into (root, root_strides, root_base) via
 *      ca_stride_compose_to_root for the CAStride family, or
 *      row-major derivation for a plain CArray entity.  Other
 *      obj_types fail immediately.
 *   2. Match ranges of parent axes to new axes so element products
 *      agree.  Inside each matched range, root_strides must be
 *      inter-axis contiguous. */
/* Three properties of an array are answered by walking its C parent chain:
   ca_is_value_array, ca_is_readonly and ca_is_mask_array.  An array that is
   built somewhere other than as a child of `src` -- a reshape that folds
   onto the root, the copy that dup / clone makes -- does not have `src` on
   that chain, so carry each property across from `src`.  Without this a
   reshape or a dup of x.value reads the mask of x again (and takes UNDEF
   into it), and a reshape of a broadcast view becomes writable. */
void
ca_keep_chain_flags (CArray *view, CArray *src)
{
  if ( ca_is_value_array(src) ) {
    if ( view->mask ) {
      ca_free(view->mask);
      view->mask = NULL;
    }
    ca_set_flag(view, CA_FLAG_VALUE_ARRAY);
  }
  if ( ca_is_readonly(src) ) {
    ca_set_flag(view, CA_FLAG_READ_ONLY);
    if ( view->mask ) {
      ca_set_flag(view->mask, CA_FLAG_READ_ONLY);
    }
  }
  if ( ca_is_mask_array(src) ) {
    ca_set_flag(view, CA_FLAG_MASK_ARRAY);
  }
}

/* The sources of folded views (CA_FLAG_FOLDED), keyed by the view.  Views are
   made and freed in any Ractor, so the table is taken under a lock.

   st_insert can grow the table through ruby_xmalloc, which can run a GC, and
   the GC frees folded views through ca_fold_forget.  ca_fold_forget therefore
   never waits for the lock: when it is held (by the inserting thread itself,
   or by a Ractor stopped for this GC) the view is put on a list instead, and
   whoever takes the lock next removes the listed views first.  A freed view's
   address can be reused by a new view only once that view is recorded, which
   takes the lock and so empties the list first. */
static st_table *ca_fold_sources;
static rb_nativethread_lock_t ca_fold_lock;

typedef struct ca_fold_gone {
  struct ca_fold_gone *next;
  st_data_t            key;
} ca_fold_gone_t;

static ca_fold_gone_t *ca_fold_gone_list = NULL;

/* With the lock held: remove the views freed while it was held elsewhere.
   The list is allocated with malloc, not xmalloc: it is grown inside a GC. */
static void
ca_fold_forget_gone (void)
{
  ca_fold_gone_t *g = __atomic_exchange_n(&ca_fold_gone_list, NULL, __ATOMIC_ACQ_REL);
  while ( g ) {
    ca_fold_gone_t *next = g->next;
    st_data_t key = g->key;
    st_delete(ca_fold_sources, &key, NULL);
    free(g);
    g = next;
  }
}

static void
ca_fold_lock_table (void)
{
  ca_native_lock_without_gvl(&ca_fold_lock);
  ca_fold_forget_gone();
}

typedef struct {
  CArray *view;
  CArray *src;
} ca_fold_note_arg_t;

static VALUE
ca_fold_insert (VALUE varg)
{
  ca_fold_note_arg_t *a = (ca_fold_note_arg_t *) varg;
  st_insert(ca_fold_sources, (st_data_t) a->view, (st_data_t) a->src);
  return Qnil;
}

/* The growth of the table can raise NoMemoryError; the lock is released
   before that raise goes on. */
void
ca_fold_note_source (CArray *view, CArray *src)
{
  ca_fold_note_arg_t arg = { view, src };
  int state = 0;
  /* lock: st_insert can run a GC; a view it frees is listed, not waited for */
  ca_fold_lock_table();
  /* protect: releases a native lock; no array is held */
  rb_protect(ca_fold_insert, (VALUE) &arg, &state);
  rb_native_mutex_unlock(&ca_fold_lock);
  if ( state ) {
    rb_jump_tag(state);
  }
  ca_set_flag(view, CA_FLAG_FOLDED);
}

CArray *
ca_fold_source (CArray *view)
{
  st_data_t src = 0;
  ca_fold_lock_table();
  st_lookup(ca_fold_sources, (st_data_t) view, &src);
  rb_native_mutex_unlock(&ca_fold_lock);
  return (CArray *) src;
}

void
ca_fold_forget (CArray *view)
{
  st_data_t key = (st_data_t) view;
  ca_fold_gone_t *g;
  if ( rb_native_mutex_trylock(&ca_fold_lock) == 0 ) {
    ca_fold_forget_gone();
    st_delete(ca_fold_sources, &key, NULL);
    rb_native_mutex_unlock(&ca_fold_lock);
    return;
  }
  g = (ca_fold_gone_t *) malloc(sizeof(*g));
  if ( g == NULL ) {
    /* No memory for the list: wait for the lock, as there is no other way
       to drop the record. */
    /* lock: only with no memory for the list; the wait may block the GC */
    rb_native_mutex_lock(&ca_fold_lock);
    ca_fold_forget_gone();
    st_delete(ca_fold_sources, &key, NULL);
    rb_native_mutex_unlock(&ca_fold_lock);
    return;
  }
  g->key  = key;
  g->next = __atomic_load_n(&ca_fold_gone_list, __ATOMIC_ACQUIRE);
  while ( ! __atomic_compare_exchange_n(&ca_fold_gone_list, &g->next, g, 0,
                                        __ATOMIC_RELEASE, __ATOMIC_ACQUIRE) ) {
    /* g->next now holds the head that won; try again on top of it */
  }
}

/* Builds the folded view of `ca` for reshape / flatten: a CAStride over
   `root`.  When `ca` is not `root` itself, it is recorded as the view's
   source. */
static VALUE
ca_reshape_folded (VALUE self, CArray *ca, CArray *root, int8_t ndim,
                   ca_size_t *dim, ca_size_t *strides, ca_size_t base)
{
  volatile VALUE obj;
  CAStride *cs = ca_stride_new(CA_OBJ_STRIDE, root, ca->data_type, ca->bytes,
                               ndim, dim, strides, base);
  ca_keep_chain_flags((CArray *) cs, ca);
  obj = ca_wrap_struct(cs);
  rb_ca_set_parent(obj, self);
  if ( root != ca ) {
    ca_fold_note_source((CArray *) cs, ca);
  }
  CA_WRAPPER_LIFT(obj, self, ca);
  return obj;
}

static int
ca_reshape_try_strides (CArray *parent,
                        const ca_size_t *new_dim,
                        int8_t new_ndim,
                        CArray **out_root,
                        ca_size_t *out_strides,
                        ca_size_t *out_base)
{
  ca_size_t pstrides_buf[CA_RANK_MAX];
  ca_size_t pstrides_composed[CA_RANK_MAX];
  const ca_size_t *pstrides;
  ca_size_t pbase;
  ca_size_t bytes = parent->bytes;
  int8_t pndim = parent->ndim;
  int8_t k;
  CArray *root;

  /* Resolve parent into (root, pstrides, pbase) in root's byte coord. */
  if (ca_func[parent->obj_type].attach == ca_stride_func.attach) {
    /* CAStride family: fold the parent's own view through its
       ancestor chain, producing strides + base in the deepest
       non-CAStride ancestor's coord. */
    ca_stride_compose_to_root((CAStride *) parent,
                              &root, pstrides_composed, &pbase);
    pstrides = pstrides_composed;
  } else if (parent->obj_type == CA_OBJ_ARRAY
          || parent->obj_type == CA_OBJ_ARRAY_WRAP
          || parent->obj_type == CA_OBJ_SCALAR) {
    /* Plain CArray entity: row-major contig, base 0. */
    ca_size_t s = bytes;
    for (k = pndim - 1; k >= 0; k--) {
      pstrides_buf[k] = s;
      s *= parent->dim[k];
    }
    pstrides = pstrides_buf;
    pbase    = 0;
    root     = parent;
    (void) pstrides_composed;
  } else {
    /* CASelect / CAReduce / CAGrid / CAObject / CAField etc. — no usable
       strides representation for reshape rewrite. */
    return 0;
  }

  *out_root = root;

  /* Zero-element corner case: nothing to gather; trivial reshape. */
  if (parent->elements == 0) {
    for (k = 0; k < new_ndim; k++) out_strides[k] = 0;
    *out_base = pbase;
    return 1;
  }

  /* Scalar reshape (new_ndim == 0) only valid if elements == 1 — but
     CArray's reshape rejects argc==0 earlier; defensive return for safety. */
  if (new_ndim == 0) {
    *out_base = pbase;
    return parent->elements == 1 ? 1 : 0;
  }

  /* Match ranges outer-to-inner.  Skip dim==1 axes on either side
     (they contribute no displacement; we'll assign stride 0 to dim==1
     new axes after matching). */
  int8_t oi = 0, ni = 0;

  while (oi < pndim && ni < new_ndim) {
    /* Skip leading dim==1 new axes (no parent axis consumed) */
    if (new_dim[ni] == 1) {
      out_strides[ni] = 0;
      ni++;
      continue;
    }
    /* Skip leading dim==1 parent axes (no contribution) */
    if (parent->dim[oi] == 1) {
      oi++;
      continue;
    }

    int8_t oj = oi + 1;
    int8_t nj = ni + 1;
    ca_size_t old_prod = parent->dim[oi];
    ca_size_t new_prod = new_dim[ni];

    while (old_prod != new_prod) {
      if (old_prod < new_prod) {
        /* Need to extend old range; require inter-axis contig */
        if (oj >= pndim) return 0;
        if (parent->dim[oj] == 0) return 0;   /* shouldn't happen */
        if (pstrides[oj - 1] != pstrides[oj] * parent->dim[oj]) return 0;
        old_prod *= parent->dim[oj];
        oj++;
      } else {
        if (nj >= new_ndim) return 0;
        if (new_dim[nj] == 0) return 0;
        new_prod *= new_dim[nj];
        nj++;
      }
    }

    /* Range matched: assign strides to new axes [ni..nj).
       Innermost gets parent's innermost stride in the matched old range.
       Outer new axes scale by following new_dim. */
    out_strides[nj - 1] = pstrides[oj - 1];
    for (k = nj - 2; k >= ni; k--) {
      out_strides[k] = out_strides[k + 1] * new_dim[k + 1];
    }

    oi = oj;
    ni = nj;
  }

  /* Trailing dim==1 axes in either side */
  while (ni < new_ndim) {
    if (new_dim[ni] != 1) return 0;
    out_strides[ni] = 0;
    ni++;
  }
  while (oi < pndim) {
    if (parent->dim[oi] != 1) return 0;
    oi++;
  }

  *out_base = pbase;
  return 1;
}

/* `refer` with its options given apart from argv, for callers in C that
   build the options themselves (a Hash at the end of argv is read as
   options only when the Ruby caller passed keywords). */
static VALUE
rb_ca_refer_kw (int argc, VALUE *argv, VALUE ropt, VALUE self)
{
  volatile VALUE obj = Qnil;
  CArray *ca;
  CARefer *cr;
  int8_t  data_type;
  int8_t  ndim;
  ca_size_t dim[CA_RANK_MAX];
  ca_size_t bytes, offset = 0;
  int8_t i;

  TypedData_Get_Struct(self, CArray, &carray_data_type, ca);

  if (argc == 0 && NIL_P(ropt)) {
    data_type = ca->data_type;
    bytes     = ca->bytes;
    ndim      = ca->ndim;
    for (i = 0; i < ndim; i++) dim[i] = ca->dim[i];
    cr = ca_refer_new((CArray *) ca, data_type, ndim, dim, bytes, offset);
    obj = ca_wrap_struct(cr);
    rb_ca_set_parent(obj, self);
  }
  else {
    volatile VALUE rtype, rdim, rbytes = Qnil, roffset = Qnil;
    rb_scan_args(argc, argv, "11", (VALUE *) &rtype, (VALUE *) &rdim);
    rb_scan_options(ropt, "bytes,offset", &rbytes, &roffset);
    ca_refuse_type_number(rtype);
    /* A :fixlen refer without bytes: is as wide as self. */
    if ( NIL_P(rbytes) && TYPE(rtype) != T_CLASS &&
         rb_ca_guess_type(rtype) == CA_FIXLEN ) {
      rbytes = rb_ca_bytes(self);
    }
    rb_ca_guess_type_and_bytes(rtype, rbytes, &data_type, &bytes);
    if (NIL_P(rdim)) {
      if (ca->bytes != bytes) {
        rb_raise(rb_eArgError,
                 "specify dimension shape for different byte size");
      } else {
        rdim = rb_ca_dim(self);
      }
    }
    if ( ca_is_face(ca) && ! rb_obj_is_data_class(rtype)
         && ( data_type == CA_OBJECT || ca->data_type == CA_FIXLEN ) ) {
      /* A Face's cells do not mean their storage bytes, and the view below
         would be lifted back to a Face reading cells of the wrong width. */
      CArray *storage = ca_strip_face(ca);
      if ( ! ( data_type == ca->data_type && bytes == ca->bytes )
           && ! ( data_type == storage->data_type
                  && bytes == storage->bytes ) ) {
        rb_raise(rb_eTypeError,
                 "%"PRIsVALUE" has no view of its values in another data_type: "
                 "#to_type gives the values, #parent.refer the raw storage",
                 rb_obj_class(self));
      }
    }
    Check_Type(rdim, T_ARRAY);
    CA_CHECK_RANK_GIVEN(RARRAY_LEN(rdim));   /* before dim[] is filled */
    ndim = RARRAY_LEN(rdim);
    for (i = 0; i < ndim; i++) dim[i] = ca_integer_arg(rb_ary_entry(rdim, i), "a dimension", NULL);
    if (! NIL_P(roffset)) offset = ca_integer_arg(roffset, "the offset", NULL);
    /* When rtype is a data_class the result is a record array.  It is
       built on the storage, never on a Face, so that a Face stays on top
       of the chain: re-reading a record array as its own data_class lifts
       it (keeping its class), any other data_class wraps a new CARecord. */
    if ( rb_obj_is_data_class(rtype) ) {
      volatile VALUE base = rb_ca_strip_face_value(self);
      CArray *base_ca;
      TypedData_Get_Struct(base, CArray, &carray_data_type, base_ca);
      cr = ca_refer_new(base_ca, data_type, ndim, dim, bytes, offset);
      obj = ca_wrap_struct(cr);
      rb_ca_set_parent(obj, base);
      if ( ca->obj_type == CA_OBJ_RECORD
           && rb_ca_data_class(self) == rtype ) {
        return ca_face_lift(obj, self);
      }
      return rb_funcall(rb_const_get(rb_cObject, rb_intern("CARecord")),
                        rb_intern("wrap"), 2, obj, rtype);
    }
    cr = ca_refer_new((CArray *) ca, data_type, ndim, dim, bytes, offset);
    obj = ca_wrap_struct(cr);
    rb_ca_set_parent(obj, self);
  }
  CA_WRAPPER_LIFT(obj, self, ca);
  return obj;
}

static VALUE
rb_ca_refer (int argc, VALUE *argv, VALUE self)
{
  volatile VALUE ropt = rb_pop_options(&argc, &argv);
  return rb_ca_refer_kw(argc, argv, ropt, self);
}

VALUE
rb_ca_refer_new (VALUE self,
                 int8_t data_type, int8_t ndim, ca_size_t *dim, ca_size_t bytes,
                 ca_size_t offset)
{
  volatile VALUE list, rdim, ropt;
  int8_t i;

  rdim = rb_ary_new2(ndim);
  for (i = 0; i < ndim; i++) {
    rb_ary_store(rdim, i, SIZE2NUM(dim[i]));
  }

  list = rb_ary_new2(3);
  if (data_type == CA_FIXLEN && rb_ca_has_data_class(self)) {
    rb_ary_store(list, 0, rb_ca_data_class(self));
  } else {
    rb_ary_store(list, 0, ID2SYM(ca_data_type_sym[data_type]));
  }
  rb_ary_store(list, 1, rdim);
  ropt = rb_hash_new();
  rb_set_options(ropt, "bytes,offset", SIZE2NUM(bytes), SIZE2NUM(offset));
  rb_ary_store(list, 2, ropt);

  {
    volatile VALUE obj = rb_ca_refer_kw(2, (VALUE *) RARRAY_CONST_PTR(list), ropt, self);
    CArray *co;

    /* CAREFUL: this is the internal builder -- some fifteen call sites want
       the refer itself, not a wrapper on top of it.  The public `refer` it
       delegates to lifts a CALazyMarker, so strip that here.

       Two things go wrong otherwise.  rb_ca_value_array strips the mask off
       what it gets back and marks the level it is handed; with a marker in
       the way the refer underneath keeps its mask and never gets
       CA_FLAG_VALUE_ARRAY, so the values read back as UNDEF.  And builders
       that stack further views on the result -- fancy indexing goes refer,
       grid, refer -- end up with a marker buried in the middle of the
       chain, which is the redundant-middle-wrapper that CAFace.md section
       8.3 exists to prevent.

       Faces stay lifted: rb_ca_value_array depends on that and says so
       where it marks the storage level. */
    TypedData_Get_Struct(obj, CArray, &carray_data_type, co);
    if ( ca_is_lazy_marker(co) ) {
      obj = rb_ca_parent(obj);
    }
    return obj;
  }
}

/* CArray#reshape(*newdim) — returns a view of self with the new
   shape (a CAStride when ca_reshape_try_strides succeeds, otherwise
   a CARefer).  Each element of `newdim` is either:
     - Integer : the new size for that axis
     - nil     : copy from the source.  Axes left of the auto-infer
                 placeholder use ca->dim[i] in position order; axes
                 to its right use ca->dim[ca->ndim - (argc - i)] so
                 trailing nils mirror trailing source axes.
     - -1 / `:~` : one axis inferred from elements / (product of the
                 others).  At most one placeholder is allowed.

   Also exported (declared in carray.h) so downstream C extensions
   can build a reshape view directly:

     VALUE args[] = {INT2NUM(3), INT2NUM(2)};
     VALUE view = rb_ca_reshape(2, args, ca);

   For typed-dim usage (bypassing the placeholder vocabulary) call
   rb_ca_refer_new(self, ca->data_type, ndim, dim, ca->bytes, 0). */
VALUE
rb_ca_reshape (int argc, VALUE *argv, VALUE self)
{
  CArray *ca;
  CARefer *cr;
  ca_size_t new_dim[CA_RANK_MAX];
  ca_size_t prod = 1;
  int overflow = 0, zero = 0;
  int placeholder_idx = -1;     /* axis with `-1` or `:~` infer placeholder */
  int i;
  volatile VALUE obj;
  VALUE sym_tilde = ID2SYM(rb_intern("~"));   /* :~ = infer-placeholder alias for -1 */

  TypedData_Get_Struct(self, CArray, &carray_data_type, ca);

  if ( argc == 0 ) {
    rb_raise(rb_eArgError, "reshape: give at least one axis");
  }
  ca_check_rank_fits(argc, "reshape");

  /* Locate the (at most one) auto-infer placeholder.  `-1` is the
     conventional spelling; `:~` is the unified auto-fill sigil
     (same meaning). */
  for (i = 0; i < argc; i++) {
    if ( (FIXNUM_P(argv[i]) && FIX2LONG(argv[i]) == -1)
         || argv[i] == sym_tilde ) {
      if (placeholder_idx >= 0) {
        rb_raise(rb_eArgError,
                 "reshape: only one auto-infer placeholder (-1 / :~) allowed");
      }
      placeholder_idx = i;
    }
  }

  /* Resolve every non-placeholder axis. */
  for (i = 0; i < argc; i++) {
    if (i == placeholder_idx) continue;
    if (NIL_P(argv[i])) {
      /* Two-sweep nil resolution:
         - With a placeholder: forward-map before it, mirror from
           the end after.
         - Without a placeholder: forward-map while in range,
           otherwise mirror from the end so trailing nils pick up
           the tail source axes (e.g. b.ndim=1, b.reshape(1, nil)
           -> (1, 3)). */
      int src;
      if (placeholder_idx >= 0) {
        src = (i < placeholder_idx) ? i : ca->ndim - (argc - i);
      } else {
        src = (i < ca->ndim) ? i : ca->ndim - (argc - i);
      }
      if (src < 0 || src >= ca->ndim) {
        rb_raise(rb_eArgError,
                 "reshape: nil at axis %d has no source dim", i);
      }
      new_dim[i] = ca->dim[src];
    }
    else {
      new_dim[i] = ca_integer_arg(argv[i], "a dimension", "reshape");
    }
    /* A product too large to count cannot equal the element count; an
       extent of zero anywhere makes it zero whatever it overflowed to. */
    if ( __builtin_mul_overflow(prod, new_dim[i], &prod) ) {
      overflow = 1;
    }
    if ( new_dim[i] == 0 ) {
      zero = 1;
    }
  }
  if ( zero ) {
    prod = 0;
  }
  else if ( overflow ) {
    rb_raise(rb_eArgError,
             "reshape: the shape has more elements than an array can hold");
  }

  /* Resolve placeholder dim from the leftover total. */
  if (placeholder_idx >= 0) {
    if (prod == 0 || ca->elements % prod != 0) {
      rb_raise(rb_eArgError,
               "reshape: cannot infer dim for `-1` placeholder");
    }
    new_dim[placeholder_idx] = ca->elements / prod;
  }
  else {
    /* CAREFUL: strict element conservation.  Without a placeholder
       the resolved product must equal the source element count.
       A smaller shape would silently truncate data (a CARefer over
       a subset), and on non-contiguous parents the compose-fold
       path corrupts data outright — hence the raise. */
    if (prod != ca->elements) {
      /* Name the shape with each nil replaced by the axis it copied, so
         the reader sees where the element count comes from. */
      volatile VALUE shape = rb_str_new_cstr("[");
      for (i = 0; i < argc; i++) {
        rb_str_catf(shape, (i ? ", %lld" : "%lld"), (long long) new_dim[i]);
      }
      rb_str_cat_cstr(shape, "]");
      rb_raise(rb_eArgError,
               "reshape: cannot reshape array of %lld elements into the shape "
               "%s of %lld elements (use -1 / :~ to infer a dim)",
               (long long) ca->elements, StringValueCStr(shape),
               (long long) prod);
    }
  }

  /* Try the stride rewrite first.  On success, construct a
     CAStride directly over the deepest non-CAStride ancestor
     (out_root) with composed strides + base in that root's byte
     coord.  The Ruby-level parent ref is still `self`, so the
     immediate parent stays alive through GC.  On failure, fall
     through to the CARefer path. */
  {
    CArray *out_root;
    ca_size_t out_strides[CA_RANK_MAX];
    ca_size_t out_base;
    if (ca_reshape_try_strides(ca, new_dim, (int8_t) argc,
                               &out_root, out_strides, &out_base)) {
      return ca_reshape_folded(self, ca, out_root, (int8_t) argc, new_dim,
                               out_strides, out_base);
    }
  }

  cr = ca_refer_new(ca, ca->data_type, (int8_t) argc,
                    new_dim, ca->bytes, 0);
  obj = ca_wrap_struct(cr);
  rb_ca_set_parent(obj, self);
  CA_WRAPPER_LIFT(obj, self, ca);
  return obj;
}

/* CArray#flatten — a 1-D view of all elements in row-major order
   (a CAStride when ca_reshape_try_strides succeeds, otherwise a
   CARefer).  Also exported (declared in carray.h). */
VALUE
rb_ca_flatten (VALUE self)
{
  CArray *ca;
  CARefer *cr;
  ca_size_t dim[1];
  volatile VALUE obj;

  TypedData_Get_Struct(self, CArray, &carray_data_type, ca);
  dim[0] = ca->elements;

  {
    CArray *out_root;
    ca_size_t out_strides[1];
    ca_size_t out_base;
    if (ca_reshape_try_strides(ca, dim, 1, &out_root, out_strides, &out_base)) {
      return ca_reshape_folded(self, ca, out_root, 1, dim,
                               out_strides, out_base);
    }
  }

  cr = ca_refer_new(ca, ca->data_type, 1, dim, ca->bytes, 0);
  obj = ca_wrap_struct(cr);
  rb_ca_set_parent(obj, self);
  CA_WRAPPER_LIFT(obj, self, ca);
  return obj;
}

/* The bare size-1 insertion primitive, in the SOURCE frame: each position
   names the existing axis the new axis goes *before* (ndim = append at the
   end; negatives count from the end gap).  A position given more than once
   stacks several length-1 axes before that source axis.  Positions do not
   shift as other axes are inserted.

     a = CArray.int32(2, 3)            # shape [2, 3]
     insert before axis 0             -> [1, 2, 3]
     insert before axis 2 (= -1, end) -> [2, 3, 1]
     before axis 0 and the end        -> [1, 2, 3, 1]
     before axis 0 twice              -> [1, 1, 2, 3]

   Returns a CARefer view (zero-copy alias to +self+'s data, via reshape).
   Bound to the private method insert_size_one_axes; the user-facing
   insert_axis (with the repeat: keyword) is the Ruby method in
   lib/carray/basics.rb, which builds on this primitive.

   Non-static so external CIFY consumers (= carray_order.c,
   carray_median_percentile.c) can call directly; they pass a single axis,
   for which the source and output frames coincide. */
VALUE
rb_ca_insert_axis (int argc, VALUE *argv, VALUE self)
{
  CArray *ca;
  VALUE   new_argv[CA_RANK_MAX];
  int     gap_count[CA_RANK_MAX + 1];
  int     ndim, new_ndim, ngap;
  int     i, c, k;

  TypedData_Get_Struct(self, CArray, &carray_data_type, ca);

  ndim     = (int) ca->ndim;
  new_ndim = ndim + argc;
  ca_check_rank_fits(new_ndim, "insert_axis");

  ngap = ndim + 1;   /* gaps live in [0, ndim] (ndim = the end gap) */

  /* Tally how many new axes go before each source axis (gap).  Negative
     positions count from the end gap; duplicates are allowed (stacking). */
  for (i = 0; i <= ndim; i++) {
    gap_count[i] = 0;
  }
  for (i = 0; i < argc; i++) {
    int g = ca_normalize_axis_arg(argv[i], ngap, "insert_axis");
    gap_count[g]++;
  }

  /* Build the output dim list: before each source axis emit its tally of
     length-1 axes, then the source dim; finally the end-gap tally. */
  k = 0;
  for (i = 0; i < ndim; i++) {
    for (c = 0; c < gap_count[i]; c++) {
      new_argv[k++] = INT2NUM(1);
    }
    new_argv[k++] = SIZE2NUM(ca->dim[i]);
  }
  for (c = 0; c < gap_count[ndim]; c++) {
    new_argv[k++] = INT2NUM(1);
  }

  return rb_ca_reshape(new_ndim, new_argv, self);
}

void
Init_ca_obj_refer (void)
{
  /* rb_cCARefer, CA_OBJ_REFER are defined in ruby_carray.c /
     carray_core.c.  Build the custom op table and override the
     baseline registration installed by Init_carray_core. */
  ca_fold_sources = st_init_numtable();
  rb_native_mutex_initialize(&ca_fold_lock);

  ca_refer_func = ca_stride_func;
  ca_refer_func.free_object = free_ca_refer;
  ca_refer_func.clone       = ca_refer_func_clone;
  ca_refer_func.create_mask = ca_refer_func_create_mask;
  /* CARefer's struct is larger than CAStride (adds mask0); inherit
     CAStride's pool_bytes / pool_init (dim + strides) but override
     struct_size so ca_array_alloc reserves the right amount. */
  ca_refer_func.struct_size = sizeof(CARefer);
  ca_func[CA_OBJ_REFER] = ca_refer_func;


  rb_define_method(rb_cCArray, "refer", rb_ca_refer, -1);
  rb_define_method(rb_cCArray, "reshape", rb_ca_reshape, -1);
  rb_define_method(rb_cCArray, "flatten", rb_ca_flatten, 0);
  /* The bare size-1 primitive.  The user-facing `insert_axis` (with its
     `repeat:` keyword) is the Ruby method in lib/carray/basics.rb, which
     owns the name and calls this primitive. */
  rb_define_private_method(rb_cCArray, "insert_size_one_axes", rb_ca_insert_axis, -1);
  rb_define_alloc_func(rb_cCARefer, rb_ca_refer_s_allocate);
  rb_define_method(rb_cCARefer, "initialize_copy",
                                       rb_ca_refer_initialize_copy, 1);
}
