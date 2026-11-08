/* ---------------------------------------------------------------------------

  The indexer: CArray#[] and #[]= plus their helpers (fill, addr2index,
  index2addr, normalize_index, scan_index).  Classifies an index spec via
  rb_ca_scan_index (forwarded to ext/carray_index_classifier.c) and
  dispatches each CA_REG_* case to the matching view constructor
  (CABlock / CASelect / CAGrid / CARemap / CASlabIterator / ...).

---------------------------------------------------------------------------- */

#include "carray.h"
#include "carray_internal.h"   /* per-obj_type view constructors */
#include "ca_obj_face.h"
#include "carray_index_classifier.h"  /* rb_ca_scan_index_v2 forward decl */

static ID id_begin, id_end, id_excl_end;
#define RANGE_BEG(r)  (rb_funcall(r, id_begin, 0))
#define RANGE_END(r)  (rb_funcall(r, id_end, 0))
#define RANGE_EXCL(r) (rb_funcall(r, id_excl_end, 0))

static ID id_to_ca;
static VALUE sym_perc, sym_under, sym_gt, sym_tilde;
static VALUE S_CAInfo;

VALUE
rb_ca_store_index (VALUE self, ca_size_t *idx, VALUE rval)
{
  CArray *ca;
  boolean8_t zero = 0, one = 1;

  rb_ca_modify(self);
  TypedData_Get_Struct(self, CArray, &carray_data_type, ca);

  if ( ca_is_empty(ca) ) {
    return rval;
  }

  if ( rval == CA_UNDEF ) { /* set mask of the element at the index 'idx' */
    ca_create_mask(ca);
    ca_store_index(ca->mask, idx, &one);
  }
  else {                   /* set value of the element at the index 'idx' and unset its mask */

    /* A value that can not be stored leaves the cell masked. */
    {
      volatile VALUE holder;
      char *v = ALLOCV_N(char, holder, ca->bytes);
      rb_ca_obj2ptr(self, rval, v);
      ca_store_index(ca, idx, v);
      ALLOCV_END(holder);
    }

    ca_update_mask(ca);
    if ( ca->mask ) {
      ca_store_index(ca->mask, idx, &zero);
    }
  }

  return rval;
}

VALUE
rb_ca_fetch_index (VALUE self, ca_size_t *idx)
{
  volatile VALUE out;
  CArray *ca;
  TypedData_Get_Struct(self, CArray, &carray_data_type, ca);

  if ( ca_is_empty(ca) ) {
    return Qnil;
  }

  /* fetch value from the element */
  {
    volatile VALUE holder;
    char *v = ALLOCV_N(char, holder, ca->bytes);
    ca_fetch_index(ca, idx, v);
    out = rb_ca_ptr2obj_storage(self, v);
    ALLOCV_END(holder);
  }

  /* check if the element is masked */
  ca_update_mask(ca);
  if ( ca->mask ) {
    boolean8_t mval;
    ca_fetch_index(ca->mask, idx, &mval);
    if ( mval ) {
      return CA_UNDEF; /* the element is masked */
    }
  }

  /* Face scalar decode (invoked if the subclass defines storage_to_element(raw)) */
  CA_FACE_STORAGE_TO_ELEMENT_IF_FACE(out, self, ca);

  /* Boolean scalar access yields true/false, not Integer 0/1.  Bulk paths
     (cast / serialize) keep 0/1.  Gate on the raw
     INT2FIX(0/1) so a boolean-storage Face that decoded to its own object is
     left untouched; note INT2FIX(0) is truthy in Ruby, so map by value, not
     by RTEST. */
  if ( ca->data_type == CA_BOOLEAN &&
       ( out == INT2FIX(0) || out == INT2FIX(1) ) ) {
    out = ( out == INT2FIX(1) ) ? Qtrue : Qfalse;
  }

  return out;
}

VALUE
rb_ca_store_addr (VALUE self, ca_size_t addr, VALUE rval)
{
  CArray *ca;
  boolean8_t zero = 0, one = 1;

  rb_ca_modify(self);
  TypedData_Get_Struct(self, CArray, &carray_data_type, ca);

  if ( ca_is_empty(ca) ) {
    return rval;
  }

  if ( rval == CA_UNDEF ) { /* set mask at the element */
    ca_create_mask(ca);
    ca_store_addr(ca->mask, addr, &one);
  }
  else {                   /* set value at the element and unset its mask */

    /* A value that can not be stored leaves the cell masked. */
    {
      volatile VALUE holder;
      char *v = ALLOCV_N(char, holder, ca->bytes);
      rb_ca_obj2ptr(self, rval, v);
      ca_store_addr(ca, addr, v);
      ALLOCV_END(holder);
    }

    ca_update_mask(ca);
    if ( ca->mask ) {
      ca_store_addr(ca->mask, addr, &zero);
    }
  }

  return rval;
}

VALUE
rb_ca_fetch_addr (VALUE self, ca_size_t addr)
{
  volatile VALUE out;
  CArray *ca;
  TypedData_Get_Struct(self, CArray, &carray_data_type, ca);

  if ( ca_is_empty(ca) ) {
    return Qnil;
  }

  /* fetch value from the element */
  {
    volatile VALUE holder;
    char *v = ALLOCV_N(char, holder, ca->bytes);
    ca_fetch_addr(ca, addr, v);
    out = rb_ca_ptr2obj_storage(self, v);
    ALLOCV_END(holder);
  }

  /* check if the element is masked */
  ca_update_mask(ca);
  if ( ca->mask ) {
    boolean8_t mval;
    ca_fetch_addr(ca->mask, addr, &mval);
    if ( mval ) {
      return CA_UNDEF; /* the element is masked */
    }
  }

  /* Face scalar decode */
  CA_FACE_STORAGE_TO_ELEMENT_IF_FACE(out, self, ca);

  /* Boolean scalar access yields true/false (see rb_ca_fetch_index). */
  if ( ca->data_type == CA_BOOLEAN &&
       ( out == INT2FIX(0) || out == INT2FIX(1) ) ) {
    out = ( out == INT2FIX(1) ) ? Qtrue : Qfalse;
  }

  return out;
}

VALUE
rb_ca_fill (VALUE self, VALUE rval)
{
  CArray *ca;

  rb_ca_modify(self);
  TypedData_Get_Struct(self, CArray, &carray_data_type, ca);

  if ( ca_is_empty(ca) ) {
    /* No cell to fill, but a value no cell could hold is refused, as an
       assignment to the empty array refuses it. */
    if ( rval != CA_UNDEF && ca->bytes > 0 ) {
      volatile VALUE holder;
      char *fval = ALLOCV_N(char, holder, ca->bytes);
      rb_ca_obj2ptr(self, rval, fval);
      ALLOCV_END(holder);
    }
    return self;                /* empty = no-op fill; return self for chaining */
  }

  if ( rval == CA_UNDEF ) {
    boolean8_t one = 1;
    ca_create_mask(ca);
    ca_fill(ca->mask, &one);
  }
  else {
    volatile VALUE holder;
    char *fval = ALLOCV_N(char, holder, ca->bytes);
    boolean8_t zero = 0;
    rb_ca_obj2ptr(self, rval, fval);
    if ( ca_has_mask(ca) ) {
      ca_fill(ca->mask, &zero);
    }
    ca_fill(ca, fval);
    ALLOCV_END(holder);
  }

  return self;
}

VALUE
rb_ca_fill_copy (VALUE self, VALUE rval)
{
  volatile VALUE out = rb_ca_template(self);
  return rb_ca_fill(out, rval);
}

/* -------------------------------------------------------------------- */

static void
ary_guess_shape (VALUE ary, int level, int *max_level, ca_size_t *dim)
{
  volatile VALUE ary0;
  ca_check_rank_fits(level + 1, NULL);

  if ( TYPE(ary) == T_ARRAY ) {
    if ( RARRAY_LEN(ary) == 0 && level == 0 ) {
      *max_level = level;
      dim[level] = 0;
    }
    else if ( RARRAY_LEN(ary) > 0 ) {
      *max_level = level;
      dim[level] = RARRAY_LEN(ary);
      ary0 = rb_ary_entry(ary, 0);
      if ( TYPE(ary0) == T_ARRAY ) {
        ca_size_t dim0 = RARRAY_LEN(ary0);
        ca_size_t i;
        int flag = 0;
        for (i=0; i<dim[level]; i++) {
          VALUE x = rb_ary_entry(ary, i);
          flag = flag || ( TYPE(x) != T_ARRAY ) || ( dim0 != RARRAY_LEN(x) );
        }
        if ( ! flag ) {
          ary_guess_shape(ary0, level+1, max_level, dim);
        }
      }
    }
  }
}

static VALUE
rb_ca_s_guess_array_shape (VALUE self, VALUE ary)
{
  volatile VALUE out;
  ca_size_t dim[CA_RANK_MAX];
  int max_level = -1;
  int i;
  ary_guess_shape(ary, 0, &max_level, dim);
  out = rb_ary_new2(max_level);
  for (i=0; i<max_level+1; i++) {
    rb_ary_store(out, i, SIZE2NUM(dim[i]));
  }
  return out;
}

static void
ary_flatten_upto_level (VALUE ary, int max_level, int level,
                        VALUE out, int *len)
{
  int32_t i;

  if ( TYPE(ary) != T_ARRAY ) {
    rb_raise(rb_eArgError, "invalid shape array for conversion to carray");
  }

  if ( level == max_level ) {
    *len += RARRAY_LEN(ary);
    for (i=0; i<RARRAY_LEN(ary); i++) {
      rb_ary_push(out, rb_ary_entry(ary, i));
    }
  }
  else {
    for (i=0; i<RARRAY_LEN(ary); i++) {
      VALUE x = rb_ary_entry(ary, i);
      ary_flatten_upto_level(x, max_level, level+1, out, len);
    }
  }
}

VALUE
rb_ary_flatten_for_elements (VALUE ary, ca_size_t elements, void *ap)
{
  CArray *ca = (CArray *) ap;
  ca_size_t dim[CA_RANK_MAX];
  ca_size_t total;
  int max_level = -1, level = -1;
  int same_shape, is_object = ( ca_is_object_type(ca) );
  int i;

  ary_guess_shape(ary, 0, &max_level, dim);

  if ( max_level == -1 ) {
    return Qnil;
  }

  if ( ! ca_is_object_type(ca) ) {
    total = 1;
    for (i=0; i<max_level+1; i++) {
      total *= dim[i];
      level = i;
      if ( is_object && total == elements ) {
        break;
      }
    }

    if ( total != ca->elements ) {
      rb_raise(rb_eArgError, "invalid shape array for conversion to carray");
    }
    else {
      volatile VALUE out = rb_ary_new2(0);
      int len = 0;
      ary_flatten_upto_level(ary, max_level, 0, out, &len);
      if ( len != elements ) {
        return Qnil;
      }
      else {
        return out;
      }
    }
  }
  else {
    same_shape = 1;
    if ( max_level+1 < ca->ndim ) {
      same_shape = 0;
    }
    else {
      for (i=0; i<ca->ndim; i++) {
        if ( ca->dim[i] != dim[i] ) {
          same_shape = 0;
          break;
        }
      }
    }

    if ( same_shape ) {
      volatile VALUE out = rb_ary_new2(0);
      int len = 0;
      ary_flatten_upto_level(ary, ca->ndim-1, 0, out, &len);

      if ( len != elements ) {
        return Qnil;
      }
      else {
        return out;
      }
    }
    else {
      total = 1;
      for (i=0; i<max_level+1; i++) {
        total *= dim[i];
        level = i;
        if ( is_object && total == elements ) {
          break;
        }
      }

      if ( level >= 0 ) {
        volatile VALUE out = rb_ary_new2(0);
        int len = 0;
        ary_flatten_upto_level(ary, level, 0, out, &len);
        if ( len != elements ) {
          return Qnil;
        }
        else {
          return out;
        }
      }
      else {
        return Qnil;
      }
    }
  }
}

