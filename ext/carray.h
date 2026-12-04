/* ---------------------------------------------------------------------------

  carray.h -- the C interface of CArray, for extension authors

  This header is what an extension gets from `#include "carray.h"`.  What
  it declares to an extension is the contract, fixed for the rest of 3.x
  from 3.0.10; a name it calls carray's own is not part of it even where
  it is shown.  It includes carray_config.h, carray_call_cfunc.h,
  carray_math_kernel.h (with the five ca_*_dispatch.h headers) and
  ca_kernel_iterator.h.  The other two installed headers, ca_obj_face.h
  and ca_for_buffer.h, an extension includes itself.

  carray's own declarations are in carray_internal.h, which this header
  includes at its end, after the sub-headers, only when carray itself is
  built (CARRAY_BUILD defined).

---------------------------------------------------------------------------- */

#ifndef CARRAY_H
#define CARRAY_H

#include "ruby.h"

/* -------------------------------------------------------------------- */

#include "carray_config.h"

/* -------------------------------------------------------------------- */

#ifndef RSTRING_PTR
#  define RSTRING_PTR(s) (RSTRING(s)->ptr)
#endif
#ifndef RSTRING_LEN
#  define RSTRING_LEN(s) (RSTRING(s)->len)
#endif

#ifndef RARRAY_PTR
#  define RARRAY_PTR(a) (RARRAY(a)->ptr)
#endif
#ifndef RARRAY_LEN
#  define RARRAY_LEN(a) (RARRAY(a)->len)
#endif

#ifndef NUM2ULL
#  define NUM2ULL(x) NUM2LL(x)
#endif

/* -------------------------------------------------------------------- */

#include <float.h>

#ifdef HAVE_SYS_TYPES_H
#  include <sys/types.h>
#endif

#ifdef HAVE_STDINT_H
#  include <stdint.h>
#endif

typedef char      dummy_t;

#ifndef HAVE_TYPE_INT8_T
#  define HAVE_TYPE_INT8_T 1
   typedef signed char   int8_t;
#endif

typedef int8_t boolean8_t;

#ifndef HAVE_TYPE_UINT8_T
#  define HAVE_TYPE_UINT8_T 1
   typedef unsigned char uint8_t;
#endif

#ifndef HAVE_TYPE_INT16_T
#  if SIZEOF_SHORT == 2
#    define HAVE_TYPE_INT16_T 1
     typedef short     int16_t;
#  else
     typedef dummy_t   int16_t;
#  endif
#endif

#ifndef HAVE_TYPE_UINT16_T
#  if SIZEOF_SHORT == 2
#    define HAVE_TYPE_UINT16_T 1
     typedef unsigned short uint16_t;
#  else
     typedef dummy_t   uint16_t;
#  endif
#endif

#ifndef HAVE_TYPE_INT32_T
#  if SIZEOF_LONG == 4
#    define HAVE_TYPE_INT32_T 1
     typedef long int32_t;
#  else
#    if SIZEOF_INT == 4
#      define HAVE_TYPE_INT32_T 1
       typedef int  int32_t;
#    else
       typedef dummy_t   uint32_t;
#    endif
#  endif
#endif

#ifndef HAVE_TYPE_UINT32_T
#  if SIZEOF_LONG == 4
#    define HAVE_TYPE_UINT32_T 1
     typedef unsigned long uint32_t;
#  else
#    if SIZEOF_INT == 4
#      define HAVE_TYPE_UINT32_T 1
       typedef unsigned int  uint32_t;
#    else
       typedef dummy_t   uint32_t;
#    endif
#  endif
#endif

#ifndef HAVE_TYPE_INT64_T
#  if HAVE_LONG_LONG && SIZEOF_LONG_LONG == 8
#    define HAVE_TYPE_INT64_T 1
     typedef long long int64_t;
#  else
     typedef dummy_t   int64_t;
#  endif
#endif

#ifndef HAVE_TYPE_UINT64_T
#  if HAVE_LONG_LONG && SIZEOF_LONG_LONG == 8
#    define HAVE_TYPE_UINT64_T 1
     typedef unsigned long long uint64_t;
#  else
     typedef dummy_t   uint64_t;
#  endif
#endif

#if HAVE_TYPE_FLOAT && SIZEOF_FLOAT == 4
#  define HAVE_TYPE_FLOAT32_T 1
   typedef float float32_t;
#else
   typedef dummy_t float32_t;
#endif

#if HAVE_TYPE_DOUBLE && SIZEOF_DOUBLE == 8
#  define HAVE_TYPE_FLOAT64_T 1
   typedef double float64_t;
#else
   typedef dummy_t float64_t;
#endif

/* There is no float128_t or cmplx256_t.  The enum slots CA_FLOAT128 (=12)
   and CA_CMPLX256 (=15) are reserved holes so that CA_NTYPE-sized tables
   keep their layout; ca_valid[12] and ca_valid[15] are 0, so no CArray of
   these types can be created. */

#ifdef HAVE_COMPLEX_H
#  include <complex.h>
#endif

#ifdef HAVE_TYPE_FLOAT_COMPLEX
#  define HAVE_TYPE_CMPLX64_T 1
   typedef float complex cmplx64_t;
#else
   typedef dummy_t  cmplx64_t;
#endif

#ifdef HAVE_TYPE_DOUBLE_COMPLEX
#  define HAVE_TYPE_CMPLX128_T 1
   typedef double complex cmplx128_t;
#else
   typedef dummy_t  cmplx128_t;
#endif

#include <stddef.h>
#include <inttypes.h>   /* PRId64 for ca_size_t (= int64_t) formatting */

#define CA_ALIGN_VOIDP    offsetof(struct { char c; void   *x; }, x)
#define CA_ALIGN_INT8     offsetof(struct { char c; int8_t  x; }, x)
#define CA_ALIGN_INT16    offsetof(struct { char c; int16_t x; }, x)
#define CA_ALIGN_INT32    offsetof(struct { char c; int32_t x; }, x)
#define CA_ALIGN_INT64    offsetof(struct { char c; int64_t x; }, x)
#define CA_ALIGN_FLOAT32  offsetof(struct { char c; float32_t  x; }, x)
#define CA_ALIGN_FLOAT64  offsetof(struct { char c; float64_t  x; }, x)
#define CA_ALIGN_CMPLX64  offsetof(struct { char c; cmplx64_t  x; }, x)
#define CA_ALIGN_CMPLX128 offsetof(struct { char c; cmplx128_t x; }, x)
#define CA_ALIGN_OBJECT   offsetof(struct { char c; VALUE      x; }, x)

/* Cells may sit at any byte.  A view's cells need not be aligned to their
   size: a struct member at offset 1, a refer with a byte offset, a wrapped
   external buffer.  Reading a cell through a plain `double *` there is
   undefined (x86 vector code may assume the alignment), so a kernel reads
   and writes cells through a type declared with CA_UNALIGNED, for example
   `typedef double my_cell_t CA_UNALIGNED;`.  Such a type has the size and
   value of the plain type; only the alignment the compiler may assume is
   1.  The kernel-iterator macros declare theirs this way. */
#if defined(__GNUC__) || defined(__clang__)
#  define CA_UNALIGNED __attribute__((aligned(1)))
#else
#  define CA_UNALIGNED
#endif

/* -------------------------------------------------------------------- */

/* CA_OBJ_TYPE_MAX and CA_NTYPE size the public tables (ca_class[],
   ca_sizeof[], the ca_<family>_<op>[CA_NTYPE] dispatch tables, ...), so
   both are fixed within 3.x.  A data type added within 3.x takes one of
   the reserved holes in the CA_DATA_TYPE enum below. */
#define CA_OBJ_TYPE_MAX  1024
#define CA_DIM_MAX       16
#define CA_RANK_MAX      CA_DIM_MAX

