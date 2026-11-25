/* Read-only walk over a libhamt version, used for memory and sharing statistics.
 *
 * libhamt does not expose its tables, so this file is compiled together with
 * vendor/hamt/src/hamt.c (see hamt_census.c) to use the real, compiler-checked struct
 * definitions instead of a copy of the layout. It never modifies a trie. */
#ifndef RAMUS_HAMT_CENSUS_H
#define RAMUS_HAMT_CENSUS_H

#include <stddef.h>
#include "hamt.h"

/* Called once per table reached. `table` is the address of the table's first row,
 * `n_rows` its row count. Return nonzero to descend into the table's children, zero
 * to skip them (for example because the table was already visited). */
typedef int (*ramus_visit_table_fn)(const void *table, size_t n_rows, void *ctx);

/* Called for every key/value row of every table that was descended into. */
typedef void (*ramus_visit_leaf_fn)(const void *key, const void *value, void *ctx);

void ramus_hamt_walk(const struct hamt *h, ramus_visit_table_fn visit_table,
                     ramus_visit_leaf_fn visit_leaf, void *ctx);

/* sizeof(struct hamt_node): the size of one table row. */
size_t ramus_hamt_node_size(void);

/* sizeof(struct hamt): the size of one version handle (a root). */
size_t ramus_hamt_handle_size(void);

#endif
