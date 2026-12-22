# HadathSQL

PostgreSQL extensions for event detection analytics: TF-IDF, custom aggregate functions, temporal and spatial partitioning, event-type filtering, and single-pass clustering — all callable from SQL.

Functions are prefixed with `hsql_` (including aggregates and partition helpers).

## Prerequisites

- **PostgreSQL** (tested with local instances on port 5432)
- **psql** — required to run the install script (it chains multiple SQL files via `\ir`)
- **Python 3** with `psycopg2` — optional, for benchmarks, dataset loading, and Python reference implementations

Create a database if you do not have one yet:

```bash
createdb hadathdb
```

## Installing UDFs and UDAs

From the **repository root**, run:

```bash
psql -v ON_ERROR_STOP=1 -d hadathdb -f install.sql
```

Replace `hadathdb` with your database name. The script expects a database that does not contain HadathSQL yet: it creates the objects without dropping existing ones, so running it a second time on the same database fails on the types and aggregates that already exist. To reinstall, use a new database.

`install.sql` loads everything in dependency order:

| Step | Script | What it installs |
|------|--------|------------------|
| 1 | `util/table_utils.sql` | Shared helpers (`hsql_table_exists_any_schema`, …) |
| 2 | `tf_idf/tf_idf.sql` | Text tokenization and TF-IDF table builders (`hsql_term_counts`, `hsql_create_tf_idf_tbl`) |
| 3 | `agg_funcs/count_shared_terms.sql` | `hsql_count_shared_terms` aggregate, for `text` and for `tsvector` input |
| 4 | `agg_funcs/entropy.sql` | `hsql_entropy` aggregate, for `text` and for `tsvector` input |
| 5 | `time_partition/time_partitioning.sql` | `time_partition_id` type and `hsql_time_partition()` |
| 6 | `spatial_partition/space_partition.sql` | `spatial_partition_id` type and `hsql_spatial_partition()` |
| 7 | `event_type/event_type.sql` | `hsql_overlap()`, `hsql_has_keyword()`, `hsql_event_type()`, `hsql_train_event_type()`, and the `hsql_event_type_model` table |
| 8 | `single_pass_clustering/sp_clustering.sql` | Single-pass clustering with built-in TF-IDF |

> **Note:** The install script must be run with `psql`. Plain `CREATE` statements sent through other clients cannot resolve `\ir` includes.

### Optional modules

These are **not** part of `install.sql` but can be loaded separately when needed:

- `tf_idf/iterative/tf_idf_itr.sql` — iterative TF-IDF builder (`hsql_create_tf_idf_tbl_itr`)
- `cfunc/` — `hadathsql_c`, a C extension with `hsql_entropy_c` and `hsql_count_shared_terms_c`, C implementations of the two aggregates. They are faster, use less memory on large groups, and count terms in parallel workers, but they have to be compiled and installed on the database server, so they are not available where extensions cannot be installed, such as most managed PostgreSQL services. The SQL aggregates `hsql_entropy` and `hsql_count_shared_terms` need no compilation and remain available next to them. See [`cfunc/README.md`](cfunc/README.md).
- Individual demo and test scripts under each module directory

## Repository layout

```
hadath-sql/
├── install.sql                 # One-shot install for all core functions
├── util/                       # Shared SQL helpers
├── tf_idf/                     # TF-IDF UDFs, Python reference, evals, tests
├── agg_funcs/                  # Custom aggregates (entropy, count_shared_terms)
├── time_partition/             # Temporal grid partitioning
├── spatial_partition/          # Web Mercator spatial grid partitioning
├── event_type/                 # Keyword match and classifier for events of a specific type
├── single_pass_clustering/     # Leader clustering
├── dataset/                    # Sample corpora and loaders (see dataset/README.md)
└── cfunc/                      # Optional C extension with the aggregates in C (see cfunc/README.md)
```

## Quick examples

**Build a TF-IDF table** after loading documents into `docs(doc_id, txt)`:

```sql
SELECT hsql_create_tf_idf_tbl('docs', 'doc_id', 'txt', 'docs_tfidf', true);
```

**Run single-pass clustering** on a timestamp-ordered corpus (a procedure that commits
every 1,000 documents; `hsql_single_pass_clustering_atomic` is the same as a function,
run with `SELECT` in one transaction; see `single_pass_clustering/sp_clustering.sql`
for when to use which):

```sql
CALL hsql_single_pass_clustering(
    'docs', 'doc_id', 'txt', 'ts',
    'sp_clusters', 0.3, true
);
```

**Group documents by time interval and grid cell** (coordinates in Web Mercator, EPSG:3857):

```sql
SELECT hsql_time_partition(ts, interval '1 hour') AS period,
       hsql_spatial_partition(x, y, 1000) AS cell,
       COUNT(*)
FROM docs
GROUP BY period, cell;
```

**Select the documents that report an event of a specific type**, after training a classifier from labeled documents in `labeled_docs(txt, is_earthquake)`:

```sql
SELECT hsql_train_event_type('earthquake', 'labeled_docs', 'txt', 'is_earthquake');

SELECT *
FROM docs
WHERE hsql_overlap(txt, 'earthquake, shaking') > 0
  AND hsql_event_type(txt, 'earthquake');
```

**Score candidate events** with the aggregates:

```sql
SELECT event_id,
       hsql_entropy(txt) AS term_entropy,
       hsql_count_shared_terms(txt, 2) AS shared_term_count
FROM candidate_events
GROUP BY event_id;
```

Each module file starts with a comment block that documents its functions, their parameters, and examples.

See module-specific `demo.sql`, `test_*.sql`, and `evaluation/eval.sql` files for fuller workflows.

## Tests and benchmarks

Examples (from repo root, with functions already installed):

```bash
# TF-IDF SQL vs Python parity
psql -d hsql_test -f tf_idf/tests/test_sql_vs_python_parity.sql

# Aggregate function tests
psql -d hadathdb -f agg_funcs/tests/test_count_shared_terms.sql
psql -d hadathdb -f agg_funcs/tests/test_entropy.sql

# Event-type UDF tests
psql -d hadathdb -f event_type/tests/test_event_type.sql

# Runtime benchmarks (may require Python eval data scripts first)
psql -d hadathdb -f tf_idf/eval/eval.sql
psql -d hadathdb -f single_pass_clustering/eval/eval.sql
```

## Dataset

Sample text files and scripts for populating document tables live in [`dataset/`](dataset/README.md).
