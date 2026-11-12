/* ---------------------------------------------------------------------------

  Face mechanism — shared helpers, abstract CAFace base class, and
  registration tables for state homogeneity / portability.

  A Face is storage-identical to its parent (same data_type, same
  layout) and performs no value transformation.  Storage ops therefore
  thin-forward:
    attach       parent attach + alias parent->ptr
    sync         parent sync (alias path auto-propagates)
    detach       release alias + parent detach
    xfer_* /     delegate to parent
      fill_data
  Concrete Faces (CATime / CATimedelta / CARecord / ...) may
  override individually; the default is pure thin-forward.

  Also housed here:
    rb_ca_face_template    struct duplication that carries subclass tail
    ca_face_lift           re-wrap a view as a Face when the source was
    ca_strip_face          walk down through Face parents to storage
    CAFace abstract class  organisational relay in the class hierarchy
    storage_to_element /    per-obj_type dispatch for element decode (read)
      element_to_storage    and encode (write) between surface and storage
    state-compatible /     homogeneity + portability registries used by
      state-portable       promote_list / CAStack
    memory_view            which Faces the MemoryView producer exports

---------------------------------------------------------------------------- */

#include "ruby.h"
#include "carray.h"
#include "ca_obj_face.h"
#include "carray_internal.h"

/* ---- shared op helpers (thin-forward) ---- */

void
ca_face_attach (void *ap)
{
  CAView *cav = (CAView *) ap;
  CArray    *ca  = (CArray *) ap;
  ca_attach(cav->parent);   /* window: a Face's attach slot; its detach slot releases */
  /* alias parent->ptr (Face has identical data layout, so copy is unneeded) */
  ca->ptr = cav->parent->ptr;
}

void
ca_face_sync (void *ap)
{
  CAView *cav = (CAView *) ap;
  /* alias means no copy-back is needed; parent sync propagates */
  ca_view_pass_mask_to_parent(cav);
  ca_sync(cav->parent);
  ca_view_sync_mask_after_parent(cav);
}

void
ca_face_detach (void *ap)
{
  CAView *cav = (CAView *) ap;
  CArray    *ca  = (CArray *) ap;
  ca->ptr = NULL;  /* release alias (do not xfree — parent owns) */
  ca_detach(cav->parent);
}

void
ca_face_fill_data (void *ap, void *ptr)
{
  CAView *cav = (CAView *) ap;
  ca_fill(cav->parent, ptr);
}

void
ca_face_fill_addrs (void *ap, ca_size_t n, ca_size_t *addrs, void *ptr)
{
  CAView *cav = (CAView *) ap;
  ca_fill_addrs(cav->parent, n, addrs, ptr);
}

void
ca_face_fill_stride (void *ap, ca_size_t base, int8_t ndim,
                            ca_size_t *counts, ca_size_t *steps, void *ptr)
{
  CAView *cav = (CAView *) ap;
  ca_fill_stride(cav->parent, base, ndim, counts, steps, ptr);
}

void
ca_face_xfer_index (void *ap, ca_size_t *idx, void *data, int dir)
{
  CAView *cav = (CAView *) ap;
  ca_xfer_index(cav->parent, idx, data, dir);
}

void
ca_face_xfer_addrs (void *ap, ca_size_t n, ca_size_t *addrs,
                           void *data, int dir)
{
  CAView *cav = (CAView *) ap;
  ca_xfer_addrs(cav->parent, n, addrs, data, dir);
}

void
ca_face_xfer_stride (void *ap, ca_size_t *starts, ca_size_t *counts,
                            ca_size_t *strides, void *data, int dir)
{
  if ( ca_region_is_empty(((CArray *) ap)->ndim, counts) ) return;
  CAView *cav = (CAView *) ap;
  ca_xfer_stride(cav->parent, starts, counts, strides, data, dir);
}

void
ca_face_xfer_all (void *ap, void *data, int dir)
{
  CAView *cav = (CAView *) ap;
  ca_xfer_all(cav->parent, data, dir);
}

/* rb_ca_face_template(original_face, new_parent, new_dim) — duplicate
 * the CArray struct of original_face (including its subclass tail) and
 * return a new Face VALUE bound to new_parent with its own shape.
 *
 * Called from ca_face_lift and from subclass lift / clone / dup paths. */
VALUE
rb_ca_face_template (VALUE original_face, CArray *new_parent,
                     ca_size_t *new_dim)
{
  CArray   *src;
  CArray   *dst;
  CAView *vdst;
  size_t    size;
  const rb_data_type_t *tdata;

  TypedData_Get_Struct(original_face, CArray, &carray_data_type, src);
  tdata = ca_typeddata[src->obj_type];

  /* The struct with its subclass tail.  struct_size is the struct alone;
     a dsize callback also counts the buffers the struct points to (dim),
     so it is only the fallback for a type registered without struct_size,
     and copying that many bytes reads past the struct. */
  if ( ca_func[src->obj_type].struct_size ) {
    size = ca_func[src->obj_type].struct_size;
  }
  else {
    size = (tdata && tdata->function.dsize)
              ? tdata->function.dsize(src)
              : sizeof(CAView);
  }

  dst = (CArray *) xmalloc(size);
  /* CAREFUL: the whole-struct memcpy is how a C-tail Face
     (CATime.unit, CARecord.data_class, ...) carries its subclass
     state without per-subclass knowledge.  It necessarily also copies
     the CAView instance-state prefix — shape, attach state, and
     framework-owned storage pointers — which must be reset below
     before the new struct is exposed to GC. */
  memcpy(dst, src, size);

  /* CAREFUL: reset every field that was copied above but must not be
     inherited from src.  The framework-owned _pool / dim in
     particular must be allocated fresh — reusing src's pool buffer
     would alias it and double-free at GC.  Pool-migrated obj_types
     route through ca_array_pool_alloc; legacy ones fall back to
     ALLOC_N.  Any raw struct copy of a CArray-family object owes
     this reset. */
  vdst = (CAView *) dst;
  vdst->parent  = new_parent;
  vdst->attach  = 0;
  vdst->nosync  = 0;
  dst->ptr      = NULL;
  dst->mask     = NULL;
  dst->elements = new_parent->elements;
  dst->_pool    = NULL;
  if ( ca_func[src->obj_type].pool_init ) {
    ca_array_pool_alloc(dst, src->obj_type, new_parent->ndim);  /* ndim + _pool + dim */
  }
  else {
    dst->ndim = new_parent->ndim;
    dst->dim  = ALLOC_N(ca_size_t, new_parent->ndim);
  }
  memcpy(dst->dim,
         new_dim ? new_dim : new_parent->dim,
         sizeof(ca_size_t) * new_parent->ndim);

  return TypedData_Wrap_Struct(CLASS_OF(original_face),
                                (rb_data_type_t *) tdata,
                                dst);
}

/* A Face put on a fresh entity has nothing to be read-only for: the template
   copied the flag of the Face it came from, which may be read-only only as
   that view was.  A Face that cannot hold a new value keeps it. */
static void
ca_face_fresh_entity_is_writable (volatile VALUE lifted, VALUE face)
{
  CArray *lc;
  TypedData_Get_Struct(lifted, CArray, &carray_data_type, lc);
  if ( ca_test_flag(lc, CA_FLAG_READ_ONLY)
       && RTEST(rb_funcall(face, rb_intern("holds_new_values?"), 0)) ) {
    ca_unset_flag(lc, CA_FLAG_READ_ONLY);
  }
}

