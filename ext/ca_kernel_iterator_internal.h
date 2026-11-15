/* ---------------------------------------------------------------------------

  ca_kernel_iterator_internal.h -- the kernel iterator's own declarations

  This header is internal to carray and carries no contract: anything in
  it may change or go away in any release, 3.x patch releases included.
  It is not installed (see ext/extconf.rb $INSTALLFILES).  It ships in
  the gem's ext/ directory only because carray is built from it there; an
  extension that puts that directory on its include path must still not
  include it.  A kernel uses the author surface of ca_kernel_iterator.h
  instead.

  It holds what the engine (ca_kernel_iterator.c) and carray's other
  sources use besides that surface:
    - the reserved kernel flag CA_KERNEL_CHUNK_HINT
    - alias_mode / src_kind routing: CA_ITER_ALIAS_* and the CA_ITER_SRC_*
      kinds other than CA_ITER_SRC_ATTACH
    - ca_iter_can_alias
    - the macros only the kernel generator (ext/mkkernel.rb) emits:
      CA_SLAB_REDUCE_SUM8_EX / MIN8_EX / MAX8_EX / STAR8_EX (8-way
      accumulator split; they take EXPR(x) rather than exposing v and
      idx), CA_SLAB_REDUCE_T_MIN_EX / _MAX_EX / _STAR_EX (what it emits
      when a :min / :max / :prod kernel does not take the 8-way form),
      CA_SLAB_REDUCE_SUM8_NARROW_EX / M2_NARROW_EX (8- and 16-bit
      integer sum and centred sum of squares), CA_SLAB_REDUCE_T_SETTLE
      with CA_SLAB_SETTLE_BLOCK (all / any / none), and
      CA_SLAB_SCAN_T_GATED
    - Init_ca_kernel_iterator
  The engine's fields of ca_iter_state are in ca_iter_state_fields.h.

  carray_internal.h includes this header, so carray's own sources get it
  from `#include "carray.h"`, which includes carray_internal.h after
  ca_kernel_iterator.h.

  --------------------------------------------------------------------------- */

#ifndef CA_KERNEL_ITERATOR_INTERNAL_H
#define CA_KERNEL_ITERATOR_INTERNAL_H 1

/* ---- kernel flags (internal) -------------------------------------- */
#define CA_KERNEL_CHUNK_HINT  0x4    /* reserved: init refuses it
                                        with CA_ITER_ERR_FLAGS          */

/* ---- alias mode: where the slabs are cut from (internal) --------------- */
#define CA_ITER_ALIAS_NONE     0     /* a scratch the walk gathered      */
#define CA_ITER_ALIAS_CONTIG   1     /* the source's own memory          */
#define CA_ITER_ALIAS_STRIDED  2     /* the root's or parent's memory,
                                        through composed strides        */
#define CA_ITER_ALIAS_ATTACH   3     /* Not set by the engine.  A
                                        SRC_ATTACH walk runs with
                                        CA_ITER_ALIAS_NONE over an
                                        iterator-owned scratch, filled with
                                        ca_xfer_all and written back with
                                        ki_scratch_push_changed (only the
                                        changed cells).  */
#define CA_ITER_ALIAS_PER_SLAB 4     /* a descriptor view read one slab at
                                        a time: ca_axis_dispatch_gather
                                        over a subset of the descriptors
                                        with the outer axes pinned, into
                                        one slab-sized scratch refilled
                                        in next_slab_axes.  Read walks
                                        only; a write walk takes the
                                        transfer walk instead.  */
#define CA_ITER_ALIAS_PER_SLAB_HOIST 5 /* PER_SLAB when the innermost slab
                                          axis is STRIDE and no axis is
                                          SHIFT: the outer and
                                          non-innermost slab offsets are
                                          computed once per slab row and
                                          the inner run is a memcpy. */
#define CA_ITER_ALIAS_PER_FIBER_FUSED 6 /* each fiber is fetched with the
                                          view's ca_xfer_stride, without
                                          gathering the whole view: a
                                          read of the innermost fiber of
                                          a conversion view (a write takes
                                          the transfer walk).  Chosen by
                                          ca_iter_should_per_fiber_fused.
                                          The fiber is handed out from
                                          fiber_data_scratch, its mask
                                          from fiber_mask_scratch. */
#define CA_ITER_ALIAS_STACK    7     /* a CAStack read with slab_axes ==
                                        [k_axis] (the stack axis alone,
                                        e.g. view.mean(axis: k_axis)).
                                        init_l2 attaches the K parents
                                        and caches their pointers and
                                        their common native strides;
                                        next_slab_axes hands out each
                                        fiber's K cells from a tile cache
                                        (K * tile * bytes, tile 8..64
                                        fibers) refilled from the parents'
                                        memory, without ca_xfer_stride.
                                        Only for slab_axes == [k_axis]
                                        and an unmasked stack; any other
                                        stack walk takes STACK_OUTER_K or
                                        the transfer walk.  Delivery
                                        through ca_xfer_stride was tried
                                        and measured ~16x slower. */
#define CA_ITER_ALIAS_STACK_OUTER_K 8 /* CAStack source + CA_SLAB_AXES
                                        whose slab leaves out the stack
                                        axis (k_axis), which is then an
                                        outer axis.  Each slab lies inside
                                        ONE parent, selected by
                                        outer_idx[stack_k_outer_pos].
                                        init_l2 attaches the K parents and
                                        caches their ptrs and parent byte
                                        strides; next_slab_axes reads
                                        parents[k]->ptr + parent_off
                                        directly.  The parents' masks are
                                        copied at init and the cursor
                                        points into the copy.  A fiber
                                        that is not contiguous in its
                                        parent is gathered (FIBER_CONTIG).
                                        READ only. */

/* ---- source kind (internal routing) ------------------------------------
   The kinds other than CA_ITER_SRC_ATTACH, which ca_kernel_iterator.h
   declares because ca_iter_register_source_kind takes it. */
#define CA_ITER_SRC_NONE       0
#define CA_ITER_SRC_CASTRIDE   1     /* entity / CAStride family         */
#define CA_ITER_SRC_DESCRIPTOR 2     /* CASelectAxis / CAGrid / CASelect /
                                        CAWindow / CAShift: per-axis
                                        descriptors (describe_axes)      */
#define CA_ITER_SRC_DESCRIPTOR_L2_ALIASABLE 4
                                     /* a descriptor view whose innermost axis
                                        is STRIDE kind, so an L2 walk can read
                                        the parent's memory in place.  Only
                                        returned by ca_iter_route_source,
                                        after describe_axes. */

/* ---- alias eligibility predicate ---------------------------------------- */

/* Generalises ca_attach_is_alias (carray_core.c) so the alias decision can be
   made level-aware.  Level is the dispatch level the caller intends
   to use:

     level == 1  (L1, contig kernel)
       Alias iff parent->ptr can be handed to the kernel as one contig
       run with stride implicit = bytes.  True for entity arrays and
       CAStride-family views whose composed strides are row-major
       contiguous — exactly ca_attach_is_alias's domain.

     level == 2  (L2, strided kernel)
       Alias iff the engine can yield per-outer-axis slabs as
       parent->ptr + offset with a native stride_bytes argument, with
       no scratch allocation.  Broader than L1: any CAStride-family
       view qualifies by its strides (init_l2 still gathers into scratch
       when the root it folds to lends no memory, which this predicate
       does not look at) (the innermost run, even a stride-of-1 of count 1,
       defines a valid strided slab).  Entity arrays also qualify
       trivially.  Pathological all-strided-no-contig sources still
       qualify here — the engine yields slab_n=1 with the native step;
       L1 fallback is an engine-policy choice, not an eligibility one.

     level == 3  (L3, multi-d kernel)
       Not implemented — answered as L1 so the predicate stays
       well-defined for callers that probe ahead.

   Descriptor views (CASelectAxis / CAGrid / CASelect / CAWindow /
   CAShift) and conversion views (CAFake / CAByteSwap / CABitfield /
   CABitarray) return 0 at every level.  init_l2 still reads a
   descriptor view in place when its innermost axis is a stride
   (CA_ITER_SRC_DESCRIPTOR_L2_ALIASABLE); this predicate does not
   report that case.

   ca_attach_is_alias stays the level=1 answer for its existing callers;
   new code in the kernel iterator path should call ca_iter_can_alias
   with an explicit level. */
int  ca_iter_can_alias (void *ap, int level);

/* CA_SLAB_REDUCE_T_SETTLE: a reduction that may stop before the end of
   the slab.  SETTLED is an expression over `acc` that is true once no
   further cell can change the result (`acc` for any, `!acc` for all).
   The slab is walked in blocks of CA_SLAB_SETTLE_BLOCK cells; each block
   is the same branch-free loop as CA_SLAB_REDUCE_T_EX, and SETTLED is
   tested between blocks, so a slab that never settles costs one extra
   test per block.  Masked cells are skipped as in CA_SLAB_REDUCE_T.
   `idx` and the masked count are not provided. */