#define CA_FLAG_SCALAR           1
#define CA_FLAG_MASK_ARRAY       2
#define CA_FLAG_VALUE_ARRAY      4
#define CA_FLAG_READ_ONLY        8
#define CA_FLAG_SHARE_INDEX     16
/* Bit 32 marks a view with more than one parent (CAStack, CAMeld and the
   lazy CABinOp / CABinCmp / CATriOp).  Generic routines that walk a single
   ->parent test this flag and instead fold over the parents[] exposed by
   the CAMultiParent layout convention. */
#define CA_FLAG_MULTI_PARENTS   32
/* Bit 64 is unused: the cyclic-read check (ca_test_cyclic_check) writes no
   flag to the array. */
#define CA_FLAG_IS_FACE        128
/* Face opt-in ordering/search flags.
   A Face declares that its numeric storage may be descended to for kernel
   dispatch.  The two flags are on independent axes -- do not conflate:
     ORDERABLE_STORAGE: storage native order == surface <=> order (self-scope).
       Unlocks sort / sort_addr / sort_index / partition / rank.  A unit-bearing
       Face (CATime) is orderable because all elements share the array's
       unit metadata, so storage-direct comparison within self is always right.
     COMPARABLE_STORAGE: an external query may be compared against storage with
       no conversion (cross-scope).  Unlocks search / bsearch / find_value_index.
       CATime is ORDERABLE but NOT COMPARABLE: a :s array vs a :ns query
       would silent-wrong under raw int64 compare.
   The gates that read these flags key on CA_FLAG_IS_FACE alone and never look
   at the surface data_type, so a Face whose surface data_type equals its
   numeric storage (a Numeric Face, e.g. CATimedelta) needs them just as much
   as a CA_FIXLEN-surface one: without ORDERABLE it is refused at sort /
   search / count / value-hash entries.  Whether COMPARABLE holds is likewise
   not a question of being numeric but of carrying a unit -- CATimedelta is
   int64 on both sides and still sets ORDERABLE only. */
#define CA_FLAG_FACE_ORDERABLE_STORAGE  256
#define CA_FLAG_FACE_COMPARABLE_STORAGE 512
/* NOTE: `flags` is int32_t, so there is plenty of bit space left. */

enum {
  CA_REAL_ARRAY,
  CA_VIEW_ARRAY
};

enum {
  CA_OBJ_ARRAY,
  CA_OBJ_ARRAY_WRAP,
  CA_OBJ_SCALAR,
  CA_OBJ_REFER,     /* carray's own view; not for extensions */
  CA_OBJ_BLOCK,     /* carray's own view; not for extensions */
  CA_OBJ_SELECT,    /* carray's own view; not for extensions */
  CA_OBJ_OBJECT,
  CA_OBJ_REPEAT,    /* carray's own view; not for extensions */
};

enum {
  CA_NONE = -1, /* -1 */
  CA_FIXLEN,  /* 0 */
  CA_BOOLEAN,   /* 1 */
  CA_INT8,      /* 2 */
  CA_UINT8,     /* 3 */
  CA_INT16,     /* 4 */
  CA_UINT16,    /* 5 */
  CA_INT32,     /* 6 */
  CA_UINT32,    /* 7 */
  CA_INT64,     /* 8 */
  CA_UINT64,    /* 9 */
  CA_FLOAT32,   /* 10 */
  CA_FLOAT64,   /* 11 */
  CA_FLOAT128,  /* 12 */
  CA_CMPLX64,   /* 13 */
  CA_CMPLX128,  /* 14 */
  CA_CMPLX256,  /* 15 */
  CA_OBJECT,    /* 16 */
  CA_NTYPE,     /* 17 */
}; /* CA_DATA_TYPE */

/* -------------------------------------------------------------------- */

#ifdef HAVE_TYPE_INT64_T
   typedef int64_t ca_size_t;
   #define CA_SIZE CA_INT64
   #define NUM2SIZE(x) NUM2LL(x)
   #define SIZE2NUM(x) LL2NUM(x)
   #define CA_LENGTH_MAX    0x7fffffffffffffff
#else
   typedef int32_t ca_size_t;
   #define CA_SIZE CA_INT32
   #define NUM2SIZE(x) NUM2LONG(x)
   #define SIZE2NUM(x) LONG2NUM(x)
   #define CA_LENGTH_MAX    0x7fffffff 
#endif

/* -------------------------------------------------------------------- */

/* xfer protocol direction flags.  The protocol is walked through in
   guides/devel/04_attach_lifecycle.md. */
#define CA_XFER_GET 0   /* target -> data (gather) */
#define CA_XFER_PUT 1   /* data -> target (scatter) */

/* compose-fold state threaded through ca_stride_compose_to_root.
   strides / base / counts are expressed
   in the *current parent*'s byte space; ndim is invariant through the walk.
   counts[] is the leaf's per-dim extent (== leaf->dim), used by
   ca_stride_compose_through's bounds check and by sometimes-fold
   participants for their per-request fold decision. */
typedef struct {
  int8_t    ndim;
  ca_size_t base;
  ca_size_t strides[CA_RANK_MAX];
  ca_size_t counts[CA_RANK_MAX];
} ca_fold_t;

typedef struct {
  int32_t obj_type;
  int32_t entity_type;
  void   (*free_object)  (void *ap);
  void * (*clone)        (void *ap);
  void   (*allocate)     (void *ap);
  void   (*attach)       (void *ap);
  void   (*sync)         (void *ap);
  void   (*detach)       (void *ap);
  void   (*fill_data)    (void *ap, void *data);
  void   (*create_mask)  (void *ap);
  /* xfer protocol.  dir = CA_XFER_GET / CA_XFER_PUT. */
  void   (*xfer_index)   (void *ap, ca_size_t *idx, void *data, int dir);
  void   (*xfer_addrs)   (void *ap, ca_size_t n, ca_size_t *addrs,
                          void *data, int dir);
  /* fold_stride: one compose-fold hop for the views that fold only
     sometimes (CAWindow, CAGrid, CASelectAxis, CAStack, CAMeld).
     Compose *f into next_parent's byte space and return 1, or decline
     (leave *f / *next_parent untouched) and return 0 -> this view is the
     fold boundary.  CAStride family leaves this NULL (handled open-inline
     by ca_stride_compose_to_root). */
  int    (*fold_stride)  (void *ap, ca_fold_t *f, void **next_parent);
  /* xfer_stride: deliver a region of
     counts[k] cells per axis to/from a caller buffer.  Local materialise of
     the requested region only (never the whole view).

     All three of starts/counts/strides describe the region in *this view's*
     own address space: the first cell is at Sigma starts[k]*native[k] (native =
     this view's row-major byte layout) and successive cells along axis k sit
     strides[k] bytes apart, so strides[k] / native[k] is the index step and
     the region need not be contiguous.  `data` is the caller buffer, holding
     the Pi counts[k] selected cells packed row-major -- it is NOT laid out
     with strides[].  dir = CA_XFER_GET / CA_XFER_PUT. */
  void   (*xfer_stride)  (void *ap, ca_size_t *starts, ca_size_t *counts,
                          ca_size_t *strides, void *data, int dir);
  /* xfer_all: whole-view transfer, the direction-unified replacement of
     copy_data / sync_data.  Holds the view's optimal whole-domain delivery
     (compose-fold, partial materialise, etc.).
     dir = CA_XFER_GET (gather: view -> data) / CA_XFER_PUT (scatter). */
  void   (*xfer_all)     (void *ap, void *data, int dir);
  /* Pool framework (guides/devel/03_memory_management.md).  Optional;
     unfilled slots leave the obj_type on the legacy ALLOC_N path.  When
     populated, framework primitives in ca_array_pool.c manage a single
     contiguous `_pool` buffer that holds dim/strides/<subclass tail>. */
  size_t struct_size;                              /* sizeof(<concrete struct>) */
  size_t (*pool_bytes)   (int8_t ndim);            /* required if struct_size != 0 */
  void   (*pool_init)    (void *ap, int8_t ndim);  /* required if struct_size != 0 */
  /* fill_addrs / fill_stride: write one value into part of the view.
     fill_data carries no
     region and so can only say "fill everything I cover"; without a region,
     filling part of a view means borrowing a pointer, which materialises a
     non-foldable root and writes all of it back.  `ptr` is a
     single element's worth of bytes, as for fill_data, since the value does
     not scale with the region.

     fill_stride describes the region over the view's own *linear addresses*:
     `base` is where it starts and steps[k] is the address step along axis k,
     counts[k] axes deep.  Addresses rather than an index box because a view
     hands its region to its parent, and the two need not agree on ndim -- a
     dimension-dropping view has no box in its parent's index space.  This is
     the shape ca_xfer_stride composes to internally before it walks.

     Leave NULL to take the per-cell default in ca_fill_addrs / ca_fill_stride. */
  void   (*fill_addrs)   (void *ap, ca_size_t n, ca_size_t *addrs, void *ptr);
  void   (*fill_stride)  (void *ap, ca_size_t base, int8_t ndim,
                          ca_size_t *counts, ca_size_t *steps, void *ptr);
} ca_operation_function_t;

