#include "carray.h"

/* ---------------------------------------------------------------------------

  Address bases -- CArray::AddressBasis.

  Some code addresses cells itself.  A generated kernel reads a[i-1] and
  writes a[i] from its own loop, so what it needs from CArray is not element
  delivery but an addressing basis: a pointer, already shifted to cell zero,
  and one byte stride per axis.  That is why this does not sit on the kernel
  iterator (per-cell / per-slab delivery, and no N-ary form) or on the
  call_cfunc families (which flatten the array and cannot recover the axis
  structure a stencil needs).

  This is a runtime facility at the same layer as ca_attach, not a user
  surface.  It hands raw addresses to Ruby, and nothing decodes them except a
  consumer that already knows what to do with them -- today carray-jit, the
  one companion carray knows by name, and the gem that runs its output
  ahead of time.  It is documented in guides/devel/, not in the user-facing
  docs/ tree, and it is not advertised as API.

  Arrays are classified in the order the public predicates suggest:

    1. ca_is_entity          -> the buffer is already the basis
    2. ca_is_stride_family,  -> ca_stride_compose_to_root folds the whole
       and the fold reaches      view chain into root + base + strides, so a
       an entity                 transpose or a column slice is addressed in
                                 place, with no gather and no scatter.  A
                                 fold that stops short of an entity is not
                                 this tier; see folds_to_an_entity below
    3. otherwise             -> ca_xfer_stride moves only the box the kernel
                                actually touches -- the loop range grown by
                                how far the kernel reaches, per array and per
                                axis -- into a packed buffer, and writes that
                                box back

  Tier 3 deliberately never calls ca_attach on the view.  A whole-view
  materialise costs the same whether the kernel touches ten cells or ten
  million: measured on a four-million-element gather view, ca_attach was
  2.7 ms regardless, while the region transfer was 0.001 ms for a hundred
  cells and 2.3 ms for a million.  A cost that does not scale with the work
  is a cost the caller cannot reason about, and hiding one behind a JIT
  would make its promise meaningless.  What tier 3 does cost is proportional
  to what the kernel asked to touch.

  The block form (`open` with four arguments) yields one descriptive Hash per
  array.  The packed form (a fifth argument that is true) yields four byte
  buffers instead, in a layout the consumer reads by offset; that layout is a
  contract between the two and is written out as such in
  guides/devel/21_address_basis.md.  See packed_body below.

--------------------------------------------------------------------------- */

/* Rounded so that each section of the block below starts where the widest
   thing in it may be read. */
#define ROUND_UP_8(n) (((n) + 7u) & ~(size_t) 7u)

#define TIER_ENTITY 1
#define TIER_STRIDE 2
#define TIER_XFER   3

/* Slot layout: slot i is array i, slot count + i is that array's mask.
   A mask is a CArray of the same shape as its parent and, for a view, the
   same kind of view -- a CABlock's mask is a CABlockMask -- so it is opened
   by exactly the same tier logic as the data. */
typedef struct {
  char      *block;           /* the one allocation the arrays below carve up */
  int        count;
  int        slots;
  VALUE      arrays;
  CArray   **carrays;
  CArray   **roots;
  int       *tier;
  int       *writable;
  int       *attached_root;
  char     **region;          /* tier 3 packed buffer, NULL otherwise */
  ca_size_t *region_start;    /* count * CA_RANK_MAX */
  ca_size_t *region_count;
  VALUE      bases;
  int       *has_box;         /* per slot: 1 when box_start/box_count hold a box */
  ca_size_t *box_start;       /* slots * CA_RANK_MAX; the whole array when */
  ca_size_t *box_count;       /*   has_box is 0 */
  int        lent;            /* every basis was acquired and the block entered */
  int        body_done;       /* the block returned without raising */
  volatile VALUE put_error;   /* the first write-back that raised, or nil */
  /* ca_with_address_bases: the caller's body and what it is handed */
  VALUE    (*c_body)(ca_address_basis_t *bases, VALUE arg);
  VALUE      c_arg;
  ca_address_basis_t *c_bases;
} open_state;

/* The view's own row-major byte layout, which is the address space
   ca_xfer_stride describes a region in. */
static void
native_steps (CArray *ca, ca_size_t *steps)
{
  ca_size_t step = ca->bytes;
  int8_t k;
  for ( k = ca->ndim - 1; k >= 0; k-- ) {
    steps[k] = step;
    step *= ca->dim[k];
  }
}

/* Whether [start, start + count) leaves [0, dim).  Written so that no sum
   is formed: a start and a count near the top of the integer range add up
   to a negative number, which `start + count > dim` lets through. */
static int
outside_axis (ca_size_t start, ca_size_t count, ca_size_t dim)
{
  return start < 0 || count < 0 || start > dim || count > dim - start;
}

/* Checks one array's box description, all of it: that it is one start and one
   count per axis, that they are numbers, and that the box they describe is
   inside the array.

   Run for every array before any of them is opened, whatever tier each turns
   out to land in.  Only tier 3 goes on to read the box -- tiers 1 and 2
   address the whole array, which covers any box inside it -- so this is the
   only place a caller's description is looked at at all for two of the three
   tiers.  Checking it there too is what keeps the same call refused the same
   way whatever the arrays turn out to be, rather than a box that is wrong
   about a plain array being noticed only once the same code is handed a
   gather view.  And it is a C extension, where a wrong type has to be a
   message and not a crash. */
static void
verify_box (VALUE box_starts, VALUE box_counts, int index, CArray *ca)
{
  VALUE  starts, counts;
  int8_t k;
  if ( NIL_P(box_starts) ) return;
  starts = rb_ary_entry(box_starts, index);
  counts = rb_ary_entry(box_counts, index);
  if ( NIL_P(starts) && NIL_P(counts) ) return;
  Check_Type(starts, T_ARRAY);
  Check_Type(counts, T_ARRAY);
  if ( RARRAY_LEN(starts) != ca->ndim || RARRAY_LEN(counts) != ca->ndim ) {
    rb_raise(rb_eArgError,
             "%s: a region is described by one start and one count per axis; "
             "this array has %d", ca_calling_method_name(), (int) ca->ndim);
  }
  for ( k = 0; k < ca->ndim; k++ ) {
    ca_size_t start = ca_integer_arg(rb_ary_entry(starts, k), "a region start",
                                     "CArray::AddressBasis.open");
    ca_size_t count = ca_integer_arg(rb_ary_entry(counts, k), "a region count",
                                     "CArray::AddressBasis.open");
    if ( outside_axis(start, count, ca->dim[k]) ) {
      rb_raise(rb_eArgError,
               "%s: the requested region falls outside the array on axis %d",
               ca_calling_method_name(), (int) k);
    }
  }
}

