# Single-pass clustering, evaluation 2: HadathSQL against the baselines

This file covers the comparison of the HadathSQL driver with two baselines that compute
the same single-pass clustering inside the database: a recursive CTE in standard SQL
only, and one PL/Python UDF (`PLPYTHON_UDF.md`); and of HadathSQL's TF-IDF stage with
the same computation in standard SQL and in a PL/Python UDF with scikit-learn. HadathSQL is not compared with applications that
run outside the database. It is separate from the ablation of the HadathSQL driver (`ABLATION.md`), which describes
the datasets and the server setup used here as well.

| Solution | Status |
|---|---|
| HadathSQL driver (`single_pass_clustering/sp_clustering.sql`; key `driver`) | ready |
| Standard SQL CTE (`prep_cte_standard.sql`, `run_cte_standard.sql`; key `cte-standard`) | ready (`cte_evaluation.conf`) |
| PL/Python UDF (`udf_plpython_clustering.sql`; key `plpython`) | ready, not yet run in a server (`driver_vs_plpython.conf`) |
| TF-IDF stage in standard SQL (`tfidf_standard.sql`) | ready (`run_tfidf_comparison.py`) |
| TF-IDF stage in a PL/Python UDF with scikit-learn (`udf_plpython_tfidf.sql`) | ready (`run_tfidf_comparison.py`) |

## Comparison with the baselines (clustering stage)

Three methods, all inside PostgreSQL, all reading the same weights table `sp_tfidf`
and processing the documents in the order `(ts, doc_id)`:

- `driver`: the HadathSQL driver, the procedure `hsql_single_pass_clustering_tfidf`
  (run with `CALL`, commits every 1,000 documents).
- `cte-standard`: the Standard SQL CTE (`prep_cte_standard.sql`, `run_cte_standard.sql`;
  Appendix of the paper). It keeps mean centroids instead of summed ones (it rewrites
  its whole state at every document anyway); the cosine similarities, and so the
  clusters, are the same.
- `plpython`: the PL/Python UDF (`hsql_spc_plpython`, `PLPYTHON_UDF.md`), which keeps
  the clustering state in Python dictionaries in the server process.

The CTE is far slower than the other two (in a partial laptop run of 2026-10-20, 808 s
at 3,200 tweets and 638 s at 400 news documents, about four times as long with every
doubling; on the server, more than 30 minutes at 200 news documents and threshold 1),
so the comparison runs in two separate sweeps, whose results the paper merges: the CTE
alone at small sizes, and the driver against the PL/Python UDF at large sizes.

| | `cte_evaluation.conf` | `driver_vs_plpython.conf` |
|---|---|---|
| methods | cte-standard (driver only as the reference of the correctness check) | driver, plpython |
| Synthetic-Tweets | 100, 200, …, 6,400 (7 sizes) | 100, 200, …, 1,638,400 (15 sizes) |
| Synthetic-News | 25, 50, …, 400 (5 sizes) | 25, 50, …, 409,600 (15 sizes) |
| thresholds | 0.2, 0.4, 0.6, 0.8 | 0.2, 0.4, 0.6, 0.8 |
| results | `results_cte_evaluation_*.csv` | `results_driver_vs_plpython_*.csv` |

For the introduction of the paper, `motivation_cte.conf` runs the three methods at the
same small points with no time limit (thresholds 0.2 and 0.8; tweets 100, 200, …,
6,400; news 25, 50, …, 400), so that every method has a time at every size:
`bash sweep.sh motivation_cte.conf` (results `results_motivation_cte_*.csv`).

- Datasets (`ABLATION.md`, *Datasets*) as in the ablation. Sizes double from one to the
  next, in one sequence per dataset shared by both sweeps and the ablation (tweets from
  100, news from 25), so that the points of all three coincide.
- Thresholds 0 and 1 are left out: 0 puts every document into a single cluster, and 1
  gives the same clusters as 0.8 (one cluster per document) on both datasets, as the
  earlier ablation run showed at every size; on Synthetic-News, 0.6 does too.
- Time: the wall-clock time of one `psql` session that runs the method. For the CTE it
  includes its input preparation (`prep_cte_standard.sql`: numbering of the documents in
  timestamp order with its primary key, one row per (document, term) with its index,
  `ANALYZE`); its assignments are written into `cte_rows_out`. For the PL/Python UDF it
  includes reading its input and writing the three output tables. Not included: building
  the weights table `sp_tfidf`, which is shared by all methods.
- Time limit: no run is stopped (`TIMEOUT=0`). A method whose run takes one hour or more
  in `cte_evaluation.conf` (`TIME_LIMIT=3600`), or two hours or more in
  `driver_vs_plpython.conf` (`TIME_LIMIT=7200`), or fails (e.g. out of memory), is not
  run at the larger sizes of the same dataset and threshold; the run that crossed the
  limit is recorded with its full time. With quadratic growth, that last run can take
  up to about four times the limit.
- Memory: during each run, `run_point.sh` samples every 0.05 s the private memory
  (`RssAnon` in `/proc/<pid>/status`) of the server process of the method's session,
  found by its `application_name`; the peak over all runs of the point is recorded
  (`driver_mb`, `cte-standard_mb`, `plpython_mb`). `RssAnon` excludes shared memory
  (`shared_buffers`) and mapped files, so it is the memory of the process itself: for the
  PL/Python UDF, the Python heap holding the centroids, the term dictionary, and the
  assignments; for the driver and the CTE, PostgreSQL's per-process memory (bounded by
  `work_mem` per operation; the CTE spills its working table to temporary files). Linux
  only (NA on macOS). The session waits 0.3 s before the measured statements, so that
  the sampler has found its process when they start; the wait is not part of the time.