/* Pool framework primitives (guides/devel/03_memory_management.md).
   - ca_array_alloc:       xmalloc(struct_size) + ca_array_pool_alloc().
                           For the C construction path (= replaces
                           TypedData_Make_Struct + per-field ALLOC_N).
   - ca_array_pool_alloc:  xmalloc(pool_bytes(ndim)) into ca->_pool, then
                           run pool_init.  For the initialize_copy path
                           where TypedData_Make_Struct has already
                           allocated the struct.  Both take pool_bytes and
                           pool_init (and ca_array_alloc struct_size) from
                           the operation table obj_type was installed
                           with, so the table given to ca_install_obj_type
                           must fill them.
   - ca_array_free:        xfree(ca->_pool) and xfree(ca).  Per-class
                           free_object callbacks call this branch when
                           ca->_pool != NULL; otherwise they fall through
                           to the legacy ALLOC_N free path. */
void * ca_array_alloc       (int16_t obj_type, int8_t ndim);
void   ca_array_pool_alloc  (void *ap, int16_t obj_type, int8_t ndim);
void   ca_array_free        (void *ap);

/* -------------------------------------------------------------------- */

/* CArray : base class of all carray object */

typedef struct _CArray CArray;

/* The fields every array struct starts with, in this order.  A view or
   an obj_type installed by an extension declares its struct as
     typedef struct { CA_ARRAY_HEADER  <its own fields> } MyView;
   so that a pointer to it can be read as a CArray *.

   _pool    framework-managed pool buffer (NULL = legacy ALLOC_N path).
            Ext authors must not read, write, or xfree it directly; see
            ext/ca_array_pool.c.
   _reserved  kept for carray to use within 3.x without moving the
            fields after the header.  carray does not read it in this
            release; ext authors must not read or write it. */
#define CA_ARRAY_HEADER          \
  int16_t     obj_type;          \
  int8_t      data_type;         \
  int8_t      ndim;              \
  int32_t     flags;             \
  ca_size_t   bytes;             \
  ca_size_t   elements;          \
  ca_size_t  *dim;               \
  char       *ptr;               \
  CArray     *mask;              \
  char       *_pool;             \
  void       *_reserved[2];

struct _CArray {
  CA_ARRAY_HEADER
};

typedef CArray CAWrap;

typedef struct {
  CA_ARRAY_HEADER
  CArray   *parent;
  uint32_t  attach;
  uint8_t   nosync;
} CAView;

/* CARefer: CAStride prefix + a `mask0` tail.
   - A refer reads the parent's bytes as a row-major contiguous array of
     its own data type, shape and element size, starting `offset` parent
     elements in; reshape and byte reinterpretation both reduce to
     (strides, base_offset).  Whether the element size equals, divides or
     spans the parent's follows from comparing ca->bytes with
     ca->parent->bytes.
   - `mask0` owns the intermediate that the visible mask refers to when
     the element sizes differ: a CARepeat that spreads each parent mask
     cell over the cells it divides into, or a CAReduce that ORs the
     parent mask cells one view cell spans.  NULL when the sizes are equal
     and when the parent has no mask. */
typedef struct {
  CA_ARRAY_HEADER
  CArray   *parent;
  uint32_t  attach;
  uint8_t   nosync;
  /* --- CAStride prefix continues --- */
  ca_size_t  *strides;
  ca_size_t   base_offset;
  /* --- CARefer tail --- */
  CArray   *mask0;
} CARefer;

typedef struct {
  CA_ARRAY_HEADER
  CArray   *parent;
  uint32_t  attach;
  uint8_t   nosync;
  /* ---------- */
  ca_size_t  *strides;     /* byte strides, negative allowed */
  ca_size_t   base_offset; /* byte offset from parent->ptr to view[0,...] */
} CAStride;              /* CA_OBJ_STRIDE: generic strided view  */

/* -------------------------------------------------------------------- */

extern const int32_t ca_valid[CA_NTYPE];
extern const int32_t ca_sizeof[CA_NTYPE];
extern const char *  ca_type_name[CA_NTYPE];

/* data_type promotion reducer.  Used by CArray.result_type and by the lazy
   view layer.  Raises ArgumentError for a code outside the data types, and
   CArray::DataTypeError for a pair with no common type.  See
   ext/carray_cast.c for the definition; this is the single source of the
   promotion rule. */
int8_t ca_promote_type (int8_t a, int8_t b);

/* Infer a data_type code from a Ruby *value* (literal Numeric, true/false,
   Complex, etc.) — distinct from rb_ca_guess_type which interprets the
   object as a data_type *representation* (e.g. T_FIXNUM as a data_type code).
   Used by rb_ca_cast_self_or_other.
   A CArray, like any object it does not recognise, answers CA_OBJECT;
   callers holding a CArray use ca->data_type. */
int8_t ca_value_to_data_type (VALUE obj);

/* Infer a data_type code from a MemoryView producer by parsing its format,
   without importing the data.  Returns -1 when obj is not an MV producer or
   its format is not representable, so the caller falls back to value inference.
   Defined in ext/carray_memory_view.c. */
int8_t ca_mv_probe_data_type (VALUE obj);

/* The Symbol of a data_type code (:int32 for CA_INT32, ...); the code
   is validated first. */
VALUE rb_ca_data_type_to_sym (int8_t data_type);

extern VALUE ca_class[CA_OBJ_TYPE_MAX];
extern const rb_data_type_t *ca_typeddata[CA_OBJ_TYPE_MAX];
extern VALUE ca_mask_class[CA_OBJ_TYPE_MAX];
extern const rb_data_type_t *ca_mask_typeddata[CA_OBJ_TYPE_MAX];

#define CAVIEW(x) ((CAView *)(x))

/* CAREFUL: `flag` is parenthesised.  Without it, ca_test_flag(ca, A | B)
   expands to `ca->flags & A | B`, and since & binds tighter than | the
   test is true for every array.  ca_unset_flag had the mirror hazard
   through ~. */
#define ca_set_flag(ca, flag)   ( (ca)->flags |= (flag) )
#define ca_unset_flag(ca, flag) ( (ca)->flags &= ~(flag) )
#define ca_test_flag(ca, flag) (( (ca)->flags & (flag) ) ? 1 : 0)

/* -------------------------------------------------------------------- */

extern const rb_data_type_t carray_data_type;
extern const rb_data_type_t caview_data_type;
extern const rb_data_type_t castride_data_type;
extern const rb_data_type_t caface_data_type;
extern const rb_data_type_t casource_data_type;

extern const rb_data_type_t carray_mask_data_type;
extern const rb_data_type_t castride_mask_data_type;

/* -------------------------------------------------------------------- */

extern VALUE rb_cCArray;
extern VALUE rb_cCAView;
extern VALUE rb_cCAStride;
extern VALUE rb_cCAFace;
extern VALUE rb_cCASource;

extern VALUE rb_cCArrayMask;

