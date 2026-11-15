# 09 Faces

> **Status: draft.** Written through once; not yet re-verified against a live
> build. See [README](README.md) for conventions.

## Why this sits next to the view catalog (Part II)

A Face is not a separate subsystem — it is **a kind of view / obj_type**: an
extended data type that wraps a numeric (or fixlen) array and reinterprets it
*semantically* without touching the bytes. It cannot be explained apart from the
view machinery (obj_type dispatch, the class hierarchy, attach), so it belongs
right after the [view catalog](08_view_catalog.md). Read it once the view
chapters are comfortable. This chapter is the implementation-side front
door for Faces.

## What a Face is

A Face is a view that gives raw storage a *meaning*: a calendar timestamp
(`CATime`), a duration (`CATimedelta`), a struct record (`CARecord`), or a
user-defined type. It satisfies three properties:

1. **Storage transparency.** The view's buffer *is* the parent's buffer, byte for
   byte. No element conversion happens at the storage layer:
   `face.bytes == face.parent.bytes`, and `face[i]` at the C level reads the same
   bytes as `face.parent[i]`. (A Face may present a *surface* data_type different
   from its *storage* data_type — see below — but the bytes are unchanged.)
2. **Identity carry.** The view has its own Ruby class, and that class survives
   every view-creating operation:
   `dt.transpose.reshape(...).flip[2..5].class == CATime`.
3. **Top-of-chain placement.** A Face is always the *outermost* view. Slicing or
   transposing a Face is rewritten so the Face stays on top —
   `CATime[CABlock[int64_entity]]`, never the other way round. The invariant
   `face.parent.data_type == storage` holds across the whole chain.

This is the implementation root of the project value "a Face can be authored
outside the core and just work" ([ch. 1](01_architecture_overview.md), runtime
obj_type install): a Face is class-independent machinery keyed off a flag, so an
external gem can add a semantic type without changing core.

## The flag is the gate; CAFace is organisation

The single source of truth for "is this a Face?" is the **`CA_FLAG_IS_FACE`** bit
in `ca->flags`, not the class:

```c
#define CA_FLAG_IS_FACE  128

#define ca_is_face(ca)   ca_test_flag((ca), CA_FLAG_IS_FACE)
        /* The single source of truth for "is this a Face?"  Not class. */
```

Every Face-aware path — the lift hook, the strip helper, the kernel-iterator
entry — reads the flag. The abstract `CAFace` class exists only for *inheritance
organisation* (C-level Face subclasses derive from it) and as a hook point; it is
not what makes something a Face. The Ruby-side test is `ca.face?`.

## The substrate

The machinery lives in `ext/ca_obj_face.{c,h}`. It is dominated by **thin
forwarders to the parent**: because storage is transparent, a Face's transfer
*is* its parent's transfer, which is why authoring a Face needs essentially no
storage code.

### Strip and re-lift

```c
CArray *ca_strip_face   (CArray *ca);
        /* Peel Face layers off the top of the chain so an internal
           pipeline (kernel iterator, math kernel) talks to the
           underlying storage. Returns the underlying CArray (= ca
           unchanged when ca is not a Face). Idempotent. */

VALUE   rb_ca_strip_face_value (VALUE v);
        /* The same walk over VALUEs: the storage array under a Face,
           or v itself when it is not a Face. */

VALUE   ca_face_lift    (VALUE storage_result, VALUE original_face);
        /* Wrap the result of a view-creating method so the Face
           stays on top of the chain (property 3 — "outermost"). */

#define CA_FACE_LIFT_IF_FACE(obj, self, ca)
        /* Calls ca_face_lift when the receiver ca is a Face and obj is
           a CArray.  An extension's view-making method puts it
           immediately before its return. */
```

The kernel author never sees a Face: it is stripped on entry (`ca_strip_face`)
and re-lifted on the result (`ca_face_lift`).

### The op-table forwarders

A Face's op table is populated mostly with these parent-forwarding slots:

```c
void  ca_face_attach     (void *ca);   /* ca_attach(ca->parent) + alias */
void  ca_face_sync       (void *ca);   /* ca_sync(ca->parent) */
void  ca_face_detach     (void *ca);   /* ca_detach(ca->parent) */
void  ca_face_fill_data  (void *ca, void *val);
void  ca_face_fill_addrs (void *ca, ca_size_t n, ca_size_t *addrs, void *val);
void  ca_face_fill_stride(void *ca, ca_size_t base, int8_t ndim,
                          ca_size_t *counts, ca_size_t *steps, void *val);
void  ca_face_xfer_index (void *ca, ca_size_t *idx, void *data, int dir);
void  ca_face_xfer_addrs (void *ca, ca_size_t n, ca_size_t *addrs,
                          void *data, int dir);
void  ca_face_xfer_stride(void *ca, ca_size_t *starts, ca_size_t *counts,
                          ca_size_t *strides, void *data, int dir);
void  ca_face_xfer_all   (void *ca, void *data, int dir);
```