#define CA_SLAB_SETTLE_BLOCK 16384
#define CA_SLAB_REDUCE_T_SETTLE(T, st, p, m, acc, INIT, REDUCE, SETTLED) do { \
    typedef T __ca_u_T CA_UNALIGNED;                                         \
    (acc) = (INIT);                                                          \
    int8_t    __srK       = (st).slab_ndim;                                  \
    int8_t    __srOuterK  = __srK - 1;                                       \
    ca_size_t __srInnerN  = (st).slab_dims[__srK - 1];                       \
    ca_size_t __srInnerS  = (st).slab_strides[__srK - 1];                    \
    ca_size_t __srInnerMS = (st).slab_mask_strides[__srK - 1];               \
    int       __srContig  = (__srInnerS == (ca_size_t) sizeof(T));           \
    int       __srMaskU   = (__srInnerMS == 1);                              \
    ca_size_t __srOC      = 1;                                               \
    for ( int8_t __sk = 0; __sk < __srOuterK; __sk++ )                       \
      __srOC *= (st).slab_dims[__sk];                                        \
    if ( ca_slab_is_flat(&(st), (st).slab_strides, sizeof(T), (m) != NULL) ) { \
      __srInnerN = (st).slab_elements;                                       \
      __srOC     = 1;                                                        \
    }                                                                        \
    ca_size_t __srIdx[CA_RANK_MAX] = { 0 };                                  \
    int       __srDone = 0;                                                  \
    for ( ca_size_t __so = 0; __so < __srOC && ! __srDone; __so++ ) {        \
      ca_size_t __srDoff = 0, __srMoff = 0;                                  \
      for ( int8_t __sk = 0; __sk < __srOuterK; __sk++ ) {                   \
        __srDoff += __srIdx[__sk] * (st).slab_strides[__sk];                 \
        __srMoff += __srIdx[__sk] * (st).slab_mask_strides[__sk];            \
      }                                                                      \
      const char *__srQ = (const char *)(p) + __srDoff;                      \
      const __ca_u_T *__srSrc = (const __ca_u_T *) __srQ;                    \
      const boolean8_t *__srMM =                                             \
        ( (m) == NULL ) ? NULL : (const boolean8_t *)(m) + __srMoff;         \
      for ( ca_size_t __sb = 0; __sb < __srInnerN;                           \
            __sb += CA_SLAB_SETTLE_BLOCK ) {                                 \
        ca_size_t __se = ( __srInnerN - __sb > CA_SLAB_SETTLE_BLOCK )        \
                         ? __sb + CA_SLAB_SETTLE_BLOCK : __srInnerN;         \
        if ( __srMM == NULL ) {                                              \
          if ( __srContig ) {                                                \
            for ( ca_size_t __sj = __sb; __sj < __se; __sj++ ) {             \
              T v = __srSrc[__sj];                                           \
              REDUCE;                                                        \
            }                                                                \
          } else {                                                           \
            for ( ca_size_t __sj = __sb; __sj < __se; __sj++ ) {             \
              T v = *(const __ca_u_T *)(__srQ + __sj * __srInnerS);          \
              REDUCE;                                                        \
            }                                                                \
          }                                                                  \
        } else if ( __srContig && __srMaskU ) {                              \
          for ( ca_size_t __sj = __sb; __sj < __se; __sj++ ) {               \
            if ( ! __srMM[__sj] ) {                                          \
              T v = __srSrc[__sj];                                           \
              REDUCE;                                                        \
            }                                                                \
          }                                                                  \
        } else {                                                             \
          for ( ca_size_t __sj = __sb; __sj < __se; __sj++ ) {               \
            if ( ! __srMM[__sj * __srInnerMS] ) {                            \
              T v = *(const __ca_u_T *)(__srQ + __sj * __srInnerS);          \
              REDUCE;                                                        \
            }                                                                \
          }                                                                  \
        }                                                                    \
        if ( SETTLED ) { __srDone = 1; break; }                              \
      }                                                                      \
      for ( int8_t __sk = __srOuterK - 1; __sk >= 0; __sk-- ) {               \
        if ( ++__srIdx[__sk] < (st).slab_dims[__sk] ) break;                  \
        __srIdx[__sk] = 0;                                                    \
      }                                                                      \
    }                                                                        \
  } while (0)

/* The SIMD reduction pragmas for min, max and product, used by the
   generator-only macros below. */
#define _CA_SIMD_MIN(var)   _Pragma(_CA_XSTR(omp simd reduction(min:var)))
#define _CA_SIMD_MAX(var)   _Pragma(_CA_XSTR(omp simd reduction(max:var)))
#define _CA_SIMD_STAR(var)  _Pragma(_CA_XSTR(omp simd reduction(*:var)))

/* CA_SLAB_REDUCE_SUM8_EX:
 *   8-way manual accumulator split for the no-mask + contig inner loop.
 *
 *   Why: GCC 11.5 with -march=native (FMA) does NOT split the pragma-simd
 *   reduction of the centred Pass 2 (M2 += (v-mean)^2) into multiple
 *   accumulators -- it fuses mul+add into a single `vfmadd231sd` whose
 *   result feeds the next iteration, a single dependency chain that is
 *   latency-bound (~1 elem per FMA latency, 4-6 cycles).  perf on
 *   i7-14700K measured variance_flatten 100% scalar in both SSE2 and AVX2
 *   builds, with the AVX2 FMA form 2.8x slower on Pass 2 -> 1.76x overall
 *   regression vs SSE2 (mul+add, whose add-only recurrence overlaps
 *   better).  Writing 8 explicit accumulators gives the compiler 8
 *   independent chains, hiding the latency on any FADD/FMA-latency arch
 *   (Golden Cove / Zen4 FMA latency 4, headroom for 6).
 *
 *   EXPR(x) is a function-like macro producing the per-element contribution
 *   (Pass 1: (double)(x); Pass 2: ((double)(x)-mean)*((double)(x)-mean)).
 *   Reassoc across the 8 lanes is the same ε-close license as _PLUS_EX
 *   (bit-exact not guaranteed; see guides/devel/11_kernel_iterator.md).
 *
 *   Only the no-mask + contig branch is 8-way; masked / non-contig
 *   branches stay single-accumulator (not the hot path).  Position
 *   counter `idx` is not tracked (variance REDUCE never uses it).  ACC_T
 *   is the accumulator C type (double for Pass 1 sum on numeric/bool and
 *   Pass 2 M2; complex Pass 1 passes its complex type).  mkkernel.rb
 *   emits it for every 8-way-eligible _PLUS reduction (sum, mean, and
 *   both passes of variance / stddev).
 */