#define CA_CHECK_INDEX_AT(index, dim, i)                                \
  if ( index < 0 ) {                                                    \
    index += (dim);                                                     \
  }                                                                     \
  if ( index < 0 || index >= (dim) ) {                                  \
    rb_raise(rb_eIndexError,                                            \
             "index out of range at %i-dim ( %" PRId64 " <=> 0..%" PRId64 " )",        \
             i, (ca_size_t) index, (ca_size_t) (dim-1));                                          \
  }

void
rb_ca_scan_index (int ca_ndim, ca_size_t *ca_dim, ca_size_t ca_elements,
                  long argc, VALUE *argv, CAIndexInfo *info)
{
  /* Forwards to the v2 classifier in ext/carray_index_classifier.c. */
  rb_ca_scan_index_v2(ca_ndim, ca_dim, ca_elements, argc, argv, info);
}

/* ----------------------------------------------------------------------- */

static VALUE
rb_ca_ref_address (VALUE self, CAIndexInfo *info)
{
  ca_size_t addr;
  addr = info->index[0].scalar;
  return rb_ca_fetch_addr(self, addr);
}

/* What a store to one cell takes from an array: its one cell.  A cell of an
   object array holds any value, the array itself included, so only a
   CScalar is opened there. */
static VALUE
ca_cell_of_store_value (VALUE self, VALUE rval)
{
  CArray *ca, *cv;
  if ( rb_obj_is_cscalar(rval) ) {
    return rb_ca_fetch_addr(rval, 0);
  }
  if ( ! rb_obj_is_carray(rval) ) {
    return rval;
  }
  TypedData_Get_Struct(self, CArray, &carray_data_type, ca);
  if ( ca->data_type == CA_OBJECT ) {
    return rval;
  }
  TypedData_Get_Struct(rval, CArray, &carray_data_type, cv);
  if ( cv->elements != 1 ) {
    rb_raise(rb_eArgError,
             "%s: shape mismatch writing to one cell (<- %" PRIi64 " cells)",
             ca_calling_method_name(), (int64_t) cv->elements);
  }
  return rb_ca_fetch_addr(rval, 0);
}

static VALUE
rb_ca_store_address (VALUE self, CAIndexInfo *info, volatile VALUE rval)
{
  ca_size_t addr;
  addr = info->index[0].scalar;
  rval = ca_cell_of_store_value(self, rval);
  rb_ca_store_addr(self, addr, rval);
  return rval;
}

static VALUE
rb_ca_ref_point (VALUE self, CAIndexInfo *info)
{
  CArray *ca;
  ca_size_t idx[CA_RANK_MAX];
  int8_t i;
  TypedData_Get_Struct(self, CArray, &carray_data_type, ca);
  for (i=0; i<ca->ndim; i++) {
    idx[i] = info->index[i].scalar;
  }
  return rb_ca_fetch_index(self, idx);
}

static VALUE
rb_ca_store_point (VALUE self, CAIndexInfo *info, volatile VALUE val)
{
  CArray *ca;
  ca_size_t idx[CA_RANK_MAX];
  int8_t i;
  TypedData_Get_Struct(self, CArray, &carray_data_type, ca);
  for (i=0; i<ca->ndim; i++) {
    idx[i] = info->index[i].scalar;
  }
  val = ca_cell_of_store_value(self, val);
  rb_ca_store_index(self, idx, val);
  return val;
}

static VALUE
rb_ca_ref_all (VALUE self, CAIndexInfo *info)
{
  return rb_funcall(self, rb_intern("refer"), 0);
}

static ID
ca_id_expression_evaluator (void)
{
  static ID id = 0;
  if ( ! id ) id = rb_intern("@expression_evaluator");
  return id;
}

/* The casting stores below convert into the destination inside a window,
   and a conversion from Ruby objects can raise part way.  Such a window
   attaches rather than allocates: the cells converted before the raise
   are then pushed back with the others left as they were -- what an
   entity destination, which has no separate buffer, shows as well.  A
   cast that cannot raise keeps the cheaper allocate. */

typedef struct {
  CArray         *ca;
  CArray         *cv;        /* CArray source, delivered into scratch */
  char           *scratch;
  boolean8_t     *mscratch;  /* cv's mask, or NULL when it has none */
  CArray         *ico;       /* Ruby Array source: an object descriptor */
  volatile VALUE  list;
  int             has_mask;
} ca_store_all_ctx_t;

static const char *
ca_store_all_mode (CArray *cv)
{
  return ( cv->data_type == CA_OBJECT ) ? "w" : "a";
}

/* The window has attached ca's mask, and the one created here joins it,
   so the mask is written in its buffer. */
static VALUE
ca_store_all_cast_body (VALUE arg)
{
  ca_store_all_ctx_t *c = (ca_store_all_ctx_t *) arg;
  CArray *ca = c->ca;
  if ( c->mscratch ) {
    if ( ! ca->mask ) {
      ca_create_mask(ca);
    }
    memcpy(ca->mask->ptr, c->mscratch, ca->elements);
  }
  else if ( ca->mask ) {
    memset(ca->mask->ptr, 0, ca->elements);
  }
  if ( ca->mask ) {
    ca_cast_block_skip_masked(ca->elements, c->cv, c->scratch, ca, ca->ptr,
                              (boolean8_t*)ca->mask->ptr);
  }
  else {
    ca_cast_block(ca->elements, c->cv, c->scratch, ca, ca->ptr);
  }
  return Qnil;
}

static VALUE
ca_store_all_list_body (VALUE arg)
{
  ca_store_all_ctx_t *c = (ca_store_all_ctx_t *) arg;
  CArray *ca = c->ca;
  VALUE   list = c->list;
  ca_size_t i;
  /* Face has surface != storage; the cast runs in the storage
     data_type.  Passing ca directly makes the cast table see FIXLEN
     and report non-implemented, so pass a shadow CArray (storage
     data_type, ptr aliased to ca). */
  CArray shadow;
  CArray *cast_target = ca;
  memset(&shadow, 0, sizeof(CArray));
  if ( ca_is_face(ca) ) {
    CArray *root = ca_strip_face(ca);
    if (root) {
      shadow.data_type = root->data_type;
      shadow.bytes     = ca->bytes;
      shadow.elements  = ca->elements;
      shadow.ptr       = ca->ptr;
      cast_target = &shadow;
    }
  }
  if ( c->has_mask ) {
    boolean8_t *m;
    m = (boolean8_t *)ca->mask->ptr;
    for (i=0; i<ca->elements; i++) {
      if ( rb_ary_entry(list,i) == CA_UNDEF ) {
        *m = 1;
      }
      else {
        *m = 0;
      }
      m++;
    }
    ca_cast_block_skip_masked(ca->elements, c->ico, (VALUE *)RARRAY_CONST_PTR(list),
                              cast_target, ca->ptr,
                              (boolean8_t*)ca->mask->ptr);
  }
  else {
    /* Every cell gets a value, so none stays masked. */
    if ( ca->mask ) {
      memset(ca->mask->ptr, 0, ca->elements);
    }
    ca_cast_block(ca->elements, c->ico, (VALUE *)RARRAY_CONST_PTR(list), cast_target, ca->ptr);
  }
  return Qnil;
}

/* A Face source stored into an array that is not the same Face.  Its cells
   are surface values, and its storage means nothing to the destination: a
   CATime's ticks are not times to an object array, and a categorical's codes
   are not its labels.  So an object destination, or a Face that does not
   reconcile a Face source itself (a fixlen string taking a const string),
   receives the values (to_type(:object)), and any other plain destination
   refuses rather than receive storage bytes.  A destination of the same Face
   class, or one that reconciles a Face (to_comparable), is left to
   ca_face_convert_store_rval. */
static VALUE
ca_face_source_for_store (VALUE self, CArray *ca, VALUE rval)
{
  CArray *cr;

  if ( ! rb_obj_is_carray(rval) ) {
    return rval;
  }
  GetCArray(rval, cr);
  if ( ! ca_is_face(cr) ) {
    return rval;
  }
  if ( ca_is_face(ca) && ca->obj_type == CA_OBJ_RECORD ) {
    /* A record is read at its data_class's member offsets, so records of
       another data_class (of the same size or not) are refused; the class
       of the record array (a subclass or CARecord itself) does not matter. */
    if ( cr->obj_type == CA_OBJ_RECORD
         && rb_ca_data_class(self) == rb_ca_data_class(rval) ) {
      return rval;
    }
    if ( cr->obj_type == CA_OBJ_RECORD ) {
      rb_raise(rb_eTypeError,
               "%s: can not store a record array of %"PRIsVALUE
               " into a record array of %"PRIsVALUE, ca_calling_method_name(),
               rb_ca_data_class(rval), rb_ca_data_class(self));
    }
    rb_raise(rb_eTypeError,
             "%s: can not store a %"PRIsVALUE" array into a record array of %"PRIsVALUE, ca_calling_method_name(),
             rb_obj_class(rval), rb_ca_data_class(self));
  }
  if ( ca_is_face(ca) ) {
    if ( rb_obj_class(self) == rb_obj_class(rval)
         || rb_respond_to(self, rb_intern("to_comparable")) ) {
      return rval;
    }
  }
  else if ( ca->data_type != CA_OBJECT ) {
    /* A fixlen string or a record is its bytes: storage and surface are
       the same, so a plain array of that type takes them as they are.  A
       const string's bytes are ranges into a pool of its own, and it is the
       read-only Face that says so. */
    CArray *storage = ca_strip_face(cr);
    if ( storage->data_type == cr->data_type && storage->bytes == cr->bytes
         && ! ca_is_readonly(cr) ) {
      return rval;
    }
    rb_raise(rb_eTypeError,
             "%s: can not store a %"PRIsVALUE" array into %s array "
             "(to_type(:object) gives its values)", ca_calling_method_name(),
             rb_obj_class(rval), ca_type_name[ca->data_type]);
  }
  return rb_funcall(rval, rb_intern("to_type"), 1, INT2NUM(CA_OBJECT));
}

/* A store into no cells writes nothing, but the value is checked as it
   would be for any cells: the same statement does not raise or pass
   depending on how many cells the index picks. */
/* Writing complex cells into real ones would drop the imaginary parts
   without a word, where a Complex scalar is refused. */
void
ca_refuse_complex_into_real (CArray *ca, CArray *cv)
{
  if ( ca_is_complex_type(cv) && ! ca_is_complex_type(ca)
       && ca->data_type != CA_OBJECT ) {
    rb_raise(rb_eCADataTypeError,
             "%s: cannot store %s cells in %s (#real and #to_type take the part wanted)",
             ca_calling_method_name(), ca_type_name[cv->data_type],
             ca_type_name[ca->data_type]);
  }
}

static void
ca_store_all_check_empty (VALUE self, VALUE rval)
{
  CArray *ca;
  TypedData_Get_Struct(self, CArray, &carray_data_type, ca);
  if ( rb_obj_is_cscalar(rval) ) {
    rval = rb_ca_fetch_addr(rval, 0);
  }
  rval = ca_face_source_for_store(self, ca, rval);
  if ( ! rb_obj_is_carray(rval) && TYPE(rval) != T_ARRAY &&
       rb_respond_to(rval, id_to_ca) ) {
    rval = rb_funcall(rval, id_to_ca, 0);
  }
  if ( rb_obj_is_carray(rval) ) {
    CArray *cv;
    ca_broadcast_to_destination(self, (volatile VALUE *) &rval);
    TypedData_Get_Struct(rval, CArray, &carray_data_type, cv);
    ca_refuse_complex_into_real(ca, cv);
  }
  else if ( TYPE(rval) == T_ARRAY ) {
    if ( NIL_P(rb_ary_flatten_for_elements(rval, ca->elements, ca)) ) {
      rb_raise(rb_eArgError, "failed to guess data size of given array");
    }
  }
  else if ( rval != CA_UNDEF ) {
    volatile VALUE holder;
    char *fval = ALLOCV_N(char, holder, ca->bytes);
    rb_ca_obj2ptr(self, rval, fval);
    ALLOCV_END(holder);
  }
}