/* Reads one array's box, the whole array when none was given.  The box was
   checked when it was given, and is checked again here because this is the
   last thing between a caller's numbers and pointer arithmetic. */
static void
read_box (open_state *state, int index, CArray *ca,
          ca_size_t *starts, ca_size_t *counts)
{
  int8_t k;
  for ( k = 0; k < ca->ndim; k++ ) {
    if ( state->has_box[index] ) {
      starts[k] = state->box_start[index * CA_RANK_MAX + k];
      counts[k] = state->box_count[index * CA_RANK_MAX + k];
    } else {
      starts[k] = 0;
      counts[k] = ca->dim[k];
    }
    if ( outside_axis(starts[k], counts[k], ca->dim[k]) ) {
      rb_raise(rb_eArgError,
               "%s: the requested region falls outside the array on axis %d",
               ca_calling_method_name(), (int) k);
    }
  }
}

static void
row_major_strides (CArray *ca, ca_size_t *strides)
{
  ca_size_t step = ca->bytes;
  int8_t k;
  for ( k = ca->ndim - 1; k >= 0; k-- ) {
    strides[k] = step;
    step *= ca->dim[k];
  }
}

static VALUE
size_array (ca_size_t *values, int8_t count)
{
  VALUE list = rb_ary_new_capa(count);
  int8_t k;
  for ( k = 0; k < count; k++ ) {
    rb_ary_push(list, LL2NUM((long long) values[k]));
  }
  return list;
}

/* Refuses what a generated kernel cannot express, rather than letting it
   produce quietly wrong numbers. */
static void
verify_usable (VALUE klass, CArray *ca, int writable)
{
  if ( ca->data_type == CA_OBJECT ) {
    rb_raise(rb_eArgError, "object arrays hold Ruby values, not numbers");
  }
  if ( writable && ca_is_readonly(ca) ) {
    /* read-only-check: names which array a basis was asked to write through */
    rb_raise(rb_eRuntimeError, "%"PRIsVALUE" is read-only", klass);
  }
}

/* The stride tier addresses the fold's root directly, which is only sound
   when that root owns its memory.  ca_stride_compose_to_root stops at the
   first thing it cannot fold through, and that need not be an entity: a
   CARefer over a gather view (`whole[whole >= 0].reshape(4, 4)`) folds one
   step and lands on the CASelect.  Attaching a root like that materialises a
   temporary, and detaching it throws the kernel's writes away -- silently.
   So a fold that does not reach an entity is not the stride tier; the box
   transfer handles it, and moves only the cells the kernel asked for. */
static int
folds_to_an_entity (CArray *ca)
{
  CArray   *root;
  ca_size_t strides[CA_RANK_MAX];
  ca_size_t base = 0;
  ca_stride_compose_to_root((CAStride *) ca, &root, strides, &base);
  return ca_is_entity(root);
}

/* A view that reinterprets the element size -- refer(CA_INT32, ...) over
   a float64 array -- gets a mask of its own shape, but one mask cell of it
   covers a fraction of a parent cell, so writing cell i's mask also marks
   its neighbour.  A per-cell kernel writes cells independently and cannot
   express that.  Checked for every tier: a box transfer moves the same
   mask, and the neighbour is marked when it is written back. */
static int
mask_cells_split (CArray *ca)
{
  CArray   *root;
  ca_size_t strides[CA_RANK_MAX];
  ca_size_t base = 0;
  if ( ! ca->mask || ! ca_is_stride_family(ca) ) return 0;
  ca_stride_compose_to_root((CAStride *) ca, &root, strides, &base);
  return ca->bytes != root->bytes;
}

static void
verify_mask_cells (VALUE klass, CArray *ca)
{
  if ( mask_cells_split(ca) ) {
    rb_raise(rb_eArgError,
             "%"PRIsVALUE" reinterprets the element size and carries a mask; "
             "its mask cells do not map one to one onto the parent's",
             klass);
  }
}

/* Why an array would be refused for reading, or NULL. */
static const char *
read_refusal (CArray *ca)
{
  if ( ca->data_type == CA_OBJECT ) {
    return "object arrays hold Ruby values, not numbers";
  }
  if ( mask_cells_split(ca) ) {
    return "it reinterprets the element size and carries a mask";
  }
  return NULL;
}

/* CArray::AddressBasis::Failure.  An exception raised while the arrays are
   checked, lent or taken back is extended with it; one raised by the block
   they are lent to is not.  Something that hands the arrays to code of its
   own can then tell a refusal or a failing array (a CAObject whose backing
   cannot be read) from a fault of that code. */
static VALUE mFailure;

static void
mark_failure (VALUE error)
{
  if ( RTEST(rb_obj_is_kind_of(error, rb_eException)) && ! OBJ_FROZEN(error) ) {
    rb_extend_object(error, mFailure);
  }
}

typedef struct {
  VALUE   klass;
  CArray *ca;
  int     writable;
} verify_args;

static VALUE
verify_array_body (VALUE argument)
{
  verify_args *a = (verify_args *) argument;
  /* A view takes its mask from its parent when first asked for it; one
     added to the parent after the view was made is not on ca->mask yet. */
  ca_update_mask(a->ca);
  verify_usable(a->klass, a->ca, a->writable);
  verify_mask_cells(a->klass, a->ca);
  return Qnil;
}