- Correctness: every method that completes is checked against the driver (or, when the
  driver has stopped at a smaller size, against the PL/Python UDF): `mismatches` counts
  the documents assigned to another cluster; NA when only one method completed.
- Same repetitions as the ablation: median of up to 3 runs; one run when a run takes
  60 s or more.

The partial laptop run of the CTE (2026-10-20) was removed with its results; it is in
the repository's history (last in commit f18dd00).

### TF-IDF stage (`run_tfidf_comparison.py`)

The clustering methods above all start from HadathSQL's weights table, built by
`hsql_create_tf_idf_tbl`. The TF-IDF stage is compared with two baselines that build
the same table inside the database, from the same documents table `sp_docs`:

- `hadath`: `hsql_create_tf_idf_tbl`, whose terms come from `to_tsvector('english', ...)`.
- `standard`: `tfidf_standard.sql`, the same weights with standard SQL only (paper,
  Appendix "TF-IDF Stage in Standard SQL"): lowercasing with `LOWER`, splitting at every
  character that is not an ASCII letter or digit (a recursive CTE generates the
  character positions, a running count of separators numbers the words, `SUBSTRING`
  cuts them out), stop words removed with `NOT EXISTS` against `std_stopwords`
  (PostgreSQL's `english.stop`), and no stemming.
- `plpython`: `hsql_tfidf_plpython` (`udf_plpython_tfidf.sql`, `PLPYTHON_UDF.md`), one
  PL/Python UDF that reads the texts through a cursor, tokenizes them as `to_tsvector`
  does (PostgreSQL's English stop words, the Snowball English stemmer of PyStemmer),
  counts the terms with scikit-learn's `CountVectorizer`, computes HadathSQL's weights
  from the counts with NumPy, and writes the table. All its state is in the server
  process.

On the synthetic datasets all three give the same terms, so the tables are identical;
the runner checks each baseline against HadathSQL at every size (`<method>_mismatches`,
`<method>_max_abs_diff`). Tested on the server on 2026-12-21 at 12,800 tweets and
1,600 news documents: the PL/Python table equals HadathSQL's (0 mismatches, largest
difference 2.2e-16).

- All three create a regular (logged) table, since standard SQL has no UNLOGGED
  tables; PostgreSQL's default configuration (up to 2 parallel workers for the SQL
  methods; the PL/Python UDF runs in one process), except `random_page_cost = 1.1` for
  the database (SSD; set by `setup_db.sh`).
- Memory: the peak private memory (RssAnon) of each method's backend process, sampled
  every 0.1 s (`<method>_mb`); parallel workers are not included.
- Sizes: Synthetic-Tweets 100 to 1,638,400, Synthetic-News 25 to 409,600 (doubling; the
  sequence of the clustering evaluation, so that both report the same sizes); median
  of up to 3 runs (one run when a run takes 60 s or more); a run is stopped after
  `--timeout` seconds (default 3600), and a method that reaches it is not run at larger
  sizes. The PL/Python UDF can be stopped only when it calls back into the database,
  so it may overrun the limit by the length of its weights step.
- Run: `python3 run_tfidf_comparison.py` (or, without a Python environment,
  `uv run --no-project --with psycopg2-binary python run_tfidf_comparison.py`).

Results: `results_tfidf_comparison_synthetic_*.csv` (server, to be run). Earlier runs
against an external Python pipeline with scikit-learn, and a preliminary laptop run of
the standard-SQL query (2026-11-23), were removed; they are in the repository's history.

## How to run (remote server)

1. Set up the server and the database as in `ABLATION.md` (*How to run*, steps 1–3).
   The PL/Python UDF needs the `plpython3u` extension and a superuser to create it. The
   server's PostgreSQL is built `--with-python` against the uv-managed CPython 3.12.16
   (`ABLATION.md`, *The server*); on another machine, check with
   `ls $(pg_config --pkglibdir)/plpython3.so`, and otherwise rebuild with `--with-python`.
   `setup_db.sh` installs it when it can, and `sweep.sh` refuses to start a config with
   `plpython` if it is missing. Before the sweep, run it once by hand and compare it with
   the driver: `bash run_point.sh synthetic_news 200 0.4 driver,plpython 0`.
2. After the ablation has finished (never at the same time as another sweep), one
   after the other:
   `nohup bash sweep.sh driver_vs_plpython.conf > sweep_driver_vs_plpython.log 2>&1 &`, then
   `nohup bash sweep.sh cte_evaluation.conf > sweep_cte_evaluation.log 2>&1 &`.
3. Resuming, starting over when the code changed (`.version` files), and the server
   check work as for the ablation.
4. Copy back `results_driver_vs_plpython_*.csv` and `results_cte_evaluation_*.csv` with their `.version` files and the logs, and run
   `python3 render_results.py` to update the results tables here.

The preliminary light run on the laptop also timed the Standard SQL CTE at 200 to
1,000 documents; its results were removed from the repository with the Array CTE
(`ABLATION.md`).

## Results

Generated from the CSV files by `render_results.py` after every point. "> limit": the
run hit the time limit; "–": not run (the method had already hit the limit at a
smaller size). Times are seconds of clustering.

<!-- RESULTS:BEGIN -->
_No results yet._
<!-- RESULTS:END -->