#define CA_SLAB_REDUCE_SUM8_EX(T, ACC_T, st, p, m, acc, INIT, EXPR, masked_cnt) do { \
    typedef T __ca_u_T CA_UNALIGNED;                                         \
    (acc) = (INIT);                                                          \
    int8_t    __srK       = (st).slab_ndim;                                  \
    int8_t    __srOuterK  = __srK - 1;                                       \
    ca_size_t __srInnerN  = (st).slab_dims[__srK - 1];                       \
    ca_size_t __srInnerS  = (st).slab_strides[__srK - 1];                    \
    ca_size_t __srInnerMS = (st).slab_mask_strides[__srK - 1];               \
    int       __srContig  = (__srInnerS == (ca_size_t) sizeof(T));           \
    int       __srMaskU   = (__srInnerMS == 1);                              \
    ca_size_t __srOC      = 1;                                               \
    for ( int8_t __sk = 0; __sk < __srOuterK; __sk++ )                       \
      __srOC *= (st).slab_dims[__sk];                                        \
    /* fold all slab axes into one flat loop when the slab is row-major      \
       contiguous (ca_slab_is_flat) */                                       \
    if ( ca_slab_is_flat(&(st), (st).slab_strides, sizeof(T), (m) != NULL) ) { \
      __srInnerN = (st).slab_elements;                                       \
      __srOC     = 1;                                                        \
    }                                                                        \
    ca_size_t __srIdx[CA_RANK_MAX] = { 0 };                                  \
    for ( ca_size_t __so = 0; __so < __srOC; __so++ ) {                      \
      ca_size_t __srDoff = 0, __srMoff = 0;                                  \
      for ( int8_t __sk = 0; __sk < __srOuterK; __sk++ ) {                   \
        __srDoff += __srIdx[__sk] * (st).slab_strides[__sk];                 \
        __srMoff += __srIdx[__sk] * (st).slab_mask_strides[__sk];            \
      }                                                                      \
      const char *__srQ = (const char *)(p) + __srDoff;                      \
      if ( (m) == NULL ) {                                                   \
        if ( __srContig ) {                                                  \
          const __ca_u_T *__srSrc = (const __ca_u_T *) __srQ;                              \
          ACC_T __a0=(ACC_T)0,__a1=(ACC_T)0,__a2=(ACC_T)0,__a3=(ACC_T)0;     \
          ACC_T __a4=(ACC_T)0,__a5=(ACC_T)0,__a6=(ACC_T)0,__a7=(ACC_T)0;     \
          ca_size_t __sj = 0, __sN = __srInnerN;                             \
          for ( ; __sj + 8 <= __sN; __sj += 8 ) {                           \
            __a0 += EXPR(__srSrc[__sj + 0]);                                 \
            __a1 += EXPR(__srSrc[__sj + 1]);                                 \
            __a2 += EXPR(__srSrc[__sj + 2]);                                 \
            __a3 += EXPR(__srSrc[__sj + 3]);                                 \
            __a4 += EXPR(__srSrc[__sj + 4]);                                 \
            __a5 += EXPR(__srSrc[__sj + 5]);                                 \
            __a6 += EXPR(__srSrc[__sj + 6]);                                 \
            __a7 += EXPR(__srSrc[__sj + 7]);                                 \
          }                                                                  \
          for ( ; __sj < __sN; __sj++ ) __a0 += EXPR(__srSrc[__sj]);         \
          (acc) += ((__a0 + __a1) + (__a2 + __a3))                           \
                 + ((__a4 + __a5) + (__a6 + __a7));                          \
        } else {                                                             \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            T v = *(const __ca_u_T *)(__srQ + __sj * __srInnerS);                   \
            (acc) += EXPR(v);                                                \
          }                                                                  \
        }                                                                    \
      } else {                                                               \
        const boolean8_t *__srMM = (const boolean8_t *)(m) + __srMoff;       \
        if ( __srContig && __srMaskU ) {                                     \
          const __ca_u_T *__srSrc = (const __ca_u_T *) __srQ;                              \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            if ( ! __srMM[__sj] ) { T v = __srSrc[__sj]; (acc) += EXPR(v); } \
            else { (masked_cnt)++; }                                         \
          }                                                                  \
        } else {                                                             \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            if ( ! __srMM[__sj * __srInnerMS] ) {                            \
              T v = *(const __ca_u_T *)(__srQ + __sj * __srInnerS);                 \
              (acc) += EXPR(v);                                              \
            } else { (masked_cnt)++; }                                       \
          }                                                                  \
        }                                                                    \
      }                                                                      \
      for ( int8_t __sk = __srOuterK - 1; __sk >= 0; __sk-- ) {               \
        if ( ++__srIdx[__sk] < (st).slab_dims[__sk] ) break;                  \
        __srIdx[__sk] = 0;                                                    \
      }                                                                      \
    }                                                                        \
  } while (0)

/* CA_SLAB_REDUCE_SUM8_NARROW_EX:
 *   CA_SLAB_REDUCE_SUM8_EX for an 8- or 16-bit integer source summed into
 *   an 8-byte accumulator, a double (mean) or an integer (sum).  Widening
 *   each cell to 8 bytes does not vectorize well for these widths, so the
 *   contig run is summed in int32 over blocks of 32768 cells (|cell| <
 *   2^16, so a block sum stays below 2^31) and only the block sums meet the
 *   accumulator.  The block
 *   sums are exact, so the answer is at least as close as the per-cell
 *   form.  EXPR(x) converts a block sum to ACC_T.  The masked and
 *   non-contig branches are the same as CA_SLAB_REDUCE_SUM8_EX.
 *
 *   The block loop has no omp simd pragma: an integer sum vectorizes on
 *   its own, and with the pragma GCC left a scalar copy of the loop in
 *   the large generated kernels.
 */
#define CA_SLAB_REDUCE_SUM8_NARROW_EX(T, ACC_T, st, p, m, acc, INIT, EXPR, masked_cnt) do { \
    typedef T __ca_u_T CA_UNALIGNED;                                         \
    (acc) = (INIT);                                                          \
    int8_t    __srK       = (st).slab_ndim;                                  \
    int8_t    __srOuterK  = __srK - 1;                                       \
    ca_size_t __srInnerN  = (st).slab_dims[__srK - 1];                       \
    ca_size_t __srInnerS  = (st).slab_strides[__srK - 1];                    \
    ca_size_t __srInnerMS = (st).slab_mask_strides[__srK - 1];               \
    int       __srContig  = (__srInnerS == (ca_size_t) sizeof(T));           \
    int       __srMaskU   = (__srInnerMS == 1);                              \
    ca_size_t __srOC      = 1;                                               \
    for ( int8_t __sk = 0; __sk < __srOuterK; __sk++ )                       \
      __srOC *= (st).slab_dims[__sk];                                        \
    /* fold all slab axes into one flat loop when the slab is row-major      \
       contiguous (ca_slab_is_flat) */                                       \
    if ( ca_slab_is_flat(&(st), (st).slab_strides, sizeof(T), (m) != NULL) ) { \
      __srInnerN = (st).slab_elements;                                       \
      __srOC     = 1;                                                        \
    }                                                                        \
    ca_size_t __srIdx[CA_RANK_MAX] = { 0 };                                  \
    for ( ca_size_t __so = 0; __so < __srOC; __so++ ) {                      \
      ca_size_t __srDoff = 0, __srMoff = 0;                                  \
      for ( int8_t __sk = 0; __sk < __srOuterK; __sk++ ) {                   \
        __srDoff += __srIdx[__sk] * (st).slab_strides[__sk];                 \
        __srMoff += __srIdx[__sk] * (st).slab_mask_strides[__sk];            \
      }                                                                      \
      const char *__srQ = (const char *)(p) + __srDoff;                      \
      if ( (m) == NULL ) {                                                   \
        if ( __srContig ) {                                                  \
          const __ca_u_T *__srSrc = (const __ca_u_T *) __srQ;                \
          for ( ca_size_t __sb = 0; __sb < __srInnerN; __sb += 32768 ) {     \
            ca_size_t __se = ( __srInnerN - __sb < 32768 )                   \
                             ? __srInnerN : __sb + 32768;                    \
            int32_t __sp = 0;                                                \
            for ( ca_size_t __sj = __sb; __sj < __se; __sj++ )               \
              __sp += __srSrc[__sj];                                         \
            (acc) += EXPR(__sp);                                             \
          }                                                                  \
        } else {                                                             \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            T v = *(const __ca_u_T *)(__srQ + __sj * __srInnerS);                   \
            (acc) += EXPR(v);                                                \
          }                                                                  \
        }                                                                    \
      } else {                                                               \
        const boolean8_t *__srMM = (const boolean8_t *)(m) + __srMoff;       \
        if ( __srContig && __srMaskU ) {                                     \
          const __ca_u_T *__srSrc = (const __ca_u_T *) __srQ;                              \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            if ( ! __srMM[__sj] ) { T v = __srSrc[__sj]; (acc) += EXPR(v); } \
            else { (masked_cnt)++; }                                         \
          }                                                                  \
        } else {                                                             \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            if ( ! __srMM[__sj * __srInnerMS] ) {                            \
              T v = *(const __ca_u_T *)(__srQ + __sj * __srInnerS);                 \
              (acc) += EXPR(v);                                              \
            } else { (masked_cnt)++; }                                       \
          }                                                                  \
        }                                                                    \
      }                                                                      \
      for ( int8_t __sk = __srOuterK - 1; __sk >= 0; __sk-- ) {               \
        if ( ++__srIdx[__sk] < (st).slab_dims[__sk] ) break;                  \
        __srIdx[__sk] = 0;                                                    \
      }                                                                      \
    }                                                                        \
  } while (0)

/* CA_SLAB_REDUCE_M2_NARROW_EX:
 *   The centred sum of squares, sum (x - MEAN)^2, of an 8- or 16-bit
 *   integer source (the second pass of variance and stddev).  Converting
 *   each cell to double does not vectorize for these widths, so the
 *   contig run is centred on the integer c nearest MEAN (held within the
 *   8- and 16-bit range), and D = sum (x - c) and sum (x - c)^2 are added
 *   in integers over blocks of 32768 cells; then
 *   sum (x - MEAN)^2 = sum (x - c)^2 - 2 (MEAN - c) D + n (MEAN - c)^2.
 *   The identity holds for any MEAN, and when MEAN is the mean of the
 *   cells its rounding error enters only squared.  Q_T is int32_t for
 *   8-bit cells (a block is at most 32768 * 255^2 < 2^31) and int64_t for
 *   16-bit cells.  The block sums are exact.  The masked and non-contig
 *   branches add EXPR(x) per cell as CA_SLAB_REDUCE_SUM8_EX does; acc is
 *   double.
 */