static void
verify_array (VALUE klass, CArray *ca, int writable)
{
  verify_args a;
  int         tag = 0;
  a.klass = klass;
  a.ca = ca;
  a.writable = writable;
  /* protect: marks the exception as a Failure and raises it again; nothing is held */
  rb_protect(verify_array_body, (VALUE) &a, &tag);
  if ( tag ) {
    mark_failure(rb_errinfo());
    rb_jump_tag(tag);
  }
}

static int
tier_for (CArray *ca)
{
  if ( ca_is_entity(ca) ) return TIER_ENTITY;
  if ( ca_is_stride_family(ca) && folds_to_an_entity(ca) ) return TIER_STRIDE;
  return TIER_XFER;
}

/* Attaches or transfers one array and answers where its first cell is,
   filling `strides` with how far apart the rest are.  This is everything a
   basis says that a kernel actually reads; the hash around it is for the
   callers that want to look. */
static char *
acquire_basis (open_state *state, int index, ca_size_t *strides)
{
  CArray   *ca = state->carrays[index];
  ca_size_t base = 0;
  char     *pointer;

  switch ( state->tier[index] ) {
  case TIER_ENTITY: {
    CArray *root = ca;
    ca_attach(root);   /* attach: released by open_ensure */
    state->roots[index] = root;
    state->attached_root[index] = 1;
    row_major_strides(ca, strides);
    pointer = ca->ptr;
    break;
  }

  case TIER_STRIDE: {
    CArray *root;
    ca_stride_compose_to_root((CAStride *) ca, &root, strides, &base);
    ca_attach(root);   /* attach: released by open_ensure */
    state->roots[index] = root;
    state->attached_root[index] = 1;
    pointer = root->ptr + base;
    break;
  }

  default: {
    /* Only the requested box crosses, never the whole view. */
    ca_size_t starts[CA_RANK_MAX], counts[CA_RANK_MAX], steps[CA_RANK_MAX];
    ca_size_t elements = 1, shift = 0, step;
    int8_t    k;
    char     *buffer;

    native_steps(ca, steps);
    read_box(state, index, ca, starts, counts);
    for ( k = 0; k < ca->ndim; k++ ) elements *= counts[k];

    /* ca_xfer_stride packs the box row-major, so the buffer's strides come
       from the box's own extents, not the view's. */
    step = ca->bytes;
    for ( k = ca->ndim - 1; k >= 0; k-- ) {
      strides[k] = step;
      step *= counts[k];
    }

    /* Recorded before the read: the read can raise, and open_ensure
       frees what state->region holds.  The counts stay zero until the
       read is done, so a buffer that was never filled is not written
       back. */
    /* A writable box keeps a second copy of what it read, so that the
       write-back can send only the cells the kernel changed (see
       put_changed). */
    buffer = ALLOC_N(char, (state->writable[index] ? 2 : 1)
                           * (elements > 0 ? elements : 1) * ca->bytes);
    for ( k = 0; k < ca->ndim; k++ ) {
      state->region_count[index * CA_RANK_MAX + k] = 0;
    }
    state->region[index] = buffer;
    if ( elements > 0 ) {
      ca_xfer_stride(ca, starts, counts, steps, buffer, CA_XFER_GET);
      if ( state->writable[index] ) {
        memcpy(buffer + elements * ca->bytes, buffer, elements * ca->bytes);
      }
    }

    for ( k = 0; k < ca->ndim; k++ ) {
      state->region_start[index * CA_RANK_MAX + k] = starts[k];
      state->region_count[index * CA_RANK_MAX + k] = counts[k];
      shift += starts[k] * strides[k];
    }
    /* Shifted so that the box's first cell lands on buffer[0], the way a
       view's base_offset shifts its parent's pointer. */
    pointer = buffer - shift;
    break;
  }
  }

  return pointer;
}

static VALUE
basis_for (open_state *state, int index)
{
  CArray   *ca = state->carrays[index];
  ca_size_t strides[CA_RANK_MAX];
  char     *pointer = acquire_basis(state, index, strides);
  VALUE     result;

  result = rb_hash_new();
  rb_hash_aset(result, ID2SYM(rb_intern("tier")), INT2NUM(state->tier[index]));
  rb_hash_aset(result, ID2SYM(rb_intern("pointer")),
               ULL2NUM((unsigned long long)(uintptr_t) pointer));
  rb_hash_aset(result, ID2SYM(rb_intern("strides")), size_array(strides, ca->ndim));
  rb_hash_aset(result, ID2SYM(rb_intern("dim")), size_array(ca->dim, ca->ndim));
  rb_hash_aset(result, ID2SYM(rb_intern("bytes")), LL2NUM((long long) ca->bytes));
  rb_hash_aset(result, ID2SYM(rb_intern("data_type")), INT2NUM(ca->data_type));
  rb_hash_aset(result, ID2SYM(rb_intern("writable")),
               state->writable[index] ? Qtrue : Qfalse);
  return result;
}

/* Each array's basis, with its mask's basis folded in under :mask_pointer
   and :mask_strides (nil when the array carries no mask). */
static VALUE
open_body (VALUE argument)
{
  open_state *state = (open_state *) argument;
  int i;
  for ( i = 0; i < state->count; i++ ) {
    VALUE basis = basis_for(state, i);
    if ( state->carrays[state->count + i] ) {
      VALUE mask = basis_for(state, state->count + i);
      rb_hash_aset(basis, ID2SYM(rb_intern("mask_pointer")),
                   rb_hash_aref(mask, ID2SYM(rb_intern("pointer"))));
      rb_hash_aset(basis, ID2SYM(rb_intern("mask_strides")),
                   rb_hash_aref(mask, ID2SYM(rb_intern("strides"))));
    } else {
      rb_hash_aset(basis, ID2SYM(rb_intern("mask_pointer")), Qnil);
      rb_hash_aset(basis, ID2SYM(rb_intern("mask_strides")), Qnil);
    }
    rb_ary_push(state->bases, basis);
  }
  {
    VALUE result;
    state->lent = 1;
    result = rb_yield(state->bases);
    state->body_done = 1;
    return result;
  }
}

typedef struct {
  CArray    *ca;
  ca_size_t *start;
  ca_size_t *count;
  ca_size_t *steps;
  char      *data;
  char      *read;      /* the box as it was read */
} write_back_args;