VALUE
rb_ca_store_all (VALUE self, VALUE rval)
{
  CArray *ca;

  rb_ca_modify(self);

  if ( self == rval ) {
    return rval;
  }
  if ( rb_ca_is_empty(self) ) {
    ca_store_all_check_empty(self, rval);
    return rval;
  }

  if ( rb_obj_is_cscalar(rval) ) {
    rval = rb_ca_fetch_addr(rval, 0);
  }

  TypedData_Get_Struct(self, CArray, &carray_data_type, ca);
  rval = ca_face_source_for_store(self, ca, rval);

 retry:

  if ( rb_obj_is_carray(rval) ) {
    CArray *cv;
    TypedData_Get_Struct(rval, CArray, &carray_data_type, cv);

    /* Where something is registered to compute an expression, and this is
       one, it is asked before the walk below -- it fills the destination
       directly, which is the whole of the saving; making an array and
       copying it over is most of the work once the expression itself is
       fast.  It may decline, and then the walk does it.  Narrow on purpose:
       the same shape and data type, so nothing here has to broadcast or
       cast on the way. */
    if ( ca_is_lazy_view(cv)
         && ca->data_type == cv->data_type
         && ca->ndim == cv->ndim
         && ca->elements == cv->elements
         && ca_in_main_ractor()
         && RTEST(rb_attr_get(rb_cCArray, ca_id_expression_evaluator())) ) {
      int8_t k;
      int    same = 1;
      for ( k = 0; k < ca->ndim; k++ ) {
        if ( ca->dim[k] != cv->dim[k] ) { same = 0; break; }
      }
      if ( same ) {
        VALUE fusion = rb_const_get(rb_cCArray, rb_intern("Fusion"));
        if ( RTEST(rb_funcall(fusion, rb_intern("evaluate_into"), 2, rval, self)) ) {
          return rval;
        }
      }
    }

    /* The destination owns the shape; see ca_broadcast_to_destination. */
    ca_broadcast_to_destination(self, &rval);
    TypedData_Get_Struct(rval, CArray, &carray_data_type, cv);
    ca_refuse_complex_into_real(ca, cv);

    /* Fixlen cells of another width are fitted cell by cell, padded with
       NUL or cut to the destination's width, as a String or an Array of
       Strings stored into fixlen cells is.  Copied as they are, the bytes
       would be read past the end of a narrower source. */
    if ( ca->data_type == CA_FIXLEN && cv->data_type == CA_FIXLEN
         && ca->bytes != cv->bytes ) {
      rval = rb_ca_to_type(rb_ca_strip_face_value(rval), INT2NUM(CA_FIXLEN),
                           SIZE2NUM(ca->bytes));
      TypedData_Get_Struct(rval, CArray, &carray_data_type, cv);
    }

    /* Source delivery via ca_xfer_all into a local scratch instead of
       ca_attach(cv).  This routes through ca_*_func_xfer_all's per-region
       partial-materialise path, avoiding a ca_attach(root) silent
       transitive attach.  When cv composes through a view root (CAFake /
       CAByteSwap / CAGrid / etc.), attaching the root would materialise
       the whole root (size = root->elements * root->bytes), producing a
       catastrophic slowdown for size-gap cases like
       big_virtual[100..200] = big_virtual[100..200].flip(0).  The scratch
       here is sized for cv only (cv->elements * cv->bytes), so the cost
       scales with the view, not the root.  (The dst-side ca_sync_data is
       already an xfer_all PUT.) */
    {
      volatile VALUE scratch_holder, mscratch_holder = 0;
      ca_size_t      cv_bytes = cv->bytes * cv->elements;
      char          *scratch  = ALLOCV_N(char, scratch_holder, cv_bytes);
      boolean8_t    *mscratch = NULL;
      ca_xfer_all(cv, scratch, CA_XFER_GET);

      /* The source's mask is taken now as well, before anything is
         written: the source may read through to the destination's mask
         (`c[] = c.flip(0)`, or a lazy expression over c whose mask is
         built from c's on demand), and the writes below clear it. */
      if ( ca_has_mask(cv) ) {
        mscratch = ALLOCV_N(boolean8_t, mscratch_holder, cv->elements);
        ca_xfer_all(cv->mask, mscratch, CA_XFER_GET);
      }

      if ( ca->data_type != cv->data_type ) {
        ca_store_all_ctx_t c;
        c.ca       = ca;
        c.cv       = cv;
        c.scratch  = scratch;
        c.mscratch = mscratch;
        ca_attach_window(1, &ca, ca_store_all_mode(cv), ca_store_all_cast_body,
                         (VALUE) &c);
      }
      else {
        if ( mscratch ) {
          if ( ! ca->mask ) {
            ca_create_mask(ca);
          }
          ca_sync_data(ca->mask, (char *) mscratch);
        }
        else {
          ca_update_mask(ca);
          if ( ca->mask ) {
            boolean8_t zero = 0;
            ca_fill(ca->mask, &zero);
          }
        }
        ca_sync_data(ca, scratch);
      }

      if ( mscratch ) {
        ALLOCV_END(mscratch_holder);
      }
      ALLOCV_END(scratch_holder);
    }
  }
  else if ( TYPE(rval) == T_ARRAY ) {
    volatile VALUE list =
                 rb_ary_flatten_for_elements(rval, ca->elements, ca);
    ca_size_t i;
    if ( NIL_P(list) ) {
      rb_raise(rb_eArgError,
               "failed to guess data size of given array");
    }
    else {
      int has_mask = 0;
      CArray ico;
      /* ca_cast_block reads ca_is_face(ca1), so flags must be 0-initialised. */
      memset(&ico, 0, sizeof(CArray));
      ico.data_type = CA_OBJECT;
      ico.bytes     = ca_sizeof[CA_OBJECT];
      for (i=0; i<ca->elements; i++) {
        if ( rb_ary_entry(list,i) == CA_UNDEF ) {
          has_mask = 1;
          ca_create_mask(ca);
          break;
        }
      }
      /* Every element is replaced, so there would be no need to gather the
         old values -- but converting a Ruby object can raise part way, and
         then the cells already converted are pushed back with the rest
         left as they were, which needs the old values in the buffer.  So
         this window attaches (see ca_store_all_mode). */
      {
        ca_store_all_ctx_t c;
        c.ca       = ca;
        c.ico      = &ico;
        c.list     = list;
        c.has_mask = has_mask;
        ca_attach_window(1, &ca, "w", ca_store_all_list_body, (VALUE) &c);
      }
    }
  }
  else if ( rb_respond_to(rval, id_to_ca) ) {
    rval = rb_funcall(rval, id_to_ca, 0);
    goto retry;
  }
  else {
    rb_ca_fill(self, rval);
  }

  return rval;
}

static void
rb_ca_index_restruct_block (int16_t *ndimp, ca_size_t *shrink, ca_size_t *dim,
                            ca_size_t *start, ca_size_t *step, ca_size_t *count,
                            ca_size_t *offsetp)
{
  ca_size_t dim0[CA_RANK_MAX];
  ca_size_t start0[CA_RANK_MAX];
  ca_size_t step0[CA_RANK_MAX];
  ca_size_t count0[CA_RANK_MAX];
  ca_size_t idx[CA_RANK_MAX];
  int16_t ndim0, ndim;
  ca_size_t offset0, offset, length;
  ca_size_t k, n;
  ca_size_t i, j, m;

  ndim0   = *ndimp;
  offset0 = *offsetp;

  /* store original start, step, count to start0, step0, count0 */
  memcpy(dim0,   dim,   sizeof(ca_size_t) * ndim0);
  memcpy(start0, start, sizeof(ca_size_t) * ndim0);
  memcpy(step0,  step,  sizeof(ca_size_t) * ndim0);
  memcpy(count0, count, sizeof(ca_size_t) * ndim0);

  /* classify and calc ndim */
  n = -1;
  for (i=0; i<ndim0; i++) {
    if ( ! shrink[i] ) {
      n += 1;
    }
    idx[i] = n;
  }
  ndim = n + 1;

  *ndimp = ndim;

  /* calc offset */

  offset = 0;

  if ( ndim0 > 0 && idx[0] == -1 ) {
    /* j = the number of leading axes collapsed by a scalar index */
    for (j=1; j<ndim0 && idx[j] == -1; j++) {
      ;
    }

    offset = start0[0];
    for (i=1; i<j; i++) {
      offset = offset * dim0[i] + start0[i];
    }

    length = 1;
    for (i=j; i<ndim0; i++) {
      length *= dim0[i];
    }

    offset *= length;
  }

  *offsetp = offset0 + offset;

  /* calc dim, start, step, count */

  for (i=0; i<ndim0; i++) {
    n = idx[i];
    if ( n == -1) {
      continue;
    }

    for (j=i+1, m=i; j<ndim0 && (idx[j] == n); j++) {
      ;
    }

    dim[n] = 1;
    for (k=m; k<j; k++) {
      dim[n] *= dim0[k];
    }

    start[n] = start0[m];
    step[n]  = step0[m];
    count[n] = count0[m];
    for (k=m+1; k<j; k++) {
      start[n] = start[n] * dim0[k] + start0[k];
      step[n]  = step[n]  * dim0[k];
      count[n] = count[n] * count0[k];
    }

    i = j - 1;
  }

}

VALUE
rb_ca_ref_block (VALUE self, CAIndexInfo *info)
{
  volatile VALUE refer;
  CArray *ca;
  ca_size_t dim[CA_RANK_MAX];
  ca_size_t start[CA_RANK_MAX];
  ca_size_t step[CA_RANK_MAX];
  ca_size_t count[CA_RANK_MAX];
  ca_size_t shrink[CA_RANK_MAX];
  int16_t ndim = 0;
  ca_size_t offset = 0;
  ca_size_t flag = 0;
  ca_size_t i;

  TypedData_Get_Struct(self, CArray, &carray_data_type, ca);

  ndim = info->ndim;

  for (i=0; i<info->ndim; i++) {
    dim[i] = ca->dim[i];
  }

  for (i=0; i<info->ndim; i++) {
    switch ( info->index_type[i] ) {
    case CA_IDX_SCALAR:
      start[i]  = info->index[i].scalar;
      step[i]   = 1;
      count[i]  = 1;
      shrink[i] = 1;
      break;
    case CA_IDX_ALL:
      start[i]  = 0;
      step[i]   = 1;
      count[i]  = ca->dim[i];
      shrink[i] = 0;
      break;
    case CA_IDX_BLOCK:
      start[i]  = info->index[i].block.start;
      step[i]   = info->index[i].block.step;
      count[i]  = info->index[i].block.count;
      shrink[i] = 0;
      break;
    }
  }

  for (i=0; i<ndim; i++) {
    if ( shrink[i] ) {
      flag = 1;
      break;
    }
  }

  refer = self;
  ndim  = ca->ndim;

  offset = 0;

  if ( flag ) {
    rb_ca_index_restruct_block(&ndim, shrink,
                              dim, start, step, count, &offset);
  }

  {
    volatile VALUE blk;
    blk = rb_ca_block_new(refer, ndim, dim, start, step, count, offset);
    /* The block inherits the Face source's FIXLEN surface; rewrite its
       data_type to the storage data_type (chain bottom) so the write path
       casts in the storage type. */
    if ( ca_is_face(ca) ) {
      CArray *blk_ca, *root = ca_strip_face(ca);
      TypedData_Get_Struct(blk, CArray, &carray_data_type, blk_ca);
      if (root && root->data_type != blk_ca->data_type) {
        blk_ca->data_type = root->data_type;
      }
    }
    return blk;
  }
}