#define CA_SLAB_REDUCE_M2_NARROW_EX(T, Q_T, st, p, m, acc, INIT, MEAN, EXPR, masked_cnt) do { \
    typedef T __ca_u_T CA_UNALIGNED;                                         \
    (acc) = (INIT);                                                          \
    int8_t    __srK       = (st).slab_ndim;                                  \
    int8_t    __srOuterK  = __srK - 1;                                       \
    ca_size_t __srInnerN  = (st).slab_dims[__srK - 1];                       \
    ca_size_t __srInnerS  = (st).slab_strides[__srK - 1];                    \
    ca_size_t __srInnerMS = (st).slab_mask_strides[__srK - 1];               \
    int       __srContig  = (__srInnerS == (ca_size_t) sizeof(T));           \
    int       __srMaskU   = (__srInnerMS == 1);                              \
    ca_size_t __srOC      = 1;                                               \
    for ( int8_t __sk = 0; __sk < __srOuterK; __sk++ )                       \
      __srOC *= (st).slab_dims[__sk];                                        \
    /* fold all slab axes into one flat loop when the slab is row-major      \
       contiguous (ca_slab_is_flat) */                                       \
    if ( ca_slab_is_flat(&(st), (st).slab_strides, sizeof(T), (m) != NULL) ) { \
      __srInnerN = (st).slab_elements;                                       \
      __srOC     = 1;                                                        \
    }                                                                        \
    ca_size_t __srIdx[CA_RANK_MAX] = { 0 };                                  \
    for ( ca_size_t __so = 0; __so < __srOC; __so++ ) {                      \
      ca_size_t __srDoff = 0, __srMoff = 0;                                  \
      for ( int8_t __sk = 0; __sk < __srOuterK; __sk++ ) {                   \
        __srDoff += __srIdx[__sk] * (st).slab_strides[__sk];                 \
        __srMoff += __srIdx[__sk] * (st).slab_mask_strides[__sk];            \
      }                                                                      \
      const char *__srQ = (const char *)(p) + __srDoff;                      \
      if ( (m) == NULL ) {                                                   \
        if ( __srContig ) {                                                  \
          const __ca_u_T *__srSrc = (const __ca_u_T *) __srQ;                \
          double  __scm = (MEAN);                                            \
          int32_t __sc  = ( __scm > 65535.0 ) ? 65535                        \
                        : ( __scm < -32768.0 ) ? -32768                      \
                        : (int32_t) lrint(__scm);                            \
          double  __sdm = __scm - (double) __sc;                             \
          int64_t __sdt = 0;                                                 \
          for ( ca_size_t __sb = 0; __sb < __srInnerN; __sb += 32768 ) {     \
            ca_size_t __se = ( __srInnerN - __sb < 32768 )                   \
                             ? __srInnerN : __sb + 32768;                    \
            Q_T     __sq = 0;                                                \
            int32_t __sl = 0;                                                \
            for ( ca_size_t __sj = __sb; __sj < __se; __sj++ ) {             \
              int32_t __sd = (int32_t) __srSrc[__sj] - __sc;                 \
              __sl += __sd;                                                  \
              __sq += (Q_T) __sd * __sd;                                     \
            }                                                                \
            __sdt += __sl;                                                   \
            (acc) += (double) __sq;                                          \
          }                                                                  \
          if ( __srInnerN > 0 )                                              \
            (acc) += __sdm * ( (double) __srInnerN * __sdm                   \
                               - 2.0 * (double) __sdt );                     \
        } else {                                                             \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            T v = *(const __ca_u_T *)(__srQ + __sj * __srInnerS);                   \
            (acc) += EXPR(v);                                                \
          }                                                                  \
        }                                                                    \
      } else {                                                               \
        const boolean8_t *__srMM = (const boolean8_t *)(m) + __srMoff;       \
        if ( __srContig && __srMaskU ) {                                     \
          const __ca_u_T *__srSrc = (const __ca_u_T *) __srQ;                              \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            if ( ! __srMM[__sj] ) { T v = __srSrc[__sj]; (acc) += EXPR(v); } \
            else { (masked_cnt)++; }                                         \
          }                                                                  \
        } else {                                                             \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            if ( ! __srMM[__sj * __srInnerMS] ) {                            \
              T v = *(const __ca_u_T *)(__srQ + __sj * __srInnerS);                 \
              (acc) += EXPR(v);                                              \
            } else { (masked_cnt)++; }                                       \
          }                                                                  \
        }                                                                    \
      }                                                                      \
      for ( int8_t __sk = __srOuterK - 1; __sk >= 0; __sk-- ) {               \
        if ( ++__srIdx[__sk] < (st).slab_dims[__sk] ) break;                  \
        __srIdx[__sk] = 0;                                                    \
      }                                                                      \
    }                                                                        \
  } while (0)

/* CA_SLAB_REDUCE_MIN8_EX / _MAX8_EX / _STAR8_EX (the SUM8_EX pattern for
 * the other standard reducers):
 *
 * Same rationale as SUM8_EX — GCC does not split single-accumulator pragma
 * reductions into multiple independent chains on FMA/FADD-latency-bound
 * paths, so we write 8 explicit accumulators in source.  On i7-14700K
 * the standalone sum kernel was measured at ~15.9 GB/s (scalar with
 * compiler-auto-unroll) while variance per-pass reached ~58.9 GB/s after
 * its SUM8_EX fix — the standalone reducers had the same headroom
 * available.  Applying SUM8/MIN8/MAX8/STAR8 to sum/mean/min/max/prod
 * closes the gap.  Only the no-mask+contig branch is 8-way; masked /
 * non-contig / object stay single-accumulator (not the hot path).
 *
 * Interface parallels SUM8_EX: EXPR(x) is a function-like macro
 * producing the value to reduce (typically `((ACC_T)(x))`), so the
 * caller controls the per-src cast without embedding it in a REDUCE
 * statement.  Reassoc across the 8 lanes is the same ε-close license
 * as _MIN_EX / _MAX_EX / _STAR_EX (bit-exact not guaranteed).  min / max
 * pick the same value as the single-accumulator walk, and handle NaN
 * alike, but of two values equal under `<` (0.0 and -0.0) the one kept
 * depends on the lane it fell in: the sign of a zero answer can differ
 * from the single-accumulator walk and between a contiguous and a
 * strided fiber.  Which of the two min / max answers is not specified.
 */