/* Sends back the cells whose bytes differ from what was read, one run
   along the last axis at a time.  Sending the whole box would also send the
   cells the kernel never wrote, and those do not come back unchanged
   through a view that converts -- a float64 array seen through an int32
   view reads 1.75 as 1 and would be left holding 1.0.  It would also
   overwrite what the kernel wrote to the same cells through another basis
   that addresses them in place. */
static VALUE
write_back (VALUE argument)
{
  write_back_args *w = (write_back_args *) argument;
  CArray   *ca    = w->ca;
  int8_t    nd    = ca->ndim;
  size_t    bytes = ca->bytes;
  ca_size_t inner = w->count[nd - 1];
  ca_size_t outer = 1;
  ca_size_t idx[CA_RANK_MAX], start[CA_RANK_MAX], count[CA_RANK_MAX];
  ca_size_t o, j, e;
  int8_t    k;

  for ( k = 0; k < nd - 1; k++ ) {
    outer *= w->count[k];
    idx[k] = 0;
    count[k] = 1;
  }
  for ( o = 0; o < outer; o++ ) {
    char *row  = w->data + o * inner * bytes;
    char *read = w->read + o * inner * bytes;
    for ( k = 0; k < nd - 1; k++ ) start[k] = w->start[k] + idx[k];
    j = 0;
    while ( j < inner ) {
      if ( ! memcmp(row + j * bytes, read + j * bytes, bytes) ) { j++; continue; }
      e = j + 1;
      while ( e < inner && memcmp(row + e * bytes, read + e * bytes, bytes) ) e++;
      start[nd - 1] = w->start[nd - 1] + j;
      count[nd - 1] = e - j;
      ca_xfer_stride(ca, start, count, w->steps, row + j * bytes, CA_XFER_PUT);
      j = e;
    }
    for ( k = nd - 2; k >= 0; k-- ) {
      if ( ++idx[k] < w->count[k] ) break;
      idx[k] = 0;
    }
  }
  return Qnil;
}

/* Closes in reverse order, and runs whether or not the kernel raised.  A
   write-back that raises -- the array's own transfer slot failing -- is
   set aside so that every other region is still written and freed and
   every root detached; the block's own exception, if it raised, wins. */
static VALUE
sync_root (VALUE root)
{
  ca_sync((CArray *) root);
  return Qnil;
}

static VALUE
open_ensure (VALUE argument)
{
  open_state *state = (open_state *) argument;
  int i;
  /* Raised before the block was entered: by lending an array */
  if ( ! state->lent ) mark_failure(rb_errinfo());
  for ( i = state->slots - 1; i >= 0; i-- ) {
    CArray *ca = state->carrays[i];
    if ( ca == NULL ) continue;
    /* A tier-1 or tier-2 basis addresses the root's own memory; the root is
       synced before it is detached, for the entity that keeps its cells
       elsewhere while attached (the mask of a CAObject that has mask
       hooks).  A region buffer is sent back cell by cell. */
    if ( state->region[i] ) {
      ca_size_t elements = 1;
      int8_t k;
      for ( k = 0; k < ca->ndim; k++ ) {
        elements *= state->region_count[i * CA_RANK_MAX + k];
      }
      if ( state->writable[i] && elements > 0 ) {
        ca_size_t       steps[CA_RANK_MAX];
        write_back_args w;
        int             tag = 0;
        native_steps(ca, steps);
        w.ca    = ca;
        w.start = &state->region_start[i * CA_RANK_MAX];
        w.count = &state->region_count[i * CA_RANK_MAX];
        w.steps = steps;
        w.data  = state->region[i];
        w.read  = state->region[i] + elements * ca->bytes;
        /* protect: keeps the error so that every region is written back first */
        rb_protect(write_back, (VALUE) &w, &tag);
        if ( tag ) {
          if ( NIL_P(state->put_error) ) {
            state->put_error = rb_errinfo();
          }
          rb_set_errinfo(Qnil);
        }
      }
      xfree(state->region[i]);
    }
    if ( state->attached_root[i] ) {
      if ( ! ca_is_readonly(state->roots[i]) ) {
        int tag = 0;
        /* protect: keeps the error so that every root is detached first */
        rb_protect(sync_root, (VALUE) state->roots[i], &tag);
        if ( tag ) {
          if ( NIL_P(state->put_error) ) {
            state->put_error = rb_errinfo();
          }
          rb_set_errinfo(Qnil);
        }
      }
      ca_detach(state->roots[i]);
    }
  }
  xfree(state->block);
  if ( state->body_done && RTEST(rb_obj_is_kind_of(state->put_error,
                                                   rb_eException)) ) {
    mark_failure(state->put_error);
    rb_exc_raise(state->put_error);
  }
  return Qnil;
}

/* What a kernel is handed, rather than what a reader wants to see.
 *
 * The hash form above exists so that a caller can ask an array how it was
 * opened.  A kernel never asks: it packs the pointers and the strides into
 * four buffers and passes their addresses to the C.  Building a Hash and an
 * Array per array so that Ruby can immediately pack them back into bytes is
 * a round trip through the object heap that nothing looks at, and it cost
 * more than the opening did.  So this writes the four buffers directly.
 *
 * An array with no mask still takes its slots in the mask strides, one per
 * axis of its own, zero.  Its own rank and not the kernel's: the generated C
 * finds an array's mask strides at the sum of the ranks of the arrays before
 * it, and an operand of lower rank than the kernel -- a row broadcast over a
 * grid -- padded to the kernel's rank moved every mask after it.
 */