static VALUE
rb_ca_refer_new_flatten (VALUE self)
{
  CArray *ca;
  ca_size_t dim0;

  TypedData_Get_Struct(self, CArray, &carray_data_type, ca);
  dim0 = ca->elements;
  return rb_ca_refer_new(self, ca->data_type, 1, &dim0, ca->bytes, 0);
}

/* CARemap routing: when self and mapper have identical shape AND
   mapper's data_type is CA_SIZE, take the same-shape per-element gather
   fast path.  Defined in ca_obj_remap.c. */
extern VALUE rb_ca_remap_new (VALUE cary, VALUE rmapper);

/* a[mapper] is semantically equivalent to
   a.flatten[mapper.flatten].reshape(*mapper.dim).

   Two routes:
     (a) Same-shape + CA_SIZE mapper -> CARemap view (fast path, avoids
         building the flatten/gather/reshape chain).
     (b) Otherwise -> normalize chain (a.flatten[mapper.flatten]
         .reshape).  A 1-D mapper is already routed to CAGrid upstream.

   A masked mapper cell selects nothing: the cell keeps its position and
   reads as masked (a CAGrid hole); the same-shape fast path is left to a
   mapper with no masked cell. */
static VALUE
rb_ca_fancy_index_chain (VALUE self, volatile VALUE rmapper)
{
  CArray *ca, *cm;
  volatile VALUE flat_self, flat_mapper, gridded, result;
  VALUE grid_argv[1];
  int i;

  TypedData_Get_Struct(self,    CArray, &carray_data_type, ca);
  TypedData_Get_Struct(rmapper, CArray, &carray_data_type, cm);

  /* (a) same-shape fast path: ndim + per-axis dim + CA_SIZE data_type.
     The view reads the index array it is given, so it is given a copy: the
     indices are the ones the caller passed at this call, as every other
     route reads them, and each is checked against self now, so an index out
     of range raises here and not at the first read. */
  if ( cm->data_type == CA_SIZE
    && ! ca_is_any_masked(cm)
    && cm->ndim == ca->ndim
    && memcmp(cm->dim, ca->dim, ca->ndim * sizeof(ca_size_t)) == 0 ) {
    volatile VALUE snapshot = rb_ca_copy(rmapper);
    CArray *cs;
    ca_size_t k, *p;
    TypedData_Get_Struct(snapshot, CArray, &carray_data_type, cs);
    p = (ca_size_t *) cs->ptr;
    for (k = 0; k < cs->elements; k++) {
      CA_CHECK_INDEX(p[k], ca->elements);
    }
    return rb_ca_remap_new(self, snapshot);
  }

  /* (b) Normalize chain fallback.  A Face is flattened through its storage
     and put on top of the result, so no Face is left in the middle of the
     chain (CAFace.md 8.3). */
  if ( ca_is_face(ca) ) {
    result = rb_ca_fancy_index_chain(rb_ca_strip_face_value(self), rmapper);
    return ca_face_lift(result, self);
  }
  flat_self    = rb_ca_refer_new_flatten(self);
  flat_mapper  = (cm->ndim == 1) ? rmapper : rb_ca_flatten(rmapper);
  grid_argv[0] = flat_mapper;
  gridded      = rb_ca_grid(1, grid_argv, flat_self);

  if ( cm->ndim == 1 ) {
    result = gridded;
  }
  else {
    VALUE *dim_argv = ALLOCA_N(VALUE, cm->ndim);
    for (i = 0; i < cm->ndim; i++) {
      dim_argv[i] = SIZE2NUM(cm->dim[i]);
    }
    result = rb_ca_reshape(cm->ndim, dim_argv, gridded);
  }
  return result;
}

/* rb_ca_mapping_new and rb_ca_mapping index cary by a mapper array through
   rb_ca_fancy_index_chain: the result is a CAGrid over the flattened array,
   reshaped (CARefer, the outermost layer) to the mapper's shape. */

VALUE
rb_ca_mapping_new (VALUE cary, CArray *mapper)
{
  CArray *m_copy = ca_copy(mapper);
  volatile VALUE rmapper = ca_wrap_struct(m_copy);
  return rb_ca_fancy_index_chain(cary, rmapper);
}

/* The index a[:m, x] stands for: a.m(x), called as a public method of
   the array would be (a[:puts] does not run Kernel#puts).  The form names
   a predicate, so the answer must be a boolean array of the array's shape;
   anything else -- a number, an address list, an array of ranks -- would be
   read as some other kind of index and pick the wrong cells without a word.
   `kw` says whether the last argument is keywords for the method. */
static VALUE
ca_index_method_answer (VALUE self, VALUE sym, int argc, const VALUE *argv,
                        int kw)
{
  volatile VALUE idx;
  CArray *ca, *ci;
  int i, same;

  idx = rb_funcallv_public_kw(self, SYM2ID(sym), argc, argv, kw);
  if ( ! rb_obj_is_carray(idx) ) {
    rb_raise(rb_eTypeError,
             "%s: %"PRIsVALUE" returned an object of class %"PRIsVALUE"; a method in an index "
             "must return a boolean array of the array's shape",
             ca_calling_method_name(), rb_inspect(sym), rb_obj_class(idx));
  }
  GetCArray(self, ca);
  GetCArray(idx, ci);
  if ( ci->data_type != CA_BOOLEAN ) {
    rb_raise(rb_eTypeError,
             "%s: %"PRIsVALUE" returned a CArray of data type %s; a method in an index "
             "must return a boolean array of the array's shape",
             ca_calling_method_name(), rb_inspect(sym),
             ca_type_name[ci->data_type]);
  }
  same = ( ci->ndim == ca->ndim );
  for (i = 0; same && i < ca->ndim; i++) {
    same = ( ci->dim[i] == ca->dim[i] );
  }
  if ( ! same ) {
    rb_raise(rb_eArgError,
             "%s: %"PRIsVALUE" returned a boolean array of shape %"PRIsVALUE
             "; a method in an index must return one of the array's shape "
             "%"PRIsVALUE,
             ca_calling_method_name(), rb_inspect(sym),
             rb_inspect(rb_ca_dim(idx)), rb_inspect(rb_ca_dim(self)));
  }
  return idx;
}

VALUE
rb_ca_mapping (int argc, VALUE *argv, VALUE self)
{
  volatile VALUE rmapper;
  rb_scan_args(argc, argv, "1", (VALUE *) &rmapper);
  rb_check_carray_object(rmapper);
  return rb_ca_fancy_index_chain(self, rmapper);
}

/* ------------------------------------------------------------------- */
/* newaxis (:_) sugar.  `:_` inserts a size-1 axis at its position.
   Strategy: strip `:_`, fetch the remaining per-axis indices into a base
   view, then reshape the base inserting size-1 axes.  reshape inherits
   the optimal view class (CAStride for stride bases, CARefer for fancy
   bases). */

/* a[:name, args] calls a method of the array, and its arguments are the
   method's, whatever they are: the scans for :_, :> and group indices
   below look at index keys only. */
static int
ca_argv_is_method_call (int argc, VALUE *argv)
{
  const char *name;
  if ( argc < 1 || ! SYMBOL_P(argv[0]) ) return 0;
  name = rb_id2name(SYM2ID(argv[0]));   /* name: read at once by strlen */
  return ( name != NULL && strlen(name) > 1 );
}

static int
ca_argv_has_newaxis (int argc, VALUE *argv)
{
  int i;
  for (i = 0; i < argc; i++) {
    if ( argv[i] == sym_under ) return 1;
  }
  return 0;
}

static int
ca_argv_has_slab_sigil (int argc, VALUE *argv)
{
  int i;
  for (i = 0; i < argc; i++) {
    if ( argv[i] == sym_gt ) return 1;
  }
  return 0;
}

static VALUE rb_ca_fetch_newaxis (int argc, VALUE *argv, VALUE self,
                                  CArray *ca);
static VALUE rb_ca_slab_iter_new (VALUE self, CAIndexInfo *info);
static VALUE rb_ca_fetch_slab_sigil (int argc, VALUE *argv, VALUE self);

/* axis-group apply (ext/ca_group_iter.c): type gate that routes a
   CACategorical/AxisGroup index to the group path. */
int   ca_argv_has_group (int argc, VALUE *argv);
VALUE rb_ca_fetch_group (int argc, VALUE *argv, VALUE self);

static VALUE
rb_ca_fetch_method (int argc, VALUE *argv, VALUE self)
{
  volatile VALUE obj = Qnil;
  CArray *ca;
  CAIndexInfo info;

 retry:

  TypedData_Get_Struct(self, CArray, &carray_data_type, ca);

  if ( ca_argv_is_method_call(argc, argv) ) {
    goto classify;
  }

  /* newaxis (:_) interception (cheap pointer scan; zero overhead beyond
     the loop when no :_ is present). */
  if ( ca_argv_has_newaxis(argc, argv) ) {
    return rb_ca_fetch_newaxis(argc, argv, self, ca);
  }

  /* slab sigil (:>) interception.  Pre-strip :> -> nil and Integer ->
     length-1 Range so mask / fancy outer slots route through the regular
     dispatch (CA_REG_SELECT / CA_REG_GRID / CA_REG_ADDRESS_ARRAY) before
     being wrapped in CASlabIterator. */
  if ( ca_argv_has_slab_sigil(argc, argv) ) {
    return rb_ca_fetch_slab_sigil(argc, argv, self);
  }

  /* Axis-group type gate: a CACategorical/AxisGroup index routes to the
     group apply path (CAGroupIterator); plain int-array indices fall
     through to the regular selection dispatch below.  The scan short-circuits
     when the surface classes have not been loaded, so a normal index pays
     nothing. */
  if ( ca_argv_has_group(argc, argv) ) {
    return rb_ca_fetch_group(argc, argv, self);
  }

 classify:
  info.range_check = 1;
  rb_ca_scan_index(ca->ndim, ca->dim, ca->elements, argc, argv, &info);

  switch ( info.type ) {
  case CA_REG_ADDRESS_COMPLEX:
    /* Re-enter against a flattened view of self.  rb_ca_refer_new_flatten
       is an internal builder and hands back a bare refer, so a marker
       receiver would be dropped here and the result would never be lifted
       at the tail.  Put it back on before the re-entry.

       A Face is flattened through its storage and put on top once at the
       end; re-entering against the flattened Face would build the view on
       it and leave a Face in the middle of the chain (CAFace.md 8.3). */
    if ( ca_is_face(ca) ) {
      volatile VALUE flat =
        rb_ca_refer_new_flatten(rb_ca_strip_face_value(self));
      obj = rb_ca_fetch_method(argc, argv, flat);
      if ( rb_obj_is_kind_of(obj, rb_cCArray) ) {
        obj = ca_face_lift(obj, self);
      }
      return obj;
    }
    self = rb_ca_refer_new_flatten(self);
    if ( ca_is_lazy_marker(ca) ) {
      extern VALUE rb_ca_lazy_marker_new (VALUE cary);
      self = rb_ca_lazy_marker_new(self);
    }
    goto retry;
  case CA_REG_ADDRESS:
    obj = rb_ca_ref_address(self, &info);
    break;
  case CA_REG_FLATTEN:
    obj = rb_ca_refer_new_flatten(self);
    break;
  case CA_REG_POINT:
    obj = rb_ca_ref_point(self, &info);
    break;
  case CA_REG_ALL:
    obj = rb_ca_ref_all(self, &info);
    break;
  case CA_REG_BLOCK:
    obj = rb_ca_ref_block(self, &info);
    break;
  case CA_REG_SELECT:
    obj = rb_ca_select_new(self, argv[0]);
    break;
  case CA_REG_ITERATOR:
    obj = rb_ca_slab_iter_new(self, &info);
    break;
  case CA_REG_REPEAT:
    obj = rb_ca_repeat(argc, argv, self);
    break;
  case CA_REG_ADDRESS_ARRAY:
    obj = rb_ca_fancy_index_chain(self, argv[0]);
    break;
  case CA_REG_GRID:
    obj = rb_ca_grid(argc, argv, self);
    break;
  case CA_REG_METHOD_CALL: {
    /* a[:eq, 0] is a[a.eq(0)]; keywords go to the method as keywords */
    volatile VALUE idx;
    idx = ca_index_method_answer(self, info.symbol, argc-1, argv+1,
                                 rb_keyword_given_p());
    obj = rb_ca_fetch(self, idx);
    break;
  }
  case CA_REG_MEMBER: {
    volatile VALUE data_class = rb_ca_data_class(self);
    if ( ! NIL_P(data_class) ) {
      /* Field projection strips Face and returns a CAField on the parent
         (= a different data_type).  Do not re-wrap with Face (CARecord
         wraps structs only; a field view like float64 is not a CARecord).
         Early-return to bypass the trailing ca_face_lift. */
      return rb_ca_face_field(self, info.symbol);
    }
    else {
      rb_raise(rb_eIndexError,
               "%s: a String names a member, and only a struct array has members", ca_calling_method_name());
    }
    break;
  }
  default:
    rb_raise(rb_eIndexError, "%s: invalid index specified", ca_calling_method_name());
  }

  /* Wrapper lift at the read touch point: if `self` is a Face or a
     CALazyMarker, re-wrap the view result so the wrapper stays on top.
     Guarded to CArray results, which drops the scalar / CASlabIterator /
     CAGroupIterator / Hash cases the switch above can produce.  The
     already-a-Face case (some builders lift their own result) is handled
     inside ca_wrapper_lift.

     Every CA_REG_* branch converges here, so this one line covers every
     index form that returns a CArray. */
  CA_WRAPPER_LIFT(obj, self, ca);

  return obj;
}

