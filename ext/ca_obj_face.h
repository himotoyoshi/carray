/* ---------------------------------------------------------------------------

  ca_obj_face.h -- the Face authoring surface

  A Face is a "mask of a semantic type": an identity layered on a storage
  type such as int64, with no value conversion.  An extension that defines
  its own Face includes this header itself, after carray.h; carray.h does
  not include it.

  For extensions, and fixed for the rest of 3.x:
    - the operation-table slots ca_face_attach / sync / detach / fill_* /
      xfer_*, which forward to the parent
    - the lift and strip parts: CA_FACE_LIFT_IF_FACE, ca_face_lift,
      ca_strip_face, rb_ca_strip_face_value
    - the hooks a Face registers (ca_face_register_storage_to_element /
      _element_to_storage / _state_compatible / _state_portable, with their
      *_fn types), and CA_FACE_STORAGE_TO_ELEMENT_IF_FACE with what it
      expands to
    - the ordering and search gate parts ca_face_require_orderable,
      ca_face_orders_by_itself, ca_face_refuse_order and
      ca_face_reconcile_operand
  The Face parts that are carray's own are declared in carray_internal.h,
  which is not installed.

--------------------------------------------------------------------------- */

#ifndef CA_OBJ_FACE_H
#define CA_OBJ_FACE_H

#include "carray.h"

/* -- shared op helpers (= thin-forward to parent, alias-based) --
   Face is data-layout identical to parent (= storage type / bytes /
   strides / dim all match), so:
     - attach: parent attach; ptr aliases parent->ptr (= no xmalloc needed)
     - sync:   parent sync (= alias path, no copy back needed; propagates
               via parent)
     - detach: release ptr alias, parent detach
     - xfer_*: delegate to parent's xfer_* (= identical shape / index space)
     - fill_data / fill_*: delegate to parent (= identical storage bytes,
       and the identity layout makes the parent's addresses ours)

   Subclasses may override as needed (= default policy, not an invariant;
   does not preclude a future transform Face). */

void ca_face_attach     (void *ap);
void ca_face_sync       (void *ap);
void ca_face_detach     (void *ap);
void ca_face_fill_data  (void *ap, void *ptr);
void ca_face_fill_addrs (void *ap, ca_size_t n, ca_size_t *addrs, void *ptr);
void ca_face_fill_stride(void *ap, ca_size_t base, int8_t ndim,
                                 ca_size_t *counts, ca_size_t *steps, void *ptr);
void ca_face_xfer_index (void *ap, ca_size_t *idx,
                                 void *data, int dir);
void ca_face_xfer_addrs (void *ap, ca_size_t n, ca_size_t *addrs,
                                 void *data, int dir);
void ca_face_xfer_stride(void *ap, ca_size_t *starts, ca_size_t *counts,
                                 ca_size_t *strides, void *data, int dir);
void ca_face_xfer_all   (void *ap, void *data, int dir);

/* -- lift / strip helpers -- */

/* At the tail of view-creating methods, `if the receiver is a Face, wrap
   the result as a Face`.  Reached through CA_FACE_LIFT_IF_FACE, which
   each view-creating method deploys at its return path. */
VALUE   ca_face_lift (VALUE view, VALUE face_parent);

/* Follow the Face flag down to the first non-Face parent, for code that
   must talk to the storage (store, mask, MemoryView export).  The kernel
   iterator strips Faces at entry with its own loop, which also strips
   lazy markers. */
CArray *ca_strip_face (CArray *src);

/* VALUE-level counterpart: walks the Face parent ivar chain to the root
   storage VALUE.  Used at ordering / search dispatcher entry so both the
   switch (src->data_type) and downstream rb_ca_template* calls see the
   root storage, not the Face surface. */
VALUE   rb_ca_strip_face_value (VALUE v);

/* -- Convenience macro for view-creating method deployment --
   Insert at the tail of each view-creating Ruby method (= rb_ca_transpose
   / rb_ca_reshape / etc.) just before return. `ca` is self's CArray *,
   `obj` is the view result, `self` is the calling VALUE. Achieves Face
   transparency in a single C-level line, subclass-agnostic. */
#define CA_FACE_LIFT_IF_FACE(obj, self, ca) do {                  \
  if ( ca_is_face(ca) && rb_obj_is_kind_of((obj), rb_cCArray) ) { \
    (obj) = ca_face_lift((obj), (self));                          \
  }                                                               \
} while (0)

/* -- Scalar fetch decode hook (storage -> surface) --
   On the scalar-return path (= tail of rb_ca_fetch_index /
   rb_ca_fetch_addr), if a Face-derived subclass defines a
   `storage_to_element(raw_value)` Ruby callback, invoke it.  This is a
   decode (copy the storage value out and construct a new value object),
   not a wrap (a zero-copy lens over live memory).  Its write-direction
   counterpart is `element_to_storage` (below).

   Use cases:
     - `dt[i]` for CATime / CATimedelta → Scalar decode
     - `ca[i,j,k]` for user-implemented CAObject Face → custom Scalar return
     - Removes the need for Ruby overrides (= alias_method :[] etc.),
       subclass-agnostic

   Guards:
     - ca_is_face(ca): no-op for non-Face
     - !is_a?(CArray): CArray results go through the lift path
       (= CA_FACE_LIFT_IF_FACE)
     - !UNDEF: don't decode the masked-element sentinel
     - respond_to?(:storage_to_element): activates once the subclass adopts
       the convention */
