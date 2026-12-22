# PL/Python UDFs of the comparisons (evaluation only)

Two baselines are PL/Python UDFs: single-pass clustering (`udf_plpython_clustering.sql`,
below) and the TF-IDF stage with scikit-learn (`udf_plpython_tfidf.sql`, last section).
Neither is part of HadathSQL (`install.sql` does not load them); `setup_db.sh` installs
both when `plpython3u` is available.

## Single-pass clustering

`udf_plpython_clustering.sql` defines `hsql_spc_plpython`, a UDF with the same
parameters and output tables as the HadathSQL driver
`hsql_single_pass_clustering_tfidf`. The difference is that the clustering runs as
Python code inside the database server process, without one SQL statement per
document. It is a function, so the whole pass is one transaction, like the driver's
alternative `hsql_single_pass_clustering_tfidf_atomic`; the driver itself is a
procedure that commits every 1,000 documents.

```sql
\i udf_plpython_clustering.sql      -- needs plpython3u; run as a superuser
SELECT hsql_spc_plpython('sp_docs', 'doc_id', 'ts', 'sp_tfidf', 'dplpy', 0.4, TRUE);
```

### What the UDF does

1. **Read.** One query, `sp_docs LEFT JOIN sp_tfidf ORDER BY ts, doc_id`, read through
   a cursor 10,000 rows at a time. A document's rows arrive together, so each
   document is clustered as soon as its rows are read, and the whole input is never
   held in memory.
2. **Cluster.** Pure Python, with no database calls. It uses the driver's rules:
   summed centroids, a term → clusters dictionary in place of the term index, the incremental
   `sum_sq_norm` update (Equation 3), the `>=` threshold, and ties going to the
   newest cluster.
3. **Write.** It creates the output tables with
   `hsql_create_tbls_for_single_pass_clustering` and fills them with
   `INSERT ... SELECT FROM unnest(arrays)`, 100,000 rows at a time. It then moves
   the `cid` sequence past the last cluster.

**Check.** The function body was run outside PostgreSQL with a psycopg2 stand-in for
`plpy`, on the 250-document `sp_docs` of the local database. At thresholds 0, 0.2,
0.4, 0.6, and 1 it gave the same output as the driver: assignments, summed
centroids, and `doc_count`/`sum_sq_norm` (0 mismatches). It has not yet run inside
a server with `plpython3u`.

### Can the clustering run without calling the database?

The algorithm can. The data still has to go in and out, and there are two ways to
do that:

- **SPI at the start and the end (this UDF).** The UDF reads its input with one
  query and writes its output with a few bulk inserts. Between those calls it never
  touches the database. The output is the same three tables as the driver's.
- **Arguments in, rows out.** The caller passes the data as arrays (for example,
  `array_agg` of the TF-IDF rows), and the UDF returns `(doc_id, cid)` as a set, so
  it makes no SPI calls at all. But the SQL around the call then does the reading.
  One argument value is limited to 1 GB. All the input is in memory at once, both
  as a PostgreSQL array and as Python lists. The centroids still need a second
  output. This way is more limited, with nothing gained.

### Limitations

- **Not standard SQL.** It needs the `plpython3u` extension. That language is
  untrusted, so a superuser has to create the function. Managed services such as
  AWS RDS and Aurora, Azure, and Google Cloud SQL do not offer `plpython3u`. In
  self-hosted PostgreSQL it is a separate package (Debian/Ubuntu:
  `postgresql-plpython3-18`). The Homebrew build of PostgreSQL on the laptop does
  not include it.
- **Memory outside PostgreSQL's control.** The centroids, the term dictionary, and
  the assignments live in the backend's Python heap. `work_mem` and
  `shared_buffers` do not cover that heap. Nothing spills to disk, so if the state
  outgrows RAM the backend fails (or the OOM killer stops it). A Python dictionary
  entry costs roughly 100–150 bytes, while a PostgreSQL row costs about 40–60.
- **All or nothing.** The state exists only during the call. The driver's
  tables are its working state, so another batch of documents can be added to its
  clusters later. To do the same, this UDF would have to load the tables back into
  Python at the next call.
- **Cancellation only at database calls.** `statement_timeout` and query cancel
  take effect only when the UDF calls into PostgreSQL: each fetch and each write
  batch. Between two fetches, the Python code cannot be interrupted. (The comparison
  sweeps set no timeout, so this does not affect them.)
- **One core.** It runs in a single backend under one interpreter, with no
  parallelism. The driver is the same.