static VALUE
packed_body (VALUE argument)
{
  open_state     *state   = (open_state *) argument;
  int             count   = state->count;
  int             i;
  long            stride_slots = 0, mask_stride_slots = 0;
  volatile VALUE pointers, strides, mask_pointers, mask_strides;
  uint64_t       *pointer_slot, *mask_pointer_slot;
  int64_t        *stride_slot, *mask_stride_slot;

  for ( i = 0; i < count; i++ ) {
    stride_slots += state->carrays[i]->ndim;
    mask_stride_slots += state->carrays[count + i]
                       ? state->carrays[count + i]->ndim
                       : state->carrays[i]->ndim;
  }

  pointers      = rb_str_new(NULL, (long) (count * sizeof(uint64_t)));
  mask_pointers = rb_str_new(NULL, (long) (count * sizeof(uint64_t)));
  strides       = rb_str_new(NULL, stride_slots * (long) sizeof(int64_t));
  mask_strides  = rb_str_new(NULL, mask_stride_slots * (long) sizeof(int64_t));

  pointer_slot      = (uint64_t *) RSTRING_PTR(pointers);
  mask_pointer_slot = (uint64_t *) RSTRING_PTR(mask_pointers);
  stride_slot       = (int64_t *)  RSTRING_PTR(strides);
  mask_stride_slot  = (int64_t *)  RSTRING_PTR(mask_strides);

  for ( i = 0; i < count; i++ ) {
    CArray   *ca = state->carrays[i];
    ca_size_t own[CA_RANK_MAX];
    char     *pointer = acquire_basis(state, i, own);
    int8_t    k;

    *pointer_slot++ = (uint64_t)(uintptr_t) pointer;
    for ( k = 0; k < ca->ndim; k++ ) *stride_slot++ = (int64_t) own[k];

    if ( state->carrays[count + i] ) {
      CArray   *mask = state->carrays[count + i];
      ca_size_t mask_own[CA_RANK_MAX];
      char     *mask_pointer = acquire_basis(state, count + i, mask_own);
      *mask_pointer_slot++ = (uint64_t)(uintptr_t) mask_pointer;
      for ( k = 0; k < mask->ndim; k++ ) *mask_stride_slot++ = (int64_t) mask_own[k];
    } else {
      *mask_pointer_slot++ = 0;
      for ( k = 0; k < ca->ndim; k++ ) *mask_stride_slot++ = 0;
    }
  }
  /* The slots point into the four Strings, and acquire_basis allocates:
     a String the stack holds is pinned, so compaction leaves it be. */

  {
    VALUE result;
    state->lent = 1;
    result = rb_yield_values(4, pointers, strides, mask_pointers, mask_strides);
    state->body_done = 1;
    return result;
  }
}

/* Allocates the state for n arrays and fills it: the arrays and their masks,
   their tiers, which ones are written, and the boxes.  The caller has
   checked every argument already: nothing here raises, so a refusal never
   finds a block to free.  `box_start` / `box_count` may be NULL (every
   array whole), and an entry of them may be NULL (that array whole). */
static void
ab_prepare (open_state *state, int n, CArray **arrays, const int *writable,
            const ca_size_t *const *box_start, const ca_size_t *const *box_count)
{
  int i;

  state->count = n;
  state->slots = n * 2;
  /* One allocation, carved up.  Every array here is the same length in
     slots and lives exactly as long as the open, so there is nothing for
     separate lifetimes to buy -- and this is a per-call cost on a path
     whose whole point is to be cheap enough to cross often.  Zeroed once
     as a block, which is also what the slots want to start as: a NULL
     array, a NULL root, not writable, not attached, no region, no box. */
  {
    size_t m        = (size_t) state->slots + 1;
    size_t pointers = ROUND_UP_8(m * sizeof(CArray *));
    size_t chars    = ROUND_UP_8(m * sizeof(char *));
    size_t sizes    = ROUND_UP_8(m * CA_RANK_MAX * sizeof(ca_size_t));
    size_t ints     = ROUND_UP_8(m * sizeof(int));
    size_t bases    = ROUND_UP_8((size_t) (n + 1) * sizeof(ca_address_basis_t));
    size_t total = 2 * pointers + chars + 4 * sizes + 4 * ints + bases;
    char  *p;
    state->block = ALLOC_N(char, total);
    MEMZERO(state->block, char, total);
    p = state->block;
    state->carrays       = (CArray **)  p; p += pointers;
    state->roots         = (CArray **)  p; p += pointers;
    state->region        = (char **)    p; p += chars;
    state->region_start  = (ca_size_t *) p; p += sizes;
    state->region_count  = (ca_size_t *) p; p += sizes;
    state->box_start     = (ca_size_t *) p; p += sizes;
    state->box_count     = (ca_size_t *) p; p += sizes;
    state->tier          = (int *)      p; p += ints;
    state->writable      = (int *)      p; p += ints;
    state->attached_root = (int *)      p; p += ints;
    state->has_box       = (int *)      p; p += ints;
    state->c_bases       = (ca_address_basis_t *) p;
  }
  state->lent = 0;
  state->body_done = 0;
  state->put_error = Qnil;

  for ( i = 0; i < n; i++ ) {
    CArray *ca = arrays[i];
    state->carrays[i]  = ca;
    state->writable[i] = writable ? writable[i] : 0;
    state->tier[i]     = tier_for(ca);
    if ( box_start && box_start[i] ) {
      state->has_box[i] = 1;
      memcpy(&state->box_start[i * CA_RANK_MAX], box_start[i],
             ca->ndim * sizeof(ca_size_t));
      memcpy(&state->box_count[i * CA_RANK_MAX], box_count[i],
             ca->ndim * sizeof(ca_size_t));
    }
    if ( ca->mask ) {
      CArray *mask = ca->mask;
      state->carrays[n + i]  = mask;
      state->writable[n + i] = state->writable[i];
      state->tier[n + i]     = tier_for(mask);
      /* The mask is the array's shape, so the array's box is its box: a
         tier-3 mask moves the cells the kernel asked for, not all of them. */
      if ( state->has_box[i] ) {
        state->has_box[n + i] = 1;
        memcpy(&state->box_start[(n + i) * CA_RANK_MAX], box_start[i],
               ca->ndim * sizeof(ca_size_t));
        memcpy(&state->box_count[(n + i) * CA_RANK_MAX], box_count[i],
               ca->ndim * sizeof(ca_size_t));
      }
    }
  }
}

/*
 * Opens every array, yields what it opened, and closes them all on the way
 * out -- including when the block raises.
 *
 * With four arguments the block is handed one basis hash per array, which is
 * the form to read an array's opening in.  Given a fifth that is true, it is
 * handed the four packed buffers a kernel passes to the C instead: pointers,
 * strides, mask pointers, mask strides.
 */