extern VALUE rb_mCA;
extern VALUE rb_eCADataTypeError;

/* -------------------------------------------------------------------- */

/* The name of the method the user called, found from the frames: an error
   message opens with "%s: " and this, so a part shared by many methods
   names the one that was called (carray_utils.c). */
const char *ca_calling_method_name (void);

/* Refuse a rank above CA_RANK_MAX, naming the method (`name`, or the method
   the user called when NULL), before any dim is written (carray_utils.c). */
void    ca_check_rank_fits (long ndim, const char *name);

/* The checks below raise naming the method the user called. */

#define CA_CHECK_DATA_TYPE(data_type) \
  do { \
    int ca_dt_ = (data_type); \
    if ( ca_dt_ <= CA_NONE || ca_dt_ >= CA_NTYPE ) { \
      rb_raise(rb_eArgError, "%s: invalid data_type id %i", \
               ca_calling_method_name(), ca_dt_); \
    } \
    if ( ! ca_valid[ca_dt_] ) { \
      rb_raise(rb_eCADataTypeError, "%s: data_type %s is disabled", \
               ca_calling_method_name(), ca_type_name[ca_dt_]); \
    } \
  } while (0)

#define CA_CHECK_DATA_TYPE_NUMERIC(data_type) \
  do { \
    int ca_dt_ = (data_type); \
    if ( ca_dt_ <= CA_NONE || ca_dt_ >= CA_NTYPE || !ca_valid[ca_dt_] || \
         ca_dt_ == CA_FIXLEN || ca_dt_ == CA_OBJECT ) { \
      rb_raise(rb_eCADataTypeError, "%s: invalid numeric data type", \
               ca_calling_method_name()); \
    } \
  } while (0)

/* No axes at all is no shape; above CA_RANK_MAX goes to ca_check_rank_fits. */
#define CA_CHECK_RANK(ndim) \
  do { \
    long ca_nd_ = (long) (ndim); \
    if ( ca_nd_ <= 0 ) { \
      rb_raise(rb_eArgError, "%s: invalid ndim", ca_calling_method_name()); \
    } \
    ca_check_rank_fits(ca_nd_, NULL); \
  } while (0)

#define CA_CHECK_DIM(ndim, dim) \
  do { \
    int8_t i_; \
    for (i_ = 0; i_ < (ndim); i_++) { \
      if ( (dim)[i_] < 0 ) { \
        rb_raise(rb_eArgError, "%s: negative size dimension at %i-dim", \
                 ca_calling_method_name(), i_); \
      } \
    } \
  } while (0)

/* A fixlen cell is at least one byte wide.  A zero-width cell has one
   possible value, and a strided view of it cannot say which cell is which:
   its byte strides are all zero. */
#define CA_CHECK_BYTES(data_type, bytes) \
  do { \
    if ( (data_type) == CA_FIXLEN ) { \
      if ( (bytes) <= 0 ) { \
        rb_raise(rb_eArgError, \
                 "%s: invalid bytes (a fixlen needs bytes: of 1 or more)", \
                 ca_calling_method_name()); \
      } \
    } \
    else { \
      (bytes) = ca_sizeof[(data_type)]; \
      if ( (bytes) <= 0 ) { \
        rb_raise(rb_eArgError, "%s: invalid bytes", ca_calling_method_name()); \
      } \
    } \
  } while (0)

/* An index into `n` places, counted from the end when negative, outside of
   which IndexError is raised naming the method the user called, `what` the
   index is ("index", "address") and the value given. */
NORETURN(void ca_index_out_of_range (ca_size_t idx, ca_size_t n, const char *what));

/* Normalise `index` in place against `dim` (a negative one counts from the
   end) and raise through ca_index_out_of_range when it falls outside. */
#define CA_CHECK_INDEX(index, dim) \
  do { \
    ca_size_t ca_check_index_given_ = (index); \
    if ( (index) < 0 ) {       \
      (index) += (dim);     \
    } \
    if ( (index) < 0 || (index) >= (dim) ) { \
      ca_index_out_of_range(ca_check_index_given_, (dim), "index"); \
    } \
  } while (0)

/* ---- Empty regions ---------------------------------------------------------

   A region with a zero count on some axis has no cells.  The per-cell walks
   visit their first cell before they test the counts, so every region
   transfer returns on an empty region before it walks: a zero-cell caller
   buffer has no room for that first cell. */

static inline int
ca_region_is_empty (int8_t ndim, const ca_size_t *counts)
{
  int8_t k;
  for ( k = 0; k < ndim; k++ ) {
    if ( counts[k] <= 0 ) return 1;
  }
  return 0;
}

/* ---- An index into n places ----------------------------------------------

   A negative index counts from the end; one outside 0...n after that raises
   IndexError, naming the method the user called, `what` the index is (an
   "index", an "address") and the value given. */

static inline ca_size_t
ca_index_in_range (ca_size_t idx, ca_size_t n, const char *what)
{
  ca_size_t i = ( idx < 0 ) ? idx + n : idx;
  if ( i < 0 || i >= n ) {
    ca_index_out_of_range(idx, n, what);
  }
  return i;
}

/* The same for an index on axis `axis` of a multi-axis index. */
NORETURN(void ca_index_out_of_range_at (ca_size_t idx, ca_size_t n, int axis));

static inline ca_size_t
ca_index_in_range_at (ca_size_t idx, ca_size_t n, int axis)
{
  ca_size_t i = ( idx < 0 ) ? idx + n : idx;
  if ( i < 0 || i >= n ) {
    ca_index_out_of_range_at(idx, n, axis);
  }
  return i;
}

/* -------------------------------------------------------------------- */

/* complex <-> Ruby Complex conversion.  NUM2CC / CC2NUM convert between a
   C complex and Ruby's built-in Complex. */

#ifdef HAVE_COMPLEX_H

/* CMPLX(re, im) builds a complex from its two parts without going through
   "re + I * im".  That expression evaluates I * im first, so an im of +0.0
   yields (0.0 + 0.0i) and adding it to a re of -0.0 gives +0.0: the sign of
   a negative zero real part is lost.  The sign matters -- branch cuts are
   selected by the sign of a zero (log(-1+0i) = +pi*i, log(-1-0i) = -pi*i).
   CMPLX is C11; provide it when the toolchain predates that. */
#ifndef CMPLX
#  if defined(__clang__) || (defined(__GNUC__) && (__GNUC__ > 4 || (__GNUC__ == 4 && __GNUC_MINOR__ >= 7)))
#    define CMPLX(re, im) __builtin_complex((double)(re), (double)(im))
#  else
#    define CMPLX(re, im) \
       (((union { double _parts[2]; double complex _value; }) \
           { { (double)(re), (double)(im) } })._value)
#  endif
#endif

/* A string as a complex cell: a real number read as Float() reads it
   (nan / inf included), else as Complex() does; anything else raises. */
double complex ca_str_to_cmplx (VALUE str);

/* Any other value as a complex cell: to_c, else to_f; nil and a value
   with neither raise. */
double complex ca_obj_to_cmplx (VALUE num);

static inline double complex
rb_carray_num2cmplx (VALUE num)
{
  if ( RB_TYPE_P(num, T_COMPLEX) ) {
    return CMPLX(NUM2DBL(rb_complex_real(num)), NUM2DBL(rb_complex_imag(num)));
  }
  if ( RB_FLOAT_TYPE_P(num) || RB_INTEGER_TYPE_P(num) ) {
    return (double complex) NUM2DBL(num);
  }
  if ( RB_TYPE_P(num, T_STRING) ) {
    return ca_str_to_cmplx(num);
  }
  return ca_obj_to_cmplx(num);
}

static inline VALUE
rb_carray_cmplx2num (double complex c)
{
  return rb_complex_new(rb_float_new(creal(c)), rb_float_new(cimag(c)));
}

#  define NUM2CC rb_carray_num2cmplx
#  define CC2NUM rb_carray_cmplx2num