#define CA_SLAB_REDUCE_MIN8_EX(T, ACC_T, st, p, m, acc, INIT, EXPR, masked_cnt) do { \
    typedef T __ca_u_T CA_UNALIGNED;                                         \
    (acc) = (INIT);                                                          \
    int8_t    __srK       = (st).slab_ndim;                                  \
    int8_t    __srOuterK  = __srK - 1;                                       \
    ca_size_t __srInnerN  = (st).slab_dims[__srK - 1];                       \
    ca_size_t __srInnerS  = (st).slab_strides[__srK - 1];                    \
    ca_size_t __srInnerMS = (st).slab_mask_strides[__srK - 1];               \
    int       __srContig  = (__srInnerS == (ca_size_t) sizeof(T));           \
    int       __srMaskU   = (__srInnerMS == 1);                              \
    ca_size_t __srOC      = 1;                                               \
    for ( int8_t __sk = 0; __sk < __srOuterK; __sk++ )                       \
      __srOC *= (st).slab_dims[__sk];                                        \
    /* fold all slab axes into one flat loop when the slab is row-major      \
       contiguous (ca_slab_is_flat) */                                       \
    if ( ca_slab_is_flat(&(st), (st).slab_strides, sizeof(T), (m) != NULL) ) { \
      __srInnerN = (st).slab_elements;                                       \
      __srOC     = 1;                                                        \
    }                                                                        \
    ca_size_t __srIdx[CA_RANK_MAX] = { 0 };                                  \
    for ( ca_size_t __so = 0; __so < __srOC; __so++ ) {                      \
      ca_size_t __srDoff = 0, __srMoff = 0;                                  \
      for ( int8_t __sk = 0; __sk < __srOuterK; __sk++ ) {                   \
        __srDoff += __srIdx[__sk] * (st).slab_strides[__sk];                 \
        __srMoff += __srIdx[__sk] * (st).slab_mask_strides[__sk];            \
      }                                                                      \
      const char *__srQ = (const char *)(p) + __srDoff;                      \
      if ( (m) == NULL ) {                                                   \
        if ( __srContig ) {                                                  \
          const __ca_u_T *__srSrc = (const __ca_u_T *) __srQ;                              \
          ACC_T __a0=(acc),__a1=(acc),__a2=(acc),__a3=(acc);                 \
          ACC_T __a4=(acc),__a5=(acc),__a6=(acc),__a7=(acc);                 \
          ca_size_t __sj = 0, __sN = __srInnerN;                             \
          for ( ; __sj + 8 <= __sN; __sj += 8 ) {                           \
            ACC_T __v0 = EXPR(__srSrc[__sj + 0]); __a0 = (__v0 < __a0) ? __v0 : __a0; \
            ACC_T __v1 = EXPR(__srSrc[__sj + 1]); __a1 = (__v1 < __a1) ? __v1 : __a1; \
            ACC_T __v2 = EXPR(__srSrc[__sj + 2]); __a2 = (__v2 < __a2) ? __v2 : __a2; \
            ACC_T __v3 = EXPR(__srSrc[__sj + 3]); __a3 = (__v3 < __a3) ? __v3 : __a3; \
            ACC_T __v4 = EXPR(__srSrc[__sj + 4]); __a4 = (__v4 < __a4) ? __v4 : __a4; \
            ACC_T __v5 = EXPR(__srSrc[__sj + 5]); __a5 = (__v5 < __a5) ? __v5 : __a5; \
            ACC_T __v6 = EXPR(__srSrc[__sj + 6]); __a6 = (__v6 < __a6) ? __v6 : __a6; \
            ACC_T __v7 = EXPR(__srSrc[__sj + 7]); __a7 = (__v7 < __a7) ? __v7 : __a7; \
          }                                                                  \
          for ( ; __sj < __sN; __sj++ ) {                                    \
            ACC_T __v = EXPR(__srSrc[__sj]); __a0 = (__v < __a0) ? __v : __a0; \
          }                                                                  \
          ACC_T __b0 = (__a0 < __a1) ? __a0 : __a1;                          \
          ACC_T __b1 = (__a2 < __a3) ? __a2 : __a3;                          \
          ACC_T __b2 = (__a4 < __a5) ? __a4 : __a5;                          \
          ACC_T __b3 = (__a6 < __a7) ? __a6 : __a7;                          \
          ACC_T __c0 = (__b0 < __b1) ? __b0 : __b1;                          \
          ACC_T __c1 = (__b2 < __b3) ? __b2 : __b3;                          \
          (acc) = (__c0 < __c1) ? __c0 : __c1;                               \
        } else {                                                             \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            ACC_T __v = EXPR(*(const __ca_u_T *)(__srQ + __sj * __srInnerS));       \
            if (__v < (acc)) (acc) = __v;                                    \
          }                                                                  \
        }                                                                    \
      } else {                                                               \
        const boolean8_t *__srMM = (const boolean8_t *)(m) + __srMoff;       \
        if ( __srContig && __srMaskU ) {                                     \
          const __ca_u_T *__srSrc = (const __ca_u_T *) __srQ;                              \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            if ( ! __srMM[__sj] ) {                                          \
              ACC_T __v = EXPR(__srSrc[__sj]);                               \
              if (__v < (acc)) (acc) = __v;                                  \
            } else { (masked_cnt)++; }                                       \
          }                                                                  \
        } else {                                                             \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            if ( ! __srMM[__sj * __srInnerMS] ) {                            \
              ACC_T __v = EXPR(*(const __ca_u_T *)(__srQ + __sj * __srInnerS));     \
              if (__v < (acc)) (acc) = __v;                                  \
            } else { (masked_cnt)++; }                                       \
          }                                                                  \
        }                                                                    \
      }                                                                      \
      for ( int8_t __sk = __srOuterK - 1; __sk >= 0; __sk-- ) {               \
        if ( ++__srIdx[__sk] < (st).slab_dims[__sk] ) break;                  \
        __srIdx[__sk] = 0;                                                    \
      }                                                                      \
    }                                                                        \
  } while (0)

#define CA_SLAB_REDUCE_MAX8_EX(T, ACC_T, st, p, m, acc, INIT, EXPR, masked_cnt) do { \
    typedef T __ca_u_T CA_UNALIGNED;                                         \
    (acc) = (INIT);                                                          \
    int8_t    __srK       = (st).slab_ndim;                                  \
    int8_t    __srOuterK  = __srK - 1;                                       \
    ca_size_t __srInnerN  = (st).slab_dims[__srK - 1];                       \
    ca_size_t __srInnerS  = (st).slab_strides[__srK - 1];                    \
    ca_size_t __srInnerMS = (st).slab_mask_strides[__srK - 1];               \
    int       __srContig  = (__srInnerS == (ca_size_t) sizeof(T));           \
    int       __srMaskU   = (__srInnerMS == 1);                              \
    ca_size_t __srOC      = 1;                                               \
    for ( int8_t __sk = 0; __sk < __srOuterK; __sk++ )                       \
      __srOC *= (st).slab_dims[__sk];                                        \
    /* fold all slab axes into one flat loop when the slab is row-major      \
       contiguous (ca_slab_is_flat) */                                       \
    if ( ca_slab_is_flat(&(st), (st).slab_strides, sizeof(T), (m) != NULL) ) { \
      __srInnerN = (st).slab_elements;                                       \
      __srOC     = 1;                                                        \
    }                                                                        \
    ca_size_t __srIdx[CA_RANK_MAX] = { 0 };                                  \
    for ( ca_size_t __so = 0; __so < __srOC; __so++ ) {                      \
      ca_size_t __srDoff = 0, __srMoff = 0;                                  \
      for ( int8_t __sk = 0; __sk < __srOuterK; __sk++ ) {                   \
        __srDoff += __srIdx[__sk] * (st).slab_strides[__sk];                 \
        __srMoff += __srIdx[__sk] * (st).slab_mask_strides[__sk];            \
      }                                                                      \
      const char *__srQ = (const char *)(p) + __srDoff;                      \
      if ( (m) == NULL ) {                                                   \
        if ( __srContig ) {                                                  \
          const __ca_u_T *__srSrc = (const __ca_u_T *) __srQ;                              \
          ACC_T __a0=(acc),__a1=(acc),__a2=(acc),__a3=(acc);                 \
          ACC_T __a4=(acc),__a5=(acc),__a6=(acc),__a7=(acc);                 \
          ca_size_t __sj = 0, __sN = __srInnerN;                             \
          for ( ; __sj + 8 <= __sN; __sj += 8 ) {                           \
            ACC_T __v0 = EXPR(__srSrc[__sj + 0]); __a0 = (__v0 > __a0) ? __v0 : __a0; \
            ACC_T __v1 = EXPR(__srSrc[__sj + 1]); __a1 = (__v1 > __a1) ? __v1 : __a1; \
            ACC_T __v2 = EXPR(__srSrc[__sj + 2]); __a2 = (__v2 > __a2) ? __v2 : __a2; \
            ACC_T __v3 = EXPR(__srSrc[__sj + 3]); __a3 = (__v3 > __a3) ? __v3 : __a3; \
            ACC_T __v4 = EXPR(__srSrc[__sj + 4]); __a4 = (__v4 > __a4) ? __v4 : __a4; \
            ACC_T __v5 = EXPR(__srSrc[__sj + 5]); __a5 = (__v5 > __a5) ? __v5 : __a5; \
            ACC_T __v6 = EXPR(__srSrc[__sj + 6]); __a6 = (__v6 > __a6) ? __v6 : __a6; \
            ACC_T __v7 = EXPR(__srSrc[__sj + 7]); __a7 = (__v7 > __a7) ? __v7 : __a7; \
          }                                                                  \
          for ( ; __sj < __sN; __sj++ ) {                                    \
            ACC_T __v = EXPR(__srSrc[__sj]); __a0 = (__v > __a0) ? __v : __a0; \
          }                                                                  \
          ACC_T __b0 = (__a0 > __a1) ? __a0 : __a1;                          \
          ACC_T __b1 = (__a2 > __a3) ? __a2 : __a3;                          \
          ACC_T __b2 = (__a4 > __a5) ? __a4 : __a5;                          \
          ACC_T __b3 = (__a6 > __a7) ? __a6 : __a7;                          \
          ACC_T __c0 = (__b0 > __b1) ? __b0 : __b1;                          \
          ACC_T __c1 = (__b2 > __b3) ? __b2 : __b3;                          \
          (acc) = (__c0 > __c1) ? __c0 : __c1;                               \
        } else {                                                             \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            ACC_T __v = EXPR(*(const __ca_u_T *)(__srQ + __sj * __srInnerS));       \
            if (__v > (acc)) (acc) = __v;                                    \
          }                                                                  \
        }                                                                    \
      } else {                                                               \
        const boolean8_t *__srMM = (const boolean8_t *)(m) + __srMoff;       \
        if ( __srContig && __srMaskU ) {                                     \
          const __ca_u_T *__srSrc = (const __ca_u_T *) __srQ;                              \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            if ( ! __srMM[__sj] ) {                                          \
              ACC_T __v = EXPR(__srSrc[__sj]);                               \
              if (__v > (acc)) (acc) = __v;                                  \
            } else { (masked_cnt)++; }                                       \
          }                                                                  \
        } else {                                                             \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            if ( ! __srMM[__sj * __srInnerMS] ) {                            \
              ACC_T __v = EXPR(*(const __ca_u_T *)(__srQ + __sj * __srInnerS));     \
              if (__v > (acc)) (acc) = __v;                                  \
            } else { (masked_cnt)++; }                                       \
          }                                                                  \
        }                                                                    \
      }                                                                      \
      for ( int8_t __sk = __srOuterK - 1; __sk >= 0; __sk-- ) {               \
        if ( ++__srIdx[__sk] < (st).slab_dims[__sk] ) break;                  \
        __srIdx[__sk] = 0;                                                    \
      }                                                                      \
    }                                                                        \
  } while (0)