VALUE
ca_face_relift_entity (VALUE face, volatile VALUE result)
{
  static ID id_copy_state = 0;
  CArray *rc, *lc;
  VALUE lifted;
  if ( id_copy_state == 0 ) id_copy_state = rb_intern("copy_state");
  TypedData_Get_Struct(result, CArray, &carray_data_type, rc);
  lifted = rb_ca_face_template(face, rc, rc->dim);
  rb_ca_set_parent(lifted, result);
  ca_face_fresh_entity_is_writable(lifted, face);
  if ( ca_has_mask(rc) ) {
    /* The template starts without a mask. */
    TypedData_Get_Struct(lifted, CArray, &carray_data_type, lc);
    ca_copy_mask(lc, rc);
  }
  if ( rb_obj_respond_to(face, id_copy_state, Qtrue) ) {
    rb_funcall(lifted, id_copy_state, 1, face);
  }
  return lifted;
}

/* A lift moves a view built on a wrapper (a Face or the lazy marker) one
 * level down, onto what the wrapper wraps, so the view no longer keeps the
 * wrapper alive.  The view's mask was built over the wrapper's mask, which
 * the wrapper owns and frees with itself; move it down the same level.
 * The wrapper's mask is a same-shape refer of its parent's mask, so the
 * mask view addresses the same cells there. */
static void
ca_lift_move_mask_down (CArray *view_ca, CArray *wp)
{
  CArray *below = ((CAView *) wp)->parent;
  if ( view_ca->mask && wp->mask && ca_is_view(wp->mask)
       && ((CAView *) wp->mask)->parent == below->mask
       && ((CAView *) view_ca->mask)->parent == wp->mask ) {
    ((CAView *) view_ca->mask)->parent = below->mask;
  }
}

/* ca_face_lift(view, face_parent) — at the tail of user-facing entry
 * points (`ca[...]` etc.), when the operand was a Face, re-wrap the
 * resulting view as a Face of the same subclass.  Thin wrapper over
 * rb_ca_face_template.
 *
 * Caller (rb_ca_aref / rb_ca_store) must have already checked that
 * face_parent carries the CA_FLAG_IS_FACE flag. */
VALUE
ca_face_lift (VALUE view, VALUE face_parent)
{
  CArray *view_ca;
  VALUE  lifted;
  static ID id_copy_state = 0;
  if ( id_copy_state == 0 ) id_copy_state = rb_intern("copy_state");

  TypedData_Get_Struct(view, CArray, &carray_data_type, view_ca);

  /* Idempotent lift: if the view is already a Face of the same class as
     face_parent, it has already been lifted — a builder that lifts internally
     (e.g. rb_ca_refer_new → rb_ca_refer) whose caller lifts the result again.
     Re-wrapping would stack an adjacent same-class double Face; return the
     already-lifted view unchanged.  Same *class* (not just obj_type) so two
     distinct CAObject-based Faces, which share obj_type CA_OBJ_OBJECT, are not
     conflated — that is a legitimate stack and must proceed to a real lift. */
  if ( ca_is_face(view_ca)
       && rb_obj_class(view) == rb_obj_class(face_parent) ) {
    return view;
  }

  /* CAREFUL: rewrite view's data_type to the storage data_type before
     lifting.  view-creation inherits the Face's surface data_type
     (often CA_FIXLEN), but the invariant is that Face.parent.data_type
     is always the storage type — so view (the new Face's parent-to-be)
     must carry the storage type, and only the new Face wrapper
     presents the surface. */
  {
    CArray *fp, *p;
    TypedData_Get_Struct(face_parent, CArray, &carray_data_type, fp);
    p = fp;
    while (p && ca_is_face(p)) {
      p = ((CAView *) p)->parent;
    }
    if (p && p->data_type != view_ca->data_type) {
      view_ca->data_type = p->data_type;
    }

    /* §8.3 one-level local swap: put the view where the Face used to sit, so
       the lifted chain carries exactly ONE Face (the new wrapper) rather than
       a redundant intermediate Face.  A fetch-path builder builds its view on
       the un-stripped Face operand, leaving view->parent == the Face; move it
       down ONE level to fp->parent.  Never a full strip_face walk: an inner
       distinct Face the user stacked underneath (docs/topics/CAFace.md §8.3) must be
       preserved, and fp->parent points at it.  Guard on pointer-equality so
       only a view built directly on this Face fires (order.c builds on
       stripped storage → no-op).  CAStack (multi-parent) is excluded here and
       handled by builder-side pre-strip.  data_type above stays a full strip
       (surface concern, §8 #7) — the parent pointer is the structural concern
       (§8.3); the two axes are deliberately separate. */
    if ( ca_is_view(view_ca)                /* an entity (a copy) has no parent field */
         && ((CAView *) view_ca)->parent == fp
         && ! ca_test_flag(view_ca, CA_FLAG_MULTI_PARENTS) ) {
      ((CAView *) view_ca)->parent = ((CAView *) fp)->parent;   /* C pointer: one level */
      rb_ca_set_parent(view, rb_ca_parent(face_parent));        /* @parent ivar: lockstep */
      ca_lift_move_mask_down(view_ca, fp);
    }
  }

  /* Pass view_ca->dim explicitly: passing new_dim=NULL would adopt
     new_parent->dim, but new_parent here is the (typically) narrower
     view. */
  lifted = rb_ca_face_template(face_parent, view_ca, view_ca->dim);
  /* Pin view as a GC root of lifted so the slice is not collected. */
  rb_ca_set_parent(lifted, view);
  /* The Face the view was taken from is off the parent chain now; keep it
     for the attributes set on it.  A fresh result the ordering kernels
     re-wrap is not a view of it and takes none. */
  if ( ca_is_view(view_ca) ) {
    rb_ca_set_lifted_from(lifted, face_parent);
  }
  else {
    ca_face_fresh_entity_is_writable(lifted, face_parent);
  }

  /* Optional Ruby callback for ivar / state carry.  Faces holding
     semantic state in the struct tail (CATime / CATimedelta
     etc.) auto-carry via the template memcpy; Faces holding state in
     Ruby ivars (Ruby-implemented CAObject-derived Faces etc.) should
     override copy_state to copy them. */
  if ( rb_obj_respond_to(face_parent, id_copy_state, Qtrue) ) {
    rb_funcall(lifted, id_copy_state, 1, face_parent);
  }

#ifdef CARRAY_DEV_BUILD
  /* Soundness tripwire (docs/internal/FaceLiftSoundness.md §0/§7): after a lift the view
     node under the new Face must not point back at the Face we lifted from —
     the §8.3 one-level swap must have moved it exactly one level, so a
     redundant middle Face is structurally caught here, wherever it enters.
     Skip only when the lifted node is not a view (the ordering kernels lift a
     fresh entity result — no swap applies).  Multi-parent CAStack is covered:
     its parents are pre-stripped in the builder (ca_stack_setup_with_axis), so
     ->parent (slot 0) is storage; this checks that slot. */
  {
    CArray *lifted_ca, *lp, *fps;
    TypedData_Get_Struct(lifted, CArray, &carray_data_type, lifted_ca);
    lp = CAVIEW(lifted_ca)->parent;
    TypedData_Get_Struct(face_parent, CArray, &carray_data_type, fps);
    if ( lp && ca_is_view(lp) ) {
      if ( CAVIEW(lp)->parent == fps ) {
        rb_bug("ca_face_lift: §8.3 one-level swap did not fire — redundant "
               "middle Face (view->parent still points at the lifted Face)");
      }
      if ( ca_is_face(lp) && lp->obj_type == fps->obj_type ) {
        rb_bug("ca_face_lift: adjacent same-class double Face under the lifted "
               "wrapper (CAFace.md §8 #2/#3)");
      }
    }
  }
#endif

  return lifted;
}