static VALUE
address_basis_open (int argc, VALUE *argv, VALUE module)
{
  VALUE arrays, writable_flags, box_start, box_count, packed;
  open_state state;
  int i, n;

  rb_scan_args(argc, argv, "23", &arrays, &writable_flags, &box_start,
               &box_count, &packed);
  Check_Type(arrays, T_ARRAY);
  Check_Type(writable_flags, T_ARRAY);
  if ( NIL_P(box_start) != NIL_P(box_count) ) {
    rb_raise(rb_eArgError, "%s: a region needs both starts and counts",
                           ca_calling_method_name());
  }
  if ( ! NIL_P(box_start) ) {
    Check_Type(box_start, T_ARRAY);
    Check_Type(box_count, T_ARRAY);
    if ( RARRAY_LEN(box_start) != RARRAY_LEN(arrays) ||
         RARRAY_LEN(box_count) != RARRAY_LEN(arrays) ) {
      rb_raise(rb_eArgError, "%s: one region per array is required",
                             ca_calling_method_name());
    }
  }
  if ( RARRAY_LEN(arrays) != RARRAY_LEN(writable_flags) ) {
    rb_raise(rb_eArgError, "%s: one writable flag per array is required",
                           ca_calling_method_name());
  }
  n = (int) RARRAY_LEN(arrays);

  /* Every argument is checked before the state is allocated: a refusal
     raises, and it must find nothing to free. */
  for ( i = 0; i < n; i++ ) {
    volatile VALUE object = rb_ary_entry(arrays, i);
    CArray *ca;
    GetCArray(object, ca);
    verify_array(rb_obj_class(object), ca, RTEST(rb_ary_entry(writable_flags, i)));
    verify_box(box_start, box_count, i, ca);
  }

  {
    /* The boxes and flags in C form, on the stack: they are copied into
       the state, and nothing below raises before that. */
    /* Laid out widest first, so every part is aligned. */
    volatile VALUE vholder = 0;
    CArray   **carrays = (CArray **) ALLOCV(vholder, (size_t) n * (sizeof(CArray *)
                           + 2 * sizeof(ca_size_t *)
                           + 2 * CA_RANK_MAX * sizeof(ca_size_t)
                           + sizeof(int)) + 1);
    const ca_size_t **bs = (const ca_size_t **) (carrays + n);
    const ca_size_t **bc = bs + n;
    ca_size_t *cells   = (ca_size_t *) (bc + n);
    int       *flags   = (int *) (cells + (size_t) n * 2 * CA_RANK_MAX);
    for ( i = 0; i < n; i++ ) {
      volatile VALUE   object = rb_ary_entry(arrays, i);
      VALUE   starts = NIL_P(box_start) ? Qnil : rb_ary_entry(box_start, i);
      VALUE   counts = NIL_P(box_count) ? Qnil : rb_ary_entry(box_count, i);
      int8_t  k;
      GetCArray(object, carrays[i]);
      flags[i] = RTEST(rb_ary_entry(writable_flags, i));
      bs[i] = bc[i] = NULL;
      if ( ! NIL_P(starts) ) {
        ca_size_t *s0 = cells + (size_t) i * 2 * CA_RANK_MAX;
        ca_size_t *c0 = s0 + CA_RANK_MAX;
        for ( k = 0; k < carrays[i]->ndim; k++ ) {
          s0[k] = NUM2LL(rb_ary_entry(starts, k));
          c0[k] = NUM2LL(rb_ary_entry(counts, k));
        }
        bs[i] = s0;
        bc[i] = c0;
      }
    }
    ab_prepare(&state, n, carrays, flags, bs, bc);
    ALLOCV_END(vholder);
  }
  /* Our own copy: the caller's Array can be emptied inside the block, and
     the arrays it held are attached until open_ensure has run. */
  state.arrays = rb_ary_dup(arrays);
  state.bases  = rb_ary_new_capa(n);

  /* state lives in this frame while the body runs, which pins its fields */
  return RTEST(packed)
    ? rb_ensure(packed_body, (VALUE) &state, open_ensure, (VALUE) &state)
    : rb_ensure(open_body, (VALUE) &state, open_ensure, (VALUE) &state);
}

/* The body of ca_with_address_bases: lends each array's basis, then runs
   the caller's body on them. */
/* recursion: calls the c_body field of the state, not itself */
static VALUE
c_body (VALUE argument)
{
  open_state *state = (open_state *) argument;
  int i;
  for ( i = 0; i < state->count; i++ ) {
    ca_address_basis_t *b = &state->c_bases[i];
    b->ptr      = acquire_basis(state, i, b->strides);
    b->writable = state->writable[i];
    if ( state->carrays[state->count + i] ) {
      b->mask = (boolean8_t *) acquire_basis(state, state->count + i,
                                             b->mask_strides);
    }
  }
  {
    VALUE result;
    state->lent = 1;
    result = state->c_body(state->c_bases, state->c_arg);
    state->body_done = 1;
    return result;
  }
}