#define CA_SLAB_REDUCE_STAR8_EX(T, ACC_T, st, p, m, acc, INIT, EXPR, masked_cnt) do { \
    typedef T __ca_u_T CA_UNALIGNED;                                         \
    (acc) = (INIT);                                                          \
    int8_t    __srK       = (st).slab_ndim;                                  \
    int8_t    __srOuterK  = __srK - 1;                                       \
    ca_size_t __srInnerN  = (st).slab_dims[__srK - 1];                       \
    ca_size_t __srInnerS  = (st).slab_strides[__srK - 1];                    \
    ca_size_t __srInnerMS = (st).slab_mask_strides[__srK - 1];               \
    int       __srContig  = (__srInnerS == (ca_size_t) sizeof(T));           \
    int       __srMaskU   = (__srInnerMS == 1);                              \
    ca_size_t __srOC      = 1;                                               \
    for ( int8_t __sk = 0; __sk < __srOuterK; __sk++ )                       \
      __srOC *= (st).slab_dims[__sk];                                        \
    /* fold all slab axes into one flat loop when the slab is row-major      \
       contiguous (ca_slab_is_flat) */                                       \
    if ( ca_slab_is_flat(&(st), (st).slab_strides, sizeof(T), (m) != NULL) ) { \
      __srInnerN = (st).slab_elements;                                       \
      __srOC     = 1;                                                        \
    }                                                                        \
    ca_size_t __srIdx[CA_RANK_MAX] = { 0 };                                  \
    for ( ca_size_t __so = 0; __so < __srOC; __so++ ) {                      \
      ca_size_t __srDoff = 0, __srMoff = 0;                                  \
      for ( int8_t __sk = 0; __sk < __srOuterK; __sk++ ) {                   \
        __srDoff += __srIdx[__sk] * (st).slab_strides[__sk];                 \
        __srMoff += __srIdx[__sk] * (st).slab_mask_strides[__sk];            \
      }                                                                      \
      const char *__srQ = (const char *)(p) + __srDoff;                      \
      if ( (m) == NULL ) {                                                   \
        if ( __srContig ) {                                                  \
          const __ca_u_T *__srSrc = (const __ca_u_T *) __srQ;                              \
          ACC_T __a0=(ACC_T)1,__a1=(ACC_T)1,__a2=(ACC_T)1,__a3=(ACC_T)1;     \
          ACC_T __a4=(ACC_T)1,__a5=(ACC_T)1,__a6=(ACC_T)1,__a7=(ACC_T)1;     \
          ca_size_t __sj = 0, __sN = __srInnerN;                             \
          for ( ; __sj + 8 <= __sN; __sj += 8 ) {                           \
            __a0 *= EXPR(__srSrc[__sj + 0]);                                 \
            __a1 *= EXPR(__srSrc[__sj + 1]);                                 \
            __a2 *= EXPR(__srSrc[__sj + 2]);                                 \
            __a3 *= EXPR(__srSrc[__sj + 3]);                                 \
            __a4 *= EXPR(__srSrc[__sj + 4]);                                 \
            __a5 *= EXPR(__srSrc[__sj + 5]);                                 \
            __a6 *= EXPR(__srSrc[__sj + 6]);                                 \
            __a7 *= EXPR(__srSrc[__sj + 7]);                                 \
          }                                                                  \
          for ( ; __sj < __sN; __sj++ ) __a0 *= EXPR(__srSrc[__sj]);         \
          (acc) *= ((__a0 * __a1) * (__a2 * __a3))                           \
                 * ((__a4 * __a5) * (__a6 * __a7));                          \
        } else {                                                             \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            T v = *(const __ca_u_T *)(__srQ + __sj * __srInnerS);                   \
            (acc) *= EXPR(v);                                                \
          }                                                                  \
        }                                                                    \
      } else {                                                               \
        const boolean8_t *__srMM = (const boolean8_t *)(m) + __srMoff;       \
        if ( __srContig && __srMaskU ) {                                     \
          const __ca_u_T *__srSrc = (const __ca_u_T *) __srQ;                              \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            if ( ! __srMM[__sj] ) { T v = __srSrc[__sj]; (acc) *= EXPR(v); } \
            else { (masked_cnt)++; }                                         \
          }                                                                  \
        } else {                                                             \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            if ( ! __srMM[__sj * __srInnerMS] ) {                            \
              T v = *(const __ca_u_T *)(__srQ + __sj * __srInnerS);                 \
              (acc) *= EXPR(v);                                              \
            } else { (masked_cnt)++; }                                       \
          }                                                                  \
        }                                                                    \
      }                                                                      \
      for ( int8_t __sk = __srOuterK - 1; __sk >= 0; __sk-- ) {               \
        if ( ++__srIdx[__sk] < (st).slab_dims[__sk] ) break;                  \
        __srIdx[__sk] = 0;                                                    \
      }                                                                      \
    }                                                                        \
  } while (0)

/* CA_SLAB_REDUCE_T_MIN_EX (emitted by the kernel generator; not author surface):
 *   Same structure as PLUS_EX; no-mask + contig inner loop carries
 *   `#pragma omp simd reduction(min:acc)`.  The :min kernel in
 *   mkkernel.rb writes REDUCE as `acc = (v < acc) ? v : acc`, which
 *   matches OpenMP `min:` reduction semantics exactly — bit-exact
 *   parity preserved (no reassoc license needed; min/max are
 *   associative + commutative under `<` / `>`).
 *
 *   NaN behaviour: `(NaN < x)` is false in C, so NaN never wins
 *   the comparison.  Final acc for all-NaN slab stays at INIT
 *   (T_LIMIT_HI), byte-identical to the loop without the SIMD pragma.
 */
#define CA_SLAB_REDUCE_T_MIN_EX(T, st, p, m, acc, INIT, REDUCE, masked_cnt) do { \
    typedef T __ca_u_T CA_UNALIGNED;                                         \
    (acc) = (INIT);                                                          \
    int8_t    __srK       = (st).slab_ndim;                                  \
    int8_t    __srOuterK  = __srK - 1;                                       \
    ca_size_t __srInnerN  = (st).slab_dims[__srK - 1];                       \
    ca_size_t __srInnerS  = (st).slab_strides[__srK - 1];                    \
    ca_size_t __srInnerMS = (st).slab_mask_strides[__srK - 1];               \
    int       __srContig  = (__srInnerS == (ca_size_t) sizeof(T));           \
    int       __srMaskU   = (__srInnerMS == 1);                              \
    ca_size_t __srOC      = 1;                                               \
    for ( int8_t __sk = 0; __sk < __srOuterK; __sk++ )                       \
      __srOC *= (st).slab_dims[__sk];                                        \
    /* fold all slab axes into one flat loop when the slab is row-major      \
       contiguous (ca_slab_is_flat) */                                       \
    if ( ca_slab_is_flat(&(st), (st).slab_strides, sizeof(T), (m) != NULL) ) { \
      __srInnerN = (st).slab_elements;                                       \
      __srOC     = 1;                                                        \
    }                                                                        \
    ca_size_t __srIdx[CA_RANK_MAX] = { 0 };                                  \
    ca_size_t idx         = 0;                                               \
    for ( ca_size_t __so = 0; __so < __srOC; __so++ ) {                      \
      ca_size_t __srDoff = 0, __srMoff = 0;                                  \
      for ( int8_t __sk = 0; __sk < __srOuterK; __sk++ ) {                   \
        __srDoff += __srIdx[__sk] * (st).slab_strides[__sk];                 \
        __srMoff += __srIdx[__sk] * (st).slab_mask_strides[__sk];            \
      }                                                                      \
      const char *__srQ = (const char *)(p) + __srDoff;                      \
      if ( (m) == NULL ) {                                                   \
        if ( __srContig ) {                                                  \
          const __ca_u_T *__srSrc = (const __ca_u_T *) __srQ;                              \
          _CA_SIMD_MIN(acc)                                                  \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            T v = __srSrc[__sj];                                             \
            REDUCE;                                                          \
            idx++;                                                           \
          }                                                                  \
        } else {                                                             \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            T v = *(const __ca_u_T *)(__srQ + __sj * __srInnerS);                   \
            REDUCE;                                                          \
            idx++;                                                           \
          }                                                                  \
        }                                                                    \
      } else {                                                               \
        const boolean8_t *__srMM = (const boolean8_t *)(m) + __srMoff;       \
        if ( __srContig && __srMaskU ) {                                     \
          const __ca_u_T *__srSrc = (const __ca_u_T *) __srQ;                              \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            if ( ! __srMM[__sj] ) {                                          \
              T v = __srSrc[__sj];                                           \
              REDUCE;                                                        \
            } else {                                                         \
              (masked_cnt)++;                                                \
            }                                                                \
            idx++;                                                           \
          }                                                                  \
        } else {                                                             \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            if ( ! __srMM[__sj * __srInnerMS] ) {                            \
              T v = *(const __ca_u_T *)(__srQ + __sj * __srInnerS);                 \
              REDUCE;                                                        \
            } else {                                                         \
              (masked_cnt)++;                                                \
            }                                                                \
            idx++;                                                           \
          }                                                                  \
        }                                                                    \
      }                                                                      \
      for ( int8_t __sk = __srOuterK - 1; __sk >= 0; __sk-- ) {               \
        if ( ++__srIdx[__sk] < (st).slab_dims[__sk] ) break;                  \
        __srIdx[__sk] = 0;                                                    \
      }                                                                      \
    }                                                                        \
    (void) idx;                                                              \
  } while (0)