#else
#  define NUM2CC(n) \
          (rb_raise(rb_eRuntimeError, "complex not supported on this build"), 0)
#  define CC2NUM(c) \
          (rb_raise(rb_eRuntimeError, "complex not supported on this build"), Qnil)
#endif

VALUE     BOOL2OBJ (boolean8_t x);
boolean8_t OBJ2BOOL (VALUE v);

unsigned long rb_obj2ulong (VALUE);
long          rb_obj2long (VALUE);
#define   OBJ2LONG(x)  rb_obj2long((VALUE)x)
#define   OBJ2ULONG(x) rb_obj2ulong((VALUE)x)

long long          rb_obj2ll (VALUE);
unsigned long long rb_obj2ull (VALUE);
#define   OBJ2LL(x)  rb_obj2ll((VALUE)x)
#define   OBJ2ULL(x) rb_obj2ull((VALUE)x)

double    OBJ2DBL (VALUE v);

/* -------------------------------------------------------------------- */

/* The element-wise kernel typedefs (ca_monop_func_t / ca_binop_func_t /
   ca_triop_func_t / ca_moncmp_func_t / ca_bincmp_func_t) and the
   per-data_type dispatch tables are declared in carray_math_kernel.h,
   which this header includes at the bottom (umbrella). */

/* -------------------------------------------------------------------- */

/* --- ca_obj_array.c --- */

int  ca_wrap_setup_null (CArray *ca,
                   int8_t data_type, int8_t ndim, ca_size_t *dim,
                   ca_size_t bytes, CArray *mask);

CArray  *carray_new (int8_t data_type,
                     int8_t ndim, ca_size_t *dim, ca_size_t bytes, CArray *ma);
CArray  *carray_new_safe (int8_t data_type,
                          int8_t ndim, ca_size_t *dim, ca_size_t bytes, CArray *mask);
VALUE    rb_carray_new (int8_t data_type,
                        int8_t ndim, ca_size_t *dim, ca_size_t bytes, CArray *mask);
VALUE    rb_carray_new_safe (int8_t data_type,
                             int8_t ndim, ca_size_t *dim, ca_size_t bytes, CArray *mask);

/* Create an entity that adopts (takes ownership of) a caller-provided
   data buffer instead of allocating its own -- for C extensions that
   already hold a freshly decoded buffer and want to avoid a copy.  The
   buffer must be ruby_xmalloc()'d and at least elements*bytes long; it
   is freed with xfree() when the array is collected.  data_type must not
   be CA_OBJECT.  When the call raises (a bad argument), the buffer stays
   the caller's. */
CArray  *carray_new_adopt (int8_t data_type,
                           int8_t ndim, ca_size_t *dim, ca_size_t bytes, char *ptr);
VALUE    rb_carray_new_adopt (int8_t data_type,
                              int8_t ndim, ca_size_t *dim, ca_size_t bytes, char *ptr);

/* Allocate a reduction-output CArray for kernel_iterator authors.  Computes
   output shape = self.dim with slab axes removed (ascending order),
   collapses to shape [1] when fully reduced.  See
   ext/carray_core.c for docstring + semantics. */
VALUE    rb_ca_new_reduced (VALUE self, int8_t *slab_axes,
                            int8_t naxes, int32_t data_type, int keep_axis);

/* Parse variadic axis argv into a validated int8_t array.  Accepts Integer
   args or a single Array arg (no argument = every axis), counts negative
   axes from the end, and raises ArgumentError for an axis out of range or
   given twice.
   Returns the validated naxes. */
int8_t   rb_ca_parse_reduce_axes (int argc, VALUE *argv,
                                  CArray *ca, int8_t *out_axes);

/* Kwarg form: caller extracts axis: kwarg via rb_scan_args + rb_get_kwargs
   and passes the raw VALUE here.  Accepts Qnil/Qundef (= full reduction),
   Integer (= single axis), or Array of Integer (= multi axes in input
   order).  Validation identical to rb_ca_parse_reduce_axes; raises
   TypeError on other input. */
int8_t   rb_ca_parse_reduce_axes_kw (VALUE axis_val,
                                     CArray *ca, int8_t *out_axes);

VALUE    rb_ca_wrap_new (int8_t data_type,
                         int8_t ndim, ca_size_t *dim, ca_size_t bytes, CArray *mask, char *ptr);

CAWrap  *ca_wrap_new (int8_t data_type,
                      int8_t ndim, ca_size_t *dim, ca_size_t bytes,
                      CArray *mask, char *ptr);

CAWrap  *ca_wrap_new_null (int8_t data_type,
                          int8_t ndim, ca_size_t *dim, ca_size_t bytes,
                          CArray *mask);

/* An extension makes a CScalar with rb_cscalar_new and sets its value
   with rb_ca_store_addr(obj, 0, val). */
VALUE    rb_cscalar_new (int8_t data_type, ca_size_t bytes, CArray *mask);

/* --- ca_obj_refer.c --- */

CARefer *ca_refer_new (CArray *ca,
                       int8_t data_type, int8_t ndim, ca_size_t *dim,
                       ca_size_t bytes, ca_size_t offset);
/* The C forms of CArray#reshape and CArray#flatten; calling them is the
   same as calling the method. */
VALUE    rb_ca_reshape (int argc, VALUE *argv, VALUE self);
VALUE    rb_ca_flatten (VALUE self);

/* --- ca_obj_stride.c --- */

/* The strides and base_offset are taken as given: they are not checked
   against the parent's extent, so a view that reaches outside it reads
   and writes outside it.

   ca_stride_setup with ca == NULL runs its checks and returns 0 without
   writing.  ca_stride_new calls it that way before it allocates, so a
   rejected argument leaves no struct behind; a subclass constructor can
   do the same through its own setup function. */
int       ca_stride_setup (CAStride *ca, int16_t obj_type, CArray *parent,
                           int8_t data_type, ca_size_t bytes,
                           int8_t ndim, ca_size_t *dim,
                           ca_size_t *strides, ca_size_t base_offset);
CAStride *ca_stride_new (int16_t obj_type, CArray *parent,
                         int8_t data_type, ca_size_t bytes,
                         int8_t ndim, ca_size_t *dim,
                         ca_size_t *strides, ca_size_t base_offset);
VALUE     rb_ca_stride_new (VALUE cary,
                            int8_t data_type, ca_size_t bytes,
                            int8_t ndim, ca_size_t *dim,
                            ca_size_t *strides, ca_size_t base_offset);
extern int16_t CA_OBJ_STRIDE;
void      ca_stride_compose_to_root (CAStride *leaf,
                                     CArray **out_root,
                                     ca_size_t *out_strides,
                                     ca_size_t *out_base);

/* API : defining new array */

/* Register an obj_type.  func_size is sizeof(*func) as the *caller* sees it:
   the table is copied by that length and the remainder zero-filled, so a
   caller built against an older header leaves later slots NULL and reaches
   the default handling for them instead of feeding the dispatcher whatever
   followed its shorter struct.  Pass sizeof of the table being installed:

     ca_install_obj_type(klass, &td, mask_klass, &mask_td,
                         &my_func, sizeof(my_func));

   The table must reach at least through xfer_all: xfer_index, xfer_addrs
   and xfer_all have no default.  fold_stride may be NULL (the view is a
   fold boundary); xfer_stride, the pool slots, fill_addrs and fill_stride
   fall back to a default when NULL.  A shorter table raises RuntimeError.
   A func_size larger than this build's struct means the caller was compiled
   against a newer carray; that is reported rather than truncated.

   An obj_type is numbered below CA_OBJ_TYPE_MAX; an install past that
   raises. */

int16_t
ca_install_obj_type (VALUE klass,
                     const rb_data_type_t *typeddata,
		     VALUE mask_klass,
                     const rb_data_type_t *mask_typeddata,
		     const ca_operation_function_t *func,
		     size_t func_size);