/* ca_lazy_marker_lift(view, marker) — the CALazyMarker half of
 * ca_wrapper_lift.  Same invariant as the Face lift (wrapper on top, view
 * built against what the wrapper wraps) reached by a shorter route: a
 * marker carries no subclass state, so there is nothing for
 * rb_ca_face_template's struct copy to preserve, and building a fresh
 * marker over the view gets data_type, bytes, shape, mask and flags right
 * by construction.  That last part is load-bearing for `refer(type)`,
 * where the view's data_type differs from the one the old marker copied
 * off the entity.
 *
 * The one piece it shares with the Face lift is the one-level swap: the
 * builder handed us a view whose parent is the marker, and leaving it
 * there would stack a redundant marker in the middle. */
static VALUE
ca_lazy_marker_lift (VALUE view, volatile VALUE marker)
{
  CArray *view_ca, *mp;
  extern VALUE rb_ca_lazy_marker_new (VALUE cary);

  TypedData_Get_Struct(view, CArray, &carray_data_type, view_ca);

  /* Idempotent: a builder that wrapped internally already returned a
     marker (mirrors the same guard in ca_face_lift). */
  if ( ca_is_lazy_marker(view_ca) ) {
    return view;
  }

  TypedData_Get_Struct(marker, CArray, &carray_data_type, mp);

  /* One-level swap (CAFace.md section 8.3, same reasoning): move the view
     off the marker and onto what the marker wraps.  Guarded on pointer
     equality so only a view built directly on this marker fires. */
  if ( ca_is_view(view_ca)
       && ((CAView *) view_ca)->parent == mp
       && ! ca_test_flag(view_ca, CA_FLAG_MULTI_PARENTS) ) {
    ((CAView *) view_ca)->parent = ((CAView *) mp)->parent;  /* C pointer */
    rb_ca_set_parent(view, rb_ca_parent(marker));            /* @parent ivar */
    ca_lift_move_mask_down(view_ca, mp);
  }

  return rb_ca_lazy_marker_new(view);
}

/* ca_wrapper_lift(view, wrapper, wrapper_ca) — dispatch for
 * CA_WRAPPER_LIFT.  The macro has already established that wrapper_ca
 * carries one of the two flags and that view is a CArray. */
VALUE
ca_wrapper_lift (VALUE view, VALUE wrapper, void *wrapper_ca)
{
  CArray *ca = (CArray *) wrapper_ca;

  if ( ca_is_face(ca) ) {
    CArray *view_ca;
    TypedData_Get_Struct(view, CArray, &carray_data_type, view_ca);
    /* Some builders (select / repeat / ...) lift their own result; a
       second lift here would double-wrap.  Mirrors the guard the `[]`
       call site used to carry inline. */
    if ( ca_is_face(view_ca) ) {
      return view;
    }
    return ca_face_lift(view, wrapper);
  }

  return ca_lazy_marker_lift(view, wrapper);
}

/* ca_strip_face(src) — walk down through Face parents to the storage
 * CArray.  Called at kernel_iterator entry and lazy chain endpoints
 * where downstream code needs to observe the storage layout, not the
 * Face surface. */
CArray *
ca_strip_face (CArray *src)
{
  while (src && ca_is_face(src)) {
    src = ((CAView *) src)->parent;
  }
  return src;
}

/* rb_ca_strip_face_value(v) — VALUE-level counterpart to ca_strip_face.
 * Walks down the Face `parent` ivar chain and returns the root storage
 * VALUE (a non-Face CArray).  Non-Face input is returned as-is.
 *
 * Used by ordering / search kernel dispatchers where the switch on
 * data_type must see storage type instead of Face surface (CA_FIXLEN),
 * and where subsequent `rb_ca_template*` calls must not re-lift the
 * result into a Face wrapper (index / addr / linear outputs are not
 * Face-semantic).  Complements ca_strip_face on the C-struct axis. */
VALUE
rb_ca_strip_face_value (VALUE v)
{
  CArray *ca;
  if ( ! rb_obj_is_kind_of(v, rb_cCArray) ) return v;
  TypedData_Get_Struct(v, CArray, &carray_data_type, ca);
  while ( ca_is_face(ca) ) {
    v = rb_ca_parent(v);
    TypedData_Get_Struct(v, CArray, &carray_data_type, ca);
  }
  return v;
}

/* CAFace — abstract marker class used as the code-organisation relay
   for the Face mechanism.  The semantic gate is CA_FLAG_IS_FACE only,
   read via ca_is_face(); the class hierarchy is organisation, not the
   basis for the predicate.  CAObject-derived Faces satisfy
   ca_is_face()=true without inheriting CAFace at the Ruby level.

   caface_data_type is a TypedData chain entry with no callbacks;
   subclasses provide their own dmark / dfree / dsize.

   rb_cCAFace's allocator is sealed off so the class cannot be
   instantiated directly; it exists only as the inheritance target
   for concrete Faces (CATime / CATimedelta / CARecord / ...). */

VALUE rb_cCAFace;

const rb_data_type_t caface_data_type = {
    .wrap_struct_name = "CAFace",
    .parent = &caview_data_type,
    .function = {
        .dmark = NULL,    /* subclass overrides */
        .dfree = NULL,    /* subclass overrides */
        .dsize = NULL,    /* subclass overrides */
    },
    .flags = RUBY_TYPED_FREE_IMMEDIATELY,
};

static VALUE
rb_ca_face_s_allocate_forbidden (VALUE klass)
{
  rb_raise(rb_eTypeError,
           "CAFace is abstract; instantiate a concrete Face subclass "
           "(CATime / CATimedelta / ...)");
}

VALUE
ca_face_storage_value (CArray *ca, VALUE raw)
{
  CArray *storage;
  CArray  as_storage;
  if ( ca->data_type != CA_FIXLEN || TYPE(raw) != T_STRING ) {
    return raw;
  }
  storage = ca_strip_face(ca);
  if ( storage == NULL
       || storage->data_type == CA_FIXLEN
       || ca_is_object_type(storage)
       || RSTRING_LEN(raw) != storage->bytes ) {
    return raw;
  }
  if ( storage->data_type == CA_BOOLEAN ) {
    return *(uint8_t *) RSTRING_PTR(raw) ? Qtrue : Qfalse;
  }
  /* The cell lives in a String's buffer, not in the storage: read it
     through a stand-in that carries only the storage's type. */
  as_storage.data_type = storage->data_type;
  as_storage.bytes     = storage->bytes;
  return ca_ptr2obj(&as_storage, RSTRING_PTR(raw));
}

