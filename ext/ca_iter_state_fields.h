/* ---------------------------------------------------------------------------

  ca_iter_state_fields.h -- the engine's fields of ca_iter_state

  This header is internal to carray and carries no contract: anything in
  it may change or go away in any release, 3.x patch releases included.
  It is not installed (see ext/extconf.rb $INSTALLFILES).

  It contains only field declarations.  ca_kernel_iterator.h includes it
  once, inside the definition of ca_iter_state, and only when carray
  itself is built; there the fields share the bytes after the frozen
  fields with _carray_private.  It has no include guard and is not
  included anywhere else.  The types of the fields are declared before
  the struct (ca_axis_desc_t and ca_op_prefix_axis_t in
  ca_axis_descriptor.h).

  --------------------------------------------------------------------------- */

  /* --- inputs (fixed at init) --- */
  struct _CArray   *src;
  uint8_t           src_kind;          /* CA_ITER_SRC_* */
  int8_t            level;             /* 1=L1 contig, 2=L2 strided */
  ca_slab_policy_t  policy;
  int8_t            ndim;
  int8_t            naxes;             /* AXES policy axis count */
  void             *pair;              /* the other state of a two-state
                                          walk (ca_iter_state_init_l2_paired),
                                          else NULL; finished with this one
                                          when the walk raises */
  uint32_t          flags;
  ca_size_t         bytes;             /* element size                     */

  /* --- CAStride compose-fold cache (L2 alias path) ---
     For CAStride-family sources at L2, init_l2 runs
     ca_stride_compose_to_root once to get the root + per-axis
     byte strides + base offset, recorded here.  These are engine
     bookkeeping, not part of the author contract (a kernel reads the
     slab_* / outer_* fields).  The walk itself steps from composed_base
     by outer_strides (below), which init builds from the composed
     strides.  Inline CA_RANK_MAX array (no heap alloc).

     root is the array init attaches and finish detaches:
       - the compose-fold root of an L2 CAStride walk (an entity, or a
         view that lends memory), whose memory the slabs are cut from
       - the parent of a descriptor view, on every descriptor route.  On
         the strided route (DESC_STRIDED) the slabs are cut from its
         memory; on the L1 descriptor walk, PER_SLAB / PER_SLAB_HOIST
         and DESC_WHOLE (SHIFT_WHOLE_VIEW included) the descriptor
         engine gathers from it into a scratch of the walk's own (once,
         or per slab for PER_SLAB) and the kernel reads the scratch, but
         root stays attached until finish.
     NULL when the walk reads src itself, a scratch filled through the
     view's own transfer, or a CAStack's parents. */
  struct _CArray   *root;              /* attached at init, detached (or
                                          synced and detached, on WRITE)
                                          by finish                        */
  ca_size_t         composed_strides[CA_RANK_MAX]; /* byte units           */
  ca_size_t         composed_base;     /* byte offset from root->ptr       */

  /* --- descriptor framework cache (descriptor sources) ---
     For CASelectAxis / CAGrid / CASelect / CAWindow / CAShift, init runs
     the view's *_describe_axes once then
     reuses the descriptor engine's substrate (ca_axis_dispatch_prepare / _layout /
     _classify_prefix) to derive the slab layout.  Cached inline so
     next_slab walks the prefix axes without re-doing the analysis. */
  ca_axis_desc_t      descs[CA_RANK_MAX];          /* post-merge axes */
  ca_size_t           pstrides[CA_RANK_MAX];       /* parent byte strides */
  ca_size_t           mdim[CA_RANK_MAX];           /* effective parent dims */
  ca_op_prefix_axis_t prefix[CA_RANK_MAX];         /* pre-classified prefix */
  ca_size_t           parent_axis_dims[CA_RANK_MAX]; /* from describe_axes */
  int8_t              desc_ndim;
  int8_t              slab_start;                  /* prefix axes [0..slab_start) */
  ca_size_t           slab_base;                   /* slab base byte offset */
  ca_size_t           slab_bytes_desc;             /* descriptor slab span */
  ca_size_t           total_elements;              /* view.elements snapshot */

  /* --- iteration cursor --- */
  ca_size_t        *outer_idx;         /* [outer_ndim]                     */
  ca_size_t         slab_n;            /* current slab element count       */
  ca_size_t         total_slabs;
  ca_size_t         slabs_emitted;

  /* --- chunk position --- */
  ca_size_t         chunk_size;

  /* --- scratch buffer --- */
  char             *scratch_ptr;
  boolean8_t       *scratch_mask;
  ca_size_t         scratch_cap;

  /* --- alias path --- */
  uint8_t           alias_mode;        /* CA_ITER_ALIAS_*                  */
  char             *alias_ptr;         /* base the slabs are yielded from:
                                          the source or root memory, or the
                                          scratch under ALIAS_NONE; NULL for
                                          STACK / STACK_OUTER_K /
                                          PER_FIBER_FUSED                  */
  boolean8_t       *alias_mask;

  /* --- WRITE-path sync timing --- */
  uint8_t           write_dirty;

  /* --- CA_SLAB_AXES policy fields ---
     Populated when init_l2 is called with policy = CA_SLAB_AXES, for
     every kind of source.  The kernel reads slab metadata directly
     from these fields (= per-walk metadata, unchanged across slabs).
     outer_axes / outer_dims / outer_strides drive the prefix walk;
     slab_axes_buf / slab_dims / slab_strides describe the K-D slab
     handed to the kernel.  All strides are byte units.  Zero-init for
     other policies (CA_SLAB_WHOLE / FREE).

     The slab axis list is "slab_axes_buf" (an inline array); the axes
     the caller passes to init are not kept in the state. */
  int8_t            slab_axes_buf[CA_RANK_MAX];   /* user axes (copied, sort-ascending) */
  ca_size_t         outer_strides[CA_RANK_MAX];   /* per-outer-axis data byte stride */
  ca_size_t         outer_mask_strides[CA_RANK_MAX]; /* per-outer-axis mask element stride */

  /* --- Per-fiber contig scratch ---
     For naxes==1 (= per-axis fiber, the catalog CA_FOR_EACH_FIBER target)
     on the paths of next_slab_axes that yield a fiber in place (the
     default fall-through and STACK_OUTER_K; ki_fiber_contig_data), when
     slab_strides[0] != bytes the fiber
     is yielded strided.  To honor the catalog contract "data contig
     delivery", next_slab_axes lazily allocates this scratch on first
     gather and gathers each fiber here before yielding.  Reused across
     fibers; size grows to max slab_dims[0] * bytes.

     last_data_off is the byte offset of the current slab from alias_ptr,
     set by next_slab_axes on its default path BEFORE the outer_idx
     advance.  sync_slab reads it for the fiber it scatters back and for
     the cells of a whole-view scratch it compares; the slab iterator's
     map_slab reads it to mark the output's mask.

     The per-slab paths (CA_ITER_ALIAS_PER_SLAB / _HOIST) and the stack
     paths do not set it. */
  char             *fiber_data_scratch;
  ca_size_t         fiber_data_scratch_cap;
  ca_size_t         last_data_off;

  /* Per-fiber contig mask scratch.
     Symmetric to fiber_data_scratch.  When the source carries a mask
     (= alias_mask != NULL) and slab_mask_strides[0] != 1, the engine
     gathers the fiber's mask into contig boolean8_t order here so the
     author can do `m[i]` without indirection.  Read-only from kernel
     POV (= L2 WRITE semantic does not propagate to mask state), so no
     scatter is needed.  See header field doc for sibling field
     fiber_data_scratch. */
  boolean8_t       *fiber_mask_scratch;
  ca_size_t         fiber_mask_scratch_cap;

  /* --- PER_FIBER_FUSED fields ---
     When alias_mode == CA_ITER_ALIAS_PER_FIBER_FUSED, next_slab_axes
     builds a fiber region from outer_idx + fiber_axis and calls
     ca_xfer_stride(src, ..., GET) into fiber_data_scratch instead of
     reading from a whole-view scratch buffer.  fiber_axis is the
     source-axis index (= same axis-space as src->dim[]) of the user-
     passed slab axis.  fiber_native_strides are row-major byte strides
     over src->dim used in ca_xfer_stride strides[] argument. */
  int8_t            fiber_axis;
  ca_size_t         fiber_native_strides[CA_RANK_MAX];

  /* --- CAStack read from its parents (STACK / STACK_OUTER_K) --- */
  /* When alias_mode is CA_ITER_ALIAS_STACK or STACK_OUTER_K, init_l2
     attaches all K parents (= O(1) per entity parent) and caches their
     ptr aliases here so next_slab_axes reads them without going through
     ca_xfer_stride.  Owned by iter (xfree in finish).
     stack_parent_strides[] are the uniform parent-native byte strides
     (all the parents of a CAStack have one shape). */
  char            **stack_parent_ptrs;             /* [n_parents] */
  int32_t           stack_n_parents;               /* = ((CAStack *)src)->n_parents */
  ca_size_t         stack_parent_strides[CA_RANK_MAX]; /* parent-space byte strides */
  /* Parent-space element strides (= 1 byte per cell) for parent mask
     addressing; filled by the STACK_OUTER_K init whether or not the
     stack has a mask.  Caching
     here lets next_slab_axes compute mask_off without reading the
     CAStack struct. */
  ca_size_t         stack_parent_mask_strides[CA_RANK_MAX];
  /* When alias_mode == CA_ITER_ALIAS_STACK_OUTER_K and the CAStack
     source carries a mask, init_l2 copies the K parent masks here, read
     alongside parents[k]->ptr.  NULL when the source has no mask.  Owned
     by the iterator (xfree in finish). */
  boolean8_t      **stack_parent_mask_ptrs;        /* [n_parents] or NULL */
  /* K axis position within the outer iter axis list.  Set by init_l2
     when alias_mode == CA_ITER_ALIAS_STACK_OUTER_K; next_slab_axes uses
     outer_idx[stack_k_outer_pos] to pick the active parent. */
  int8_t            stack_k_outer_pos;
  /* CA_ITER_ALIAS_STACK tile cache.  Refills TILE fibers (= K cells each)
     at once via K contig parent reads, then serves the next TILE next_slab
     calls from L1d-resident buffer.  Layout: cache[t][k] so a fiber at
     tile_pos = cache + tile_pos * K * bytes (matches slab_strides[0] =
     bytes).  Tile capacity sized to fit ~32 KB L1d budget; current refill
     length clamped to remaining slabs.  Owned by iter (xfree in finish). */
  char             *stack_tile_cache;     /* K * stack_tile_cap * bytes */
  ca_size_t         stack_tile_cap;       /* TILE = fibers per refill (0 = disabled) */
  ca_size_t         stack_tile_pos;       /* 0..stack_tile_have-1 (= ready); ==have triggers refill */
  ca_size_t         stack_tile_have;      /* fibers actually present in current tile */