/* Copies the operation table of an installed obj_type into dst, as the
   starting point for a table of one's own:

     ca_operation_function_t f;
     ca_operation_table_copy(CA_OBJ_ARRAY, &f, sizeof(f));
     f.attach = my_attach;
     ca_install_obj_type(klass, ..., &f, sizeof(f));

   size is sizeof(ca_operation_function_t) as the caller was compiled.
   Slots the caller's struct has and this carray does not are zeroed.
   Raises ArgumentError for an obj_type that is not installed. */
void ca_operation_table_copy (int16_t obj_type,
                              ca_operation_function_t *dst, size_t size);


void    ca_mark (void *ap);
void    ca_free (void *ap);
void    ca_free_nop (void *ap);

#define ca_length(ca) ((ca)->elements * (ca)->bytes)

/* API : query of array properties */

int     ca_is_scalar (void *ap);

/* ca_is_entity indexes ca_func[], so expanding it inline compiles in the
   current sizeof(ca_operation_function_t) as the array stride.  Sources built
   with the rest of carray are recompiled whenever a slot is added and get the
   macro; anything built separately gets the function. */
#ifdef CARRAY_BUILD
#define ca_is_entity(ca) ( ca_func[(ca)->obj_type].entity_type == CA_REAL_ARRAY )
#else
int     ca_is_entity (const void *ap);
#endif

int     ca_is_view (void *ap);

/* True iff ca is a member of the CAStride family -- the views whose
   addressing is a linear stride expression over a single parent, and
   which ca_stride_compose_to_root therefore folds into
   root->ptr + base + sum(idx[k] * strides[k]).  Currently CAStride,
   CARefer, CABlock, CARepeat, CATranspose, CAFarray and CAField, plus
   the mask array of each.  Membership is decided by the operation table
   an obj_type was installed with, so an externally installed view that
   shares the table is recognised too.  Passing a non-member to
   ca_stride_compose_to_root reads the struct past its end, so guard the
   call with this.  (Defined in ca_obj_stride.c, out of line: it indexes
   ca_func[], and a function keeps that stride out of separately built
   callers.) */
int     ca_is_stride_family (const void *ap);

int     ca_is_readonly (void *ap);
int     ca_is_value_array (void *ap);
int     ca_is_mask_array (void *ap);
#define ca_is_face(ca) ( ca_test_flag((ca), CA_FLAG_IS_FACE) )

#define ca_is_attached(ca) ( (ca)->ptr != NULL )
#define ca_is_empty(ca) ( (ca)->elements == 0 )

/* Shorthand for TypedData_Get_Struct against the base CArray tag.
   Accepts any concrete subclass (CScalar / CAWrap / CAView subtypes)
   because their TypedData is registered with carray_data_type as parent. */
#define GetCArray(obj, ca) \
    TypedData_Get_Struct((obj), CArray, &carray_data_type, (ca))

/* True when ca_attach(ca) gives ca->ptr the cells in place, without
   materialising: entity arrays, CAWrap, CScalar, and CAStride-family
   views whose composed strides are row-major contiguous over an attached
   root (alias-attach path).  It is not the same as "attach is O(1)": a
   Face attaches in O(1) by borrowing its parent and answers false, and a
   CASource entity that publishes its ptr only while attached answers
   true.  Used by the kernel iterator's alias decision, the sweep engine,
   and the views and mask paths that skip a sync when nothing was copied. */
int     ca_attach_is_alias (void *ap);

/* OR operand masks into
   ca_out->mask without ca_attach on operand masks (= gathers via
   ca_xfer_all into arena scratch then byte OR-folds).  ca_out's mask is
   written through its ptr, so ca_out is an entity or an attached view.
   Each operand other than a scalar has ca_out's number of elements
   (ArgumentError otherwise); n is at most 8.  For bang variant where
   ca_out IS one of the operands, the existing mask is preserved as
   initial accumulator. */
void    ca_mask_overlay_safe (CArray *ca_out, int n, ...);

#define ca_is_caobject(ca) ( (ca)->obj_type == CA_OBJ_OBJECT )

int     ca_is_fixlen_type (void *ap);
int     ca_is_boolean_type (void *ap);
int     ca_is_numeric_type (void *ap);
int     ca_is_integer_type (void *ap);
int     ca_is_float_type (void *ap);
int     ca_is_complex_type (void *ap);
int     ca_is_object_type (void *ap);

/* API : check of array properties */

void    ca_check_type (void *ap, int8_t data_type);
#define ca_check_data_type(ap, data_type) ca_check_type(ap, data_type)
void    ca_check_ndim (void *ap, int ndim);
void    ca_check_shape (void *ap, int ndim, ca_size_t *dim);
void    ca_check_same_data_type (void *ap1, void *ap2);
void    ca_check_same_ndim (void *ap1, void *ap2);
void    ca_check_same_elements (void *ap1, void *ap2);
void    ca_check_same_shape (void *ap1, void *ap2);
void    ca_check_index (void *ap, ca_size_t *idx);
int     ca_is_valid_index (void *ap, ca_size_t *idx);

#define ca_ndim(ca) ((ca)->ndim)
#define ca_shape(ca) ((ca)->dim)

/* API : allocate, attach, update, sync, detach */

/* To read or write the cells of an array, use the kernel iterator
   (ca_kernel_iterator.h) or ca_xfer_all / ca_copy_data / ca_sync_data.
   Use ca_attach only where these cannot be used: attaching a view can copy
   its cells into a new buffer.  The rules for code that attaches (R1-R6)
   are in guides/devel/04_attach_lifecycle.md. */

/* ca_allocate attaches an array for writing every cell: what the cells held
   before is not kept, also when the array is already attached (object cells
   are reset to 0 and the mask is cleared). */
void    ca_allocate (void *ap);
void    ca_attach (void *ca);
/* Re-gather an attached view's buffer from its parent (one level: a parent
   that holds its own buffer is read as it is). */
void    ca_update (void *ca);
void    ca_sync (void *ca);
void    ca_detach (void *ca);
void    ca_sync_detach (void *ca);

void    ca_allocate_n (int n, ...);
void    ca_attach_n (int n, ...);
void    ca_update_n (int n, ...);
void    ca_sync_n (int n, ...);
void    ca_detach_n (int n, ...);

/* For code that runs Ruby or can raise while arrays are attached.  It
   attaches list[0..n-1], one mode per array ('r' attach, 'w' attach and
   sync, 'a' allocate and sync), runs body(arg), and detaches every array
   however body leaves.  The arrays are attached all or none.  On a raise a
   'w' array is synced with what was written, and an 'a' array is not
   synced (allocate does not read the cells, so the unwritten ones hold
   nothing). */
VALUE   ca_attach_window (int32_t n, CArray **list, const char *modes,
                          VALUE (*body)(VALUE), VALUE arg);

/* API : lending the addresses of cells

   A kernel that reads cells by address itself -- a stencil reading
   a[i-1][j] and a[i+1][j] from its own loop -- needs, for each array, a
   pointer to cell (0, ..., 0) and the byte distance between neighbours
   along each axis.  ca_with_address_bases lends that for the duration of
   `body`, whatever the arrays are, and puts back what the kernel wrote:

     - an entity, or a view the engine can fold down to one (a slice, a
       transpose, a reshape), is addressed in place;
     - any other view (a selection, a conversion, a lazy expression) has
       the cells the kernel touches copied into a buffer, which is lent
       instead and, for a writable array, sent back afterwards: only the
       cells the kernel changed, through the view.

   `box_start[i]` / `box_count[i]` (ndim values each) say which cells
   array i's kernel touches -- its loop range, widened by how far the
   kernel reaches (one cell each way for a[i-1] .. a[i+1]).  They decide
   what the second case copies; the first case lends the whole array
   either way.  Pass NULL for `box_start` and `box_count` (or for an
   entry of them) to lend the whole array.  A box outside the array is
   refused.  Address only the box, whichever way the array was lent.

   `writable[i]` says whether the kernel writes array i (NULL: none is
   written); a read-only array is refused for writing.  An object array
   is refused (its cells are Ruby values, not numbers), and so is a view
   with a mask that reinterprets the element size (its mask cells do not
   map one to one onto the parent's).

   A masked array also lends its mask: one boolean8_t per cell (nonzero =
   masked), addressed with mask_strides the same way.  A write to the
   mask is put back like a write to a cell.  `mask` is NULL for an array
   with no mask.

   `body` may raise: the arrays are still written back and closed.
   Returns what `body` returns.  The CArray pointers must stay alive for
   the call (keep the VALUEs they came from). */