The remaining slots — `free_object`, `clone`, `allocate`, `create_mask` and the
pool slots — are the Face's own. An extension writes them with public names:
`allocate` attaches the parent and aliases `parent->ptr`, and `create_mask` calls
`ca_create_mask(ca->parent)` and makes the Face's mask with
`ca_refer_new(ca->parent->mask, CA_BOOLEAN, ca->ndim, ca->dim, 0, 0)`, a view of
the parent's mask. carray's own Faces put the generic view slot
`ca_view_func_create_mask` there, which does the same and is declared only
inside carray.

### The element and state hooks

A Face registers its per-cell conversions and its state answers from `Init_`,
keyed by its obj_type:

```c
typedef VALUE (*ca_face_storage_to_element_fn)(VALUE self, VALUE raw);
typedef VALUE (*ca_face_element_to_storage_fn)(VALUE self, VALUE surface);
typedef int   (*ca_face_state_compatible_fn)(CArray *a, CArray *b);

void ca_face_register_storage_to_element (int16_t obj_type,
                                          ca_face_storage_to_element_fn fn);
void ca_face_register_element_to_storage (int16_t obj_type,
                                          ca_face_element_to_storage_fn fn);
void ca_face_register_state_compatible   (int16_t obj_type,
                                          ca_face_state_compatible_fn fn);
void ca_face_register_state_portable     (int16_t obj_type, int portable);
```

The read hook turns one cell into the surface value; under a `CA_FIXLEN` surface
a registered C function receives the cell as a `String` of its storage bytes,
and a Ruby `storage_to_element` receives the storage value (an Integer for an
integer storage). The write hook turns a
surface value into a storage-domain value that the storage cast stores. A Face
that registers no C function may define the Ruby methods `storage_to_element` /
`element_to_storage` instead. The state hooks are described below.

`CA_FACE_STORAGE_TO_ELEMENT_IF_FACE(obj, self, ca)` is the return-path macro for a
method that hands back one cell of a Face as a Ruby value: it applies the read
hook. It expands to the hook table (`ca_face_storage_to_element_table`) and to
`ca_face_storage_value`, which are declared only so that the macro compiles; an
author fills the table through `ca_face_register_storage_to_element` and does not
touch either directly.

### Identity carry: where `face_template` is used

Every view-creating method on a CArray (`reshape`, `transpose`, `flip`, `[]`
slice, …) ends with a `ca_face_lift` when the original was a Face. The lift
internally calls `rb_ca_face_template` (carray's own, not declared to an
extension) to build the new Face instance from the original, replacing its
storage parent and its shape — and that is the one place in core that
raw-copies a CArray struct, hence the load-bearing **`_pool` reset invariant** ([ch. 3](03_memory_management.md), "the reset
invariant").

## Surface vs storage data_type (the FIXLEN gate)

A Face keeps its parent's *storage* data_type (e.g. `int64` for a CATime) but
may declare a different *surface* data_type. The important case: a **NonNumeric
Face declares surface `CA_FIXLEN`** to **gate mkkernel numeric dispatch**:

```c
ca->data_type = CA_FIXLEN;          /* surface: numeric kernels decline */
ca->parent->data_type = CA_INT64;   /* storage: int64 ticks */
ca->bytes = ca->parent->bytes;      /* = 8 */
```

When mkkernel-generated arithmetic (`+`, `*`) dispatches on `ca->data_type`, it
sees `CA_FIXLEN` and declines — so `dt + 1` doesn't silently run integer addition
on a calendar timestamp. The Face's own Ruby-level `+` method, when it makes
semantic sense, is implemented directly (calling into the int64 storage through
`ca_face_xfer_*`). The gate is what makes "a Face is not arithmetically a
number" both safe (no silent wrong math) and overrideable (a Face can opt in
to specific operations on its own terms).

## The ordering gate (ORDERABLE)

A family that orders, compares, searches or hashes the cells of a Face reads
its storage only when the Face declares `CA_FLAG_FACE_ORDERABLE_STORAGE`. A
second flag, `CA_FLAG_FACE_COMPARABLE_STORAGE`, says that an external value
may be compared against the storage as it stands; a Face with a unit sets only
ORDERABLE and defines `to_comparable(operand)` in Ruby, which brings an operand
into its own space. A fixlen storage is no exception: its bytes are an order
only when the Face says so. A new entry calls the parts declared in
`ca_obj_face.h` rather than testing the flags, and an extension that writes its
own ordering or search kernel calls them at the entry of that kernel in the
same way:

- `ca_face_require_orderable(face, name, verb)` returns for an ORDERABLE Face
  and refuses any other with `ArgumentError`, naming the method.
