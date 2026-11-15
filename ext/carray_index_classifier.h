/* ---------------------------------------------------------------------------

  carray_index_classifier.h

  The index classifier behind rb_ca_scan_index: rb_ca_scan_index (in
  ext/carray_access.c) forwards to rb_ca_scan_index_v2, defined in
  ext/carray_index_classifier.c.  It reads CAIndexInfo, which carray_internal.h
  declares.

  This header is internal to carray and carries no contract.  It is not
  installed; it ships in the gem's ext/ directory only because carray is
  built from it there.

--------------------------------------------------------------------------- */

#ifndef CARRAY_INDEX_CLASSIFIER_H
#define CARRAY_INDEX_CLASSIFIER_H

#include "carray.h"

/* The classifier's entry point, with the signature of rb_ca_scan_index. */
void rb_ca_scan_index_v2 (int ca_ndim, ca_size_t *ca_dim, ca_size_t ca_elements,
                          long argc, VALUE *argv, CAIndexInfo *info);

/* The Symbol CArray::IndexInfo#type holds for a CA_REG_* region type. */
VALUE ca_region_type_symbol (int type);

#endif /* CARRAY_INDEX_CLASSIFIER_H */