/* Face-local C dispatch table for storage_to_element (the read/decode
   direction).  Sized to CA_OBJ_TYPE_MAX so any registered obj_type can be
   indexed directly; file-scope zero-init leaves unregistered slots NULL. */
ca_face_storage_to_element_fn ca_face_storage_to_element_table[CA_OBJ_TYPE_MAX];

void
ca_face_register_storage_to_element (int obj_type, ca_face_storage_to_element_fn fn)
{
  if ( obj_type < 0 || obj_type >= CA_OBJ_TYPE_MAX ) {
    rb_raise(rb_eArgError,
             "ca_face_register_storage_to_element: obj_type %d out of range",
             obj_type);
  }
  ca_face_storage_to_element_table[obj_type] = fn;
}

/* Face-local C dispatch table for element_to_storage (the write/encode
   direction), the mirror of the decode table above.  Unregistered slots
   stay NULL; a Face without a C fast path relies on the Ruby fallback in
   ca_face_element_to_storage (carray_cast.c). */
ca_face_element_to_storage_fn ca_face_element_to_storage_table[CA_OBJ_TYPE_MAX];

void
ca_face_register_element_to_storage (int obj_type, ca_face_element_to_storage_fn fn)
{
  if ( obj_type < 0 || obj_type >= CA_OBJ_TYPE_MAX ) {
    rb_raise(rb_eArgError,
             "ca_face_register_element_to_storage: obj_type %d out of range",
             obj_type);
  }
  ca_face_element_to_storage_table[obj_type] = fn;
}

/* -- Face state homogeneity check -- */

ca_face_state_compatible_fn ca_face_state_compatible_table[CA_OBJ_TYPE_MAX];

void
ca_face_register_state_compatible (int obj_type, ca_face_state_compatible_fn fn)
{
  if ( obj_type < 0 || obj_type >= CA_OBJ_TYPE_MAX ) {
    rb_raise(rb_eArgError,
             "ca_face_register_state_compatible: obj_type %d out of range",
             obj_type);
  }
  ca_face_state_compatible_table[obj_type] = fn;
}

/* Detect whether `va`'s class overrides `face_state_compatible?` (= the
   method is owned by a class other than rb_cCArray). Uses #method / #owner
   reflection; called only on the cold path (no C hook registered). */
static int
ca_face_has_ruby_state_check (VALUE va)
{
  ID id_face_state_compatible_p = rb_intern("face_state_compatible?");
  ID id_method                  = rb_intern("method");
  ID id_owner                   = rb_intern("owner");
  VALUE m, owner;
  m = rb_funcall(va, id_method, 1, ID2SYM(id_face_state_compatible_p));
  owner = rb_funcall(m, id_owner, 0);
  return ( owner != rb_cCArray ) ? 1 : 0;
}

int
ca_face_state_compatible (VALUE va, CArray *a, VALUE vb, CArray *b)
{
  ca_face_state_compatible_fn fn = ca_face_state_compatible_table[a->obj_type];
  if ( fn != NULL ) {
    return fn(a, b);
  }
  if ( ca_face_has_ruby_state_check(va) ) {
    VALUE r = rb_funcall(va, rb_intern("face_state_compatible?"), 1, vb);
    return RTEST(r) ? 1 : 0;
  }
  return 1;
}

/* Ruby-side: CArray#face_state_compatible?(other) */
static VALUE
rb_ca_face_state_compatible_p (VALUE self, VALUE other)
{
  CArray *a, *b;

  if ( ! rb_obj_is_kind_of(other, rb_cCArray) ) {
    rb_raise(rb_eArgError,
             "face_state_compatible?: argument must be a CArray");
  }
  TypedData_Get_Struct(self,  CArray, &carray_data_type, a);
  TypedData_Get_Struct(other, CArray, &carray_data_type, b);
  if ( ! ca_is_face(a) || ! ca_is_face(b) ) {
    rb_raise(rb_eArgError,
             "face_state_compatible?: both receiver and argument must be Face");
  }
  if ( a->obj_type != b->obj_type ) {
    rb_raise(rb_eArgError,
             "face_state_compatible?: must be the same Face class");
  }
  return ca_face_state_compatible(self, a, other, b) ? Qtrue : Qfalse;
}

/* -- Face MemoryView export -- */

/* A Face is exported through MemoryView only when its storage bytes carry
   its values without the Face (a struct record, fixed-width bytes).  Zero
   (the default) refuses the export: the consumer would see the storage
   with nothing to say what it means. */
static int8_t ca_face_memory_view_table[CA_OBJ_TYPE_MAX];

void
ca_face_register_memory_view (int obj_type, int exportable)
{
  if ( obj_type < 0 || obj_type >= CA_OBJ_TYPE_MAX ) {
    rb_raise(rb_eArgError,
             "ca_face_register_memory_view: obj_type %d out of range",
             obj_type);
  }
  ca_face_memory_view_table[obj_type] = exportable ? 1 : 0;
}

int
ca_face_memory_view_exportable (CArray *ca)
{
  return ca_face_memory_view_table[ca->obj_type] == 1;
}

/* -- Face state portability -- */

/* int8_t per slot to distinguish "unregistered" (-1, dispatch falls
   through to Ruby fallback) from "registered as not-portable"
   (0, e.g. CAConstString) and "registered as portable" (1). */
int8_t ca_face_state_portable_table[CA_OBJ_TYPE_MAX];

/* Per-obj_type bound Ruby class method returning the registered value.
   Defined once for each obj_type that registers a value, so user-facing
   `<FaceClass>.face_state_portable?` reflects the C table without
   needing a reverse-lookup at every call. */
static VALUE
rb_ca_s_face_state_portable_true (VALUE klass)
{
  return Qtrue;
}

static VALUE
rb_ca_s_face_state_portable_false (VALUE klass)
{
  return Qfalse;
}

void
ca_face_register_state_portable (int obj_type, int portable)
{
  if ( obj_type < 0 || obj_type >= CA_OBJ_TYPE_MAX ) {
    rb_raise(rb_eArgError,
             "ca_face_register_state_portable: obj_type %d out of range",
             obj_type);
  }
  ca_face_state_portable_table[obj_type] = portable ? 1 : 0;
  /* Mirror to a singleton method on the class so Ruby-side
     introspection (<FaceClass>.face_state_portable?) agrees with the
     C table.  CAREFUL: ca_class[obj_type] must be set by
     ca_install_obj_type before this call — Faces register from
     within their Init_*, which runs after ca_install_obj_type. */
  if ( !NIL_P(ca_class[obj_type]) ) {
    rb_define_private_method(rb_singleton_class(ca_class[obj_type]), "face_state_portable?",
                               portable ? rb_ca_s_face_state_portable_true
                                        : rb_ca_s_face_state_portable_false,
                               0);
  }
}

/* Detect whether `klass`'s singleton class owns `face_state_portable?`
   (= the predicate is defined on the Face class itself, not inherited
   from rb_cCArray's metaclass).  Cold path; only consulted when no C
   entry is registered. */