/* newaxis (:_) implementation (reshape).  See the forward decl + the
   interception hook in rb_ca_fetch_method.  Pre-condition: argv contains
   at least one sym_under. */
static VALUE
rb_ca_fetch_newaxis (int argc, VALUE *argv, VALUE self, CArray *ca)
{
  int i;
  int nclean = 0;
  int nscalar = 0;
  int nunder = 0;
  VALUE clean[CA_RANK_MAX];
  volatile VALUE base;
  ca_size_t final_dims[CA_RANK_MAX];
  int nfinal = 0;
  int base_cursor;
  CArray *cb;
  VALUE dim_argv[CA_RANK_MAX];

  /* Build clean argv (strip :_); reject disjoint sigils + rubber dim. */
  for (i = 0; i < argc; i++) {
    VALUE a = argv[i];
    if ( a == sym_under ) {
      nunder++;
      continue;
    }
    if ( ca_index_key_is_scalar(a) ) {
      nscalar++;
    }
    if ( a == sym_gt || a == sym_perc
         || a == Qfalse || a == sym_tilde ) {
      rb_raise(rb_eIndexError,
               "%s: newaxis (:_) cannot be combined with :>, :%%, "
               "or rubber dim (false / :~)", ca_calling_method_name());
    }
    if ( nclean >= CA_RANK_MAX ) {   /* rank-check: a count of indices */
      rb_raise(rb_eIndexError, "%s: too many indices", ca_calling_method_name());
    }
    clean[nclean++] = a;
  }

  /* newaxis requires full per-axis indexing (CArray uses flat addressing
     for partial indices, which is incoherent with axis-position newaxis). */
  if ( nclean != ca->ndim ) {
    rb_raise(rb_eIndexError,
             "%s: newaxis (:_) requires full per-axis indexing "
             "(got %d non-:_ indices for ndim %d)", ca_calling_method_name(),
             nclean, (int) ca->ndim);
  }

  /* Every real axis indexed by a scalar: fetching `clean` would yield the
     element itself, and there would be nothing left to reshape.  Ask for a
     length-1 block on each axis instead, so the base stays a CArray and the
     result is a view into self.  The result carries exactly the axes :_ asked
     for, all of length 1 -- an operand that states rank nunder and one
     element, which is what the shape rules then hold it to. */
  if ( nscalar == nclean ) {
    VALUE blocks[CA_RANK_MAX];
    ca_check_rank_fits(nunder, NULL);   /* the result has the :_ axes only */
    for (i = 0; i < nclean; i++) {
      blocks[i] = rb_range_new(clean[i], clean[i], 0);
    }
    base = rb_ca_fetch_method(nclean, blocks, self);
    for (i = 0; i < nunder; i++) {
      dim_argv[i] = INT2FIX(1);
    }
    return rb_ca_reshape(nunder, dim_argv, base);
  }

  base = rb_ca_fetch_method(nclean, clean, self);

  TypedData_Get_Struct(base, CArray, &carray_data_type, cb);

  /* The result has the base's axes and one for each :_, before any is
     written into final_dims. */
  ca_check_rank_fits((long) nunder + cb->ndim, NULL);

  /* Reconstruct final shape: walk original argv.  :_ -> size-1, scalar
     (Integer) -> dropped (skip), else -> base.dim[cursor].  A key gives one
     axis, except an integer CArray read alone (a mapping), which gives as
     many as it has: the axes the base has beyond one per key are its. */
  {
    int nkeys = 0, extra, ncarray = 0;
    for (i = 0; i < nclean; i++) {
      if ( ! ca_index_key_is_scalar(clean[i]) ) {
        nkeys++;
        if ( rb_obj_is_carray(clean[i]) ) ncarray++;
      }
    }
    extra = cb->ndim - nkeys;
    base_cursor = ( extra != 0 && ncarray != 1 ) ? -1 : 0;
    for (i = 0; i < argc && base_cursor >= 0; i++) {
      VALUE a = argv[i];
      int take = 1, t;
      if ( a == sym_under ) {
        final_dims[nfinal++] = 1;
        continue;
      }
      if ( ca_index_key_is_scalar(a) ) {
        /* scalar index -> axis dropped in base; contributes no output axis */
        continue;
      }
      if ( rb_obj_is_carray(a) ) {
        take += extra;
      }
      for (t = 0; t < take; t++) {
        if ( base_cursor >= cb->ndim || nfinal >= CA_RANK_MAX ) {   /* rank-check: a count of indices */
          base_cursor = -1;
          break;
        }
        final_dims[nfinal++] = cb->dim[base_cursor++];
      }
    }
  }
  if ( base_cursor != cb->ndim ) {
    rb_raise(rb_eIndexError, "%s: newaxis: base axis count mismatch", ca_calling_method_name());
  }

  for (i = 0; i < nfinal; i++) {
    dim_argv[i] = SIZE2NUM(final_dims[i]);
  }
  return rb_ca_reshape(nfinal, dim_argv, base);
}

/* Build a CASlabIterator from a classified ITERATOR index.  The
   `:>` axes (CA_IDX_SYMBOL) become the slab axes; they are converted to
   CA_IDX_ALL so rb_ca_ref_block yields the sliced base view keeping all
   axes (scalars are already length-1 BLOCKs via the finalize_reg post-
   pass).  CASlabIterator delegates to each_slab / map_slab / reduce_slab. */
static VALUE
rb_ca_slab_iter_new (VALUE self, CAIndexInfo *info)
{
  volatile VALUE slab_axes = rb_ary_new();
  volatile VALUE base;
  volatile VALUE klass;
  int i;

  for (i = 0; i < info->ndim; i++) {
    if ( info->index_type[i] == CA_IDX_SYMBOL ) {
      rb_ary_push(slab_axes, INT2NUM(i));
      info->index_type[i] = CA_IDX_ALL;   /* :> axis -> full range */
    }
  }

  base  = rb_ca_ref_block(self, info);
  klass = rb_const_get(rb_cObject, rb_intern("CASlabIterator"));
  return rb_funcall(klass, rb_intern("new"), 2, base, slab_axes);
}

/* Slab sigil dispatcher that supports any outer-slot index type
   (Integer / Range / nil / boolean mask / CArray / Symbol-method etc.).
   Strategy: expand rubber dim (false / :~) if present so :> positions
   align with the post-expansion ndim, replace :> with nil (full axis),
   promote Integer to length-1 Range so the base view preserves ndim,
   recurse through the regular indexer dispatch to build the base
   reference (CABlock / CASelectAxis / CAGrid / ...), then
   wrap in CASlabIterator with the recorded slab_axes positions. */
static VALUE
rb_ca_fetch_slab_sigil (int argc, VALUE *argv, VALUE self)
{
  VALUE expanded[CA_RANK_MAX];
  VALUE clean[CA_RANK_MAX];
  volatile VALUE slab_axes = rb_ary_new();
  volatile VALUE base;
  volatile VALUE klass;
  CArray *ca;
  int i, j;
  int eargc;
  VALUE *eargv;
  int rubber_pos = -1;

  TypedData_Get_Struct(self, CArray, &carray_data_type, ca);

  /* Rubber-dim expansion (mirrors ca_classifier_expand_rubber_dim).
     Only the first rubber marker is honoured; later ones are left for
     the regular classifier to reject downstream. */
  for (i = 0; i < argc; i++) {
    if ( argv[i] == Qfalse || argv[i] == sym_tilde ) {
      rubber_pos = i;
      break;
    }
  }
  if ( rubber_pos < 0 ) {
    eargc = argc;
    eargv = argv;
  }
  else {
    int rndim;
    if ( argc > ca->ndim + 1 ) {
      rb_raise(rb_eIndexError,
               "%s: index specification exceeds the ndim of carray (%i)", ca_calling_method_name(),
               ca->ndim);
    }
    rndim = ca->ndim - argc + 1;
    if ( rndim < 0 ) rndim = 0;
    j = 0;
    for (i = 0; i < argc; i++) {
      if ( i == rubber_pos ) {
        int k;
        for (k = 0; k < rndim; k++) expanded[j++] = Qnil;
      }
      else {
        expanded[j++] = argv[i];
      }
    }
    eargc = j;
    eargv = expanded;
  }

  if ( eargc > CA_RANK_MAX ) {   /* rank-check: a count of indices */
    rb_raise(rb_eIndexError, "%s: too many indices", ca_calling_method_name());
  }

  for (i = 0; i < eargc; i++) {
    VALUE a = eargv[i];
    if ( a == sym_gt ) {
      rb_ary_push(slab_axes, INT2NUM(i));
      clean[i] = Qnil;
    }
    else if ( ca_index_key_is_scalar(a) ) {
      /* Promote Integer to length-1 Range so the recursed view keeps
         the axis (matches the existing :> dispatcher semantics where
         scalars become length-1 BLOCKs via finalize_reg). */
      clean[i] = rb_range_new(a, a, 0);
    }
    else {
      clean[i] = a;
    }
  }

  base = rb_ca_fetch_method(eargc, clean, self);
  if ( ! rb_obj_is_kind_of(base, rb_cCArray) ) {
    rb_raise(rb_eIndexError,
             "%s: slab sigil (:>) requires the base view to be a CArray", ca_calling_method_name());
  }
  klass = rb_const_get(rb_cObject, rb_intern("CASlabIterator"));
  return rb_funcall(klass, rb_intern("new"), 2, base, slab_axes);
}

/* A CScalar is one cell and takes no index: s[] and s[0] name that cell,
   anything else is refused. */

static void
rb_cs_check_index (int argc, VALUE *argv, const char *op)
{
  if ( argc == 0 ) {
    return;
  }
  if ( argc == 1 && FIXNUM_P(argv[0]) && FIX2LONG(argv[0]) == 0 ) {
    return;
  }
  rb_raise(rb_eArgError,
           "CScalar%s takes no index other than [] or [0]", op);
}

static VALUE
rb_cs_fetch_method (int argc, VALUE *argv, VALUE self)
{
  rb_cs_check_index(argc, argv, "#[]");
  return rb_ca_fetch_addr(self, 0);
}

