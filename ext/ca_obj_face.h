/* ---------------------------------------------------------------------------

  ca_obj_face.h

  Face mechanism — shared op helper signatures + lift/strip entry points.

  This header provides signatures for (1) shared op helpers (= thin-forward
  for storage ops, alias-based since Face is data-layout identical to
  parent), (2) `rb_ca_face_template` (struct duplicate + parent swap),
  (3) `ca_face_lift` (= wrap hook at the tail of user-facing access
  methods), (4) `ca_strip_face` (= Face-stripping helper for code that
  must see the storage).

  A Face is a "mask of a semantic type" (= identity layered on a storage
  type such as int64, with no value conversion), sibling to CAFake which
  was a "mask of data_type conversion".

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

/* Struct duplicate + parent + shape swap.  The primitive under
   ca_face_lift; also called directly where a result is re-wrapped under
   a Face without going through a view (partition, generated reduce). */
VALUE   rb_ca_face_template (VALUE original_face, CArray *new_parent,
                              ca_size_t *new_dim);

/* At the tail of view-creating methods, `if the receiver is a Face, wrap
   the result as a Face`.  Reached through CA_FACE_LIFT_IF_FACE, which
   each view-creating method deploys at its return path. */
VALUE   ca_face_lift (VALUE view, VALUE face_parent);

/* Lift a fresh array `result` (one a reduction, a scan or a partition built
   from the Face's storage) into the Face `face`: the same Face class over
   `result`, carrying the subclass tail, `result`'s mask and the state
   copy_state carries.  `result` stays reachable through the new Face. */
VALUE   ca_face_relift_entity (VALUE face, VALUE result);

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

/* Face gate for the element-wise comparison operators (< <= > >=, eq, ne).
   When self is a Face over numeric storage, descends both operands to
   storage (ORDERABLE required) and reconciles a Face RHS via to_comparable;
   a fixlen-storage Face or a non-Face self is left untouched.  Called from
   rb_ca_call_bincmp.  See ca_obj_face.c for the full contract. */
void    ca_face_reconcile_comparison (volatile VALUE *pself,
                                      volatile VALUE *pother);

/* CAFace abstract base class init (rev11 2026-06-10).
   Called from ruby_carray.c's Init after rb_cCAView is defined, before
   CATime / CATimedelta Init. */
void Init_ca_face (void);

/* -- R.5: composite Face data_class universal dispatch --
   Extern for direct C access from `rb_ca_data_class` (carray_attribute.c)
   into the CARecord tail. CA_OBJ_RECORD identifies the obj_type (assigned
   at runtime by ca_install_obj_type). To add a future composite Face,
   follow the same pattern: add an extern here and one line of case in the
   switch in carray_attribute.c. */
extern int8_t CA_OBJ_RECORD;
VALUE   rb_ca_record_get_data_class (CArray *ca);

/* CA_OBJ_STRING identifies CAString, read by the store path
   (carray_access.c) to send an array source through the write hook. */
extern int8_t CA_OBJ_STRING;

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

/* -- wrapper lift (Face or CALazyMarker) --

   A Face and a CALazyMarker are both storage-identical wrappers: they add
   an interpretation over their parent's bytes without changing them.  Both
   want the same invariant at a view-creating method -- the wrapper stays on
   top, and the view is built against what the wrapper wraps.  For a Face
   that keeps `dt.shift(1)` a CATime; for a marker it keeps a fuse block's
   expression lazy instead of dropping out of the chain.

   The flag test comes first and covers both bits in one mask, so an
   ordinary array leaves through a single AND.  That matters: `[]` is the
   hottest method this is deployed on.

   NOT interchangeable with CA_FACE_LIFT_IF_FACE.  Face is lifted at ~24
   sites, including ones a marker must not follow it through -- `copy` owns
   its data, `sort` reorders values, `value` and `strip_mask` change what
   the mask means.  Deploy this only where the result is a view whose shape
   was fixed at construction and which only moves positions. */
#define CA_WRAPPER_LIFT(obj, self, ca) do {                          \
  if ( ca_test_flag((ca), CA_FLAG_IS_FACE | CA_FLAG_IS_LAZY_MARKER)  \
       && rb_obj_is_kind_of((obj), rb_cCArray) ) {                   \
    (obj) = ca_wrapper_lift((obj), (self), (ca));                    \
  }                                                                  \
} while (0)

VALUE ca_wrapper_lift (VALUE view, VALUE wrapper, void *wrapper_ca);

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

