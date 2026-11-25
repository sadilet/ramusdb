/* Compiled INSTEAD of vendor/hamt/src/hamt.c: it includes that file so both live in one
 * translation unit and this code can use libhamt's private structs and macros. */
#include "hamt.c"
#include "hamt_census.h"

static void census_walk(const struct hamt_node *anchor,
                        ramus_visit_table_fn visit_table,
                        ramus_visit_leaf_fn visit_leaf, void *ctx)
{
    struct hamt_node *table = TABLE(anchor);
    if (!table)
        return;
    size_t n_rows = (size_t)get_popcount(INDEX(anchor));
    if (!visit_table(table, n_rows, ctx))
        return;
    for (size_t i = 0; i < n_rows; i++) {
        struct hamt_node *row = &table[i];
        if (is_value(VALUE(row))) {
            visit_leaf(KEY(row), untagged(VALUE(row)), ctx);
        } else {
            census_walk(row, visit_table, visit_leaf, ctx);
        }
    }
}

void ramus_hamt_walk(const struct hamt *h, ramus_visit_table_fn visit_table,
                     ramus_visit_leaf_fn visit_leaf, void *ctx)
{
    census_walk(h->root, visit_table, visit_leaf, ctx);
}

size_t ramus_hamt_node_size(void) { return sizeof(struct hamt_node); }

size_t ramus_hamt_handle_size(void) { return sizeof(struct hamt); }