static VALUE rb_ca_store_method (int argc, VALUE *argv, VALUE self);

static VALUE
rb_cs_store_method (int argc, VALUE *argv, VALUE self)
{
  rb_check_arity(argc, 1, UNLIMITED_ARGUMENTS);
  rb_cs_check_index(argc - 1, argv, "#[]=");
  return rb_ca_store_method(argc, argv, self);
}

/* Recursively convert a store rvalue's surface value objects into
   storage-domain values for a Face `self`, applied at the Ruby `[]=` entry
   before any store-side view (block / newaxis / grid / ...) is built.  The
   store-side view is stripped to the storage data_type, so the Face is only
   visible here at the top of the dispatch; converting now lets every view
   path store a Face surface scalar correctly.

   - a Face CArray rvalue is reconciled to self's storage via to_comparable
     (unit-safe: cross-group / non-exact raises), so a same-Face bulk store
     (t[0..1] = t[1..2]) becomes a storage int64 xfer.  A non-Face CArray
     (e.g. datetime[0..1] = plain_int64_array) passes through unchanged --
     the documented raw-storage escape -- but it has to be raw *storage*: an
     integer-storage Face takes integer cells only.  The scalar path already
     refuses a bare Float there (to_comparable does not recognise it) instead
     of letting the storage cast truncate it, and the bulk path must not be
     the looser door.
   - an Array is mapped structure-preserving (leaves converted),
   - a scalar goes through the write hook (ca_face_element_to_storage), which
     leaves a bare Integer / String unchanged.

   Idempotent: an already-converted Integer passes through, so re-running on
   a `goto retry` iteration is harmless. */
static VALUE
ca_face_convert_store_rval (VALUE self, CArray *ca, VALUE val)
{
  if ( rb_obj_is_carray(val) ) {
    CArray *cval;
    GetCArray(val, cval);
    /* An object array holding struct elements (a record array's
       to_type(:object)) goes in as its values, each through the write
       hook; masked cells come back as UNDEF and stay masked. */
    if ( ca->obj_type == CA_OBJ_RECORD && cval->data_type == CA_OBJECT ) {
      return ca_face_convert_store_rval(self, ca,
                                        rb_funcall(val, rb_intern("to_a"), 0));
    }
    /* A CAString takes Strings.  A text Face goes in as the CAString its
       to_string gives, and an object array as itself wrapped in a CAString,
       which checks every cell that is not masked; either keeps its shape,
       so it meets the shape rule of a store as an object array would.  Any
       other array goes in as its values, each through the write hook. */
    if ( ca->obj_type == CA_OBJ_STRING && cval->obj_type != CA_OBJ_STRING ) {
      if ( ca_is_face(cval) && rb_respond_to(val, rb_intern("to_string")) ) {
        return ca_face_convert_store_rval(self, ca,
                                          rb_funcall(val, rb_intern("to_string"), 0));
      }
      if ( ! ca_is_face(cval) && cval->data_type == CA_OBJECT ) {
        return ca_face_convert_store_rval(self, ca,
                 rb_funcall(rb_obj_class(self), rb_intern("wrap"), 1, val));
      }
      return ca_face_convert_store_rval(self, ca,
                                        rb_funcall(val, rb_intern("to_a"), 0));
    }
    /* Face RHS: reconcile to self's unit and descend to storage.  Mirror of
       the scalar path (ca_face_element_to_storage) for a bulk CArray source.
       Guarded on self having to_comparable so a Face without a reconcile
       algebra (e.g. a fixlen-storage Face, whose same-storage store already
       takes the storage xfer branch) is left to the existing store path. */
    if ( ca_is_face(cval) && rb_respond_to(self, rb_intern("to_comparable")) ) {
      return ca_face_reconcile_operand(self, val, "[]=");
    }
    /* A Face of the same class and a compatible state holds values of the
       same kind in the same encoding: it goes in as its storage. */
    if ( ca_is_face(cval) && rb_obj_class(val) == rb_obj_class(self)
         && ca_face_state_compatible(self, ca, val, cval) ) {
      return rb_ca_strip_face_value(val);
    }
    /* Bare storage escape, integer storage: integer cells only (see above). */
    {
      CArray *storage = ca_strip_face(ca);
      if ( storage && ca_is_integer_type(storage) && ! ca_is_integer_type(cval) ) {
        const char *method = ca_face_storage_method(self);
        if ( method ) {
          rb_raise(rb_eTypeError,
                   "%"PRIsVALUE" cannot store a bare %s array as raw storage "
                   "(write the %s storage, which #%s gives, directly)",
                   rb_obj_class(self), ca_type_name[cval->data_type],
                   ca_type_name[storage->data_type], method);
        }
        rb_raise(rb_eTypeError,
                 "%"PRIsVALUE" cannot store a bare %s array as raw storage",
                 rb_obj_class(self), ca_type_name[cval->data_type]);
      }
    }
    return val;
  }
  if ( TYPE(val) == T_ARRAY ) {
    long i, n = RARRAY_LEN(val);
    volatile VALUE out = rb_ary_new2(n);
    for (i = 0; i < n; i++) {
      rb_ary_push(out, ca_face_convert_store_rval(self, ca, rb_ary_entry(val, i)));
    }
    return out;
  }
  return ca_face_element_to_storage(self, ca, val);
}

static VALUE
rb_ca_store_method (int argc, VALUE *argv, VALUE self)
{
  volatile VALUE obj = Qnil, rval, dest;
  CArray *ca;
  CAIndexInfo info;
  int converted = 0;   /* rval has been through the Face's write hook */

  rb_ca_modify(self);

  obj = rval = argv[argc-1];
  argc -= 1;

 retry:

  TypedData_Get_Struct(self, CArray, &carray_data_type, ca);
  rval = ca_face_source_for_store(self, ca, rval);

  /* Face store: bring a surface value object (Scalar / Time / DateTime) into
     the storage domain while self is still the Face.  Store-side views strip
     the Face to storage, so this is the only point that sees it. */
  if ( ca_is_face(ca) ) {
    /* Once: a retry below comes back here with rval already converted. */
    if ( ! converted ) {
      rval = ca_face_convert_store_rval(self, ca, rval);
      converted = 1;
    }
    /* A CArray source is storage now, so the destination has to be too.
       A block store descends on its own (its view is built on the storage);
       a whole, boolean or address store kept the Face and cast the storage
       to the Face's surface type, which an int64 tick cannot become.  A Face
       whose surface type is its storage's (a string or record Face) needs
       no descent, and keeps its own index forms (a record's field name). */
    if ( rb_obj_is_carray(rval) ) {
      CArray *cr;
      GetCArray(rval, cr);
      if ( ! ca_is_face(cr) && ca_strip_face(ca)->data_type != ca->data_type ) {
        self = rb_ca_strip_face_value(self);
        TypedData_Get_Struct(self, CArray, &carray_data_type, ca);
      }
    }
  }

  /* newaxis (:_) interception on store.  Build the newaxis view (a
     writable reshape aliasing self), then assign rval into the whole view
     (writes propagate to self). */
  if ( ! ca_argv_is_method_call(argc, argv) && ca_argv_has_newaxis(argc, argv) ) {
    volatile VALUE view = rb_ca_fetch_newaxis(argc, argv, self, ca);
    rb_ca_store_all(view, rval);
    return rval;
  }

  /* slab sigil on store is rejected regardless of outer-slot type.  Catch
     :> before scan_index so mask/fancy outer slots get the same "not
     supported" message instead of a misleading TypeError. */
  if ( ! ca_argv_is_method_call(argc, argv) && ca_argv_has_slab_sigil(argc, argv) ) {
    rb_raise(rb_eIndexError,
             "%s: assignment through a slab iterator (:>) is not supported "
             "(use a block index, e.g. ca[range, nil] = val, or each_slab)", ca_calling_method_name());
  }

  info.range_check = 1;
  rb_ca_scan_index(ca->ndim, ca->dim, ca->elements, argc, argv, &info);

  /* A value or a Ruby Array converted above is in the storage domain now.
     Stored through the Face it would meet the write hook a second time
     (rb_ca_obj2ptr converts too), so a positional store goes into the
     storage, which has the Face's shape.  A predicate (:sym) is still
     asked of the Face; a member store keeps the Face for its data_class. */
  dest = self;
  if ( converted && ca_is_face(ca) && ! rb_obj_is_carray(rval) ) {
    dest = rb_ca_strip_face_value(self);
  }

  /* One cell of a CAString holds a String.  Stored into the object storage,
     a Ruby Array would become the cell's value, which a plain object array
     allows. */
  if ( ca->obj_type == CA_OBJ_STRING && TYPE(rval) == T_ARRAY &&
       ( info.type == CA_REG_ADDRESS || info.type == CA_REG_POINT ) ) {
    rb_raise(rb_eTypeError,
             "%s: an Array is not a String (one cell of a CAString holds "
             "a String; UNDEF masks a cell)", ca_calling_method_name());
  }

  switch ( info.type ) {
  case CA_REG_ADDRESS_COMPLEX:
    self = rb_ca_refer_new_flatten(self);
    goto retry;
  case CA_REG_ADDRESS:
    obj = rb_ca_store_address(dest, &info, rval);
    break;
  case CA_REG_FLATTEN:
    obj = rb_ca_store_all(rb_ca_refer_new_flatten(dest), rval);
    break;
  case CA_REG_POINT:
    obj = rb_ca_store_point(dest, &info, rval);
    break;
  case CA_REG_ALL:
    obj = rb_ca_store_all(dest, rval);
    break;
  case CA_REG_BLOCK: {
    volatile VALUE block;
    block = rb_ca_ref_block(dest, &info);
    obj   = rb_ca_store_all(block, rval); 
    break;
  }
  case CA_REG_SELECT: {
    obj = rb_ca_select_new(dest, argv[0]);
    obj = rb_ca_store_all(obj, rval);
    break;
  }
  case CA_REG_ITERATOR: {
    /* assignment through a slab iterator (:>) is not supported.
       Use a block index (ca[range, nil] = val) or each_slab/map_slab. */
    rb_raise(rb_eIndexError,
             "%s: assignment through a slab iterator (:>) is not supported "
             "(use a block index, e.g. ca[range, nil] = val, or each_slab)", ca_calling_method_name());
    break;
  }
  case CA_REG_REPEAT: {
    obj = rb_ca_repeat(argc, argv, dest);
    obj = rb_ca_store_all(obj, rval);
    break;
  }
  case CA_REG_ADDRESS_ARRAY: {
    obj = rb_ca_fancy_index_chain(dest, argv[0]);
    obj = rb_ca_store_all(obj, rval);
    break;
  }
  case CA_REG_GRID: {
    obj = rb_ca_grid(argc, argv, dest);
    obj = rb_ca_store_all(obj, rval);
    break;
  }
  case CA_REG_METHOD_CALL: {
    /* a[:eq, 0] = v is a[a.eq(0)] = v: the index is computed first and the
       store then goes through it, as the read does -- only the cells it
       picks are written. */
    volatile VALUE idx;
    /* Ruby allows no keywords in an index assignment, so there are none
       to pass on. */
    idx = ca_index_method_answer(self, info.symbol, argc-1, argv+1, 0);
    obj = rb_ca_store(dest, idx, rval);
    break;
  }
  case CA_REG_MEMBER: {
    volatile VALUE data_class = rb_ca_data_class(self);
    if ( ! NIL_P(data_class) ) {
      obj = rb_ca_face_field(self, info.symbol);
      obj = rb_ca_store_all(obj, rval);
    }
    else {
      rb_raise(rb_eIndexError, 
               "%s: a String names a member, and only a struct array has members", ca_calling_method_name());
    }
    break;
  }
  }

  return obj;
}