void ca_face_register_storage_to_element (int obj_type,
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

extern ca_face_element_to_storage_fn ca_face_element_to_storage_table[];

void ca_face_register_element_to_storage (int obj_type,
                                         ca_face_element_to_storage_fn fn);

/* Single source of truth for the surface -> storage-domain conversion.
   Returns `obj` unchanged when `ca` is not a Face or when no hook is
   registered / defined (so a bare Integer / String passes through to the
   existing storage cast).  Otherwise returns the storage-domain value the
   Face produced.  Called from rb_ca_obj2ptr (single-cell / fill / masked /
   range stores) and from the Array-of-scalars bulk store branch. */
VALUE ca_face_element_to_storage (VALUE self, CArray *ca, VALUE obj);

/* -- F.S0: Face state homogeneity check (= prerequisite for multi-Face APIs
   such as CAStack lift) --
   Per-obj_type C hook returning 1 if `a` and `b` (= both Face instances of
   the same obj_type) have compatible state (= same struct tail fields).
   Caller of `ca_face_state_compatible` guarantees both args are Face and
   have identical obj_type. */
typedef int (*ca_face_state_compatible_fn)(CArray *a, CArray *b);

extern ca_face_state_compatible_fn ca_face_state_compatible_table[];

void ca_face_register_state_compatible (int obj_type,
                                        ca_face_state_compatible_fn fn);

/* Dispatch order:
     1. C hook registered for a->obj_type → call hook, return its result
     2. Else if the Ruby class of `va` defines `face_state_compatible?`
        on a Face subclass (= overrides CArray's default) → invoke with
        `vb`, return RTEST of result
     3. Else → 1 (= default compatible, class identity only)
   Caller must pre-check a->obj_type == b->obj_type. `va` / `vb` are
   the Ruby VALUEs of the same instances (used only for the Ruby fallback
   path). */
int ca_face_state_compatible (VALUE va, CArray *a, VALUE vb, CArray *b);

/* -- F.S1: Face state portability (= class-level predicate) --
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
extern int8_t ca_face_state_portable_table[];

void ca_face_register_state_portable (int obj_type, int portable);

/* Dispatch:
     1. C table entry registered for obj_type → return that value
     2. Else if the Ruby class `klass` defines a singleton method
        `face_state_portable?` (= subclass owns it) → invoke and RTEST
     3. Else → 1 (= default portable)
   `klass` is the Ruby class of the Face instance (used for the Ruby
   fallback path).  Pass Qnil when the class is unknown / unavailable
   (= falls through to default). */
int ca_face_state_portable (int obj_type, VALUE klass);

/* Check a list of arrays about to be combined into one (CAStack, CAMeld,
   promote_list).  Returns the Face class every element shares, or Qnil
   when none of them is a Face; the combined array is then lifted into
   that class.  Raises ArgumentError for a mix of Face and non-Face arrays
   or of two Face classes, for two or more of a Face whose state is not
   portable, and for elements whose state differs from the first one's.
   `who` names the caller at the head of the message. */
VALUE ca_face_list_class (VALUE list, const char *who);

/* A Face array's storage-side parent, one level down; any other array
   as it is. */
VALUE ca_face_strip_one (VALUE v);

/* CArray#parent: for a Face, a read-only view of its storage; for any other
   array, its parent as it is. */
VALUE rb_ca_parent_method (VALUE self);

/* Bring a Face *operand* into the reference's storage space, or refuse.

   The gate asks `fz_face_descend`'s question -- "is your storage your
   surface?" -- of the receiver, and for a long time asked nothing at all of
   the operand: a COMPARABLE receiver stripped any Face handed to it, and got
   back that Face's encoding rather than its values.  Where the two encodings
   happened to be the same width the comparison then answered, wrongly and
   silently.  Call this instead of stripping an operand by hand.

   A Face passes only if it declares COMPARABLE_STORAGE, i.e. its storage
   cells *are* the values it shows.  Anything else -- a byte range, a code, a
   tick -- is refused rather than compared as bytes.  Non-Face operands are
   returned untouched.  `name` opens the message. */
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

/* The conversion a refusal of a Face whose cells encode its values points
   at (#to_string for a string Face, to_type(:object) for any other). */
const char *ca_face_conversion_hint (VALUE face);

/* The method that gives the storage under a Face (#ticks, #codes), or NULL
   when the Face has none of those. */
const char *ca_face_storage_method (VALUE face);

/* Raise eclass naming a Face that does not define the numeric operation
   `name`; returns when self is not a Face.  See ca_obj_face.c. */
void ca_face_refuse_numeric (VALUE self, const char *name, VALUE eclass);

VALUE ca_face_operand_descend (VALUE operand, const char *name);

/* Bring an operand into the storage space of a Face reference (a record's
   own data_class, a COMPARABLE Face's plain values, or the reference's
   to_comparable), refusing what the reference cannot read.  See
   ca_obj_face.c. */
VALUE ca_face_reconcile_operand (VALUE reference, VALUE operand,
                                 const char *name);

/* `==` (strict = 0) / `eql?` (strict = 1) when an operand is a Face other
   than a record array.  See ca_obj_face.c. */
int ca_face_equal (VALUE va, VALUE vb, int strict);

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