/* Face-local C-level dispatch table for storage_to_element, separate
   from the global ca_operation_function_t (no API change to existing
   subsystems). A Face subclass that wants the per-cell scalar fetch hot
   path to skip rb_funcall registers its C function via
   ca_face_register_storage_to_element(obj_type, fn) at Init time.
   Unregistered obj_types (= external gem Faces that only define the Ruby
   method) fall through to the rb_funcall branch.  The Ruby
   `storage_to_element` method is still defined as a regular method so
   user-facing Ruby code may call it directly. */
typedef VALUE (*ca_face_storage_to_element_fn)(VALUE self, VALUE raw);

extern ca_face_storage_to_element_fn ca_face_storage_to_element_table[];

void ca_face_register_storage_to_element (int16_t obj_type,
                                         ca_face_storage_to_element_fn fn);

/* -- Scalar store encode hook (surface -> storage), mirror of the decode --
   The write-direction counterpart of storage_to_element.  Given a surface
   value object (a Scalar / Time / DateTime), a Face-owned function returns
   a storage-domain value (for datetime/timedelta: an Integer in self's
   unit) that the storage cast in rb_ca_obj2ptr can consume directly.  A
   Face that needs no conversion (surface == storage) simply does not
   register.  Faces may either register a C fast-path function here or
   define the Ruby method `element_to_storage`; the C table is consulted
   first, then the Ruby fallback. */
typedef VALUE (*ca_face_element_to_storage_fn)(VALUE self, VALUE surface);

void ca_face_register_element_to_storage (int16_t obj_type,
                                         ca_face_element_to_storage_fn fn);

/* -- Face state homogeneity check (what multi-Face operations such as
   CAStack lift ask) --
   Per-obj_type C hook returning 1 if `a` and `b` (= both Face instances of
   the same obj_type) have compatible state (= same struct tail fields).
   carray calls it only with two Faces of the same obj_type. */
typedef int (*ca_face_state_compatible_fn)(CArray *a, CArray *b);

void ca_face_register_state_compatible (int16_t obj_type,
                                        ca_face_state_compatible_fn fn);

/* -- Face state portability (= class-level predicate) --
   Whether a Face class's state can be "moved" from one parent to
   another -- i.e., whether list[0]'s state can stand in for the result
   when a multi-parent operation (CAStack lift, compose family Face
   preservation, etc.) is performed.

   - portable = 1: state is metadata-only (= CATime unit, CACircular
     @range), can be carried to the lifted view via ca_face_lift.
   - portable = 0: state holds per-parent storage tied to the specific
     parent (= CAConstString buffer); cannot be exchanged across parents.
     Multi-parent operations must reject.

   Default for unregistered obj_types is 1 (= safe for the common case of
   metadata-only Faces, including Ruby-implemented Faces that don't reach
   a C Init).  Faces whose state holds per-parent storage MUST explicitly
   register 0 (= CAConstString). */
void ca_face_register_state_portable (int16_t obj_type, int portable);

/* Refuse to order (verb "order") or count by value (verb "count") a Face
   whose storage does not hold its values in order, naming the conversion. */
NORETURN(void ca_face_refuse_order (const char *name, VALUE face,
                                    const char *verb));

/* The gate of every family that orders, compares, searches or hashes a Face
   reference: returns when the Face is ORDERABLE_STORAGE, refuses otherwise
   (ca_face_refuse_order).  Call this rather than testing the flag. */
void ca_face_require_orderable (VALUE face, const char *name,
                                const char *verb);

/* Whether a Face is not ORDERABLE and answers #order itself (CAConstString,
   CARecord), so a family that orders by a key takes that order instead of
   the storage. */
int  ca_face_orders_by_itself (VALUE face);

/* Bring an operand into the storage space of a Face reference (a record's
   own data_class, a COMPARABLE Face's plain values, or the reference's
   to_comparable), refusing what the reference cannot read.  See
   ca_obj_face.c. */
VALUE ca_face_reconcile_operand (VALUE reference, VALUE operand,
                                 const char *name);

/* The storage value of a cell read through a Face.  A gated (CA_FIXLEN)
   surface over a numeric storage delivers the cell as its bytes; they are
   read back as the storage data_type (a boolean as true / false).  A
   fixlen or object storage, and anything not a String, comes back as it
   came.  This is what a Ruby storage_to_element receives, and the element
   of a Face that defines none.  A C function registered for the obj_type
   receives the cell as it was read, the bytes under a gated surface. */
VALUE ca_face_storage_value (CArray *ca, VALUE raw);

#define CA_FACE_STORAGE_TO_ELEMENT_IF_FACE(obj, self, ca) do {                \
  if ( ca_is_face(ca) && (obj) != CA_UNDEF && (obj) != Qnil                  \
       && ! rb_obj_is_kind_of((obj), rb_cCArray) ) {                         \
    ca_face_storage_to_element_fn _decode_fn = ca_face_storage_to_element_table[(ca)->obj_type]; \
    if ( _decode_fn != NULL ) {                                              \
      (obj) = _decode_fn((self), (obj));                                     \
    }                                                                        \
    else {                                                                   \
      static ID _id_storage_to_element = 0;                                   \
      (obj) = ca_face_storage_value((ca), (obj));                            \
      if ( _id_storage_to_element == 0 ) _id_storage_to_element = rb_intern("storage_to_element"); \
      if ( rb_obj_respond_to((self), _id_storage_to_element, Qtrue) ) {                  \
        (obj) = rb_funcall((self), _id_storage_to_element, 1, (obj));         \
      }                                                                      \
    }                                                                        \
  }                                                                          \
} while (0)

#endif /* CA_OBJ_FACE_H */