typedef struct {
  char       *ptr;                        /* cell (0, ..., 0) */
  ca_size_t   strides[CA_RANK_MAX];       /* byte step along each axis */
  boolean8_t *mask;                       /* NULL when no mask */
  ca_size_t   mask_strides[CA_RANK_MAX];  /* byte step in the mask */
  int         writable;
} ca_address_basis_t;

VALUE   ca_with_address_bases (int32_t n, CArray **arrays, const int *writable,
                               const ca_size_t *const *box_start,
                               const ca_size_t *const *box_count,
                               VALUE (*body)(ca_address_basis_t *bases,
                                             VALUE arg),
                               VALUE arg);

/* API : copying */

/* A CA_OBJECT copy holds VALUEs the GC does not see until the struct is
   wrapped, and wrapping allocates: for an object array use rb_ca_copy, which
   keeps them alive and returns the wrapped copy. */
CArray *ca_copy (void *ap);           /* use rb_ca_copy() */
/* A new entity of the shape of ap, without a mask: the cells are left as
   allocated (ca_template) or zero-filled (_safe).  Wrap it with
   ca_wrap_struct before anything can raise, or use rb_ca_template(). */
CArray *ca_template (void *ap);
CArray *ca_template_safe (void *ap);
CArray *ca_template_safe2 (void *ap, int8_t data_type, ca_size_t bytes);

/* API : fetch, store */

void    ca_addr2index (void *ap, ca_size_t addr, ca_size_t *idx);
ca_size_t ca_index2addr (void *ap, ca_size_t *idx);


void    ca_fetch_index (void *ap, ca_size_t *idx, void *ptr);
void    ca_fetch_addr (void *ap, ca_size_t addr, void *ptr);
void    ca_store_index (void *ap, ca_size_t *idx, void *ptr);
void    ca_store_addr (void *ap, ca_size_t addr, void *ptr);
void    ca_xfer_index (void *ap, ca_size_t *idx, void *data, int dir);
void    ca_xfer_addrs (void *ap, ca_size_t n, ca_size_t *addrs, void *data, int dir);

/* Shared gate for the xfer_stride slots' structural fast paths.

   An xfer_stride request is given over the view's linear ADDRESSES (see the
   slot comment above), so request axis k need not be view axis k: a caller
   is free to hand over a transposed region -- counts/strides in one order,
   the packed destination buffer in another -- and a degenerate axis makes
   that indistinguishable from an axis-aligned request by divisibility alone
   (an (n, 1) view has the same native step on both axes).  A structural path
   that composes request axis k onto view axis k must therefore ask first:
   does request axis k advance view axis k, and stay inside it for the whole
   traversal?  Returns 1 when that holds for every axis (count <= 1 axes move
   nothing and always pass), 0 when the request is not such a box -- the
   caller then takes its per-cell fallback, which is address-correct for any
   request.  ndim is the request's rank, which the slots' wiring keeps equal
   to ca->ndim. */
int     ca_xfer_stride_request_is_axis_box (void *ap, ca_size_t *starts,
                                            ca_size_t *counts,
                                            ca_size_t *strides);

void    ca_xfer_stride (void *ap, ca_size_t *starts, ca_size_t *counts,
                        ca_size_t *strides, void *data, int dir);
void    ca_xfer_all (void *ap, void *data, int dir);

void    ca_copy_data (void *ap, char *ptr);
void    ca_sync_data (void *ap, char *ptr);
/* ca_fill_data writes one value (ptr, one element's worth of bytes) into
   every cell of the array. */
void    ca_fill_data (void *ap, void *ptr);

/* Write one value into part of a view.  ptr is one element's worth of bytes.
   Both describe the region over the view's own linear addresses; see the
   fill_stride slot comment for why addresses rather than an index box.
   A view without the matching slot (the slot left NULL) gets a per-cell
   default that descends through xfer_index, so the region is still all that
   gets touched. */
void    ca_fill_stride (void *ap, ca_size_t base, int8_t ndim,
                        ca_size_t *counts, ca_size_t *steps, void *ptr);
void    ca_fill_addrs (void *ap, ca_size_t n, ca_size_t *addrs, void *ptr);

/* The entity fill, against a buffer the caller resolved for itself.  A source
   that hands out its pointer on demand rather than keeping one at rest gets
   the same run-writing walk without having to write it again, and without
   publishing the pointer into ca->ptr to do so. */
void    ca_fill_stride_buffer (char *dst, ca_size_t bytes, ca_size_t base,
                               int8_t ndim, ca_size_t *counts,
                               ca_size_t *steps, void *ptr);
void    ca_fill_addrs_buffer (char *dst, ca_size_t bytes, ca_size_t n,
                              ca_size_t *addrs, void *ptr);

/* API : mask handling */

extern VALUE CA_UNDEF;
extern VALUE CA_UNSPECIFIED;

/* The mask's buffer, which a view's mask has only while attached: NULL
   otherwise. */
boolean8_t *ca_mask_ptr (void *ap);
int     ca_has_mask (void *ap);
int     ca_is_any_masked (void *ap);
int     ca_is_all_masked (void *ap);
void    ca_update_mask (void *ap);
void    ca_create_mask (void *ap);
void    ca_clear_mask (void *ap);
void    ca_setup_mask (void *ap, CArray *mask);
void    ca_copy_mask (void *ap, void *ao);
void    ca_copy_mask_overlay_n (void *ap, ca_size_t elements, int n, CArray **slist);
void    ca_copy_mask_overlay (void *ap, ca_size_t elements, int n, ...);
void    ca_copy_mask_overwrite_n (void *ap, ca_size_t elements, int n, CArray **slist);
void    ca_copy_mask_overwrite (void *ap, ca_size_t elements, int n, ...);
ca_size_t ca_count_masked (void *ap);
ca_size_t ca_count_not_masked (void *ap);
void    ca_unmask (void *ap, char *fill_value);
CArray *ca_unmask_copy (void *ap, char *fill_value);

/* API : cast, conversion */

void    ca_cast_block(ca_size_t n, void *a1, void *ptr1, void *a2, void *ptr2);
void    ca_cast_block_with_mask (ca_size_t n, void *ap1, void *ptr1,
                                 void *ap2, void *ptr2, boolean8_t *m);
void    ca_ptr2ptr   (void *ca1, void *ptr1, void *ca2, void *ptr2);
void    ca_ptr2val (void *ap1, void *ptr1, int8_t data_type2, void *ptr2);
void    ca_val2ptr (int8_t data_type1, void *ptr1, void *ap2, void *ptr2);
void    ca_val2val (int8_t data_type1, void *ptr1, int8_t data_type2, void *ptr2);

#define ca_wrap_writable(obj, data_type) \
  (obj = rb_ca_wrap_writable(obj, INT2NUM(data_type)), \
   (CArray *) rb_check_typeddata((obj), &carray_data_type))
#define ca_wrap_readonly(obj, data_type) \
  (obj = rb_ca_wrap_readonly(obj, INT2NUM(data_type)), \
   (CArray *) rb_check_typeddata((obj), &carray_data_type))

VALUE   rb_carray_wrap_ptr (int8_t data_type,
                            int8_t ndim, ca_size_t *dim, ca_size_t bytes,
                            CArray *mask, char *ptr, VALUE refer);

/* API : utils */

boolean8_t *ca_allocate_mask_iterator (int n, ...);
boolean8_t *ca_allocate_mask_iterator_n (int n, CArray **slist);