static int
ca_face_class_has_portable_method (VALUE klass)
{
  ID id_face_state_portable_p = rb_intern("face_state_portable?");
  ID id_method                = rb_intern("method");
  ID id_owner                 = rb_intern("owner");
  VALUE m, owner;
  if ( NIL_P(klass) ) return 0;
  if ( !rb_obj_respond_to(klass, id_face_state_portable_p, Qtrue) ) return 0;
  m = rb_funcall(klass, id_method, 1, ID2SYM(id_face_state_portable_p));
  owner = rb_funcall(m, id_owner, 0);
  /* owner is a (singleton) class — if it isn't rb_singleton_class(rb_cCArray)
     or the singleton chain rooted at CArray, the Face class (or its
     ancestor) has its own definition. */
  return ( owner != rb_singleton_class(rb_cCArray) ) ? 1 : 0;
}

/* The conversion a refusal of a Face whose cells encode its values points
   at: a string Face gives its strings with #to_string, any other its values
   with to_type(:object). */
const char *
ca_face_conversion_hint (VALUE face)
{
  return rb_respond_to(face, rb_intern("to_string"))
    ? "#to_string gives its strings"
    : "to_type(:object) gives its values";
}

/* The method that gives the storage under a Face, for a refusal to point
   at: #ticks for a time or a duration, #codes for a categorical.  NULL for
   a Face that names its storage some other way, or not at all. */
const char *
ca_face_storage_method (VALUE face)
{
  static const char *names[] = { "ticks", "codes" };
  size_t i;
  for (i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
    if ( rb_respond_to(face, rb_intern(names[i])) ) {
      return names[i];
    }
  }
  return NULL;
}

/* ca.face_storage_method -- the name of the method that gives the storage
   under ca (ca_face_storage_method), as a String, or nil.  For refusals
   written in Ruby. */
static VALUE
rb_ca_face_storage_method (VALUE self)
{
  const char *name = ca_face_storage_method(self);
  return name ? rb_str_new_cstr(name) : Qnil;
}

/* Refuse to order (or, with verb "count", to count by value) a Face whose
   storage does not hold its values in order, pointing at what does: its
   values, or its storage when that is what is meant. */
void
ca_face_refuse_order (const char *name, VALUE face, const char *verb)
{
  const char *storage = ca_face_storage_method(face);
  if ( storage ) {
    rb_raise(rb_eArgError,
             "%s: %"PRIsVALUE" is not orderable by storage (a cell encodes the value "
             "rather than being it); %s its values instead -- %s -- or %s "
             "its storage, which #%s gives",
             name, rb_obj_class(face), verb,
             ca_face_conversion_hint(face), verb, storage);
  }
  rb_raise(rb_eArgError,
           "%s: %"PRIsVALUE" is not orderable by storage (a cell encodes the value "
           "rather than being it); %s its values instead -- %s",
           name, rb_obj_class(face), verb,
           ca_face_conversion_hint(face));
}

/* The rule every family that orders, compares, searches or hashes the cells
   of a Face reference keeps: the storage stands for the values only when the
   Face declares ORDERABLE_STORAGE.  A fixlen storage is no exception -- its
   bytes are an order only when the Face says so (CAFixlenString).  Returns
   when the Face is ORDERABLE; refuses otherwise (ca_face_refuse_order).  A
   family that can order by a key asks ca_face_orders_by_itself first. */
void
ca_face_require_orderable (VALUE face, const char *name, const char *verb)
{
  CArray *ca;
  TypedData_Get_Struct(face, CArray, &carray_data_type, ca);
  if ( ! ca_test_flag(ca, CA_FLAG_FACE_ORDERABLE_STORAGE) ) {
    ca_face_refuse_order(name, face, verb);
  }
}

/* Whether a Face is ordered by its own #rank_index rather than by its
   storage: it is not ORDERABLE and answers #rank_index itself
   (CAConstString, CARecord), so a family that orders by a key can take that
   order.  CArray#rank_index is not one: it sorts the storage and comes back
   to the gate. */
int
ca_face_orders_by_itself (VALUE face)
{
  ID id_order  = rb_intern("rank_index");
  ID id_method = rb_intern("method");
  ID id_owner  = rb_intern("owner");
  CArray *ca;
  VALUE m;
  TypedData_Get_Struct(face, CArray, &carray_data_type, ca);
  if ( ca_test_flag(ca, CA_FLAG_FACE_ORDERABLE_STORAGE) ) {
    return 0;
  }
  m = rb_funcall(face, id_method, 1, ID2SYM(id_order));
  return ( rb_funcall(m, id_owner, 0) != rb_cCArray ) ? 1 : 0;
}

/* Refuse a numeric operation (arithmetic, math, a reduction) on a Face,
   whose cells encode its values rather than being numbers, pointing at what
   gives numbers.  Returns when `self` is not a Face. */
void
ca_face_refuse_numeric (VALUE self, const char *name, VALUE eclass)
{
  CArray *ca;
  if ( ! rb_obj_is_carray(self) ) {
    return;
  }
  GetCArray(self, ca);
  if ( ! ca_is_face(ca) ) {
    return;
  }
  {
    const char *storage = ca_face_storage_method(self);
    if ( storage ) {
      rb_raise(eclass,
               "%s: %"PRIsVALUE" does not define it (a cell encodes the value rather "
               "than being a number); compute on its values instead -- %s -- "
               "or on its storage, which #%s gives",
               name, rb_obj_class(self), ca_face_conversion_hint(self),
               storage);
    }
  }
  rb_raise(eclass,
           "%s: %"PRIsVALUE" does not define it (a cell encodes the value rather than "
           "being a number); compute on its values instead -- %s",
           name, rb_obj_class(self), ca_face_conversion_hint(self));
}

VALUE
ca_face_operand_descend (VALUE operand, const char *name)
{
  CArray *op;
  if ( ! RTEST(rb_obj_is_carray(operand)) ) {
    return operand;
  }
  TypedData_Get_Struct(operand, CArray, &carray_data_type, op);
  if ( ! ca_is_face(op) ) {
    return operand;
  }
  if ( ca_test_flag(op, CA_FLAG_FACE_COMPARABLE_STORAGE) ) {
    return rb_ca_strip_face_value(operand);
  }
  {
    const char *storage = ca_face_storage_method(operand);
    if ( storage ) {
      rb_raise(rb_eArgError,
               "%s: cannot take a %"PRIsVALUE" operand: its storage is not its surface "
               "(a cell encodes the value rather than being it), so comparing "
               "the storage would compare the encoding. Convert the operand "
               "to the receiver's space first -- %s -- or compare the storage "
               "of both sides, which #%s gives",
               name, rb_obj_class(operand),
               ca_face_conversion_hint(operand), storage);
    }
  }
  rb_raise(rb_eArgError,
           "%s: cannot take a %"PRIsVALUE" operand: its storage is not its surface "
           "(a cell encodes the value rather than being it), so comparing "
           "the storage would compare the encoding. Convert the operand to "
           "the receiver's space first -- %s",
           name, rb_obj_class(operand), ca_face_conversion_hint(operand));
  return Qnil;   /* not reached */
}

/* Whether two arrays, at least one a Face other than a record array, are
   equal (`==`, strict = 0) or the same key (`eql?`, strict = 1).

   A Face equals only a Face of its own class.  When the two share their
   state (a time array's unit) and the storage holds the values in their
   order, cell for cell at one width, equal storage is equal values, so the
   storage is compared.  Otherwise `==` compares the values themselves (two
   time arrays of different units, two const strings over different pools,
   two categoricals with differently ordered labels, two fixed-length
   strings of different widths), and `eql?`, which has to agree with #hash,
   answers false. */