/* CA_SLAB_REDUCE_T_MAX_EX (generator-only): same as MIN_EX with `_CA_SIMD_MAX`. */
#define CA_SLAB_REDUCE_T_MAX_EX(T, st, p, m, acc, INIT, REDUCE, masked_cnt) do { \
    typedef T __ca_u_T CA_UNALIGNED;                                         \
    (acc) = (INIT);                                                          \
    int8_t    __srK       = (st).slab_ndim;                                  \
    int8_t    __srOuterK  = __srK - 1;                                       \
    ca_size_t __srInnerN  = (st).slab_dims[__srK - 1];                       \
    ca_size_t __srInnerS  = (st).slab_strides[__srK - 1];                    \
    ca_size_t __srInnerMS = (st).slab_mask_strides[__srK - 1];               \
    int       __srContig  = (__srInnerS == (ca_size_t) sizeof(T));           \
    int       __srMaskU   = (__srInnerMS == 1);                              \
    ca_size_t __srOC      = 1;                                               \
    for ( int8_t __sk = 0; __sk < __srOuterK; __sk++ )                       \
      __srOC *= (st).slab_dims[__sk];                                        \
    /* fold all slab axes into one flat loop when the slab is row-major      \
       contiguous (ca_slab_is_flat) */                                       \
    if ( ca_slab_is_flat(&(st), (st).slab_strides, sizeof(T), (m) != NULL) ) { \
      __srInnerN = (st).slab_elements;                                       \
      __srOC     = 1;                                                        \
    }                                                                        \
    ca_size_t __srIdx[CA_RANK_MAX] = { 0 };                                  \
    ca_size_t idx         = 0;                                               \
    for ( ca_size_t __so = 0; __so < __srOC; __so++ ) {                      \
      ca_size_t __srDoff = 0, __srMoff = 0;                                  \
      for ( int8_t __sk = 0; __sk < __srOuterK; __sk++ ) {                   \
        __srDoff += __srIdx[__sk] * (st).slab_strides[__sk];                 \
        __srMoff += __srIdx[__sk] * (st).slab_mask_strides[__sk];            \
      }                                                                      \
      const char *__srQ = (const char *)(p) + __srDoff;                      \
      if ( (m) == NULL ) {                                                   \
        if ( __srContig ) {                                                  \
          const __ca_u_T *__srSrc = (const __ca_u_T *) __srQ;                              \
          _CA_SIMD_MAX(acc)                                                  \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            T v = __srSrc[__sj];                                             \
            REDUCE;                                                          \
            idx++;                                                           \
          }                                                                  \
        } else {                                                             \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            T v = *(const __ca_u_T *)(__srQ + __sj * __srInnerS);                   \
            REDUCE;                                                          \
            idx++;                                                           \
          }                                                                  \
        }                                                                    \
      } else {                                                               \
        const boolean8_t *__srMM = (const boolean8_t *)(m) + __srMoff;       \
        if ( __srContig && __srMaskU ) {                                     \
          const __ca_u_T *__srSrc = (const __ca_u_T *) __srQ;                              \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            if ( ! __srMM[__sj] ) {                                          \
              T v = __srSrc[__sj];                                           \
              REDUCE;                                                        \
            } else {                                                         \
              (masked_cnt)++;                                                \
            }                                                                \
            idx++;                                                           \
          }                                                                  \
        } else {                                                             \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            if ( ! __srMM[__sj * __srInnerMS] ) {                            \
              T v = *(const __ca_u_T *)(__srQ + __sj * __srInnerS);                 \
              REDUCE;                                                        \
            } else {                                                         \
              (masked_cnt)++;                                                \
            }                                                                \
            idx++;                                                           \
          }                                                                  \
        }                                                                    \
      }                                                                      \
      for ( int8_t __sk = __srOuterK - 1; __sk >= 0; __sk-- ) {               \
        if ( ++__srIdx[__sk] < (st).slab_dims[__sk] ) break;                  \
        __srIdx[__sk] = 0;                                                    \
      }                                                                      \
    }                                                                        \
    (void) idx;                                                              \
  } while (0)

/* CA_SLAB_REDUCE_T_STAR_EX (emitted by the kernel generator; not author surface):
 *   Same structure as PLUS_EX; no-mask + contig inner loop carries
 *   `#pragma omp simd reduction(*:acc)`.  Used by :prod kernel
 *   (acc *= v).  f64 / f32 multiplication parity is ε-close (same
 *   reassoc license as PLUS_EX); integer multiplication is bit-exact
 *   under reassoc (associative + commutative on bounded-precision
 *   integers).
 */
#define CA_SLAB_REDUCE_T_STAR_EX(T, st, p, m, acc, INIT, REDUCE, masked_cnt) do { \
    typedef T __ca_u_T CA_UNALIGNED;                                         \
    (acc) = (INIT);                                                          \
    int8_t    __srK       = (st).slab_ndim;                                  \
    int8_t    __srOuterK  = __srK - 1;                                       \
    ca_size_t __srInnerN  = (st).slab_dims[__srK - 1];                       \
    ca_size_t __srInnerS  = (st).slab_strides[__srK - 1];                    \
    ca_size_t __srInnerMS = (st).slab_mask_strides[__srK - 1];               \
    int       __srContig  = (__srInnerS == (ca_size_t) sizeof(T));           \
    int       __srMaskU   = (__srInnerMS == 1);                              \
    ca_size_t __srOC      = 1;                                               \
    for ( int8_t __sk = 0; __sk < __srOuterK; __sk++ )                       \
      __srOC *= (st).slab_dims[__sk];                                        \
    /* fold all slab axes into one flat loop when the slab is row-major      \
       contiguous (ca_slab_is_flat) */                                       \
    if ( ca_slab_is_flat(&(st), (st).slab_strides, sizeof(T), (m) != NULL) ) { \
      __srInnerN = (st).slab_elements;                                       \
      __srOC     = 1;                                                        \
    }                                                                        \
    ca_size_t __srIdx[CA_RANK_MAX] = { 0 };                                  \
    ca_size_t idx         = 0;                                               \
    for ( ca_size_t __so = 0; __so < __srOC; __so++ ) {                      \
      ca_size_t __srDoff = 0, __srMoff = 0;                                  \
      for ( int8_t __sk = 0; __sk < __srOuterK; __sk++ ) {                   \
        __srDoff += __srIdx[__sk] * (st).slab_strides[__sk];                 \
        __srMoff += __srIdx[__sk] * (st).slab_mask_strides[__sk];            \
      }                                                                      \
      const char *__srQ = (const char *)(p) + __srDoff;                      \
      if ( (m) == NULL ) {                                                   \
        if ( __srContig ) {                                                  \
          const __ca_u_T *__srSrc = (const __ca_u_T *) __srQ;                              \
          _CA_SIMD_STAR(acc)                                                 \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            T v = __srSrc[__sj];                                             \
            REDUCE;                                                          \
            idx++;                                                           \
          }                                                                  \
        } else {                                                             \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            T v = *(const __ca_u_T *)(__srQ + __sj * __srInnerS);                   \
            REDUCE;                                                          \
            idx++;                                                           \
          }                                                                  \
        }                                                                    \
      } else {                                                               \
        const boolean8_t *__srMM = (const boolean8_t *)(m) + __srMoff;       \
        if ( __srContig && __srMaskU ) {                                     \
          const __ca_u_T *__srSrc = (const __ca_u_T *) __srQ;                              \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            if ( ! __srMM[__sj] ) {                                          \
              T v = __srSrc[__sj];                                           \
              REDUCE;                                                        \
            } else {                                                         \
              (masked_cnt)++;                                                \
            }                                                                \
            idx++;                                                           \
          }                                                                  \
        } else {                                                             \
          for ( ca_size_t __sj = 0; __sj < __srInnerN; __sj++ ) {            \
            if ( ! __srMM[__sj * __srInnerMS] ) {                            \
              T v = *(const __ca_u_T *)(__srQ + __sj * __srInnerS);                 \
              REDUCE;                                                        \
            } else {                                                         \
              (masked_cnt)++;                                                \
            }                                                                \
            idx++;                                                           \
          }                                                                  \
        }                                                                    \
      }                                                                      \
      for ( int8_t __sk = __srOuterK - 1; __sk >= 0; __sk-- ) {               \
        if ( ++__srIdx[__sk] < (st).slab_dims[__sk] ) break;                  \
        __srIdx[__sk] = 0;                                                    \
      }                                                                      \
    }                                                                        \
    (void) idx;                                                              \
  } while (0)