void    ca_parse_range (VALUE vrange, ca_size_t size,
                        ca_size_t *offset, ca_size_t *count, ca_size_t *step);
void    ca_zerodiv(void)  __attribute__((noreturn));

int     rb_ca_normalize_axis_value (VALUE self, VALUE raxis, const char *name);
/* An `axis` argument as an axis in [0, ndim): an Integer, negative counting
   from the end.  Any other Integer raises ArgumentError naming the value,
   and anything else raises TypeError.  `name` names the method in the
   message (NULL: the method the user called).  For an insertion position,
   pass ndim + 1. */
int     rb_ca_normalize_axis_arg (VALUE raxis, int ndim, const char *name);
int     rb_ca_normalize_axis_for_ndim (long raw, int ndim, const char *name);

/* A Ruby value read for an integer cell of `data_type`: an Integer, refused
   with RangeError naming the method when it does not fit the type.  Any
   other value goes through Integer() (1.5 is 1; nil and NaN raise). */
VALUE   rb_ca_obj2integer_fitting (VALUE v, int8_t data_type);

/* API : high level */

/* parsing options */
VALUE   rb_pop_options (int *argc, VALUE **argv);
void    rb_scan_options (VALUE opt, const char *spec_in, ...);
void    rb_reject_options (VALUE opt);
void    rb_set_options (VALUE opt, const char *spec_in, ...);

/* predicates for check object is carray or cscalar */
#define rb_obj_is_carray(obj) rb_obj_is_kind_of(obj, rb_cCArray)
VALUE   rb_obj_is_cscalar (VALUE obj);
void    rb_check_carray_object (VALUE arg);

/* specific Data_Wrap_Struct for carray */
VALUE   ca_wrap_struct (void *ap);
/* As ca_wrap_struct, under the class klass.  klass is not checked: it must
   be a CArray class whose instances share ap's TypedData. */
VALUE   ca_wrap_struct_as (void *ap, VALUE klass);

/* query data_type */
int8_t  rb_ca_guess_type (VALUE obj);


/* cast */
void    rb_ca_cast_self_or_other (volatile VALUE *self, volatile VALUE *other);

VALUE   rb_ca_wrap_writable (VALUE obj, VALUE vtype);
VALUE   rb_ca_wrap_readonly (VALUE obj, VALUE vtype);

/* inheritance */
VALUE   rb_ca_set_parent (VALUE self, VALUE obj);
                             /* call once for a view carray */

/* freeze and decraration of modifing contents of carray */
void    rb_ca_modify (VALUE self);  /* guard: rb_check_frozen(self) + ca_is_readonly */

/* attributes */
VALUE   rb_ca_parent (VALUE self);

/* mask */

/* rb_ca_is_masked, rb_ca_is_not_masked, rb_ca_value_array,
   rb_ca_mask_array and rb_ca_set_mask here, rb_ca_fill and
   rb_ca_fill_copy, and rb_ca_reshape and rb_ca_flatten are the C forms of
   the Ruby methods is_masked, is_not_masked, value, mask, mask=, fill,
   fill_copy, reshape and flatten: calling one is the same as calling the
   method.  rb_ca_fetch, rb_ca_fetch2, rb_ca_store and rb_ca_store2 below
   are the C forms of [] and []=, with the exceptions given there. */
VALUE   rb_ca_value_array (VALUE self);
VALUE   rb_ca_mask_array (VALUE self);
VALUE   rb_ca_set_mask (VALUE self, VALUE val);
VALUE   rb_ca_is_masked (VALUE self);
VALUE   rb_ca_is_not_masked (VALUE self);
VALUE   rb_ca_unmask (VALUE self);
VALUE   rb_ca_mask_fill (VALUE self, VALUE fval);
VALUE   rb_ca_unmask_copy (VALUE self);
VALUE   rb_ca_mask_fill_copy (VALUE self, VALUE fval);

/* copy */

VALUE   rb_ca_copy (VALUE self);
int     ca_to_ca_writable_arg (int argc, VALUE *argv);
NORETURN(void ca_to_ca_refuse_writable (VALUE self));
VALUE   rb_ca_template (VALUE self);
VALUE   rb_ca_template_with_type (VALUE self, VALUE rtype, VALUE rbytes);
VALUE   rb_ca_template_n (int n, ...);

VALUE   rb_ca_fill (VALUE self, VALUE val);
VALUE   rb_ca_fill_copy (VALUE self, VALUE val);

/* A cell's bytes (self's data type, self->bytes wide) as the value ca[i]
   gives for that cell: true or false for a boolean, the element for a
   Face, a record for a struct.  The mask is not consulted. */
VALUE   rb_ca_ptr2obj (VALUE self, void *ptr);

/* elemental access like ca[i,j,k] or ca[addr] */
VALUE   rb_ca_fetch_index (VALUE self, ca_size_t *idx);
VALUE   rb_ca_fetch_addr (VALUE self, ca_size_t addr);

/* rb_ca_fetch and rb_ca_fetch2 are CArray#[], and rb_ca_store and
   rb_ca_store2 are CArray#[]=, with val as the value.  rb_ca_fetch and
   rb_ca_store take the indices as one Ruby Array, or a single index as
   itself.  The messages of their errors name the Ruby method that called
   the extension.

   A CScalar has [] and []= of its own, which take no index or the index
   0 and refuse any other.  These functions index a CScalar as CArray#[]
   indexes a one-cell 1-D array instead: with no index rb_ca_fetch2 gives
   a one-cell view of it, not its value, and indices such as -1, nil, 0..0
   or a boolean array are taken.  An extension reads a CScalar's value
   with rb_ca_fetch_addr(obj, 0) and stores it with rb_ca_store_addr(obj,
   0, val), or calls [] and []= with rb_funcall.  An extension stores val
   in every cell of an array with rb_ca_store2(self, 0, NULL, val). */
VALUE   rb_ca_fetch (VALUE self, VALUE index);
VALUE   rb_ca_fetch2 (VALUE self, int n, VALUE *vindex);

VALUE   rb_ca_obj2ptr (VALUE self, VALUE val, void *ptr);
VALUE   rb_ca_store_index (VALUE self, ca_size_t *idx, VALUE val);
VALUE   rb_ca_store_addr (VALUE self, ca_size_t addr, VALUE val);
VALUE   rb_ca_store (VALUE self, VALUE index, VALUE val);
VALUE   rb_ca_store2 (VALUE self, int n, VALUE *vindex, VALUE val);

VALUE   rb_ca_to_type (VALUE self, VALUE rtype, VALUE rbytes);

/* API : the call_cfunc / cslab entry points
 *
 * Declarations live in carray_call_cfunc.h, co-generated with
 * carray_call_cfunc.c by ext/mk_call_cfunc.rb to keep prototypes
 * and definitions in lockstep. */
#include "carray_call_cfunc.h"

/* -------------------------------------------------------------------- */
/* Public umbrella                                                       */
/* -------------------------------------------------------------------- */

/* Pull the ext-author / math-backend surface in under the carray.h
   umbrella so a downstream gem reaches it with a single
   `#include "carray.h"`.  Placed at the bottom so these sub-headers see
   every type / enum / struct defined above (ca_size_t, CA_NTYPE, CArray,
   ...).  All sub-headers are include-guarded, so the carray.h re-entry
   from inside them is a no-op.  The Face authoring surface (ca_obj_face.h)
   and rb_ca_call_with_buffer (ca_for_buffer.h) are not pulled in: an
   extension that uses them includes them itself. */

#include "carray_math_kernel.h"   /* kernel typedefs + dispatch tables */
#include "ca_kernel_iterator.h"   /* CA_FOR_EACH_SLAB / CA_WITH_WHOLE_VIEW / CA_SLAB_*_T */

/* carray's own declarations, which an extension, built without
   CARRAY_BUILD, never reads.  They come last because they build on every
   public declaration above, ca_iter_state included. */
#ifdef CARRAY_BUILD
#include "carray_internal.h"
#endif

#endif