- `ca_face_orders_by_itself(face)` is true for a Face that is not ORDERABLE
  but defines `#rank_index` (CAConstString, CARecord). Only a family that orders
  by a key may take that order instead; carray's own `ca_order_key` does.
- `ca_face_refuse_order(name, face, verb)` raises the refusal itself, naming the
  conversion that gives the Face's values. It does not return.
- `ca_face_reconcile_operand(reference, operand, name)` returns an operand in
  the storage space of the Face `reference`. A COMPARABLE reference takes a
  plain operand as it is and brings a Face operand to its values or its
  storage (a time Face operand is refused); any other reference returns the
  storage of `reference.to_comparable(operand)` after the ORDERABLE check. It
  raises when the reference has no way to read the operand.

A kernel then works on `rb_ca_strip_face_value(face)`, the storage. Inside
carray, `rake face_parts_check` refuses a flag test or a direct
`ca_face_refuse_order` written outside `ext/ca_obj_face.c`.

## Two authoring paths

The same substrate supports two implementation styles:

- **C-level struct subclass** — used for `CATime` / `CATimedelta` /
  `CARecord` / `CAConstString`. You define the struct (CAView prefix +
  face-specific tail), pick the storage `data_type`, fill the op table (mostly
  with the `ca_face_*` forwarders, substituting your own only where the Face
  genuinely needs custom behaviour — typically the constructor, the per-cell
  element hooks, and the Ruby class surface), write a setup and `Init_`,
  register the obj_type via `ca_install_obj_type` (with a pointer to the table
  and its size), and add the Ruby surface. An extension can take this path with
  the public names alone: its table starts from
  `ca_operation_table_copy(CA_OBJ_ARRAY, ...)`, its struct is allocated with
  `ca_array_alloc` once the table names `struct_size` and the pool hooks, and
  its class is defined under `rb_cCAFace` with `caface_data_type` as the
  TypedData parent.
- **Ruby-level `CAObject` subclass** — for user-defined Faces. Requires **zero
  storage callbacks**: a complete Face is roughly six lines of `initialize`, with
  all per-cell I/O delegated to the parent CArray at native C speed. This is
  the path an external gem author normally takes. Over a numeric storage it
  gets the `CA_FIXLEN` surface unless it passes `numeric: true`, so a Face
  whose stored numbers are not its values refuses arithmetic rather than
  computing it.

The runtime obj_type install ([ch. 1](01_architecture_overview.md)) is what lets
an external gem add a Face without recompiling the core.

## The portable-state table

```c
void ca_face_register_state_portable (int16_t obj_type, int portable);
```

`ca_face_register_state_compatible` is its companion: it registers a function
that answers whether two Faces of the obj_type have state that agrees (the same
unit, the same encoding), and carray calls it only with two Faces of the same
obj_type before it combines them.

A Face registers its portable answer at `Init_` time; carray keeps it in a table with
one entry per obj_type (carray's own). `1` means the Face's state can be carried
over several parents — the multi-parent constructors (CAStack, `concatenate`,
`stack`, `meld`) read it, and nothing else does. A `0` means the state is tied to
a specific parent buffer and those constructors must reject it. A `CAString` is
`1`: its cells are the Strings themselves.

The canonical `0` is **CAConstString**: its backing buffer is per-parent (a
pure-concat UTF-8 byte pool indexed by fixlen-16 `(start, end)` pairs), so a
CAConstString cell's meaning depends on which parent it came from. Stacking K
CAConstStrings would mean reconciling K independent byte pools — which is why
CAStack et al. reject it. The portable escape hatch is `to_fixlen_string`, which
copies each cell into a fixed-width slot.

`CATime` and `CATimedelta` set `1` — their state is two numbers in the
struct tail (the tick base `unit` and the multiplier `count`), which do not
point into any parent buffer.

An obj_type that registers nothing holds `-1`. `CARecord` is deliberately
left *unregistered* in the C table: portability is a
property of the record's schema (its member types), which a single per-obj_type
flag cannot express. Resolution therefore defers to the concrete record class —
a class-level `face_state_portable?` if one is defined, otherwise the default
(portable). No such predicate is defined today, so a CARecord currently resolves
to portable.

## Open: serialising a Face

`Marshal.dump` and `CArray.save` refuse a Face with a `TypeError` today
rather than write its storage and lose the Face; the message points at
`.parent` to save the storage explicitly. Carrying the Face itself — so a
saved `CATime` reloads as a `CATime` with its `unit` and `count`, including
anonymous subclasses — is **deferred** to a later serialisation phase.

## Where to go next

- The view machinery a Face rides on →
  [ch. 6](06_view_algebra_and_castride.md),
  [ch. 8](08_view_catalog.md).
- How the kernel iterator strips and re-lifts Faces →
  [ch. 11](11_kernel_iterator.md).
- The `_pool` reset invariant `rb_ca_face_template` honours →
  [ch. 3](03_memory_management.md).

---
*When done, update the status row in [README](README.md).*