/* CA_SLAB_SCAN_T_GATED(T_LOAD, T_OUT, ...): variant of CA_SLAB_SCAN_T for
   extremum scans (cummax / cummin) whose accumulator has no identity, so
   the running value is undefined until the first present cell of a fiber.
   Adds a per-fiber `int seen` flag and an output-mask base `m_out`.

   Behavior differs from CA_SLAB_SCAN_T only on masked input cells:
     - while !seen (leading masked cells, before any present value): the
       output cell is UNDEF -- the mask bit at m_out is set instead of
       leaking the init sentinel (T_LIMIT_LO / T_LIMIT_HI / Qnil).
     - once a present cell has been processed (seen = 1): a masked cell
       holds the running extremum, unmasked (= what CA_SLAB_SCAN_T
       writes there).
   With no input mask (m_in == NULL) there is no unseen region, so the walk
   is byte-identical to CA_SLAB_SCAN_T and m_out is never touched.

   `seen` tracks the boundary explicitly rather than testing acc against the
   sentinel: a real datum may equal the sentinel, so a value-compare would
   spuriously re-mask a genuine T_LIMIT_LO / T_LIMIT_HI extremum.

   m_out is the output mask base for this fiber, parallel to p_out (= the
   caller passes co->mask->ptr + (p_out - co->ptr) / sizeof(T_OUT)).  It is
   valid only because the scan output is always a fresh contiguous entity
   whose value slab aliases co->ptr (ALIAS_CONTIG); the mask element offset
   parallel to a value byte offset X is X / sizeof(T_OUT).  m_out may be NULL
   (defensive: falls back to holding the sentinel unmasked). */
#define CA_SLAB_SCAN_T_GATED(T_LOAD, T_OUT, st_in, p_in, m_in,                \
                             st_out, p_out, m_out, INIT, STEP) do {           \
    typedef T_LOAD __ca_u_T_LOAD CA_UNALIGNED;                               \
    typedef T_OUT __ca_u_T_OUT CA_UNALIGNED;                                 \
    T_OUT     acc          = (INIT);                                          \
    int8_t    __ssK        = (st_in).slab_ndim;                               \
    int8_t    __ssOuterK   = __ssK - 1;                                       \
    ca_size_t __ssInnerN   = (st_in).slab_dims[__ssK - 1];                    \
    ca_size_t __ssInS      = (st_in).slab_strides[__ssK - 1];                 \
    ca_size_t __ssOutS     = (st_out).slab_strides[__ssK - 1];                \
    ca_size_t __ssInMS     = (st_in).slab_mask_strides[__ssK - 1];            \
    int       __ssIContig  = (__ssInS  == (ca_size_t) sizeof(T_LOAD));        \
    int       __ssOContig  = (__ssOutS == (ca_size_t) sizeof(T_OUT));         \
    int       __ssMaskU    = (__ssInMS == 1);                                 \
    ca_size_t __ssMoStep   = __ssOutS / (ca_size_t) sizeof(T_OUT);            \
    ca_size_t __ssOC       = 1;                                               \
    for ( int8_t __sk = 0; __sk < __ssOuterK; __sk++ )                        \
      __ssOC *= (st_in).slab_dims[__sk];                                      \
    ca_size_t __ssIdx[CA_RANK_MAX] = { 0 };                                   \
    for ( ca_size_t __so = 0; __so < __ssOC; __so++ ) {                       \
      ca_size_t __ssDoff = 0, __ssOOff = 0, __ssMoff = 0;                     \
      for ( int8_t __sk = 0; __sk < __ssOuterK; __sk++ ) {                    \
        __ssDoff += __ssIdx[__sk] * (st_in).slab_strides[__sk];               \
        __ssOOff += __ssIdx[__sk] * (st_out).slab_strides[__sk];              \
        __ssMoff += __ssIdx[__sk] * (st_in).slab_mask_strides[__sk];          \
      }                                                                       \
      const char *__ssQi = (const char *)(p_in)  + __ssDoff;                  \
      char       *__ssQo = (char *)      (p_out) + __ssOOff;                  \
      ca_size_t   __ssMoBase = __ssOOff / (ca_size_t) sizeof(T_OUT);          \
      int         __ssSeen   = 0;                                             \
      if ( (m_in) == NULL ) {                                                 \
        if ( __ssIContig && __ssOContig ) {                                   \
          const __ca_u_T_LOAD *__ssSi = (const __ca_u_T_LOAD *) __ssQi;                     \
          __ca_u_T_OUT *__ssSo = (__ca_u_T_OUT *) __ssQo;                                   \
          for ( ca_size_t __sj = 0; __sj < __ssInnerN; __sj++ ) {             \
            T_LOAD v = __ssSi[__sj];                                          \
            T_OUT  r;                                                         \
            STEP;                                                             \
            __ssSo[__sj] = r;                                                 \
          }                                                                   \
        } else {                                                              \
          for ( ca_size_t __sj = 0; __sj < __ssInnerN; __sj++ ) {             \
            T_LOAD v = *(const __ca_u_T_LOAD *)(__ssQi + __sj * __ssInS);            \
            T_OUT  r;                                                         \
            STEP;                                                             \
            *(__ca_u_T_OUT *)(__ssQo + __sj * __ssOutS) = r;                         \
          }                                                                   \
        }                                                                     \
      } else {                                                                \
        const boolean8_t *__ssMM = (const boolean8_t *)(m_in) + __ssMoff;     \
        for ( ca_size_t __sj = 0; __sj < __ssInnerN; __sj++ ) {               \
          T_OUT r;                                                            \
          if ( ! __ssMM[__ssMaskU ? __sj : __sj * __ssInMS] ) {               \
            T_LOAD v = __ssIContig                                            \
              ? ((const __ca_u_T_LOAD *) __ssQi)[__sj]                               \
              : *(const __ca_u_T_LOAD *)(__ssQi + __sj * __ssInS);                   \
            STEP;                                                             \
            __ssSeen = 1;                                                     \
          } else if ( ! __ssSeen && (m_out) != NULL ) {                       \
            ((boolean8_t *)(m_out))[__ssMoBase + __sj * __ssMoStep] = 1;      \
            r = acc;   /* value slot masked; sentinel held, never read */     \
          } else {                                                            \
            r = acc;   /* masked after first present: hold running extremum */\
          }                                                                   \
          if ( __ssOContig )                                                  \
            ((__ca_u_T_OUT *) __ssQo)[__sj] = r;                                     \
          else                                                                \
            *(__ca_u_T_OUT *)(__ssQo + __sj * __ssOutS) = r;                         \
        }                                                                     \
      }                                                                       \
      for ( int8_t __sk = __ssOuterK - 1; __sk >= 0; __sk-- ) {               \
        if ( ++__ssIdx[__sk] < (st_in).slab_dims[__sk] ) break;              \
        __ssIdx[__sk] = 0;                                                    \
      }                                                                       \
    }                                                                         \
  } while (0)

/* ---- Ruby surface ---------------------------------------------------- */
/* Called from Init_carray_ext (ruby_carray.c).  In a development build
   (CARRAY_DEV_BUILD) it registers the CArray.t1_* smoke entry points the
   spec_ai kernel iterator tests use; in a release build it does nothing. */
void Init_ca_kernel_iterator (void);

#endif /* CA_KERNEL_ITERATOR_INTERNAL_H */