VALUE
rb_ca_fetch (VALUE self, VALUE index)
{
  switch ( TYPE(index) ) {
  case T_ARRAY:
    return rb_ca_fetch_method((int) RARRAY_LEN(index), (VALUE *)RARRAY_CONST_PTR(index), self);
  default:
    return rb_ca_fetch_method(1, &index, self);
  }
}

VALUE
rb_ca_fetch2 (VALUE self, int n, VALUE *rindex)
{
  return rb_ca_fetch_method(n, rindex, self);
}

VALUE
rb_ca_store (VALUE self, VALUE index, VALUE rval)
{
  switch ( TYPE(index) ) {
  case T_ARRAY:
    index = rb_obj_clone(index);
    rb_ary_push(index, rval);
    rval = rb_ca_store_method((int)RARRAY_LEN(index), (VALUE *)RARRAY_CONST_PTR(index), self);
    RB_GC_GUARD(index);   /* the store reads its arguments out of index */
    return rval;
  default: {
    VALUE rindex[2] = { index, rval };
    return rb_ca_store_method(2, rindex, self);
  }
  }
}

VALUE
rb_ca_store2 (VALUE self, int n, VALUE *rindex, VALUE rval)
{
  volatile VALUE index = rb_ary_new4(n, rindex);
  rb_ary_push(index, rval);
  rval = rb_ca_store_method((int)RARRAY_LEN(index), (VALUE *)RARRAY_CONST_PTR(index), self);
  RB_GC_GUARD(index);   /* the store reads its arguments out of index */
  return rval;
}

static VALUE
rb_ca_s_scan_index (VALUE self, VALUE rdim, volatile VALUE ridx)
{
  volatile VALUE rtype, rindex;
  CAIndexInfo info;
  int     ndim;
  ca_size_t dim[CA_RANK_MAX];
  ca_size_t elements;
  int i;

  Check_Type(rdim, T_ARRAY);
  Check_Type(ridx, T_ARRAY);
  /* Converting an entry can run Ruby that changes the Array: read a copy. */
  ridx = rb_ary_dup(ridx);

  ndim = (int) RARRAY_LEN(rdim);
  CA_CHECK_RANK_GIVEN(ndim);
  for (i=0; i<ndim; i++) {
    dim[i] = ca_integer_arg(rb_ary_entry(rdim, i), "a dimension", NULL);
  }
  CA_CHECK_DIM_GIVEN(ndim, dim);
  elements = ca_shape_elements(ndim, dim, 1);

  info.range_check = 1;
  rb_ca_scan_index(ndim, dim, elements,
                   RARRAY_LEN(ridx), (VALUE *)RARRAY_CONST_PTR(ridx), &info);

  rtype  = INT2NUM(info.type);
  rindex = rb_ary_new2(info.ndim);

  switch ( info.type ) {
  case CA_REG_NONE:
  case CA_REG_ALL:
    break;
  case CA_REG_ADDRESS:
    rb_ary_store(rindex, 0, SIZE2NUM(info.index[0].scalar));
    break;
  case CA_REG_FLATTEN:
    break;
  case CA_REG_ADDRESS_COMPLEX: {
    volatile VALUE rinfo;
    ca_size_t elements = 1;
    for (i=0; i<ndim; i++) {
      elements *= dim[i];
    }
    rinfo = rb_ca_s_scan_index(self, rb_ary_new3(1, SIZE2NUM(elements)), ridx);
    rtype = INT2NUM(CA_REG_ADDRESS_COMPLEX);
    rindex = rb_struct_aref(rinfo, rb_str_new2("index"));
    break;
  }
  case CA_REG_POINT:
    for (i=0; i<ndim; i++) {
      rb_ary_store(rindex, i, SIZE2NUM(info.index[i].scalar));
    }
    break;
  case CA_REG_SELECT:
    break;
  case CA_REG_BLOCK:
  case CA_REG_ITERATOR:
    for (i=0; i<ndim; i++) {
      switch ( info.index_type[i] ) {
      case CA_IDX_SCALAR:
        rb_ary_store(rindex, i, SIZE2NUM(info.index[i].scalar));
        break;
      case CA_IDX_ALL:
        rb_ary_store(rindex, i,
                     rb_ary_new3(3,
                                 INT2NUM(0),
                                 rb_ary_entry(rdim, i),
                                 INT2NUM(1)));
        break;
      case CA_IDX_BLOCK:
        rb_ary_store(rindex, i,
                     rb_ary_new3(3,
                                 SIZE2NUM(info.index[i].block.start),
                                 SIZE2NUM(info.index[i].block.count),
                                 SIZE2NUM(info.index[i].block.step)));
        break;
      case CA_IDX_SYMBOL:
        rb_ary_store(rindex, i,
                     rb_ary_new3(2,
                                 ID2SYM(info.index[i].symbol.id),
                                 info.index[i].symbol.spec));
        break;
      default:
        rb_raise(rb_eIndexError, "unknown index spec");
      }
    }
    break;
  case CA_REG_REPEAT:
  case CA_REG_GRID:
  case CA_REG_ADDRESS_ARRAY:
  case CA_REG_METHOD_CALL:
  case CA_REG_MEMBER:
    break;
  default:
    rb_raise(rb_eArgError, "unknown index specification");
  }

  return rb_struct_new(S_CAInfo, rtype, rindex);
}

static VALUE
rb_ca_normalize_index (VALUE self, volatile VALUE ridx)
{
  volatile VALUE rindex;
  CArray *ca;
  CAIndexInfo info;
  int i;

  TypedData_Get_Struct(self, CArray, &carray_data_type, ca);
  Check_Type(ridx, T_ARRAY);
  /* Converting an entry can run Ruby that changes the Array: read a copy. */
  ridx = rb_ary_dup(ridx);

  info.range_check = 1;
  rb_ca_scan_index(ca->ndim, ca->dim, ca->elements,
                   RARRAY_LEN(ridx), (VALUE *)RARRAY_CONST_PTR(ridx), &info);

  switch ( info.type ) {
  case CA_REG_ALL:
  case CA_REG_SELECT:
  case CA_REG_ADDRESS:
    rindex = rb_ary_new2(info.ndim);
    rb_ary_store(rindex, 0, SIZE2NUM(info.index[0].scalar));
    return rindex;
  case CA_REG_POINT:
    rindex = rb_ary_new2(info.ndim);
    for (i=0; i<ca->ndim; i++) {
      rb_ary_store(rindex, i, SIZE2NUM(info.index[i].scalar));
    }
    return rindex;
  case CA_REG_BLOCK:
  case CA_REG_ITERATOR:
    rindex = rb_ary_new2(info.ndim);
    for (i=0; i<ca->ndim; i++) {
      switch ( info.index_type[i] ) {
      case CA_IDX_SCALAR:
        rb_ary_store(rindex, i, SIZE2NUM(info.index[i].scalar));
        break;
      case CA_IDX_ALL:
        rb_ary_store(rindex, i, Qnil);
        break;
      case CA_IDX_BLOCK:
        rb_ary_store(rindex, i,
                     rb_ary_new3(3,
                                 SIZE2NUM(info.index[i].block.start),
                                 SIZE2NUM(info.index[i].block.count),
                                 SIZE2NUM(info.index[i].block.step)));
        break;
      case CA_IDX_SYMBOL:
        rb_ary_store(rindex, i, ID2SYM(info.index[i].symbol.id));
        break;
      default:
        rb_raise(rb_eIndexError, "unknown index spec");
      }
    }
    return rindex;
  case CA_REG_ADDRESS_COMPLEX:
  case CA_REG_FLATTEN:
    self = rb_ca_refer_new_flatten(self);
    return rb_ca_normalize_index(self, ridx);
  default:
    rb_raise(rb_eArgError, "unknown index specification");
  }
  rb_raise(rb_eArgError, "fail to normalize index");
}

/* ------------------------------------------------------------------- */

/* ------------------------------------------------------------------- */
/* addr <-> index conversion primitives.
 *
 * Two dispatch axes:
 *   (a) instance form (uses self.shape) vs class form (`shape:` kwarg)
 *   (b) scalar input vs CArray input (per method)
 *
 * The four Ruby entry points (rb_ca_{addr2index,index2addr},
 * rb_ca_s_{addr2index,index2addr}) all funnel into the two _do helpers
 * below, which take an already-resolved (ndim, dim[], elements) triple.
 */

static void
parse_shape_kwarg (VALUE rshape, int *out_ndim, ca_size_t *dim,
                   ca_size_t *out_elements)
{
  int i, ndim;
  ca_size_t elements = 1;

  Check_Type(rshape, T_ARRAY);
  ndim = (int) RARRAY_LEN(rshape);
  if ( ndim < 1 ) {
    rb_raise(rb_eArgError, "invalid shape ndim %d (must be 1..%d)",
             ndim, CA_RANK_MAX);
  }
  ca_check_rank_fits(ndim, NULL);
  for (i = 0; i < ndim; i++) {
    dim[i] = ca_integer_arg(rb_ary_entry(rshape, i), "a dimension", NULL);
    if ( dim[i] < 0 ) {
      rb_raise(rb_eArgError, "negative dim %" PRId64 " at axis %d",
               (ca_size_t) dim[i], i);
    }
  }
  elements = ca_shape_elements(ndim, dim, 1);
  *out_ndim = ndim;
  *out_elements = elements;
}

/* A scalar key of index2addr / addr2index, by the rule of `[]`: a Float that
   is a whole number is that position, any other is no position at all. */
static VALUE
ca_scalar_position_key (VALUE v)
{
  return RB_FLOAT_TYPE_P(v) ? SIZE2NUM(ca_index_key_value(v)) : v;
}

static VALUE
addr2index_do (int ndim, ca_size_t *dim, ca_size_t elements, VALUE raddr)
{
  volatile VALUE out;
  int i;

  raddr = ca_scalar_position_key(raddr);
  /* Scalar path (Integer input): returns Ruby Array of N Integers.
   * Preserves legacy shape for callers like `i, j = ca.addr2index(k)`. */
  if ( rb_obj_is_kind_of(raddr, rb_cInteger) ) {
    ca_size_t addr = ca_index_in_range(NUM2SIZE(raddr), elements, "address");
    out = rb_ary_new2(ndim);
    for (i = ndim - 1; i >= 0; i--) {
      rb_ary_store(out, i, SIZE2NUM(addr % dim[i]));
      addr /= dim[i];
    }
    return out;
  }

  /* Vector path (CArray input): returns Ruby Array of N CArrays,
   * each with the same shape as the input; mask propagated. */
  {
    CArray *cin, *co[CA_RANK_MAX];
    ca_size_t *p_out[CA_RANK_MAX];
    boolean8_t *m;
    ca_size_t j, n;
    volatile VALUE objs[CA_RANK_MAX];

    ca_check_index_array(raddr);
    cin = ca_wrap_readonly(raddr, CA_SIZE);
    ca_attach(cin);   /* window: detached before its one raise */

    out = rb_ary_new2(ndim);
    for (i = 0; i < ndim; i++) {
      objs[i] = rb_carray_new(CA_SIZE, cin->ndim, cin->dim, 0, NULL);
      TypedData_Get_Struct(objs[i], CArray, &carray_data_type, co[i]);
      p_out[i] = (ca_size_t *) co[i]->ptr;
      rb_ary_store(out, i, objs[i]);
    }

    m = cin->mask ? (boolean8_t *) cin->mask->ptr : NULL;
    if ( m ) {
      for (i = 0; i < ndim; i++) {
        ca_create_mask(co[i]);
        memcpy(co[i]->mask->ptr, m, cin->elements);
      }
    }

    n = cin->elements;
    {
      ca_size_t *src = (ca_size_t *) cin->ptr;
      ca_size_t addr;
      int k;
      for (j = 0; j < n; j++) {
        if ( m && m[j] ) {
          for (k = 0; k < ndim; k++) { p_out[k][j] = 0; }
          continue;
        }
        addr = src[j];
        if ( addr < -elements || addr >= elements ) {
          ca_detach(cin);
          ca_index_out_of_range(addr, elements, "address");
        }
        addr = ca_index_in_range(addr, elements, "address");
        for (k = ndim - 1; k >= 0; k--) {
          p_out[k][j] = addr % dim[k];
          addr /= dim[k];
        }
      }
    }

    ca_detach(cin);
    RB_GC_GUARD(raddr);   /* the CA_SIZE view is reached only through cin */
    return out;
  }
}