int
ca_face_equal (VALUE va, VALUE vb, int strict)
{
  CArray *a, *b;
  int8_t i;
  TypedData_Get_Struct(va, CArray, &carray_data_type, a);
  TypedData_Get_Struct(vb, CArray, &carray_data_type, b);
  if ( ! ca_is_face(a) || ! ca_is_face(b) ) {
    return 0;
  }
  if ( rb_obj_class(va) != rb_obj_class(vb) ) {
    return 0;
  }
  if ( a->ndim != b->ndim ) {
    return 0;
  }
  for (i = 0; i < a->ndim; i++) {
    if ( a->dim[i] != b->dim[i] ) {
      return 0;
    }
  }
  if ( ca_face_state_compatible(va, a, vb, b)
       && ( strict || ( ca_test_flag(a, CA_FLAG_FACE_ORDERABLE_STORAGE)
                        && a->bytes == b->bytes ) ) ) {
    return strict ? ca_eql_storage(ca_strip_face(a), ca_strip_face(b))
                  : ca_equal(ca_strip_face(a), ca_strip_face(b));
  }
  if ( strict ) {
    return 0;
  }
  return RTEST(rb_equal(rb_funcall(va, rb_intern("to_a"), 0),
                        rb_funcall(vb, rb_intern("to_a"), 0)));
}

/* An operand Face whose storage is not even in the order of its values
   (a CAConstString, a CACategorical) is read by its values: its strings
   (#to_string) or, for any other, its values (to_type(:object)).  Any
   other operand is returned as it is. */
static VALUE
ca_face_operand_values (VALUE operand)
{
  CArray *op;
  if ( ! RTEST(rb_obj_is_carray(operand)) ) {
    return operand;
  }
  TypedData_Get_Struct(operand, CArray, &carray_data_type, op);
  if ( ! ca_is_face(op) || op->obj_type == CA_OBJ_RECORD
       || ca_test_flag(op, CA_FLAG_FACE_ORDERABLE_STORAGE) ) {
    return operand;
  }
  if ( rb_respond_to(operand, rb_intern("to_string")) ) {
    return rb_funcall(operand, rb_intern("to_string"), 0);
  }
  return rb_funcall(operand, rb_intern("to_type"), 1, ID2SYM(ca_data_type_sym[CA_OBJECT]));
}

/* Bring `operand` into the storage space of `reference`, a Face, so the
   two can be compared, searched, counted or hashed cell by cell.  Every
   family that takes an operand against a Face goes through here; the
   family keeps its own gate on the reference (ORDERABLE, a record's own
   rules) and its own handling of a scalar operand afterwards.

   - A record reference takes records of its own data_class (stripped to
     their bytes) and plain operands as they are; any other Face operand is
     refused with TypeError.
   - A COMPARABLE reference stores its values as they are, so a plain
     operand is taken as it is, a Face whose cells are its values is
     stripped, a string or categorical Face is read by its values, and a
     Face whose cells encode its values in order (a time) is refused
     (ca_face_operand_descend).
   - A reference whose storage is not in the order of its values refuses,
     naming the conversion that gives its values.
   - A reference with to_comparable brings any operand into its own space
     (a unit, an instant), and refuses what it cannot convert.
   - Any other reference has no way to read the operand in its space, and
     refuses it.
   UNDEF is undefined in every space, so it passes as it is and the entry
   answers it as it does for a plain array. */
VALUE
ca_face_reconcile_operand (VALUE reference, VALUE operand, const char *name)
{
  CArray *ca;
  if ( operand == CA_UNDEF ) {
    return operand;
  }
  TypedData_Get_Struct(reference, CArray, &carray_data_type, ca);
  if ( ca->obj_type == CA_OBJ_RECORD ) {
    if ( RTEST(rb_obj_is_carray(operand)) ) {
      CArray *op;
      TypedData_Get_Struct(operand, CArray, &carray_data_type, op);
      if ( ca_is_face(op) ) {
        if ( op->obj_type != CA_OBJ_RECORD ) {
          rb_raise(rb_eTypeError,
                   "%s: can not take a %"PRIsVALUE" operand for a record array of "
                   "%"PRIsVALUE, name, rb_obj_class(operand),
                   rb_ca_data_class(reference));
        }
        if ( rb_ca_data_class(operand) != rb_ca_data_class(reference) ) {
          rb_raise(rb_eTypeError,
                   "%s: can not take a record array of %"PRIsVALUE
                   " for a record array of %"PRIsVALUE, name,
                   rb_ca_data_class(operand), rb_ca_data_class(reference));
        }
        return rb_ca_strip_face_value(operand);
      }
    }
    return operand;
  }
  if ( ca_test_flag(ca, CA_FLAG_FACE_COMPARABLE_STORAGE) ) {
    return ca_face_operand_descend(ca_face_operand_values(operand), name);
  }
  ca_face_require_orderable(reference, name, "compare");
  if ( rb_obj_respond_to(reference, rb_intern("to_comparable"), Qtrue) ) {
    return rb_ca_strip_face_value(rb_funcall(reference,
                                             rb_intern("to_comparable"),
                                             1, operand));
  }
  {
    const char *storage = ca_face_storage_method(reference);
    if ( storage ) {
      rb_raise(rb_eArgError,
               "%s: %"PRIsVALUE" is not comparable by storage and has no to_comparable "
               "to bring the operand into its space; compare the storage of "
               "both sides, which #%s gives",
               name, rb_obj_class(reference), storage);
    }
  }
  rb_raise(rb_eArgError,
           "%s: %"PRIsVALUE" is not comparable by storage and has no to_comparable "
           "to bring the operand into its space",
           name, rb_obj_class(reference));
  return Qnil;   /* not reached */
}

/* The reference and the operand of a comparison (an operator, count(v), a
   search, linear_section) brought into one space.  A time reference answers
   both through comparable_pair: it keeps itself when the operand sits on its
   grid, and otherwise meets the operand in the finer unit the two share,
   where to_comparable would refuse a value off its grid.  Every other
   reference keeps itself and reconciles the operand
   (ca_face_reconcile_operand).  An assignment, which has to land on the
   reference's grid, uses ca_face_reconcile_operand. */
void
ca_face_reconcile_pair (volatile VALUE *pref, volatile VALUE *poperand,
                        const char *name)
{
  static ID id_comparable_pair = 0;
  VALUE ref = *pref, operand = *poperand;
  CArray *ca;
  if ( id_comparable_pair == 0 ) {
    id_comparable_pair = rb_intern("comparable_pair");
  }
  TypedData_Get_Struct(ref, CArray, &carray_data_type, ca);
  if ( operand != CA_UNDEF
       && ca->obj_type != CA_OBJ_RECORD
       && ! ca_test_flag(ca, CA_FLAG_FACE_COMPARABLE_STORAGE)
       && ca_test_flag(ca, CA_FLAG_FACE_ORDERABLE_STORAGE)
       && rb_obj_respond_to(ref, id_comparable_pair, Qtrue) ) {
    VALUE pair = rb_funcall(ref, id_comparable_pair, 1, operand);
    *pref     = rb_ary_entry(pair, 0);
    *poperand = rb_ca_strip_face_value(rb_ary_entry(pair, 1));
    return;
  }
  *poperand = ca_face_reconcile_operand(ref, operand, name);
}

