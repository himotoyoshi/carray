# Semantic identity views with `CAFace`

CArray 3.0 introduces a *Face* mechanism that lets a CArray carry a
Ruby-visible semantic identity (a date, a duration, an angle, a
quantity with units, …) without altering its storage layout. A Face
view shares the parent's data buffer byte-for-byte, but presents a
different Ruby class, a different scalar return type, and any
domain-specific methods its author chooses to attach.

CAFake (a data_type-reinterpreting view) and CAByteSwap (an
endian-reinterpreting view) belong to the same family — *masks* that
sit on top of a storage layer without copying data. Face is the
semantic-identity variant: the storage is unchanged, the identity is.

This document is the user- and extension-author-facing reference for
the Face substrate.

---

## 1. Overview

A Face view satisfies three properties:

1. **Storage transparency.** The view's buffer is the parent's buffer
   verbatim. No element conversion happens at the storage layer.
   `dt.bytes == dt.parent.bytes`, and `dt[i]` (at the C level) reads
   the same bytes that `dt.parent[i]` reads. A Face may optionally
   present a *surface* `data_type` different from its parent's
   *storage* `data_type` (e.g. a NonNumericFace declares surface =
   `CA_FIXLEN` to gate mkkernel numeric dispatch while parent stays
   int64); see §2.5 below.
2. **Identity carry.** The view has its own Ruby class
   (`CATime`, `CATimedelta`, user-defined `CACircular`, …) and
   that class is preserved across every view-creating operation
   (`dt.transpose.reshape(...).flip[2..5].class == CATime`).
3. **Top-of-chain placement.** A Face is always the outermost view in
   the chain. A reference / slice / transpose operation on a Face is
   rewritten so the Face stays on top:
   `CATime[CABlock[int64_entity]]`, never
   `CABlock[CATime[int64_entity]]`.
   `dt.parent.data_type == storage` is the invariant maintained
   across the full view chain (§8).

The mechanism is implemented as a small substrate in
`ext/ca_obj_face.{c,h}`:

- A flag, `CA_FLAG_IS_FACE`, marks an instance as a Face.
- An abstract class, `CAFace`, sits in the class hierarchy as the
  organisational base for C-level Face subclasses.
- A set of helper functions, `ca_face_*`, implements the
  storage-transparent op-table slots (attach / sync / detach /
  fill_data / xfer_*) by forwarding to the parent.
- A lift hook, `ca_face_lift`, wraps the result of a view-creating
  method so the Face stays at the top of the chain.
- A strip helper, `ca_strip_face`, peels Face layers off when an
  internal pipeline (e.g. `kernel_iterator`) needs to talk to the
  underlying storage directly.

The same mechanism supports two implementation styles — a C-level
struct subclass (used for `CATime` / `CATimedelta`) and a
Ruby-level subclass of `CAObject` (used for user-defined Faces).
Section 3 lays out the choice; sections 4 and 5 walk through each
path.  For Ruby authors writing a new semantic type, the headline
is that the CAObject path requires **zero storage callbacks** — a
complete Face is roughly six lines of `initialize`, with all
per-cell I/O delegated to the parent CArray at native C speed.
See §3 for the worked example.

---


`parent` hands the storage out as a **read-only view**: a write through it
would change a Face's values without the Face's conversion (a tick count
into a time, bytes into a record). This holds for every Face, whether it is
written in C or in Ruby (§5). A Face that lets its storage be written
names a method for it (`CATime#ticks`); inside a Face class the storage is
`face_storage`.

## 2. The flag is the gate, the class hierarchy is organisation

The single source of truth for "is this a Face?" is the
`CA_FLAG_IS_FACE` bit in `ca->flags`. Every Face-aware code path —
`ca_face_lift`, `ca_strip_face`, the deployment macros, the
`kernel_iterator` entry — reads the flag, not the class hierarchy.

```c
#define ca_is_face(ca) ( ca_test_flag((ca), CA_FLAG_IS_FACE) )
```

The Ruby-side equivalent is `ca.face?`, which reads the same bit. Test a
Face with `face?`, not with `is_a?(CAFace)`: a Face built in Ruby, such as
CACategorical (a subclass of CAObject), is a Face without being a subclass of
`CAFace`.

The `CAFace` class exists for two unrelated reasons:

- **Inheritance organisation.** C-level Face subclasses derive from
  `CAFace`, so their Ruby class hierarchy reads
  `CATime < CAFace < CAView < CArray`. The shared op
  helpers live in the same source file (`ext/ca_obj_face.c`) — the
  class is the natural owner of the file's other contents.
- **TypedData chain.** `caface_data_type.parent =
  &caview_data_type`, and concrete subclasses chain their
  `data_type` through `caface_data_type`. This is purely a
  type-tag-relationship marker; the callbacks (`dmark`, `dfree`,
  `dsize`) are defined per subclass, not inherited from the chain.

Because the class hierarchy is organisation rather than the gate, two
useful invariants hold:

- **C-level Face subclasses inherit from CAFace.** `is_a?(CAFace)` is
  true for them, but this is a *consequence* of how they happen to
  be organised, not the definition of "Face".
- **CAObject-based Faces do not inherit from CAFace.** A user-written
  Face that subclasses `CAObject` does not enter the `CAFace`
  hierarchy. It still sets the flag, so `ca_is_face` returns true,
  but `is_a?(CAFace)` returns false. Code that decides whether
  something is a Face must use the flag.

`CAFace` itself is abstract; its allocator raises `TypeError`. Only
concrete subclasses can be instantiated.

## 2.5 Numeric vs NonNumeric surface — the FIXLEN gate

A Face declares one of two surface choices at setup time:

| | surface `data_type` | mkkernel numeric dispatch | example |
|---|---|---|---|
| **Numeric Face** | `parent->data_type` (e.g. float64) | passes through to numeric kernels | a latitude column: `lat + 0.5` and `lat.mean` are right on the stored numbers |
| **NonNumeric Face** | `CA_FIXLEN` | hits `ca_*_not_implement` stub → `rb_eCADataTypeError` | `CATime`, `CATimedelta` (`dt + dt`, `sqrt(dur)` are nonsense); an angle in radians (the arithmetic mean of angles is not their mean) |

The NonNumeric variant leverages the fact that mkkernel emits
`ca_*_not_implement` raise stubs for `CA_FIXLEN` slots — by declaring
`ca->data_type = CA_FIXLEN` in setup, all numeric / math / reduction
kernels naturally raise without any new gate infrastructure. The
*storage* remains the parent's `data_type` (e.g. int64); the FIXLEN
label is the *surface* the dispatch table sees.

Choosing between the two:

- If the parent storage operations make algebraic sense on the Face
  (`+` `-` `*` `sum` etc. preserve domain semantics), choose Numeric.
- If they do not (time + time, sqrt(epoch), bitwise(offset),
  …), choose NonNumeric — silent nonsense becomes a loud TypeError.

A Numeric Face adds little beyond its name and its own methods: views
carry it, but the result of any operation is a plain array. A Face whose
stored numbers are not its values is wrong under Numeric without a
warning, so NonNumeric is the default a CAObject Face gets (§5.4), and
Numeric is chosen with `numeric: true`.

Note that "some of them make sense" is not Numeric: the dispatch is
all-or-nothing, so a Face whose `+` is meaningful but whose `sqrt` is not
takes NonNumeric and defines the meaningful ones itself. `CATimedelta` is
the worked example — durations add, scale and average, and every one of
those is a Ruby override, while `sqrt(5 seconds)` and a variance in
squared ticks are exactly what the gate should stop.

### Choosing NonNumeric means declaring `#to_numeric`

The gate stops the *implicit* numeric dispatch, not an explicit request.
`to_type(:float64)` is the caller saying "give me these values as
numbers", and a NonNumeric Face must answer it — its storage is not the
answer (scaled integers, codes, serials), and no rule can infer one. So
the Face declares it:

```ruby
class CAFixedPoint < CAObject       # int64 storage, CA_FIXLEN surface
  def to_numeric
    parent.float64 / @scale.to_f
  end
end

prices.to_type(:float64)   # => [123.45, 130.20, 128.75]
prices.to_type(:int64)     # => [123, 130, 128]  (ordinary cast of the above)
```

`#to_numeric` returns the values as a **plain CArray** of any numeric
type and the requested type follows as an ordinary cast of it, so one
method covers every target. It is array-level on purpose: the vectorised
expression the author writes anyway costs 1.45 ms per million cells,
where going through the surface cell by cell costs 449 ms.

A Face that declares nothing raises when cast to anything but `:object`
— which is the Face saying its values are not numbers, information that
an array of `UNDEF` would not carry. The two explicit escapes remain:
`to_type(:object)` for the surface values, `#parent` for the storage.
None of this applies to a Numeric Face, whose surface *is* its storage.