/* The vector path of index2addr reads every index array inside one
   window: an index out of range raises part way through. */

typedef struct {
  int        ndim;
  ca_size_t *dim;
  CArray   **cidx;
  int        out_ndim;
  ca_size_t *out_dim;
  ca_size_t  out_elements;
} ca_index2addr_ctx_t;

static VALUE
ca_index2addr_body (VALUE arg)
{
  ca_index2addr_ctx_t *c = (ca_index2addr_ctx_t *) arg;
  int        ndim = c->ndim;
  ca_size_t *dim  = c->dim;
  CArray   **cidx = c->cidx;
  ca_size_t  out_elements = c->out_elements;
  volatile VALUE obj;
  CArray *co;
  ca_size_t *q, *p[CA_RANK_MAX], s[CA_RANK_MAX];
  ca_size_t addr, k, n;
  boolean8_t *m;
  int i;

  for (i = 0; i < ndim; i++) {
    ca_set_iterator(1, cidx[i], &p[i], &s[i]);
  }

  obj = rb_carray_new(CA_SIZE, c->out_ndim, c->out_dim, 0, NULL);
  TypedData_Get_Struct(obj, CArray, &carray_data_type, co);

  q = (ca_size_t *) co->ptr;

  ca_copy_mask_overwrite_n(co, out_elements, ndim, cidx);
  m = ( co->mask ) ? (boolean8_t *) co->mask->ptr : NULL;

  if ( m ) {
    n = out_elements;
    while ( n-- ) {
      if ( ! *m ) {
        addr = 0;
        for (i = 0; i < ndim; i++) {
          k = *(p[i]);
          p[i] += s[i];
          CA_CHECK_INDEX(k, dim[i]);
          addr = dim[i] * addr + k;
        }
        *q = addr;
      }
      else {
        for (i = 0; i < ndim; i++) { p[i] += s[i]; }
      }
      m++; q++;
    }
  }
  else {
    n = out_elements;
    while ( n-- ) {
      addr = 0;
      for (i = 0; i < ndim; i++) {
        k = *(p[i]);
        p[i] += s[i];
        CA_CHECK_INDEX(k, dim[i]);
        addr = dim[i] * addr + k;
      }
      *q = addr;
      q++;
    }
  }

  return obj;
}

static VALUE
index2addr_do (int ndim, ca_size_t *dim, int argc, VALUE *argv)
{
  CArray *cidx[CA_RANK_MAX];
  ca_size_t addr, k;
  int i, all_number = 1;
  int out_ndim = 1;
  ca_size_t out_dim[CA_RANK_MAX];
  ca_size_t out_elements = 1;
  int shape_from = -1;
  VALUE keys[CA_RANK_MAX];

  if ( argc != ndim ) {
    rb_raise(rb_eArgError,
             "wrong number of indices (%d for %d)", argc, ndim);
  }

  for (i = 0; i < ndim; i++) {
    keys[i] = ca_scalar_position_key(argv[i]);
  }
  argv = keys;

  for (i = 0; i < ndim; i++) {
    if ( ! rb_obj_is_kind_of(argv[i], rb_cInteger) ) {
      all_number = 0;
      break;
    }
  }

  /* All-scalar path: returns single Integer (unchanged). */
  if ( all_number ) {
    addr = 0;
    for (i = 0; i < ndim; i++) {
      k = NUM2SIZE(argv[i]);
      CA_CHECK_INDEX(k, dim[i]);
      addr = dim[i] * addr + k;
    }
    return SIZE2NUM(addr);
  }

  /* Vector path: wrap each arg as CA_SIZE view.  Output shape follows
   * the first non-scalar CArray input; other non-scalar inputs must
   * match that shape. */
  for (i = 0; i < ndim; i++) {
    ca_check_index_array(argv[i]);
    cidx[i] = ca_wrap_readonly(argv[i], CA_SIZE);
    if ( ! ca_is_scalar(cidx[i]) ) {
      if ( shape_from < 0 ) {
        shape_from = i;
        out_ndim = cidx[i]->ndim;
        memcpy(out_dim, cidx[i]->dim, sizeof(ca_size_t) * out_ndim);
        out_elements = cidx[i]->elements;
      }
      else {
        int j;
        if ( cidx[i]->ndim != out_ndim
             || cidx[i]->elements != out_elements ) {
          rb_raise(rb_eArgError,
                   "shape mismatch: axis %d has shape ndim=%d elements=%"
                   PRId64 ", expected ndim=%d elements=%" PRId64,
                   i, cidx[i]->ndim, (ca_size_t) cidx[i]->elements,
                   out_ndim, (ca_size_t) out_elements);
        }
        for (j = 0; j < out_ndim; j++) {
          if ( cidx[i]->dim[j] != out_dim[j] ) {
            rb_raise(rb_eArgError,
                     "shape mismatch at axis %d dim %d", i, j);
          }
        }
      }
    }
  }

  {
    ca_index2addr_ctx_t c;
    char modes[CA_RANK_MAX + 1];
    memset(modes, 'r', (size_t) ndim);
    modes[ndim] = '\0';
    c.ndim         = ndim;
    c.dim          = dim;
    c.cidx         = cidx;
    c.out_ndim     = out_ndim;
    c.out_dim      = out_dim;
    c.out_elements = out_elements;
    return ca_attach_window(ndim, cidx, modes, ca_index2addr_body, (VALUE) &c);
  }
}

VALUE
rb_ca_addr2index (VALUE self, VALUE raddr)
{
  CArray *ca;
  TypedData_Get_Struct(self, CArray, &carray_data_type, ca);
  return addr2index_do(ca->ndim, ca->dim, ca->elements, raddr);
}

VALUE
rb_ca_index2addr (int argc, VALUE *argv, VALUE self)
{
  CArray *ca;
  TypedData_Get_Struct(self, CArray, &carray_data_type, ca);
  return index2addr_do(ca->ndim, ca->dim, argc, argv);
}

/* CArray.addr2index(addr, shape: [...]) */
static VALUE
rb_ca_s_addr2index (int argc, VALUE *argv, VALUE klass)
{
  VALUE raddr, opts;
  ID kw_ids[1];
  VALUE kw_vals[1];
  int ndim;
  ca_size_t dim[CA_RANK_MAX];
  ca_size_t elements;

  kw_ids[0] = rb_intern("shape");
  rb_scan_args(argc, argv, "1:", &raddr, &opts);
  if ( NIL_P(opts) ) {
    rb_raise(rb_eArgError, "missing keyword: shape");
  }
  rb_get_kwargs(opts, kw_ids, 1, 0, kw_vals);
  parse_shape_kwarg(kw_vals[0], &ndim, dim, &elements);
  return addr2index_do(ndim, dim, elements, raddr);
}

/* CArray.index2addr(*index, shape: [...]) */
static VALUE
rb_ca_s_index2addr (int argc, VALUE *argv, VALUE klass)
{
  VALUE rest, opts, out;
  ID kw_ids[1];
  VALUE kw_vals[1];
  int ndim;
  ca_size_t dim[CA_RANK_MAX];
  ca_size_t elements;

  kw_ids[0] = rb_intern("shape");
  rb_scan_args(argc, argv, "*:", &rest, &opts);
  if ( NIL_P(opts) ) {
    rb_raise(rb_eArgError, "missing keyword: shape");
  }
  rb_get_kwargs(opts, kw_ids, 1, 0, kw_vals);
  parse_shape_kwarg(kw_vals[0], &ndim, dim, &elements);
  /* index2addr_do reads, and replaces, its arguments in rest */
  out = index2addr_do(ndim, dim, (int) RARRAY_LEN(rest), RARRAY_PTR(rest));
  RB_GC_GUARD(rest);
  return out;
}


void
Init_carray_access (void)
{

  id_begin    = rb_intern("begin");
  id_end      = rb_intern("end");
  id_excl_end = rb_intern("exclude_end?");

  id_to_ca = rb_intern("to_ca");
  sym_perc  = ID2SYM(rb_intern("%"));
  sym_under = ID2SYM(rb_intern("_"));
  sym_gt    = ID2SYM(rb_intern(">"));
  sym_tilde = ID2SYM(rb_intern("~"));

  rb_define_method(rb_cCArray, "[]", rb_ca_fetch_method, -1);
  rb_define_method(rb_cCArray, "[]=", rb_ca_store_method, -1);

  rb_define_method(rb_cCScalar, "[]", rb_cs_fetch_method, -1);
  rb_define_method(rb_cCScalar, "[]=", rb_cs_store_method, -1);

  rb_define_method(rb_cCArray, "fill", rb_ca_fill, 1);
  rb_define_method(rb_cCArray, "fill_copy", rb_ca_fill_copy, 1);

  S_CAInfo = rb_struct_define("CAIndexInfo", "type", "index", NULL);

  rb_define_singleton_method(rb_cCArray, "guess_array_shape",
                                          rb_ca_s_guess_array_shape, 1);
  rb_define_singleton_method(rb_cCArray, "scan_index", rb_ca_s_scan_index, 2);
  rb_define_method(rb_cCArray, "normalize_index", rb_ca_normalize_index, 1);

  rb_define_method(rb_cCArray, "index2addr", rb_ca_index2addr, -1);
  rb_define_method(rb_cCArray, "addr2index", rb_ca_addr2index, 1);

  rb_define_singleton_method(rb_cCArray, "addr2index", rb_ca_s_addr2index, -1);
  rb_define_singleton_method(rb_cCArray, "index2addr", rb_ca_s_index2addr, -1);

  rb_define_const(rb_cObject, "CA_REG_NONE",     INT2NUM(CA_REG_NONE));
  rb_define_const(rb_cObject, "CA_REG_ALL",      INT2NUM(CA_REG_ALL));
  rb_define_const(rb_cObject, "CA_REG_ADDRESS",  INT2NUM(CA_REG_ADDRESS));
  rb_define_const(rb_cObject, "CA_REG_FLATTEN",  INT2NUM(CA_REG_FLATTEN));
  rb_define_const(rb_cObject, "CA_REG_ADDRESS_COMPLEX",
                                                 INT2NUM(CA_REG_ADDRESS_COMPLEX));
  rb_define_const(rb_cObject, "CA_REG_POINT",    INT2NUM(CA_REG_POINT));
  rb_define_const(rb_cObject, "CA_REG_BLOCK",    INT2NUM(CA_REG_BLOCK));
  rb_define_const(rb_cObject, "CA_REG_SELECT",   INT2NUM(CA_REG_SELECT));
  rb_define_const(rb_cObject, "CA_REG_ITERATOR", INT2NUM(CA_REG_ITERATOR));
  rb_define_const(rb_cObject, "CA_REG_REPEAT",   INT2NUM(CA_REG_REPEAT));
  rb_define_const(rb_cObject, "CA_REG_GRID",     INT2NUM(CA_REG_GRID));
  rb_define_const(rb_cObject, "CA_REG_ADDRESS_ARRAY", INT2NUM(CA_REG_ADDRESS_ARRAY));
  rb_define_const(rb_cObject, "CA_REG_METHOD_CALL",
                                                 INT2NUM(CA_REG_METHOD_CALL));
  rb_define_const(rb_cObject, "CA_REG_MEMBER",   INT2NUM(CA_REG_MEMBER));
  rb_define_const(rb_cObject, "CA_REG_ATTRIBUTE",   INT2NUM(CA_REG_ATTRIBUTE));

}