int
ca_face_state_portable (int obj_type, VALUE klass)
{
  int8_t entry;
  if ( obj_type < 0 || obj_type >= CA_OBJ_TYPE_MAX ) return 1;
  entry = ca_face_state_portable_table[obj_type];
  if ( entry >= 0 ) {
    return entry ? 1 : 0;
  }
  if ( !NIL_P(klass) && ca_face_class_has_portable_method(klass) ) {
    VALUE r = rb_funcall(klass, rb_intern("face_state_portable?"), 0);
    return RTEST(r) ? 1 : 0;
  }
  return 1;   /* default portable */
}

VALUE
ca_face_list_class (VALUE list, const char *who)
{
  long n = RARRAY_LEN(list), i;
  int any_face = 0, all_face = 1;
  VALUE face_class = Qnil, face = Qnil;
  CArray *ref = NULL;

  for ( i = 0; i < n; i++ ) {
    VALUE p = rb_ary_entry(list, i);
    CArray *ca;
    rb_check_carray_object(p);
    TypedData_Get_Struct(p, CArray, &carray_data_type, ca);
    if ( ! ca_is_face(ca) ) { all_face = 0; continue; }
    any_face = 1;
    if ( NIL_P(face_class) ) {
      face_class = rb_obj_class(p);
      face = p;
      ref = ca;
    }
    else if ( rb_obj_class(p) != face_class ) {
      all_face = 0;
    }
  }
  if ( ! any_face ) return Qnil;
  if ( ! all_face ) {
    const char *storage = ca_face_storage_method(face);
    if ( ref->obj_type == CA_OBJ_STRING ) {
      rb_raise(rb_eArgError,
               "%s: cannot mix Face and non-Face arrays, or arrays of "
               "different Face classes; convert them first to one Face "
               "class or to no Face (CArray.string(a) makes a CAString of "
               "an object array of Strings)",
               who);
    }
    if ( storage ) {
      rb_raise(rb_eArgError,
               "%s: cannot mix Face and non-Face arrays, or arrays of "
               "different Face classes; convert them first to one Face "
               "class or to no Face, or combine their storage (#%s gives "
               "the storage of a %"PRIsVALUE")",
               who, storage, rb_obj_class(face));
    }
    rb_raise(rb_eArgError,
             "%s: cannot mix Face and non-Face arrays, or arrays of "
             "different Face classes; convert them first to one Face "
             "class or to no Face",
             who);
  }
  if ( n > 1 && ! ca_face_state_portable(ref->obj_type, face_class) ) {
    rb_raise(rb_eArgError,
             "%s: %"PRIsVALUE" state is not portable across several arrays (each "
             "keeps its values in storage of its own); convert them first "
             "(%s)",
             who, face_class,
             ca_face_conversion_hint(face));
  }
  for ( i = 1; i < n; i++ ) {
    VALUE p = rb_ary_entry(list, i);
    CArray *ca;
    TypedData_Get_Struct(p, CArray, &carray_data_type, ca);
    if ( ! ca_face_state_compatible(rb_ary_entry(list, 0), ref, p, ca) ) {
      rb_raise(rb_eArgError,
               "%s: Face state mismatch (the %"PRIsVALUE" at index %ld differs from "
               "index 0)", who, face_class, i);
    }
  }
  return face_class;
}

VALUE
ca_face_strip_one (VALUE v)
{
  CArray *c;
  TypedData_Get_Struct(v, CArray, &carray_data_type, c);
  return ca_is_face(c) ? rb_ca_parent(v) : v;
}

/* CArray.face_state_portable? — class method on CArray.  Subclasses
   (Face classes) override by defining their own `def self.face_state_portable?`.
   This default returns true (= 1) for non-Face CArray classes; the actual
   per-Face decision goes through ca_face_state_portable from C callers. */
static VALUE
rb_ca_s_face_state_portable_p (VALUE klass)
{
  return Qtrue;
}

/* ca.orderable_storage? -- whether ca's storage holds its values, in
   their order, so that a lookup may compare the storage: true for an array
   that is not a Face and for a Face that declares
   CA_FLAG_FACE_ORDERABLE_STORAGE, false for a Face whose cells encode the
   value (a const string's ranges, a categorical's codes). */
static VALUE
rb_ca_orderable_storage_p (VALUE self)
{
  CArray *ca;
  GetCArray(self, ca);
  if ( ! ca_is_face(ca) ) return Qtrue;
  return ca_test_flag(ca, CA_FLAG_FACE_ORDERABLE_STORAGE) ? Qtrue : Qfalse;
}

/* ca.comparable_storage? -- whether ca's storage holds its values as
   they are, so that a plain operand may be compared with the storage: true
   for an array that is not a Face and for a Face that declares
   CA_FLAG_FACE_COMPARABLE_STORAGE. */
static VALUE
rb_ca_comparable_storage_p (VALUE self)
{
  CArray *ca;
  GetCArray(self, ca);
  if ( ! ca_is_face(ca) ) return Qtrue;
  return ca_test_flag(ca, CA_FLAG_FACE_COMPARABLE_STORAGE) ? Qtrue : Qfalse;
}

/* ca.face_storage -- the storage under a Face (ca itself when it is not
   a Face). */
static VALUE
rb_ca_face_storage (VALUE self)
{
  return rb_ca_strip_face_value(self);
}

/* ca.reconcile_operand(operand, name) -- operand brought into ca's
   storage space by the rule every operand family follows
   (ca_face_reconcile_operand for a Face, ca_face_operand_descend for an
   array that is not one).  For the families written in Ruby. */
static VALUE
rb_ca_reconcile_operand (VALUE self, VALUE operand, VALUE rname)
{
  CArray *ca;
  const char *name = StringValueCStr(rname);
  GetCArray(self, ca);
  if ( ca_is_face(ca) ) {
    return ca_face_reconcile_operand(self, operand, name);
  }
  return ca_face_operand_descend(operand, name);
}

/* CArray#face_lift(face_parent) — Ruby surface for ca_face_lift.
   Used by CArray.stack to re-wrap a raw CAStack with the homogeneous
   Face class carried by face_parent (typically list[0] after the
   promote_list pass).  Delegates the data_type rewrite and optional
   copy_state callback to ca_face_lift. */