VALUE
ca_with_address_bases (int32_t n, CArray **arrays, const int *writable,
                       const ca_size_t *const *box_start,
                       const ca_size_t *const *box_count,
                       VALUE (*body)(ca_address_basis_t *bases, VALUE arg),
                       VALUE arg)
{
  open_state state;
  int32_t    i;
  int8_t     k;

  if ( n < 0 || (n > 0 && arrays == NULL) || body == NULL ) {
    rb_raise(rb_eArgError, "ca_with_address_bases: no arrays or no body");
  }
  if ( (box_start == NULL) != (box_count == NULL) ) {
    rb_raise(rb_eArgError,
             "ca_with_address_bases: a region needs both starts and counts");
  }
  /* Every argument is checked before the state is allocated. */
  for ( i = 0; i < n; i++ ) {
    CArray *ca = arrays[i];
    VALUE   klass;
    if ( ca == NULL ) {
      rb_raise(rb_eArgError, "ca_with_address_bases: array %d is NULL", (int) i);
    }
    /* a CAObject (a Face among them) is named by its own class */
    klass = ca_is_caobject(ca) ? rb_obj_class(((CAObject *) ca)->self)
                               : ca_class[ca->obj_type];
    verify_array(klass, ca, writable ? writable[i] : 0);
    if ( box_start && ((box_start[i] == NULL) != (box_count[i] == NULL)) ) {
      rb_raise(rb_eArgError,
               "ca_with_address_bases: a region needs both starts and counts");
    }
    if ( box_start && box_start[i] ) {
      for ( k = 0; k < ca->ndim; k++ ) {
        if ( outside_axis(box_start[i][k], box_count[i][k], ca->dim[k]) ) {
          rb_raise(rb_eArgError,
                   "ca_with_address_bases: the requested region falls outside "
                   "the array on axis %d",
                   (int) k);
        }
      }
    }
  }

  ab_prepare(&state, (int) n, arrays, writable, box_start, box_count);
  state.arrays = Qnil;
  state.bases  = Qnil;
  state.c_body = body;
  state.c_arg  = arg;
  return rb_ensure(c_body, (VALUE) &state, open_ensure, (VALUE) &state);
}

/* Reports how an array would be opened, without opening it. */
static VALUE
address_basis_classify (VALUE module, volatile VALUE object)
{
  CArray *ca;
  VALUE   result;
  int     tier;

  GetCArray(object, ca);
  ca_update_mask(ca);
  tier = tier_for(ca);

  result = rb_hash_new();
  rb_hash_aset(result, ID2SYM(rb_intern("tier")), INT2NUM(tier));
  rb_hash_aset(result, ID2SYM(rb_intern("entity")), ca_is_entity(ca) ? Qtrue : Qfalse);
  rb_hash_aset(result, ID2SYM(rb_intern("stride_family")),
               ca_is_stride_family(ca) ? Qtrue : Qfalse);
  rb_hash_aset(result, ID2SYM(rb_intern("read_only")), ca_is_readonly(ca) ? Qtrue : Qfalse);
  rb_hash_aset(result, ID2SYM(rb_intern("masked")), ca_has_mask(ca) ? Qtrue : Qfalse);
  rb_hash_aset(result, ID2SYM(rb_intern("dim")), size_array(ca->dim, ca->ndim));
  rb_hash_aset(result, ID2SYM(rb_intern("bytes")), LL2NUM((long long) ca->bytes));
  rb_hash_aset(result, ID2SYM(rb_intern("data_type")), INT2NUM(ca->data_type));
  {
    const char *refusal = read_refusal(ca);
    rb_hash_aset(result, ID2SYM(rb_intern("refusal")),
                 refusal ? rb_str_new_cstr(refusal) : Qnil);
  }
  return result;
}

/* The tier alone, for a caller that only wants to know which of the three
   an array would be opened at: classify builds a Hash to say it. */
static VALUE
address_basis_tier (VALUE module, volatile VALUE object)
{
  CArray *ca;
  GetCArray(object, ca);
  return INT2NUM(tier_for(ca));
}

/* ------------------------------------------------------------------- */

/* The call of a sweep, with the parts locked: a view that runs Ruby while
   it hands over its cells (a CAObject) could otherwise resize a part under
   the pointer the slab writes through. */
typedef struct {
  ca_cslab_r_t   function;
  const char    *fsync;
  int            n;
  const VALUE   *arrays;
  void         **table;
  volatile VALUE *parts;
  int            nparts;
  int            nlocked;    /* parts[0..nlocked) were considered for a lock */
} address_basis_sweep_call_t;

/* Whether parts[i] is a String to lock: not frozen, and not one that an
   earlier part already is. */
static int
address_basis_sweep_locks (address_basis_sweep_call_t *c, int i)
{
  int k;
  if ( OBJ_FROZEN(c->parts[i]) ) return 0;
  for ( k = 0; k < i; k++ ) {
    if ( c->parts[k] == c->parts[i] ) return 0;
  }
  return 1;
}

static VALUE
address_basis_sweep_body (VALUE arg)
{
  address_basis_sweep_call_t *c = (address_basis_sweep_call_t *) arg;
  const VALUE *a = c->arrays;
  for ( ; c->nlocked < c->nparts; c->nlocked++ ) {
    if ( address_basis_sweep_locks(c, c->nlocked) ) {
      rb_str_locktmp(c->parts[c->nlocked]);
    }
  }
  switch ( c->n ) {
  case 1: ca_call_cslab_1_r(c->function, c->fsync, a[0], c->table); break;
  case 2: ca_call_cslab_2_r(c->function, c->fsync, a[0], a[1], c->table); break;
  case 3: ca_call_cslab_3_r(c->function, c->fsync, a[0], a[1], a[2], c->table); break;
  case 4: ca_call_cslab_4_r(c->function, c->fsync, a[0], a[1], a[2], a[3],
                            c->table); break;
  case 5: ca_call_cslab_5_r(c->function, c->fsync, a[0], a[1], a[2], a[3], a[4],
                            c->table); break;
  case 6: ca_call_cslab_6_r(c->function, c->fsync, a[0], a[1], a[2], a[3], a[4],
                            a[5], c->table); break;
  case 7: ca_call_cslab_7_r(c->function, c->fsync, a[0], a[1], a[2], a[3], a[4],
                            a[5], a[6], c->table); break;
  }
  return Qnil;
}

static VALUE
address_basis_sweep_unlock (VALUE arg)
{
  address_basis_sweep_call_t *c = (address_basis_sweep_call_t *) arg;
  int i;
  for ( i = 0; i < c->nlocked; i++ ) {
    if ( address_basis_sweep_locks(c, i) ) {
      rb_str_unlocktmp(c->parts[i]);
    }
  }
  return Qnil;
}