This choice governs the **arithmetic / math / reduction** dispatch only.
It is independent of the ordering, search, count and value-hash families,
which are gated separately by `CA_FLAG_FACE_ORDERABLE_STORAGE` /
`CA_FLAG_FACE_COMPARABLE_STORAGE` (§6.3, and
[`FaceOrderingSearch.md`](../authoring/FaceOrderingSearch.md)). Those gates test
`CA_FLAG_IS_FACE` and never read the surface `data_type`, so **a Numeric Face
needs the flags exactly as much as a NonNumeric one** — a Face whose surface
and storage are the same `int64` is still refused by `sort` / `bsearch` /
`unique` until it sets `ORDERABLE`. Picking Numeric buys you `+` and `sum`; it
buys you nothing at those other gates.

The invariant `Face.parent.data_type == storage` is maintained across
view chains regardless of which choice is made: the lift hook rewrites
intermediate view `data_type` to the storage type so that
`dt[0..2].parent.data_type` is still int64, never FIXLEN.

Permitted operations on a NonNumeric Face are restored by Ruby method
overrides that route through `parent` (e.g. `dt.sort` calls
`parent.sort.time(unit: unit)`). See §6 / §9 for examples.

External-gem Faces (`carray-text`, `carray-categorical`,
`carray-sparse` etc.) gain the gate without extra code by setting
`data_type = CA_FIXLEN` at setup; no coordination with the core
flag mechanism is required. This is the design rationale for the
FIXLEN-surface approach.

A CAObject-based (= pure-Ruby) Face declares the same surface choice
via `super(CA_FIXLEN, dim, bytes: 8, storage: <storage_type>,
parent: <entity>, face: true)`; see §5.4 for the full pattern.

---

## 3. Two implementation paths

Both paths produce a Face that obeys the three properties of §1, and
both are transparently consumed by every view-creating method, by
`kernel_iterator`, and by per-cell access.