static VALUE
rb_ca_face_lift_method (VALUE self, VALUE face_parent)
{
  CArray *fp, *vc, *storage;
  if ( ! rb_obj_is_kind_of(face_parent, rb_cCArray) ) {
    rb_raise(rb_eArgError, "face_lift: face_parent must be a CArray");
  }
  TypedData_Get_Struct(face_parent, CArray, &carray_data_type, fp);
  if ( ! ca_is_face(fp) ) {
    rb_raise(rb_eArgError, "face_lift: face_parent must be a Face instance");
  }
  rb_check_carray_object(self);
  TypedData_Get_Struct(self, CArray, &carray_data_type, vc);
  /* A Face of the same class is already lifted (see ca_face_lift). */
  if ( ca_is_face(vc) && rb_obj_class(self) == rb_obj_class(face_parent) ) {
    return self;
  }
  storage = ca_strip_face(fp);
  /* A Face reads the cells under it as its own, so they must be held in
     its surface type or its storage type.  A Face receiver is held in its
     surface type, and is checked the same way. */
  if ( ! ( vc->data_type == fp->data_type && vc->bytes == fp->bytes )
       && ! ( vc->data_type == storage->data_type
              && vc->bytes == storage->bytes ) ) {
    rb_raise(rb_eArgError,
             "face_lift: a %"PRIsVALUE" holds its cells as %s, not as %s",
             rb_obj_class(face_parent), ca_type_name[storage->data_type],
             ca_type_name[vc->data_type]);
  }
  return ca_face_lift(self, face_parent);
}

/* ca_face_reconcile_comparison(pself, pother) — Face gate for the element-
 * wise comparison operators (< <= > >=, eq, ne; <=> composes from > and <).
 * Mirrors the search query gate (docs/authoring/FaceOrderingSearch.md): when the LHS
 * is a Face over NUMERIC storage, memcmp on the surface fixlen bytes would
 * mis-order the storage, so descend to storage (ORDERABLE licenses that the
 * numeric order equals the surface order) and reconcile the RHS:
 *
 *   the RHS goes through ca_face_reconcile_operand: a COMPARABLE self takes
 *   a plain RHS or a COMPARABLE Face, a self with to_comparable brings any
 *   RHS into its space, and anything else is refused.
 *
 * A Face over FIXLEN storage (CARecord / string faces) keeps its Face:
 * memcmp on its bytes is already the correct order/equality, same as a plain
 * fixlen array; only the RHS is reconciled.  Both operands are rebound via
 * *pself / *pother.
 * No-op when self is not a Face. */
void
ca_face_reconcile_comparison (volatile VALUE *pself, volatile VALUE *pother)
{
  VALUE self = *pself, other = *pother;
  CArray *sc, *storage;

  if ( ! rb_obj_is_kind_of(self, rb_cCArray) ) {
    return;
  }
  TypedData_Get_Struct(self, CArray, &carray_data_type, sc);
  if ( ! ca_is_face(sc) ) {
    return;
  }

  /* Two string arrays of different kinds (CAString, CAFixlenString,
     CAConstString) or of different cell widths hold their strings in
     different storage: the padded bytes of one are not the bytes of the
     other.  They are compared by their strings. */
  if ( RTEST(rb_obj_is_carray(other)) ) {
    static ID id_to_string = 0;
    CArray *oc;
    if ( id_to_string == 0 ) id_to_string = rb_intern("to_string");
    TypedData_Get_Struct(other, CArray, &carray_data_type, oc);
    if ( ca_is_face(oc) && rb_respond_to(self, id_to_string)
         && rb_respond_to(other, id_to_string)
         && ( rb_obj_class(self) != rb_obj_class(other)
              || sc->bytes != oc->bytes ) ) {
      *pself  = rb_ca_strip_face_value(rb_funcall(self, id_to_string, 0));
      *pother = rb_ca_strip_face_value(rb_funcall(other, id_to_string, 0));
      return;
    }
  }

  storage = ca_strip_face(sc);
  if ( storage->data_type == CA_FIXLEN ) {
    /* genuine fixlen semantics: memcmp is the correct comparison, so self
       keeps its Face (same result as a plain fixlen array) and only the
       operand is brought to bytes of the same meaning. */
    *pother = ca_face_reconcile_operand(self, other, "comparison");
    return;
  }

  ca_face_require_orderable(self, "comparison", "compare");

  {
    /* A Ruby Array is a list of values (to_comparable reads it cell by
       cell), not one value, so it keeps the length it was given. */
    int other_was_scalar = ! RTEST(rb_obj_is_carray(other))
                           && ! RB_TYPE_P(other, T_ARRAY);
    volatile VALUE ref = self, op = other;
    ca_face_reconcile_pair(&ref, &op, "comparison");
    /* The reconcile lifts a scalar operand to a length-1 array; unwrap it
       so the comparison stays array-vs-scalar instead of a shape check
       against [1] (which only a 1-D reference would pass). */
    if ( other_was_scalar && RTEST(rb_obj_is_carray(op)) ) {
      op = rb_ca_fetch_addr(op, 0);
    }
    *pself  = rb_ca_strip_face_value(ref);
    *pother = op;
  }
}

/* CArray#parent.  A Face's parent, the array its values are stored in, is
   handed out as a read-only view: a write through it would change the
   Face's values without the Face's conversion (a tick count stored into a
   time, bytes into a record).  The storage is written through the Face's
   own named methods (CATime#ticks), which take it with face_storage.  A
   Face is told by its flag, so a Face written in Ruby (a CAObject with
   face: true) is handed the same view as a subclass of CAFace.  Any other
   array gets its parent itself. */
VALUE
rb_ca_parent_method (VALUE self)
{
  volatile VALUE st = rb_ca_parent(self), view;
  CArray *ca, *cs, *cv;
  if ( NIL_P(st) ) {
    return st;
  }
  TypedData_Get_Struct(self, CArray, &carray_data_type, ca);
  if ( ! ca_is_face(ca) ) {
    return st;
  }
  TypedData_Get_Struct(st, CArray, &carray_data_type, cs);
  view = rb_ca_refer_new(st, cs->data_type, cs->ndim, cs->dim, cs->bytes, 0);
  TypedData_Get_Struct(view, CArray, &carray_data_type, cv);
  ca_set_flag(cv, CA_FLAG_READ_ONLY);
  return view;
}

void
Init_ca_face (void)
{
  int i;

  /* CAREFUL: rb_cCAView must already exist (defined in ruby_carray.c
     ahead of this Init) — CAFace inherits from it. */
  rb_cCAFace = rb_define_class("CAFace", rb_cCAView);
  rb_define_alloc_func(rb_cCAFace, rb_ca_face_s_allocate_forbidden);

  /* Initialise the portable table to -1 for every slot so dispatch
     can distinguish "explicitly registered 0" (CAConstString) from
     "never registered" (falls through to the Ruby default). */
  for ( i = 0; i < CA_OBJ_TYPE_MAX; i++ ) {
    ca_face_state_portable_table[i] = -1;
  }

  rb_define_private_method(rb_cCArray, "face_state_compatible?",
                   rb_ca_face_state_compatible_p, 1);
  rb_define_private_method(rb_singleton_class(rb_cCArray), "face_state_portable?",
                             rb_ca_s_face_state_portable_p, 0);
  rb_define_private_method(rb_cCArray, "face_lift", rb_ca_face_lift_method, 1);
  rb_define_private_method(rb_cCArray, "orderable_storage?",
                           rb_ca_orderable_storage_p, 0);
  rb_define_private_method(rb_cCArray, "comparable_storage?",
                           rb_ca_comparable_storage_p, 0);
  rb_define_private_method(rb_cCArray, "face_storage",
                           rb_ca_face_storage, 0);
  rb_define_private_method(rb_cCArray, "reconcile_operand",
                           rb_ca_reconcile_operand, 2);
  rb_define_private_method(rb_cCArray, "face_storage_method",
                           rb_ca_face_storage_method, 0);
}