- **Python and PostgreSQL versions are tied.** `plpython3u` is compiled against
  one Python version. Libraries such as numpy must be installed for that Python on
  the server. This UDF uses only the standard library.
- **Debugging and observability.** Python errors come back as `plpy` errors. The
  intermediate state cannot be inspected with SQL while the call runs.

### Scaling

- **Time.** The work per document is the same as the driver's: one dictionary
  lookup per term, plus one similarity per candidate cluster (a cluster that shares
  a term). The growth with the number of documents is therefore also the same. It
  is linear when candidates stay few (low thresholds, distinct vocabularies). It
  approaches quadratic when every new document shares terms with a growing number
  of clusters (high thresholds with a common background vocabulary). The constant
  is much smaller: a few dictionary operations per term instead of two executed SQL
  statements per document, which go through the executor, the buffer manager,
  index lookups, and WAL. An additional fixed cost per run is the sort for the
  `ORDER BY`, plus converting every input row to a Python dict and every output
  value to an array.
- **Memory.** It grows with the number of centroid entries, Σ over clusters of
  the distinct terms in each cluster, plus one assignment per document. It does
  not grow with the size of the TF-IDF table. It is largest at threshold 1 (every
  document is its own cluster, so there is about one centroid entry per TF-IDF row)
  and smallest at threshold 0 (one cluster: the vocabulary). Rough estimate at
  about 120 bytes per entry: Synthetic-News at 16,000 documents and threshold 1
  (about 200–400 terms per document) needs about 0.4–0.8 GB. Synthetic-Tweets at
  64,000 documents needs well under 0.2 GB. A corpus with tens of millions of
  centroid entries needs several GB in one backend.
- **Output.** The output is written in one transaction at the end, as logged
  inserts. For large outputs this write, and its WAL, becomes a visible part of the
  time.

### Status in the evaluation

The UDF is the second baseline of the comparison (`STANDARD_SQL_COMPARISON.md`), next
to the Standard SQL CTE: it computes the same clusters inside the database, but not in
standard SQL. Its key in `run_point.sh` is `plpython`; it runs in `comparison_small.conf`
(with the CTE and the driver) and `driver_vs_plpython.conf` (with the driver). For each
run, `run_point.sh` records its time (`plpython_s`) and the peak private memory of its
server process (`plpython_mb`, `RssAnon`), which includes the Python heap described
under *Memory* above. `setup_db.sh` installs it when `plpython3u` is available.

## TF-IDF stage with scikit-learn

`udf_plpython_tfidf.sql` defines `hsql_tfidf_plpython`, with the same parameters, output
table, rows, and weights as HadathSQL's `hsql_create_tf_idf_tbl`, computed in Python in
the server process:

```sql
\i udf_plpython_tfidf.sql      -- needs plpython3u, scikit-learn, and PyStemmer
SELECT hsql_tfidf_plpython('sp_docs', 'doc_id', 'txt', 'tfidf_ply', TRUE, FALSE);
```

1. **Read and tokenize.** One query, `SELECT doc_id, txt FROM sp_docs`, read through a
   cursor 10,000 rows at a time; each text is tokenized as it arrives, as
   `to_tsvector('english', ...)` does: lowercase, split on non-alphanumeric characters,
   drop the server's English stop words (`tsearch_data/english.stop`), stem with the
   Snowball English stemmer (PyStemmer, the algorithm of PostgreSQL's `english_stem`).
   On the synthetic datasets this gives exactly the terms and counts of `to_tsvector`;
   on real text it differs for tokens PostgreSQL's parser treats specially (URLs,
   e-mail addresses, hyphenated words, decimals).
2. **Weights.** scikit-learn's `CountVectorizer` builds the sparse document x term count
   matrix; NumPy computes HadathSQL's weights from it, (count / terms of the document) *
   log10(N / df). `TfidfVectorizer` is not used because its formula differs (smoothed
   natural-log IDF, unit-length rows), and the comparison needs the same table.
3. **Write.** `CREATE [UNLOGGED] TABLE` and `INSERT ... SELECT FROM unnest(arrays)` in
   batches of 100,000 rows.

Unlike the clustering UDF, it holds the whole input in memory: the token lists of all
documents, the vocabulary, the count matrix, and the output arrays. Its key in
`run_tfidf_comparison.py` is `plpython`; the runner records its time (`plpython_s`) and
the peak private memory of its server process (`plpython_mb`). The server's Python has
scikit-learn 1.10.0, PyStemmer 3.2.1, NumPy 2.5.5, and SciPy 1.18.1 (`machine.txt`).