| Path | Class hierarchy | Storage type | Hot path | Effort |
|---|---|---|---|---|
| **C-level Face** | `MyFace < CAFace < CAView` | Any (int64, float64, FIXLEN, …) | C struct + op table; per-cell access is dispatcher-direct | ~250 lines C |
| **CAObject Face** | `MyFace < CAObject` (flag set via `face: true`) | Any | Ruby-level method definitions; per-cell access still C-fast (Face mode bypasses CAObject's per-cell Ruby callback) | 6 lines Ruby at minimum, plus the domain methods |

### A complete Face is six lines of Ruby

The headline UX of the CAObject path: **Face mode requires zero
storage callbacks**.  Unlike traditional CAObject usage
([`CAObject.md`](CAObject.md) §2), where the author must define at
least `fetch_index` / `fetch_addr` (and `store_*` for writable
arrays) to back per-cell Ruby callbacks, a Face under
`face: true` short-circuits all of that — storage lives in the
`:parent` CArray and the `ca_face_*` thin-forward helpers route
every storage op directly to it.

```ruby
class MyPrice < CAObject
  def initialize(parent, currency: :usd)
    @currency = currency
    super(CA_INT64, parent.shape, parent: parent, face: true)
  end
end
```

That is a complete, fully functional Face.  No `fetch_index`, no
`store_index`, no `copy_data`, no `sync_data` — and per-cell access
runs at the parent's native C speed (= int64 dispatch here), not
the ~100× overhead of a Ruby-callback per cell.  From this point
on, the author only writes what is *new* about their type: domain
methods (`#convert_to`, `#total`, …), operator overrides where the
semantics differ from raw storage arithmetic, and optional
`copy_state` / `storage_to_element` hooks.

This is what makes external-gem Faces (`carray-text`,
`carray-categorical`, `carray-money`, `carray-sparse`, …) tractable
to build without touching CArray core: the Face substrate provides
view-chain identity carry, mkkernel gating (via FIXLEN surface),
mask propagation, and all storage access. (MemoryView export is
not among them: a Face defined outside carray is refused, see §4.5.)
The Ruby author writes only the semantic layer.

**Use the C-level path** when the Face is part of the core type
system (time, timedelta), when extra struct-tail state is needed
beyond what a Ruby ivar comfortably expresses, or when the Face needs
to participate in C-level dispatch in a non-trivial way.

**Use the CAObject path** for user-domain semantic types (angle,
quantity, custom calendar, fixed-point) where Ruby-level operator
definitions and ivar state are sufficient.

The two paths are interchangeable from a *user's* perspective: code
that consumes a Face cannot tell which path it came from.

---

## 4. Writing a C-level Face subclass

This section builds a small C-level Face, `CAMilli`: its storage is `int32` and holds thousandths, and its element is the value as a Float (`1500` reads as `1.5`). Every name it uses is declared by `carray.h` or `ca_obj_face.h` to an extension, so the code compiles without `CARRAY_BUILD`. The extension includes the two headers in this order:

```c
#include "ruby.h"
#include "carray.h"
#include "ca_obj_face.h"
```

carray's own C Faces (`CATime` in `ext/ca_obj_time.c`, `CAFixlenString` in `ext/ca_obj_fixlen_string.c`) have the same structure. In a few places they call carray's own parts, which an extension cannot see; this section shows the public part that an extension calls in each of those places.

### 4.1 The struct

```c
typedef struct {
  CA_ARRAY_HEADER
  CArray    *parent;
  uint32_t   attach;
  uint8_t    nosync;
  /* Face tail */
  int32_t    scale;          /* storage units per surface unit */
} CAMilli;

static int16_t CA_OBJ_MILLI;
static VALUE   rb_cCAMilli;
```

The fields up to `nosync` are the `CAView` prefix: `CA_ARRAY_HEADER` (which also holds `_pool` and `_reserved`) followed by `parent`, `attach` and `nosync`, in this order. The tail holds whatever per-instance semantic state the Face needs. `CAMilli` keeps its scale there; `CATime` keeps a unit byte and an int64 tick multiplier.

The dim array lives in the pool buffer of the pool framework, so the Face supplies the two pool hooks:

```c
static size_t
milli_pool_bytes (int8_t ndim)
{
  ca_size_t n = (ndim > 0) ? ndim : 1;
  return (size_t) n * sizeof(ca_size_t);
}

static void
milli_pool_init (void *ap, int8_t ndim)
{
  CAMilli *ca = (CAMilli *) ap;
  (void) ndim;
  ca->dim = (ca_size_t *) ca->_pool;
}
```

Its `struct_size` slot is `sizeof(CAMilli)` (§4.3). When a derived view takes over the Face's identity, the lift copies `struct_size` bytes of the struct, tail included (§6), so the tail is carried without any code of the Face's own.

### 4.2 The `data_type`

```c
static size_t
milli_dsize (const void *ap)
{
  const CAMilli *ca = (const CAMilli *) ap;
  return sizeof(CAMilli) + ca->ndim * sizeof(ca_size_t);
}

static const rb_data_type_t camilli_data_type = {
  .wrap_struct_name = "CAMilli",
  .parent = &caface_data_type,
  .function = {
    .dmark = ca_mark,
    .dfree = ca_free,
    .dsize = milli_dsize,
  },
  .flags = RUBY_TYPED_FREE_IMMEDIATELY,
};
```

The parent pointer goes through `caface_data_type` (declared `extern`
in `carray.h`), which itself chains `caview_data_type`. This makes
`TypedData_Get_Struct(obj, ..., &carray_data_type, ca)` work for any
Face — the chain reaches `carray_data_type` at the root.

`dmark` / `dfree` / `dsize` are defined per subclass; the
`caface_data_type` entry leaves them NULL and does not contribute to
inheritance. The chain is purely a type-tag-relationship marker.

### 4.3 The op table

The table starts from a copy of the entity's table, `ca_operation_table_copy(CA_OBJ_ARRAY, ...)`, and every slot that matters is then replaced. This runs in the `Init_` function (§4.5):

```c
static ca_operation_function_t milli_func;

  /* in Init_milli */
  ca_operation_table_copy(CA_OBJ_ARRAY, &milli_func, sizeof(milli_func));
  milli_func.entity_type = CA_VIEW_ARRAY;
  milli_func.free_object = milli_free;
  milli_func.clone       = milli_func_clone;
  milli_func.allocate    = milli_func_allocate;
  milli_func.attach      = ca_face_attach;
  milli_func.sync        = ca_face_sync;
  milli_func.detach      = ca_face_detach;
  milli_func.fill_data   = ca_face_fill_data;
  milli_func.create_mask = milli_func_create_mask;
  milli_func.xfer_index  = ca_face_xfer_index;
  milli_func.xfer_addrs  = ca_face_xfer_addrs;
  milli_func.fold_stride = NULL;     /* an identity Face is not foldable */
  milli_func.xfer_stride = ca_face_xfer_stride;
  milli_func.xfer_all    = ca_face_xfer_all;
  milli_func.fill_addrs  = ca_face_fill_addrs;
  milli_func.fill_stride = ca_face_fill_stride;
  milli_func.struct_size = sizeof(CAMilli);
  milli_func.pool_bytes  = milli_pool_bytes;
  milli_func.pool_init   = milli_pool_init;
```

Ten slots are the shared `ca_face_*` helpers declared in `ca_obj_face.h`. They implement the storage-transparent default: attach forwards to the parent and aliases `parent->ptr`, sync forwards, detach releases the alias and detaches the parent, the xfer slots delegate to the parent's xfer routines, and the three fill slots delegate to the parent's fill. `fold_stride` is `NULL`.

The Face writes four slots itself. `create_mask` builds the Face's mask as a view over the parent's mask, with `ca_create_mask` and `ca_refer_new`:

```c
static void
milli_func_create_mask (void *ap)
{
  CAMilli *ca = (CAMilli *) ap;
  ca_create_mask(ca->parent);
  ca->mask = (CArray *) ca_refer_new(ca->parent->mask,
                                     CA_BOOLEAN, ca->ndim, ca->dim, 0, 0);
}
```

Because the mask is a view of the parent's mask, a mask set on the Face is the storage's mask, and a mask set on the storage is visible on the Face.

The other three cover the things that must know about the tail:

```c
static void
milli_free (void *ap)
{
  CAMilli *ca = (CAMilli *) ap;
  if ( ca != NULL ) {
    ca_free(ca->mask);
    if ( ca->_pool ) {
      ca_array_free(ca);
    }
    else {
      xfree(ca->dim);
      xfree(ca);
    }
  }
}

static void *
milli_func_clone (void *ap)
{
  CAMilli *ca = (CAMilli *) ap;
  return milli_new(ca->parent, ca->scale);
}

static void
milli_func_allocate (void *ap)
{
  CAMilli *ca = (CAMilli *) ap;
  ca_attach(ca->parent);
  ca->ptr = ca->parent->ptr;
}
```

- `free_object` frees the mask, the pool and the struct.
- `clone` duplicates with the correct tail.
- `allocate` establishes the alias to `parent->ptr`. The alias is
  the entire reason Face is "free": no buffer is malloced, no bytes
  are copied; the Face sees the parent's buffer as its own.

### 4.4 The setup function

```c
static int
milli_setup (CAMilli *ca, CArray *parent, int32_t scale)
{
  if ( parent->data_type != CA_INT32 ) {
    rb_raise(rb_eTypeError, "CAMilli requires int32 storage");
  }
  if ( ca == NULL ) {
    return 0;
  }
  ca->obj_type  = CA_OBJ_MILLI;
  ca->data_type = CA_FIXLEN;                 /* NonNumeric surface (§2.5) */
  ca->flags     = CA_FLAG_IS_FACE | CA_FLAG_FACE_ORDERABLE_STORAGE;
  ca->ndim      = parent->ndim;
  ca->bytes     = sizeof(int32_t);           /* FIXLEN needs bytes set explicitly */
  ca->elements  = parent->elements;
  ca->ptr       = NULL;                      /* the alias is set in allocate */
  ca->mask      = NULL;
  if ( ! ca->_pool ) {
    ca->dim     = ALLOC_N(ca_size_t, parent->ndim);
  }
  memcpy(ca->dim, parent->dim, sizeof(ca_size_t) * parent->ndim);
  ca->parent    = parent;
  ca->attach    = 0;
  ca->nosync    = 0;
  ca->scale     = scale;
  if ( ca_is_scalar(parent) ) {
    ca_set_flag(ca, CA_FLAG_SCALAR);
  }
  if ( ca_test_flag(parent, CA_FLAG_READ_ONLY) ) {
    ca_set_flag(ca, CA_FLAG_READ_ONLY);
  }
  return 0;
}
```

The critical bit is `CA_FLAG_IS_FACE` in `ca->flags`. Every Face
subclass sets this flag in setup; downstream Face-aware machinery
detects Face-ness from the flag alone. The other flag on the same line
opens operation families (§6.3): `CAMilli` adds
`CA_FLAG_FACE_ORDERABLE_STORAGE` because its int32 storage sorts in the
same order as the values it encodes. A Numeric Face writes
`ca->data_type = parent->data_type` (= the storage type); a NonNumeric
Face — `CAMilli`, `CATime` and `CATimedelta` — writes
`ca->data_type = CA_FIXLEN` to opt into the mkkernel gate.

The constructor calls setup twice: first with `ca == NULL`, which runs the checks before anything is allocated, then on the struct returned by `ca_array_alloc`, which allocates the struct and its pool from the table's `struct_size` and pool hooks:

```c
static CAMilli *
milli_new (CArray *parent, int32_t scale)
{
  CAMilli *ca;
  milli_setup(NULL, parent, scale);
  ca = (CAMilli *) ca_array_alloc(CA_OBJ_MILLI, parent->ndim);
  milli_setup(ca, parent, scale);
  return ca;
}
```

The Ruby constructor wraps the struct, records the storage as the Ruby-level parent with `rb_ca_set_parent`, and only then gives the Face a mask when the storage has one. Asking `ca_has_mask` can call Ruby (a `CAObject` parent answers in Ruby and can raise); after `ca_wrap_struct` the struct belongs to the Ruby object, so a raise there leaves nothing behind:

```c
static VALUE
rb_milli_s_wrap (VALUE klass, volatile VALUE parent_val)
{
  volatile VALUE obj;
  CArray *parent;
  CAMilli *ca;
  (void) klass;
  rb_check_carray_object(parent_val);
  GetCArray(parent_val, parent);
  ca  = milli_new(parent, 1000);
  obj = ca_wrap_struct(ca);
  rb_ca_set_parent(obj, parent_val);
  if ( ca_has_mask(parent) ) {
    ca_create_mask((CArray *) ca);
  }
  return obj;
}
```

`dup` and `clone` need an allocator and an `initialize_copy`. The allocator zeroes the struct, so `dim` is `NULL` until the copy sets it up:

```c
static VALUE
rb_milli_s_allocate (VALUE klass)
{
  CAMilli *ca;
  return TypedData_Make_Struct(klass, CAMilli, &camilli_data_type, ca);
}

static VALUE
rb_milli_initialize_copy (volatile VALUE self, volatile VALUE other)
{
  CAMilli *ca, *cs;
  TypedData_Get_Struct(self,  CAMilli, &camilli_data_type, ca);
  TypedData_Get_Struct(other, CAMilli, &camilli_data_type, cs);
  if ( ca->dim != NULL ) {
    rb_raise(rb_eTypeError, "already initialized array");
  }
  ca_array_pool_alloc(ca, CA_OBJ_MILLI, cs->parent->ndim);
  milli_setup(ca, cs->parent, cs->scale);
  if ( ca_has_mask(cs->parent) ) {
    ca_create_mask((CArray *) ca);
  }
  return self;
}
```

### 4.5 The `Init_` function

```c
void
Init_milli (void)
{
  rb_cCAMilli = rb_define_class("CAMilli", rb_cCAFace);

  /* ... the table, as in §4.3 ... */

  CA_OBJ_MILLI = ca_install_obj_type(rb_cCAMilli, &camilli_data_type,
                                     rb_cCArrayMask, &carray_mask_data_type,
                                     &milli_func, sizeof(milli_func));

  rb_define_alloc_func(rb_cCAMilli, rb_milli_s_allocate);
  rb_define_method(rb_cCAMilli, "initialize_copy", rb_milli_initialize_copy, 1);
  rb_define_singleton_method(rb_cCAMilli, "wrap", rb_milli_s_wrap, 1);
  rb_define_method(rb_cCAMilli, "scale", rb_milli_scale, 0);
  rb_define_private_method(rb_cCAMilli, "storage_to_element",
                           milli_storage_to_element, 1);
  rb_define_private_method(rb_cCAMilli, "element_to_storage",
                           milli_element_to_storage, 1);

  ca_face_register_storage_to_element(CA_OBJ_MILLI, milli_storage_to_element);
  ca_face_register_element_to_storage(CA_OBJ_MILLI, milli_element_to_storage);
  ca_face_register_state_compatible(CA_OBJ_MILLI, milli_state_compatible);
  ca_face_register_state_portable(CA_OBJ_MILLI, 1);
}
```

`ca_install_obj_type` takes a pointer to the table and its size as the extension sees it, and returns the new obj_type number, which the extension keeps in an `int16_t`. The mask class is `rb_cCArrayMask` with `carray_mask_data_type`, which carray's own Faces also use.

The class is registered under `rb_cCAFace` (not `rb_cCAView`), so its Ruby class hierarchy reads `CAMilli < CAFace < CAView < CArray`. `rb_cCAFace` must exist when the `Init_` runs: carray defines it when it loads, before its own Face subclasses, and an extension's `Init_` runs after carray is loaded.

The two element hooks convert one cell in each direction (§6.1, §6.2). Because the surface is `CA_FIXLEN`, the read hook receives the cell as a `String` of its 4 storage bytes; the write hook returns an Integer in storage units, which the storage cast stores:

```c
static VALUE
milli_storage_to_element (volatile VALUE self, volatile VALUE raw)
{
  CAMilli *ca;
  int32_t v;
  TypedData_Get_Struct(self, CAMilli, &camilli_data_type, ca);
  if ( TYPE(raw) == T_STRING ) {
    if ( RSTRING_LEN(raw) != (long) sizeof(int32_t) ) {
      rb_raise(rb_eArgError, "CAMilli: expected 4 bytes");
    }
    memcpy(&v, RSTRING_PTR(raw), sizeof(int32_t));
  }
  else {
    v = NUM2INT(raw);
  }
  return DBL2NUM((double) v / ca->scale);
}

static VALUE
milli_element_to_storage (volatile VALUE self, VALUE surface)
{
  CAMilli *ca;
  TypedData_Get_Struct(self, CAMilli, &camilli_data_type, ca);
  if ( ! rb_obj_is_kind_of(surface, rb_cNumeric) ) {
    return surface;
  }
  return rb_funcall(rb_funcall(surface, rb_intern("*"), 1, INT2NUM(ca->scale)),
                    rb_intern("round"), 0);
}
```

The state hooks answer the questions of §5.5 for a C Face: two `CAMilli` arrays can be combined when their scales agree, and the scale is metadata, so the state is portable:

```c
static int
milli_state_compatible (CArray *a, CArray *b)
{
  return ((CAMilli *) a)->scale == ((CAMilli *) b)->scale;
}
```

With this extension loaded, `m = CAMilli.wrap(CA_INT32([1500, -250, 3000]))` gives `m[0] == 1.5`; `m[1] = 2.5` stores `2500`; `m[1..2]` and `m.flip(0)` are `CAMilli` (and so is `transpose` of a 2-D `CAMilli`); `m[0] = UNDEF` masks the storage cell; `m.copy` is a `CAMilli` over a new storage; `m.sort` is a `CAMilli` in value order; and `m + 1` raises `CArray::DataTypeError`, because the surface is `CA_FIXLEN`. A Face defined by an extension is not exported through MemoryView, and `Marshal.dump` refuses it as it refuses every Face (§8.5).

### 4.6 Ruby surface

Ruby-side methods are ordinary methods on the registered class; nothing about the Ruby surface is special-cased for Face. `CAMilli` sets ORDERABLE but not COMPARABLE, so the comparison operators, `eq`, `search` and `is_in` refuse it until the class defines `to_comparable` (`FaceOrderingSearch.md` §3). The reference is the receiver, and it brings the operand into its own storage space:

```ruby
class CAMilli
  def to_comparable(operand)
    case operand
    when CAMilli
      raise ArgumentError, "CAMilli scales differ" if operand.scale != scale
      operand
    when Numeric  then (operand * scale).round
    when CArray   then CA_INT32(operand.to_a.map { |x| (x * scale).round })
    when Array    then CA_INT32(operand.map { |x| (x * scale).round })
    else raise TypeError, "CAMilli cannot compare #{operand.class}"
    end
  end
end
```

With it, `m < 0.02`, `m.eq(m[1])`, `m.search(0.02)` and `m.is_in([0.02])` answer in surface values. carray's own Faces keep their Ruby surface in `lib/carray/` (for `CATime`: `unit`, operator overrides, `CArray.time_series`, in `lib/carray/time.rb`).

---

## 5. Writing a CAObject Face

The Ruby-level path uses `CAObject`'s existing infrastructure
(`:parent` option, callback-based `fetch_index` / `store_index`) but
sets the Face flag at construction. With the flag set, the per-cell
Ruby callbacks are bypassed (`CAObject` shortcuts to a
thin-forward path semantically equivalent to `ca_face_*`), so the
view runs at C speed; the Ruby class is consulted only for
operator dispatch, ivar carry, and scalar-return wrapping.

### 5.1 Minimal example

```ruby
class MyFace < CAObject
  def initialize(parent, *args, **opts)
    @semantic_state = ...                    # whatever state the Face needs

    super(STORAGE_DTYPE,                     # parent.data_type: CA_INT64, CA_FLOAT64, ...
          parent.shape,
          parent: parent,
          face: true)                        # <-- sets CA_FLAG_IS_FACE
  end

  attr_reader :semantic_state

  def copy_state(src)                        # called by lift (see §6)
    @semantic_state = src.semantic_state
  end

  # domain-specific methods, operator overrides, etc.
end
```

The `face: true` option is what installs the flag. `CAObject`'s
constructor honours it; nothing else in user code has to change.

The flags that open the ordering families (§6.3) are keyword options
next to it: `orderable_storage: true` sets
`CA_FLAG_FACE_ORDERABLE_STORAGE` and `comparable_storage: true` sets
`CA_FLAG_FACE_COMPARABLE_STORAGE`. Both require `face: true`. Without
them, `sort`, `min`, `max`, search and the value-hash family raise on
the Face — including on a Numeric Face — unless the Face declares that
storage order is its order. `CACircular` below does not: an angle near
2π is next to one near 0.

### 5.2 Worked example — `CACircular`

A view that treats its parent's float64 buffer as angles, with
circular statistics defined on top:

```ruby
class CACircular < CAObject
  def initialize(parent, range: :rad)
    @range = range                            # :rad or :deg
    super(CA_FLOAT64, parent.shape, parent: parent, face: true)
  end

  attr_reader :range

  def copy_state(src)
    @range = src.range
  end

  def circular_mean
    vals    = self.to_a
    factor  = (@range == :deg) ? (Math::PI / 180.0) : 1.0
    sum_sin = vals.sum { |v| Math.sin(v * factor) }
    sum_cos = vals.sum { |v| Math.cos(v * factor) }
    mean    = Math.atan2(sum_sin / vals.size, sum_cos / vals.size)
    mean   += 2 * Math::PI if mean < 0
    (@range == :deg) ? mean * 180.0 / Math::PI : mean
  end
end

raw = CArray.float64(5) { |i| i * Math::PI / 4 }
cc  = CACircular.new(raw, range: :rad)
cc.mean                      # => raises (NonNumeric, the default)
cc.circular_mean             # => π/2
cc[1..3].circular_mean       # view chain preserves the Face
cc.flip.range                # => :rad (ivar carried via copy_state)
```

### 5.3 What you may not do

- Do not change the storage. The thin-forward path assumes that
  reading the Face yields the parent's bytes unchanged. Defining
  `fetch_index` that returns a translated value is silently ignored
  in Face mode (it would be a no-op shortcut, not the callback).
- Do not omit `face: true`. Without it the instance is a plain
  CAObject and per-cell Ruby callbacks run on every access.
- Do not omit `copy_state` if you have ivars. The lift mechanism
  uses `dsize`-driven memcpy for the C struct, but Ruby ivars are
  carried via the optional `copy_state` callback. Without it, a
  sliced view's ivars are nil.

### 5.4 NonNumeric by default — `numeric: true` and `:storage`

A CAObject Face over a numeric storage is NonNumeric unless it says
otherwise. Passing the parent's `data_type` gives it the `CA_FIXLEN`
surface, so `face_arr + x` and the reductions raise upfront instead of
computing on the stored numbers:

```ruby
class MyTagArray < CAObject
  def initialize(parent_int64)
    super(CA_INT64, parent_int64.shape, parent: parent_int64, face: true)
  end
end

raw = CArray.int64(5) { |i| i }
arr = MyTagArray.new(raw)
arr.data_type    # => :fixlen
arr * 2          # => raises (mkkernel CA_FIXLEN slot is not_implement)
arr.sum          # => raises
arr[1]           # => 1  (an element is the stored value)
arr[0..2].parent.data_type   # => :int64  (storage invariant maintained)
```

`numeric: true` opts into the Numeric surface instead (surface ==
storage, §2.5). A surface of another kind is passed as `data_type`
with the storage named by `:storage`; the default above is the same
as `super(CA_FIXLEN, dim, bytes: 8, storage: CA_INT64, parent:,
face: true)`. The mechanism is the same surface-vs-storage split that
`CATime` uses internally — only that the C-level Face puts both values
in its struct. See §2.5 for the rationale.

#### Contract

| call | surface | numeric ops |
|---|---|---|
| `super(parent.data_type, …, face: true)`, numeric storage | `CA_FIXLEN` | raise |
| the same with `numeric: true` | the storage | compute |
| `super(parent.data_type, …, face: true)`, object or fixlen storage | the storage | as the storage does |
| `super(surface, …, storage: parent.data_type, face: true)` | `surface` | as `surface` does |

A storage that is not `parent.data_type` raises `TypeError`, as does a
surface other than `CA_OBJECT` over an object storage (an object cell
is a VALUE, not bytes to hand out). `:numeric` over an object or fixlen
storage, `:numeric` together with `:storage`, and either of them
without `face: true` raise `ArgumentError`. `bytes` (or `:bytes`) must
always match `parent.bytes`; this is the memory-layout invariant the
lift mechanism depends on.

#### Recovering permitted operations

Numeric ops that *are* meaningful (e.g. comparison, sort) come back
via Ruby overrides that route through `face_storage`:

```ruby
class MyTagArray < CAObject
  # ... super(...) above ...

  def sort(*a, **o)
    self.class.new(face_storage.sort(*a, **o))
  end

  def <(other);  face_storage < other.parent;  end
  def ==(other); face_storage == other.parent; end
end
```

`face_storage` (a private method) is the storage int64 (or whatever the
parent's data_type is); the FIXLEN surface only blocks the
*unconditional* numeric-kernel dispatch, not Ruby-level delegation.
`parent` reads the same cells but is a read-only view, so a Face built
on a view of it (`self.class.new(parent.sort)`) is read-only too; build
on `face_storage` when writes through the result should reach the
storage, as they do through the views of a Face. `other.parent` is
enough where the other array is only read.

### 5.5 State that must agree — `face_state_compatible?` and `face_state_portable?`

Two arrays of the same Face class can still disagree about what their storage means. Two `CACircular` arrays hold float64 storage, but one holds radians and the other degrees. CArray asks the Face about this through two Ruby methods. A Face that holds state in ivars defines them; a Face without state needs neither.

`face_state_compatible?(other)` is an instance method. CArray calls it with another array of the same Face class, and it returns true when the two arrays' storage has the same meaning. The default returns true, so only the class is compared.

```ruby
class CACircular < CAObject
  # ... initialize, range, copy_state as in §5.2 ...

  def face_state_compatible?(other)
    other.range == @range
  end
end
```

CArray calls it in these places:

| operation | when it returns false |
|---|---|
| `CArray.stack`, `CArray.meld`, `CArray.concatenate` and the other operations that combine several arrays into one | the operation raises `ArgumentError` ("Face state mismatch") |
| `a[] = b`, with `b` of the same Face class | `b` is not stored as its storage; its values are stored one by one, as for any other source |
| `a == b` | the storages are not compared directly; the values are compared |
| `a.eql?(b)` | returns false |

`CACategorical` is an example in this repository: two categorical arrays are compatible only when they have the same labels in the same code order.

`face_state_portable?` is a class method. It returns false when the state of each array refers to storage of its own, so that the state of one array cannot describe the values of another. CArray then refuses to combine two or more arrays of the class into one; an operation on a single array is not affected. The default returns true. Define it as false only in that case:

```ruby
def MyPooledFace.face_state_portable?
  false
end
```

`CAConstString` is such a Face: each array keeps its strings in a byte pool of its own, and its cells are positions in that pool.

A Face written in C registers the same two answers from its `Init_` function with `ca_face_register_state_compatible(obj_type, fn)` and `ca_face_register_state_portable(obj_type, portable)` (`ext/ca_obj_face.h`). A registered answer is used before the Ruby methods.

---

## 6. The lift mechanism

The "Face is always at the top of the chain" property is enforced at
the tail of every view-creating method (`[]`, `reshape`, `transpose`,
`flip`, `sort`, …). When the receiver is a Face, the result is
wrapped so the Face identity comes back on top.

The wiring is a single macro:

```c
#define CA_FACE_LIFT_IF_FACE(obj, self, ca) do {                   \
  if ( ca_is_face(ca) && rb_obj_is_kind_of((obj), rb_cCArray) ) {  \
    (obj) = ca_face_lift((obj), (self));                           \
  }                                                                \
} while (0)
```

placed just before the `return` in each view-creating method. The
macro is deployed at the tail of every view-creating method in
CArray's core (slice, reshape, transpose, flip, roll, sort, select,
window, shift, tile, partition, and so on — roughly two dozen sites).
Adding a new view-creating method means adding one line of macro at
its tail.

`ca_face_lift` itself does three things (the struct duplicator it calls,
`rb_ca_face_template`, is carray's own and is not declared to an
extension):

```c
VALUE
ca_face_lift (volatile VALUE view, VALUE face_parent)
{
  CArray *view_ca;
  VALUE   lifted;

  GetCArray(view, view_ca);

  /* (a) Duplicate the Face's C struct (including tail), swap its
         parent to point at the new view, and wrap it under the
         Face's Ruby class. */
  lifted = rb_ca_face_template(face_parent, view_ca, view_ca->dim);

  /* (b) Pin the underlying view as the Ruby-level parent of the
         lifted Face, so GC cannot collect the slice we wrap. */
  rb_ca_set_parent(lifted, view);

  /* (c) If the Face's Ruby class defines copy_state, call it to
         carry Ruby-side ivars from the source Face to the lifted
         Face. */
  static ID id = 0;
  if ( id == 0 ) id = rb_intern("copy_state");
  if ( rb_respond_to(face_parent, id) )
    rb_funcall(lifted, id, 1, face_parent);

  return lifted;
}
```

The work done by `rb_ca_face_template` is the storage-transparent
copy. It takes the struct size (including the subclass tail) from the
`struct_size` slot of the Face's operation table, falling back to the
`dsize` callback only for a table that leaves `struct_size` at 0,
`memcpy`s the whole struct, rewrites
the `parent` pointer and the shape fields to point at the new
underlying view, resets `ptr`/`mask` (the lifted Face is unattached
until the next access), and wraps the result under `CLASS_OF(face_
parent)` so the Ruby class identity is preserved.

The Ruby ivar carry, the GC root, and the deployment macro are the
only three things subclass authors need to be aware of:

- C-level Face authors usually do not need `copy_state` because their
  state lives in the struct tail (which the memcpy carries
  automatically). They define `copy_state` only when they hold
  state in Ruby ivars in addition to the tail.
- CAObject-based Face authors usually do need `copy_state`, because
  their state is in ivars by definition.
- New view-creating methods need one line of `CA_FACE_LIFT_IF_FACE`
  at the return path.

### 6.1 Element return — `storage_to_element`

Per-cell access (`ca[i]`, `ca.fetch_index(...)`, `ca.to_a[k]`, …)
returns a Ruby scalar, not a CArray. The lift mechanism cannot apply
here; instead a parallel hook reads the Face's storage value and
hands it to a wrapper. The hook prefers a C function pointer
registered via `ca_face_register_storage_to_element` and falls back to a
Ruby method named `storage_to_element` if none is registered:

```c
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
```

A Face registers its C function at `Init_` time (§4.5 shows an extension doing it). carray's own `CATime` does:

```c
ca_face_register_storage_to_element(CA_OBJ_TIME,
                                rb_ca_time_storage_to_element);
```

The Ruby class also binds `storage_to_element` to the same C
function, as a private method: the hooks of a Face (`storage_to_element`,
`element_to_storage`, `to_comparable`, `copy_state` and the rest) are
called by CArray, not by users, so the built-in Faces define them
private. External-gem Faces that omit `ca_face_register_storage_to_element`
still work via the `rb_funcall` fallback by defining `storage_to_element`
in Ruby; the fallback finds it whether it is public or private.

A Ruby `storage_to_element` receives the cell's **storage value**: an
Integer for an int64 storage, a Float for float64, `true` / `false` for
boolean — whether the surface is the storage or the `CA_FIXLEN` gate.
Only a fixlen storage arrives as a `String` of its bytes. A Face that
defines no hook returns that storage value as its element.

A C function registered with `ca_face_register_storage_to_element`
receives the cell as it was read: under the `CA_FIXLEN` gate, a
`String` of the storage's bytes, which it decodes itself without a
Ruby value in between:

```c
static VALUE
rb_ca_time_storage_to_element (volatile VALUE self, volatile VALUE raw)
{
  CATime *ca; CATimeElement *s;
  int64_t epoch;
  TypedData_Get_Struct(self, CATime, &catime_data_type, ca);
  if (TYPE(raw) == T_STRING) {
    memcpy(&epoch, RSTRING_PTR(raw), sizeof(int64_t));
  } else {
    epoch = NUM2LL(raw);   /* an Integer passed by a Ruby caller */
  }
  VALUE obj = TypedData_Make_Struct(rb_cCATimeElement,
                                    CATimeElement,
                                    &catime_element_data_type, s);
  s->value = epoch;
  s->unit  = ca->unit;
  return obj;
}
```

Note the `Element` itself is also a C TypedData struct (= `int64 value
+ int8 unit`); direct `TypedData_Make_Struct` + field write avoids
both `LL2NUM` boxing and `rb_class_new_instance` (= Ruby `initialize`
dispatch). The Ruby-side `CATime::Element` keeps only
non-perf-critical methods (`to_time`, `to_s`, `inspect`, `<=>`,
`==`); `value` / `unit` are C accessors.

The macro is a no-op for non-Face arrays, for `UNDEF` (masked
elements), and for sub-array fetches (those go through the lift
macro).

Naming: `storage_to_element` is a decode — it copies the storage value
out and constructs a fresh surface value object (not a zero-copy wrap of
the parent bytes). Its write counterpart is `element_to_storage`
(§6.2); the two form a matched directional pair.

**Bulk paths take the same route.** Anything that hands a Face's cells
back as Ruby values decodes through this hook, so it yields the surface:

- `to_a` — a Face never takes the numeric fast path (which reads the
  storage buffer), whatever its storage `data_type`. A numeric-storage
  Face (`CATimedelta` is `int64`) would otherwise hand back serials while
  `ca[i]` handed back `Element`s.
- `to_type(:object)` / `#object` — the object cast of a Face is its
  **surface values**: labels rather than codes, `CATime::Element` rather
  than serials, the string rather than the `(start, end)` descriptor. The
  same rule data_class arrays (`CARecord` / `CAStruct`) have always had.
- `as_type` / `fake` / `CArray.wrap_readonly` / `CArray.wrap_writable` —
  these reinterpret storage under another `data_type`, and no view
  decodes a surface, so none of them may answer with the bytes. The one
  that never promised a view answers with the conversion `to_type`
  performs: `wrap_readonly` gives the surface values for `:object` and
  `#to_numeric` for a numeric type, which is what makes a Face usable as
  an operand of a plain array without silently arriving as bytes.
  `as_type`, `fake` and `wrap_writable` raise, naming both ways down.
  A Numeric Face asked for another numeric type is not affected — its
  surface is its storage, so the ordinary adapting view is right.

The storage stays reachable, deliberately and explicitly, through
`.parent` — `td.parent.to_a` gives the serials, and it keeps the fast
path. Reaching the storage should be something the caller wrote down.

### 6.2 Element store — `element_to_storage`

The read hook has a write counterpart: storing a surface value object
into a Face cell (`dt[i] = other_instant`) must convert *back* to the
Face's storage domain, or the raw store would ignore the unit. The
hook is the mirror of `storage_to_element`: it prefers a C function
registered via `ca_face_register_element_to_storage` and falls back to
a Ruby method `element_to_storage(surface)`.

Unlike the read hook, the write hook is not placed at each return
site. It runs **once for each stored value**, in one of two places.
`[]=` converts the value as it enters, while the destination is still the
Face, and stores the result into the storage; every other store (`fill`,
`elem_store`, a fill value) converts in `rb_ca_obj2ptr`, just before the
storage cast:

```c
if ( ca_face_safe_check(ca) ) {
  obj = ca_face_element_to_storage(self, ca, obj);   /* surface -> storage-domain */
  convert_type = ca_storage_type_of(ca);
}
```

`ca_face_safe_check`, `ca_face_element_to_storage` and `ca_storage_type_of` are carray's own. `ca_face_element_to_storage` returns `obj` unchanged for
a non-Face `ca` (so the non-Face store path is untouched), consults the
C table first, then the Ruby fallback. The contract of the hook:

- a recognized surface value object (for time/timedelta: `Element`,
  `Time`, `DateTime`) → a storage-domain value in the Face's unit;
- a value it does not recognize → either returned unchanged, so the
  storage cast takes it (time/timedelta keep this for a bare `Integer`, a
  raw count of ticks), or refused with a raise — a Face for which a bare
  number has no meaning (a unit-bearing quantity) may refuse it, since the
  hook never sees its own output a second time;
- an unconvertible value (e.g. a cross-unit-group instant) → raise,
  never a silent mis-store.

The hook sees every value a Ruby Array or a plain object array brings, one
cell at a time, so `face[] = values` and `face[] = CA_OBJECT(values)` store
what writing each cell by itself stores; in particular the values
`to_type(:object)` gives are written back. A plain numeric array is the
storage instead, and does not go through the hook.

A read-only Face needs the hook too: its cells are never stored into, but a
fill value (`shift` / `window` / `project`) is written into the storage of
the new array through `rb_ca_obj2ptr`. Without a hook the value would reach
the storage cast as it is. A categorical's hook turns a label into its code
and refuses anything else; a CAConstString, whose cells are byte ranges of
one shared buffer, refuses every value but UNDEF.

A Face **array** stored into an array that is not the same Face goes the
other way: its cells are surface values, and its storage means nothing to
the destination. An object destination receives the values, as
`to_type(:object)` gives them (`obj[] = times` holds `CATime::Element`s, not
ticks); so does a Face destination that does not reconcile a Face source
itself (a fixlen string taking a const string). Any other plain destination
refuses, rather than receive storage bytes. A fixlen string or a record,
whose storage is its surface, still goes into a plain fixlen array of its
width as its bytes.

time/timedelta implement the hook by delegating to the same
`to_comparable` unit algebra the reference side uses, so read and write
stay in lockstep: `dt[0] = dt[2]; dt[0] == dt[2]` holds by
construction. The Ruby-only tier (fallback, no C table entry) is
sufficient for correctness; a C table entry is an optional hot-path
follow-up.

### 6.3 Operation families — what each one takes from you

§6 covers who puts the Face back on a **view**, 6.1 / 6.2 on a **scalar**.
This section is the third layer: the operation *families* that will meet your
Face, what each needs from you, and how to tell you have covered them.

It is written from the bill: bringing `CATime` through the families cost five
rounds of "this site did not know", one of which answered **silently wrong**
rather than visibly wrong. The failures were not N unrelated items — they were
three patterns repeating across sites, which is what makes them checkable.

#### The three questions

Answer these before writing any code; they decide your flags and your overrides.

| question | yes | no |
|---|---|---|
| Does descending to storage preserve my element **order**? | set `CA_FLAG_FACE_ORDERABLE_STORAGE`: the sort, search, count and value-hash families descend and lift for you | leave it unset and answer for yourself (below) |
| Can an external value be compared against my storage **as it stands**? | also set `CA_FLAG_FACE_COMPARABLE_STORAGE` | define `to_comparable(operand)`, which reconciles any operand type into your space |
| Do I carry a **unit** — an alternative space for the same value? | `to_comparable` is where the conversion lives (and where you refuse what cannot convert) | you need neither flag's conversion path; one space is all there is |

The order question carries the equality question with it, which is why the
value-hash family (equality, not order) uses the same flag. The hazard it rules
out is **distinct storage that decodes to the same value**: an order-preserving
descent cannot have it, and a Face that does have it must not claim ORDERABLE.

None of the three asks whether your surface is numeric, and that is not an
omission: the gates key on `CA_FLAG_IS_FACE` alone. A Numeric Face (§2.5,
surface `data_type` == its numeric storage) answers the same three questions
and sets the same flags — `CATimedelta` is `int64` on both sides, answers
*yes / no / yes*, and so sets `ORDERABLE` only plus a `to_comparable`. Setting
neither flag means the families refuse you, whatever your surface type is.

#### The three patterns

Every gap found so far is one of these. The middle one is the dangerous one.

| # | pattern | what it looks like when a site does not know |
|---|---|---|
| **P1** | a **value output** is not lifted back | raw storage leaks to the caller — byte strings, or bare ticks. Ugly, but visible the first time you look |
| **P2** | an **operand** is not reconciled into your space | **a wrong answer that looks right.** Same-unit input still works, so ordinary tests pass; only a cross-unit case exposes it (`d(:D).is_in(h(:h))` answered "no shared instants" for arrays that shared one) |
| **P3** | the **write** direction disagrees with the read | a bare value truncates into storage instead of being refused |

#### What the flags buy, and what stays yours

| family | covered by the flags? | your part |
|---|---|---|
| view-creating (`[]`, `reshape`, `sort`, `flip`, …) | yes (lift macro, §6) | nothing |
| scalar read / store | — | `storage_to_element` / `element_to_storage` (6.1 / 6.2) |
| `min` / `max` / `minmax` / `clip` / sort / partition / rank | ORDERABLE | nothing |
| search / `linear_section` / `count(v)` | ORDERABLE + (COMPARABLE or `to_comparable`) | the one `to_comparable` |
| value-hash discovery (`unique`, `value_counts`, `mode`, `is_in`, set operations, `locate_addr`, `categorize`) | ORDERABLE + same | nothing |
| gap-fill (`unmask` / `strip_mask` with `method:`) | hold is byte-generic (any Face); `:linear` defers to your `linear_fetch` | nothing, once `linear_fetch` is decided |
| `linear_fetch` | **no** — it returns a value in your space, and the grid policy is yours | a Ruby override (`CATime` keeps its unit and rounds to its grid) |
| reductions that land in a **different** value space (`sum`, `mean`, `median`, `stddev`, `variance`) | **no** | decide each one in Ruby. `CATime` raises on `sum` (instants do not add) and on `variance` (squared time has no type), answers `mean` / `median` on its own unit rounded to the nearest tick, and returns a `CATimedelta` for `stddev` |

The last two rows are the ones no flag can answer: they are semantics, not
mechanism. Everything above them should be free once the flags are right — and
if it is not, that is a bug in the family, not something for you to work around.

#### When your equality is not your storage's

Do **not** set ORDERABLE. Answer for yourself instead, in plain Ruby methods
next to your other surface methods. The two in-tree cases show the two shapes:

| Face | why the flag would lie | shape of the answer |
|---|---|---|
| `CAConstString` | a cell is a `(start, end)` byte range, so the same string at two offsets is two cells | **decode and delegate**: run the family on `#to_string` (where a cell *is* the string) and rebuild value outputs with `#to_const_string` |
| `CACategorical` | code order is the vocabulary's order, not the labels'; and a lifted code array is still codes | **translate only what crosses the surface**: keep distinctness on the codes (a `uint8` pass) and map codes to labels on the way out |

Two ordering traps in the second shape, both real: a "sorted" result must be
sorted in **your** space (`unique(sort: true)` sorts labels, not codes), and any
contract that says "ascending" (`mode`) has to be evaluated there too.

#### Knowing you are done

The families are enumerable, so make a matrix rather than trusting review:

1. For every **value-returning** member, assert the returned **class** and the
   state that identifies your space (unit, labels, encoding). This catches P1.
2. For every **two-array** member, assert one case whose operand is in a
   *different* space from the receiver — a different unit, a different
   vocabulary. This is the only thing that catches P2, and it is cheap.
3. Assert one **write** case per surface type you accept, plus one bare-storage
   case that must be refused. This catches P3.
4. Assert that the members you deliberately left plain (counts, booleans,
   addresses) are still plain, so a later sweep does not "fix" them.

That matrix exists: **`spec/spec_ai/test_face_family_matrix.rb`**. Adding a Face
means adding one row to its `FACES` table; a member your Face does not support
is declared in `raises:` and asserted to raise, so a skip is an assertion too —
if someone later makes it work, the matrix fails and asks for the table to be
updated rather than quietly losing the coverage.

It earns its keep immediately: its first run named `CAFixlenString#unique lost
the Face (P1)`, which is how that gap got closed. Prevention is not available —
the lift and gate points are per-site by construction (§6 says two dozen sites,
and that is the cost of not having a data type descriptor) — so detection is where
the effort belongs.

---

## 7. Helper reference

The helpers a Face author uses are declared in `ext/ca_obj_face.h`, which an extension includes itself after `carray.h`. The Face parts that are carray's own are declared in `ext/carray_internal.h`, which is not installed.

### 7.1 Storage thin-forward helpers (op-table slots)

```c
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
```

Each forwards to the parent's corresponding routine. They constitute
the default storage-transparent op table. A Face subclass installs
them by reference in its `ca_operation_function_t` table (§4.3); a Face that
needs to interpose at the storage layer can override any slot. The
remaining slots (`free_object`, `clone`, `allocate`, `create_mask`, the
pool slots) are the Face's own; §4.3 shows them written with public names.

### 7.2 Lift / strip helpers

```c
VALUE   ca_face_lift           (VALUE view, VALUE face_parent);
CArray *ca_strip_face          (CArray *src);
VALUE   rb_ca_strip_face_value (VALUE v);
```

- `ca_face_lift` is the deployment-site entry. It wraps a view under
  the Face's Ruby class. A view-making method calls it through
  `CA_FACE_LIFT_IF_FACE` (§7.3).
- `ca_strip_face` walks down through Face layers and returns the
  first non-Face parent. It is what `kernel_iterator` calls at entry
  to talk to underlying storage directly. Multiple Face layers
  (rare; only possible when a user explicitly stacks one Face over
  another) are all stripped.
- `rb_ca_strip_face_value` is the same walk over `VALUE`s, returning the
  storage array under a Face.

### 7.3 Deployment macros

```c
CA_FACE_LIFT_IF_FACE(obj, self, ca)
CA_FACE_STORAGE_TO_ELEMENT_IF_FACE(obj, self, ca)
```

The convention is: place the macro just before the `return` of a
view-creating method (LIFT) or a scalar-fetch method (STORAGE_TO_ELEMENT).
`obj` is the result being returned; the macro mutates it in place if
the receiver is a Face.

`CA_FACE_STORAGE_TO_ELEMENT_IF_FACE` is for an extension's own method that returns one cell of a Face as a Ruby value: it applies the Face's read hook (§6.1) to that value. It expands to `ca_face_storage_to_element_table` and `ca_face_storage_value`, which are declared only so that the macro compiles; an author reaches the table through `ca_face_register_storage_to_element` and does not write to it or call `ca_face_storage_value` directly.

The write counterpart, `element_to_storage` (§6.2), is *not* a
return-path macro. It fires inside `rb_ca_obj2ptr` (the single
surface-value store funnel), so a Face's store conversion applies to
every store path without the author placing a macro at each call site.

### 7.3a Face-local dispatch tables for `storage_to_element` / `element_to_storage`

```c
/* read: storage -> surface scalar */
typedef VALUE (*ca_face_storage_to_element_fn)(VALUE self, VALUE raw);
extern ca_face_storage_to_element_fn ca_face_storage_to_element_table[];

void ca_face_register_storage_to_element (int16_t obj_type,
                                      ca_face_storage_to_element_fn fn);

/* write: surface scalar -> storage */
typedef VALUE (*ca_face_element_to_storage_fn)(VALUE self, VALUE surface);

void ca_face_register_element_to_storage (int16_t obj_type,
                                      ca_face_element_to_storage_fn fn);
```

A Face subclass that wants the per-cell scalar fetch/store hot path to
skip `rb_funcall` registers its C function at `Init_` time. Both
tables are local to the Face mechanism — they are *not* the same as
`ca_operation_function_t`, so extending them does not require
modifying the global op table or any other subsystem.
Unregistered obj_types fall through to `rb_funcall` of the Ruby
`storage_to_element` / `element_to_storage` method (= the
external-gem-friendly fallback). Registering neither is valid too: a
Face whose surface value already equals its storage value (no unit or
encoding to apply) leaves both tables NULL and stores/reads raw.

### 7.3b State hooks

```c
typedef int (*ca_face_state_compatible_fn)(CArray *a, CArray *b);

void ca_face_register_state_compatible (int16_t obj_type,
                                        ca_face_state_compatible_fn fn);
void ca_face_register_state_portable   (int16_t obj_type, int portable);
```

These are the C forms of `face_state_compatible?` and `face_state_portable?` (§5.5), registered from `Init_` (§4.5). The compatible function returns 1 when two arrays of the obj_type have state that agrees; carray calls it only with two Faces of the same obj_type. `portable` is 1 when the state is metadata that can stand for any parent, and 0 when it refers to storage of its own; an obj_type that registers nothing is portable.

### 7.3c Ordering and search gate parts

```c
void  ca_face_require_orderable (VALUE face, const char *name,
                                 const char *verb);
int   ca_face_orders_by_itself  (VALUE face);
void  ca_face_refuse_order      (const char *name, VALUE face,
                                 const char *verb);   /* does not return */
VALUE ca_face_reconcile_operand (VALUE reference, VALUE operand,
                                 const char *name);
```

carray's own sort, search, count and value-hash families call these at their entry. An extension that writes its own ordering or search kernel calls them in the same way, so that a Face is not ordered or compared by its storage when the storage does not stand for its values. [`FaceOrderingSearch.md`](../authoring/FaceOrderingSearch.md) §6.4 says when to call which, what each returns or raises, and shows two such kernels.

### 7.4 The class and the TypedData entry

```c
extern VALUE                rb_cCAFace;
extern const rb_data_type_t caface_data_type;
```

`rb_cCAFace` is the abstract superclass for C-level Face subclasses.
`caface_data_type` is the TypedData chain entry; its callbacks are
NULL (subclasses define their own). carray defines the class when it
loads and forbids direct instantiation, so it exists before any
concrete Face subclass's `Init_` runs.

---

## 8. Invariants

These rules are load-bearing: code outside the Face substrate is
allowed to assume them.

1. **Flag is the gate.** `ca_is_face(ca)` is the only Face-ness
   check. Class hierarchy is organisation; do not use
   `rb_obj_is_kind_of(obj, rb_cCAFace)` as a Face test.
2. **Face stays on top.** Every view-creating method that operates on
   a Face returns a Face. The lift mechanism is responsible for this;
   new view-creating methods must deploy the lift macro.
3. **Local swap, no sort.** When a view-creating method runs on a
   Face, the reference node and the Face are swapped once. There is
   no Face stack walk, no order preservation across multiple Face
   layers — explicit stacking is the user's responsibility.
4. **Storage is the parent's, by default.** Storage-layer ops on a
   Face thin-forward to the parent. A Face that needs to interpose
   at the storage layer overrides the relevant op-table slot
   explicitly; the default policy is transparency.
5. **kernel_iterator strips Faces at entry.** Reduction / sort /
   search kernels run on storage; the Face-or-not decision is the
   caller's (does the result get re-lifted?), not the kernel's.
6. **Both legs.** Face is a two-leg mask: reads return the parent's
   value (optionally re-wrapped by `storage_to_element` for scalars and
   by `ca_face_lift` for view-returning paths); writes accept Ruby
   values (optionally translated by `element_to_storage`, §6.2) and
   store them through to the parent. Read-only Face is
   a degenerate case, not the structural rule.
7. **`Face.parent.data_type == storage` across the chain.** For a
   NonNumericFace (surface = `CA_FIXLEN`), the lift hook rewrites
   intermediate view `data_type` to the storage type so any
   `view.parent.data_type` reachable from a Face is the storage type
   (e.g. int64), never `CA_FIXLEN`. This is the escape-hatch
   invariant that lets Ruby overrides write
   `parent.subtract(other.parent)` and have it dispatch on int64.
8. **Primitive non-modification.** Face-aware logic stays at call
   sites, not inside global primitives (`ca_cast_block`,
   `ca_*_func_table` lookup, kernel dispatch). When a call site needs
   to feed a Face into a primitive, it constructs a "shadow CArray"
   (= zero-initialised local with the storage `data_type`, aliasing
   the Face's `ptr`) and passes that to the primitive; the primitive
   never sees the Face. See `rb_ca_store_all`'s Array-RHS branch for
   the canonical example.

---

## 8.5 Saving a Face

`Marshal.dump` and `CArray.save` refuse a Face with a `TypeError`: both
formats record what an array is, and they have no place yet for a
Face's state. The message points at `.parent` to save the storage.

`dump_binary` writes element bytes with no header, so it records no
state for any array, and on a Face it writes the storage. The state is
not written: the unit of a `CATime`, the labels of a `CACategorical`.
`load_binary` reads the bytes back into the receiver's storage, so load
into a Face set up with the same state. A `CAConstString` cell is a
`(start, end)` pair into its own byte pool, so `dump_binary` writes no
text at all; call `to_fixlen_string` first.

---

## 9. Existing Face subclasses

| Class | Path | Storage | Surface | Domain | Defined in |
|---|---|---|---|---|---|
| `CATime` | C-level | `CA_INT64` | `CA_FIXLEN` (NonNumeric) | an absolute instant as an int64 tick index on a `count × base` grid | `ext/ca_obj_time.c`, `lib/carray/time.rb` |
| `CATimedelta`  | C-level | `CA_INT64` | `CA_FIXLEN` (NonNumeric) | a duration as an int64 tick count on a `count × base` grid | `ext/ca_obj_timedelta.c`, `lib/carray/time.rb` |
| `CAString` | C-level | `CA_OBJECT` | `CA_OBJECT` | a String column whose cells are the Strings themselves | `ext/ca_obj_string.c` |
| `CAConstString` | C-level | `CA_FIXLEN` (16 B `(start,end)` pair) | `CA_FIXLEN` | a read-only String column over one shared byte buffer | `ext/ca_obj_const_string.c`, `lib/carray/const_string.rb` |
| `CAFixlenString` | C-level | `CA_FIXLEN` | `CA_FIXLEN` (identical — the Face adds the String surface, not a representation) | a fixed-width String column | `ext/ca_obj_fixlen_string.c` |
| `CACategorical` | Ruby (over the codes) | narrow unsigned codes | `CA_FIXLEN` | dense codes + a label vocabulary | `lib/carray/categorical.rb` |
| `CARecord` | C-level | the struct bytes | `CA_FIXLEN` | a record whose `data_class` decodes the fields | `ext/ca_obj_record.c` |

What each one answered to §6.3's three questions — the same table read as
precedent:

| Class | ORDERABLE | COMPARABLE | `to_comparable` | value families |
|---|---|---|---|---|
| `CATime` / `CATimedelta` | yes | no (a unit-bearing operand needs converting) | yes | ride the gate; `linear_fetch` and the centroid reductions are Ruby overrides |
| `CAString` | yes | yes | no (one space, nothing to convert) | ride the gate |
| `CAConstString` | **no** — storage is a byte range, not the bytes | — | — | own overrides via `#to_string` (§6.3) |
| `CACategorical` | **no** — code order is the vocabulary's | — | — | own overrides in label space (§6.3) |
| `CAFixlenString` | yes | yes | no (one space) | ride the gate. Both flags hold, but *not* because the descent is the identity map — it strips trailing NUL. See the note below |
| `CARecord` | no | — | — | own ordering members, ranked by the struct's `order_by:` members (none declared → raise); equality and the discovery family (`unique`, `is_in`, `count(v)`, ...) by the record's bytes, against records of the same `data_class` only |

`CAFixlenString` is the case worth knowing about, because the flags are right
and the tempting reason for them is wrong. Its surface is *not* its storage
byte for byte: the scalar decode strips trailing NUL, so the descent is not the
identity map. The flags hold anyway, for two reasons worth separating:

- **ORDERABLE** because every cell is padded to the same width with NUL, and
  NUL is the smallest byte. `memcmp` on the padded cells therefore orders them
  the way `String#<=>` orders the stripped strings — a prefix sorts before any
  continuation, which is exactly what the padding reproduces. The stripping is
  *order-preserving*, which is a weaker and truer claim than *absent*.
- **COMPARABLE** because a String query is padded out to the cell width before
  it is compared, so byte equality on the padded form is equality on the
  stripped form. Note the boundary: a query longer than the cell width is
  truncated by that same padding step, and then matches a cell it is not equal
  to.

Declaring them was worth it — without the flags the cost was exactly P1:
`unique` / `value_counts` / `mode` / the set operations handed their results
back as a plain fixlen array while `sort` / `mask_duplicates` kept the class,
plus a search family that refused a String query for no reason. But if your
Face declares a flag, state the reason it actually holds. "Surface is storage"
is the easy reason and it is not this one.

`CATime` is the canonical NonNumericFace example: `dt + dt` is
a category error, so its surface flips to `CA_FIXLEN` and the mkkernel
dispatch table's existing `ca_*_not_implement` stubs do the gating.
`CATimedelta` is NonNumeric for the same reason read one level down:
`dur + dur = dur` does make sense, but the dispatch is all-or-nothing,
and letting it through also lets through `sqrt` of a duration and a
variance in squared ticks. So it gates the surface too and defines the
handful of meaningful operations (`+ - * /`, `abs`, unary `-`, `sum`,
`mean`, `median`, `stddev`) itself; `min` / `max` / `minmax` come from the core order gate. Turning one into a plain
number is `#ticks`, which says which unit it is counting.

`docs/CATime.md` is the user-facing reference for these two
classes. They are also the worked example of the C-level path: the
struct layout, op table, setup function, and Ruby surface follow the
template described in §4 verbatim.

---

## 10. See also

- [`FaceOrderingSearch.md`](../authoring/FaceOrderingSearch.md) — how a Face joins the
  ordering / search / interpolation kernels: the ORDERABLE / COMPARABLE
  flags and the `to_comparable` template method, plus (§5) the read / write
  asymmetry on a bare storage value and (§5.0) why equality rides ORDERABLE.
  §6.3 above is the family-level checklist that sits on top of it.
- [`CATime.md`](CATime.md) — user-facing reference for
  the first two Face subclasses.
- [`CAObject.md`](CAObject.md) — the CAObject callback-based view,
  which is also the substrate for Ruby-level Faces.
- [`WritingCExtensions.md`](../authoring/WritingCExtensions.md) — general guide
  for C extensions against CArray; §3 covers `ca_install_obj_type`
  and the op-table format that every Face subclass uses.
