/* ---------------------------------------------------------------------------

  carray_slab.h

  This header is internal to carray and carries no contract.  It is not
  installed; it ships in the gem's ext/ directory only because carray is
  built from it there.

  The state of one call of the slab iterator.  Each `CArray#map_slab` /
  `#reduce_slab` / `#each_slab` entry heap-allocates a zeroed
  `ca_slab_iter_state_t` under a guard from `ca_window_guard_arm`
  (slab_state_new), fills it with `slab_state_init`, which acquires
  nothing, and runs `slab_state_run_body` and `slab_state_finish` under
  `rb_ensure`, so the kernel iterator states and the scratch buffers are
  released on both normal and exceptional exit.  If the block's Fiber is
  abandoned mid-walk, the guard's finalizer runs `slab_state_finish`.

  The walk goes through the kernel iterator (ext/ca_kernel_iterator.h).

  `ca_detach(slab_view)` is never called in finish: the slab buffer
  belongs to the kernel iterator state or to this state, and a detach
  would free it as if slab_view owned it.  Finish drops the slab_view
  VALUE handle instead, and GC reclaims the CAStride wrapper without
  freeing the borrowed ptr.

  --------------------------------------------------------------------------- */

#ifndef CARRAY_SLAB_H
#define CARRAY_SLAB_H 1

#include "carray.h"
#include "ca_kernel_iterator.h"

/* Which method the call serves.  reduce_slab has two forms: with `init:`
   the block is yielded per element of a fiber (REDUCE_FIBER), without it
   the block receives the whole slab (REDUCE_SLAB).  The form is fixed by
   the entry point before slab_state_init, and slab_state_run_body
   switches on it once per call. */
typedef enum {
  CA_SLAB_FORM_MAP          = 0,
  CA_SLAB_FORM_REDUCE_FIBER = 1,   /* `init:` given, per-element yield */
  CA_SLAB_FORM_REDUCE_SLAB  = 2,   /* `init:` absent, per-slab block scalar */
  CA_SLAB_FORM_EACH         = 3
} ca_slab_form_t;

/* How the slab view reaches the cells: aliasing the source, or through a
   scratch buffer.  carray_slab.c does not set the `mode` field of the
   state; a slab view read through a scratch buffer has a non-nil
   `carrier`. */
typedef enum {
  CA_SLAB_MODE_ALIAS           = 0,
  CA_SLAB_MODE_SCRATCH_CONTIG  = 1,
  CA_SLAB_MODE_SCRATCH_STRIDED = 2
} ca_slab_mode_t;

/* The state of one call.  The guard from ca_window_guard_arm marks the
   VALUE fields.  The kernel iterator states (`t1`, `t1_out`) and the
   own_*_scratch buffers are heap-allocated and freed by slab_state_finish.
   The other resources (carrier / output / *_slab_view) are CArray VALUEs
   that GC reclaims; finish sets the slab view and carrier handles to
   Qnil. */
typedef struct ca_slab_iter_state {
  VALUE  self;              /* source CArray (= @reference compatible) */
  VALUE  slab_view;         /* CAStride view, per-iter ptr mutate target */
  VALUE  carrier;           /* SCRATCH mode owning CArray, Qnil in ALIAS */
  VALUE  mask_carrier;      /* unused (always Qnil): the mask sibling
                               is owned by `carrier` through its C-level
                               mask field and needs no Ruby pin of its
                               own */
  VALUE  output;            /* map_slab output / reduce_slab accumulator */
  VALUE  output_slab_view;  /* write-side CAStride, Qnil unless MAP */
  ca_iter_state *t1;        /* kernel iterator state (READ side), heap, freed in finish */
  ca_iter_state *t1_out;    /* kernel iterator state (WRITE side, MAP only), heap */
  uint8_t  t1_started;      /* 1 once t1 init_l2 returned OK (= finish gate) */
  uint8_t  t1_out_started;  /* 1 once t1_out init_l2 returned OK */
  int8_t   form;            /* ca_slab_form_t */
  int8_t   mode;            /* ca_slab_mode_t */
  int8_t   slab_ndim;       /* number of slab axes */
  int8_t   slab_axes[CA_RANK_MAX];
  int8_t   out_data_type;       /* output data_type (MAP / REDUCE forms) */
  ca_size_t out_bytes;      /* output element size in bytes */
  VALUE    init_val;        /* REDUCE_FIBER initial accumulator, Qnil if N/A */

  /* Own gather/scatter scratch for a slab of more than one axis that
     cannot be lent in place: allocated when slab_ndim > 1 and the walk
     does not read the source in place with row-major contiguous slab
     strides; freed in finish.  Independent of the kernel iterator's own
     scratch.                                                             */
  char        *own_data_scratch;       /* per-iter K-D gather (input side) */
  boolean8_t  *own_mask_scratch;       /* per-iter K-D gather (input mask) */
  char        *own_out_scratch;        /* per-iter K-D scatter (map output) */
  ca_size_t    own_scratch_elements;   /* Π slab_dims (= scratch size in cells) */
} ca_slab_iter_state_t;

#endif /* CARRAY_SLAB_H */