/*
 * call-seq:
 *   CArray::AddressBasis.sweep(function, fsync, arrays, *parts) -> nil
 *
 * Runs ca_call_cslab_N_r over `arrays` with the slab function at the address
 * `function`, and hands it as `userdata` a table of pointers to the bytes of
 * each of `parts`, in order.
 *
 * This is what a consumer did through Fiddle: copy the parts into memory
 * from malloc, write the table in front of them, and call the family member
 * for the arity.  The copy was there because a String's bytes may be moved
 * by GC compaction, and the sweep allocates -- so a collection can run
 * between taking an address and the slab reading it.  It is not needed
 * here: every part is also held in an array on the machine stack for the
 * length of this call, and an object referenced from there is pinned.  The
 * VM stack is not enough by itself -- a splat of 128 or more arguments
 * reaches a C method as a heap array, whose elements compaction moves.
 * The machine stack is why the parts are limited to 1024.
 *
 * A part that is not frozen is the slab's to write (an error slot), and is
 * made unshared first so the write lands in that String alone.  A frozen
 * part is read only.  Each part has to start on an 8-byte boundary, since a
 * slab reads doubles and int64s out of them.
 */
static VALUE
address_basis_sweep (int argc, VALUE *argv, VALUE module)
{
  volatile VALUE rfunction, rfsync, rarrays;
  ca_cslab_r_t function;
  char fsync[8];
  volatile VALUE vholder = 0;
  void **table;
  volatile VALUE arrays[7];
  volatile VALUE *parts;
  address_basis_sweep_call_t call;
  int i, n, nparts;

  rb_reject_options(rb_pop_options(&argc, &argv));
  rb_check_arity(argc, 3, UNLIMITED_ARGUMENTS);
  rfunction = argv[0];
  rfsync    = argv[1];
  rarrays   = argv[2];
  nparts    = argc - 3;

  if ( nparts > 1024 ) {
    rb_raise(rb_eArgError, "%s: a sweep takes at most 1024 parts, got %d",
             ca_calling_method_name(), nparts);
  }
  /* Held on the machine stack, which the GC scans conservatively and so
     pins.  argv is not written: it may be the storage of a heap array. */
  parts = ALLOCA_N(VALUE, nparts > 0 ? nparts : 1);
  for ( i = 0; i < nparts; i++ ) {
    parts[i] = argv[3 + i];
  }

  Check_Type(rarrays, T_ARRAY);
  n = (int) RARRAY_LEN(rarrays);
  if ( n < 1 || n > 7 ) {
    rb_raise(rb_eArgError, "%s: a sweep takes 1 to 7 arrays, got %d",
             ca_calling_method_name(), n);
  }
  {
    /* Copied: nothing may change it while the sweep reads it. */
    const char *f = StringValueCStr(rfsync);
    long len = (long) strlen(f);
    if ( len != n ) {
      rb_raise(rb_eArgError, "%s: fsync has %ld characters for %d arrays",
               ca_calling_method_name(), len, n);
    }
    memcpy(fsync, f, (size_t) n);
    fsync[n] = '\0';
  }
  for ( i = 0; i < n; i++ ) {
    if ( fsync[i] != '0' && fsync[i] != '1' ) {
      rb_raise(rb_eArgError,
               "%s: fsync character %d is '%c', not '0' (read) or '1' (written)",
               ca_calling_method_name(), i, fsync[i]);
    }
  }
  function = (ca_cslab_r_t) (uintptr_t) NUM2ULL(rfunction);
  if ( ! function ) {
    rb_raise(rb_eArgError, "%s: the slab function's address is zero",
             ca_calling_method_name());
  }

  /* Copied onto the machine stack, which pins them: the list itself can be
     changed by Ruby that runs during the sweep. */
  for ( i = 0; i < n; i++ ) {
    arrays[i] = RARRAY_AREF(rarrays, i);
  }
  for ( i = 0; i < n; i++ ) {
    if ( ! rb_obj_is_kind_of(arrays[i], rb_cCArray) ) {
      rb_raise(rb_eTypeError, "%s: array %d is not a CArray",
               ca_calling_method_name(), i);
    }
  }

  for ( i = 0; i < nparts; i++ ) {
    volatile VALUE part = parts[i];
    StringValue(part);
    parts[i] = part;
    if ( ! OBJ_FROZEN(part) ) {
      rb_str_modify(part);
    }
    if ( (uintptr_t) RSTRING_PTR(part) & 7 ) {
      rb_raise(rb_eArgError, "%s: part %d does not start on an 8-byte boundary",
               ca_calling_method_name(), i);
    }
  }

  /* Taken after every check, so a refusal has nothing to free.  The sweep
     itself can raise (a shape that will not broadcast); then the table is
     left to ALLOCV's own holder, which the GC reclaims. */
  table = ALLOCV_N(void *, vholder, nparts > 0 ? nparts : 1);
  for ( i = 0; i < nparts; i++ ) {
    table[i] = RSTRING_PTR(parts[i]);
  }

  call.function = function;
  call.fsync    = fsync;
  call.n        = n;
  call.arrays   = (const VALUE *) arrays;
  call.table    = table;
  call.parts    = parts;
  call.nparts   = nparts;
  call.nlocked  = 0;
  rb_ensure(address_basis_sweep_body, (VALUE) &call,
            address_basis_sweep_unlock, (VALUE) &call);

  ALLOCV_END(vholder);
  return Qnil;
}

/* ------------------------------------------------------------------- */
/* Init_carray_address_basis                                            */
/* ------------------------------------------------------------------- */

void
Init_carray_address_basis (void)
{
  VALUE mAddressBasis = rb_define_module_under(rb_cCArray, "AddressBasis");

  rb_define_singleton_method(mAddressBasis, "open", address_basis_open, -1);
  rb_define_singleton_method(mAddressBasis, "classify",
                             address_basis_classify, 1);
  rb_define_singleton_method(mAddressBasis, "tier", address_basis_tier, 1);
  rb_define_singleton_method(mAddressBasis, "sweep", address_basis_sweep, -1);

  rb_define_const(mAddressBasis, "TIER_ENTITY", INT2NUM(TIER_ENTITY));
  rb_define_const(mAddressBasis, "TIER_STRIDE", INT2NUM(TIER_STRIDE));
  rb_define_const(mAddressBasis, "TIER_XFER", INT2NUM(TIER_XFER));

  mFailure = rb_define_module_under(mAddressBasis, "Failure");
}
