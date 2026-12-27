# Single-pass clustering, evaluation 2: HadathSQL against the baselines

This file covers the comparison of the HadathSQL driver with two baselines that compute
the same single-pass clustering inside the database: a recursive CTE in standard SQL
only, and one PL/Python UDF (`PLPYTHON_UDF.md`); and of HadathSQL's TF-IDF stage with
the same computation in a PL/Python UDF with scikit-learn. HadathSQL is not compared with applications that
run outside the database. It is separate from the ablation of the HadathSQL driver (`ABLATION.md`), which describes
the datasets and the server setup used here as well.

| Solution | Status |
|---|---|
| HadathSQL driver (`single_pass_clustering/sp_clustering.sql`; key `driver`) | ready |
| Standard SQL CTE (`prep_cte_standard.sql`, `run_cte_standard.sql`; key `cte-standard`) | ready (`cte_evaluation.conf`) |
| PL/Python UDF (`udf_plpython_clustering.sql`; key `plpython`) | ready, not yet run in a server (`driver_vs_plpython.conf`) |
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

The table in the introduction of the paper (the CTE against the driver) uses the same two
sweeps, at threshold 0.2 with 400, 1,600, and 6,400 tweets and 25, 100, and 400 news
documents: the times of the CTE come from `results_cte_evaluation_*.csv`, those of the
driver from `results_driver_vs_plpython_*.csv`. The separate sweep that measured it before
(`motivation_cte.conf`, run on 2026-12-21 with the previous CTE) was removed with its
results; it is in the repository's history (last in commit c6ab45e).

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
- Time limit: no run is stopped (`TIMEOUT=0`). A method whose run takes two hours or more
  (`TIME_LIMIT=7200` in both `cte_evaluation.conf` and `driver_vs_plpython.conf`), or
  fails (e.g. out of memory), is not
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
`hsql_create_tf_idf_tbl`. The TF-IDF stage is compared with one baseline that builds
the same table inside the database, from the same documents table `sp_docs`:

- `hadath`: `hsql_create_tf_idf_tbl`, whose terms come from `to_tsvector('english', ...)`.
- `plpython`: `hsql_tfidf_plpython` (`udf_plpython_tfidf.sql`, `PLPYTHON_UDF.md`), one
  PL/Python UDF that reads the texts through a cursor, tokenizes them as `to_tsvector`
  does (PostgreSQL's English stop words, the Snowball English stemmer of PyStemmer),
  counts the terms with scikit-learn's `CountVectorizer`, computes HadathSQL's weights
  from the counts with NumPy, and writes the table. All its state is in the server
  process.

On the synthetic datasets both give the same terms, so the tables are identical;
the runner checks the baseline against HadathSQL at every size (`<method>_mismatches`,
`<method>_max_abs_diff`). Tested on the server on 2026-12-21 at 12,800 tweets and
1,600 news documents: the PL/Python table equals HadathSQL's (0 mismatches, largest
difference 2.2e-16).

- Both create a regular (logged) table, their default, and run in one process;
  PostgreSQL's default configuration, except `random_page_cost = 1.1` for the database
  (SSD; set by `setup_db.sh`).
- Memory: the peak private memory (RssAnon) of each method's backend process, sampled
  every 0.1 s (`<method>_mb`).
- Sizes: Synthetic-Tweets 100 to 1,638,400, Synthetic-News 25 to 409,600 (doubling; the
  sequence of the clustering evaluation, so that both report the same sizes); median
  of up to 3 runs (one run when a run takes 60 s or more); a run is stopped after
  `--timeout` seconds (default 3600), and a method that reaches it is not run at larger
  sizes. The PL/Python UDF can be stopped only when it calls back into the database,
  so it may overrun the limit by the length of its weights step.
- Run: `python3 run_tfidf_comparison.py` (or, without a Python environment,
  `uv run --no-project --with psycopg2-binary python run_tfidf_comparison.py`).

Results: `results_tfidf_comparison_synthetic_*.csv` (server, to be run). Earlier runs
against an external Python pipeline with scikit-learn, a preliminary laptop run of a
standard-SQL baseline (2026-11-23), and that baseline itself (`tfidf_standard.sql`),
were removed; they are in the repository's history.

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
### Large sizes: HadathSQL driver against PL/Python UDF

Settings in driver_vs_plpython.conf. (s): clustering time; (MB): peak private memory (RssAnon) of the method's server process. No run is stopped; a method whose run took two hours or more was not run at larger sizes. Median of up to 3 runs per point (single run when a run takes 60 s or more).

#### Synthetic-Tweets

**Threshold 0.2**

| docs | clusters | TF-IDF | HadathSQL (s) | PL/Python UDF (s) | HadathSQL (MB) | PL/Python (MB) | mismatches | load (start / end) |
|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 100 | 50 | 0.04 | 0.15 | 0.11 | 4.40 | 7.50 | 0 | 0.51 / 0.51 |
| 200 | 61 | 0.06 | 0.26 | 0.14 | 4.50 | 8.10 | 0 | 0.51 / 0.55 |
| 400 | 66 | 0.08 | 0.44 | 0.18 | 4.60 | 9.00 | 0 | 0.55 / 0.51 |
| 800 | 67 | 0.13 | 0.80 | 0.27 | 4.70 | 10.80 | 0 | 0.51 / 0.50 |
| 1600 | 66 | 0.22 | 1.50 | 0.44 | 5.10 | 14.40 | 0 | 0.50 / 0.54 |
| 3200 | 67 | 0.42 | 2.88 | 0.78 | 5.90 | 18.20 | 0 | 0.54 / 0.65 |
| 6400 | 70 | 0.73 | 5.79 | 1.55 | 7.20 | 23.10 | 0 | 0.65 / 0.79 |
| 12800 | 70 | 1.36 | 12.09 | 3.15 | 9.80 | 31.70 | 0 | 0.79 / 0.91 |
| 25600 | 70 | 2.67 | 27.00 | 6.62 | 10.40 | 44.80 | 0 | 0.91 / 1.16 |
| 51200 | 70 | 5.21 | 61.90 | 13.97 | 11.40 | 60.00 | 0 | 1.16 / 1.06 |
| 102400 | 70 | 7.33 | 130.02 | 29.70 | 13.40 | 66.10 | 0 | 1.06 / 1.02 |
| 204800 | 70 | 14.71 | 301.73 | 62.60 | 13.30 | 72.00 | 0 | 1.02 / 1.08 |
| 409600 | 70 | 30.06 | 636.41 | 129.67 | 13.20 | 81.10 | 0 | 1.08 / 1.16 |
| 819200 | 70 | 60.54 | 1552.07 | 263.84 | 13.30 | 99.90 | 0 | 1.16 / 1.14 |
| 1638400 | 70 | 120.47 | 3558.78 | 538.50 | 13.40 | 137.50 | 0 | 1.14 / 1.05 |

**Threshold 0.4**

| docs | clusters | TF-IDF | HadathSQL (s) | PL/Python UDF (s) | HadathSQL (MB) | PL/Python (MB) | mismatches | load (start / end) |
|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 100 | 88 | 0.27 | 0.17 | 0.12 | 4.50 | 7.60 | 0 | 1.05 / 1.04 |
| 200 | 154 | 0.06 | 0.25 | 0.15 | 4.50 | 8.20 | 0 | 1.04 / 0.96 |
| 400 | 232 | 0.08 | 0.41 | 0.21 | 4.70 | 9.40 | 0 | 0.96 / 0.88 |
| 800 | 296 | 0.13 | 0.73 | 0.32 | 5.00 | 11.50 | 0 | 0.88 / 0.81 |
| 1600 | 338 | 0.22 | 1.46 | 0.53 | 5.40 | 15.30 | 0 | 0.81 / 0.76 |
| 3200 | 361 | 0.42 | 3.06 | 0.94 | 6.00 | 19.60 | 0 | 0.76 / 0.82 |
| 6400 | 367 | 0.72 | 6.31 | 1.85 | 8.00 | 25.40 | 0 | 0.82 / 0.89 |
| 12800 | 366 | 1.36 | 13.38 | 3.96 | 10.10 | 36.20 | 0 | 0.89 / 1.04 |
| 25600 | 373 | 2.67 | 30.30 | 9.39 | 10.30 | 57.40 | 0 | 1.04 / 1.01 |
| 51200 | 373 | 5.21 | 74.04 | 24.37 | 11.30 | 70.30 | 0 | 1.01 / 1.19 |
| 102400 | 375 | 7.34 | 201.31 | 66.53 | 13.50 | 91.20 | 0 | 1.19 / 1.08 |
| 204800 | 382 | 14.68 | 571.11 | 182.15 | 13.30 | 119.90 | 0 | 1.08 / 1.07 |
| 409600 | 404 | 30.03 | 1521.01 | 478.06 | 13.20 | 155.80 | 0 | 1.07 / 1.17 |
| 819200 | 437 | 60.17 | 3718.92 | 1190.82 | 13.30 | 192.20 | 0 | 1.16 / 1.14 |
| 1638400 | 465 | 120.38 | 7525.85 | 2796.80 | 13.50 | 242.60 | 0 | 1.14 / 1.02 |

**Threshold 0.6**

| docs | clusters | TF-IDF | HadathSQL (s) | PL/Python UDF (s) | HadathSQL (MB) | PL/Python (MB) | mismatches | load (start / end) |
|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 100 | 100 | 0.27 | 0.17 | 0.12 | 4.50 | 7.60 | 0 | 1.02 / 1.02 |
| 200 | 200 | 0.06 | 0.24 | 0.15 | 4.50 | 8.30 | 0 | 1.02 / 1.02 |
| 400 | 397 | 0.08 | 0.39 | 0.24 | 4.60 | 9.70 | 0 | 1.02 / 0.94 |
| 800 | 799 | 0.13 | 0.76 | 0.39 | 5.00 | 12.50 | 0 | 0.94 / 0.94 |
| 1600 | 1574 | 0.22 | 1.49 | 0.77 | 6.00 | 17.60 | 0 | 0.94 / 0.87 |
| 3200 | 3110 | 0.42 | 4.25 | 1.62 | 7.80 | 25.40 | 0 | 0.87 / 0.91 |
| 6400 | 6051 | 0.72 | 10.23 | 3.92 | 9.70 | 39.70 | 0 | 0.92 / 0.96 |
| 12800 | 11373 | 1.36 | 31.27 | 10.41 | 10.10 | 61.10 | 0 | 0.96 / 1.00 |
| 25600 | 19548 | 2.67 | 96.25 | 31.00 | 10.40 | 77.90 | 0 | 1.00 / 1.12 |
| 51200 | 28501 | 5.21 | 292.26 | 94.47 | 11.40 | 102.90 | 0 | 1.12 / 0.99 |
| 102400 | 34948 | 7.33 | 1196.65 | 285.05 | 13.60 | 139.90 | 0 | 0.99 / 1.08 |
| 204800 | 40552 | 14.66 | 4309.76 | 827.36 | 13.10 | 203.60 | 0 | 1.08 / 1.00 |
| 409600 | 48959 | 30.09 | 11906.60 | 2422.61 | 13.10 | 320.10 | 0 | 1.00 / 1.11 |
| 819200 | 65287 | 60.13 | – | 7439.84 | – | 523.00 | NA | 1.11 / 1.09 |

**Threshold 0.8**

| docs | clusters | TF-IDF | HadathSQL (s) | PL/Python UDF (s) | HadathSQL (MB) | PL/Python (MB) | mismatches | load (start / end) |
|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 100 | 100 | 0.16 | 0.17 | 0.12 | 4.50 | 7.60 | 0 | 1.09 / 1.00 |
| 200 | 200 | 0.06 | 0.25 | 0.16 | 4.50 | 8.20 | 0 | 1.00 / 1.00 |
| 400 | 400 | 0.08 | 0.39 | 0.24 | 4.60 | 9.70 | 0 | 1.00 / 1.08 |
| 800 | 800 | 0.13 | 0.76 | 0.41 | 5.00 | 12.50 | 0 | 1.08 / 1.06 |
| 1600 | 1600 | 0.23 | 1.48 | 0.77 | 5.70 | 17.60 | 0 | 1.06 / 1.05 |
| 3200 | 3200 | 0.42 | 4.26 | 1.64 | 7.90 | 25.60 | 0 | 1.05 / 1.11 |
| 6400 | 6400 | 0.72 | 10.22 | 3.97 | 9.70 | 40.30 | 0 | 1.11 / 1.01 |
| 12800 | 12800 | 1.36 | 29.04 | 10.81 | 10.00 | 61.90 | 0 | 1.01 / 1.02 |
| 25600 | 25600 | 2.67 | 104.70 | 34.33 | 10.50 | 81.80 | 0 | 1.02 / 1.37 |
| 51200 | 51200 | 5.22 | 359.76 | 121.57 | 11.40 | 122.00 | 0 | 1.37 / 1.17 |
| 102400 | 102399 | 7.34 | 1353.76 | 479.90 | 13.50 | 202.10 | 0 | 1.17 / 1.14 |
| 204800 | 204798 | 14.67 | 5423.59 | 1930.59 | 13.30 | 361.50 | 0 | 1.14 / 1.23 |
| 409600 | 409591 | 30.00 | 30776.64 | 7924.75 | 13.20 | 682.50 | 0 | 1.23 / 1.06 |

#### Synthetic-News

**Threshold 0.2**

| docs | clusters | TF-IDF | HadathSQL (s) | PL/Python UDF (s) | HadathSQL (MB) | PL/Python (MB) | mismatches | load (start / end) |
|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 25 | 21 | 0.19 | 0.39 | 0.35 | 4.80 | 12.70 | 0 | 1.06 / 1.05 |
| 50 | 32 | 0.23 | 0.84 | 0.59 | 5.90 | 17.60 | 0 | 1.05 / 0.97 |
| 100 | 45 | 0.44 | 1.80 | 1.03 | 7.50 | 24.40 | 0 | 0.97 / 0.97 |
| 200 | 49 | 0.76 | 4.09 | 1.88 | 9.50 | 35.10 | 0 | 0.97 / 0.98 |
| 400 | 50 | 1.41 | 8.33 | 3.53 | 9.60 | 53.20 | 0 | 0.98 / 1.05 |
| 800 | 50 | 2.66 | 16.97 | 6.78 | 9.80 | 67.60 | 0 | 1.05 / 1.05 |
| 1600 | 50 | 5.17 | 35.19 | 13.49 | 9.90 | 88.80 | 0 | 1.05 / 1.18 |
| 3200 | 50 | 10.19 | 75.70 | 27.86 | 9.90 | 112.30 | 0 | 1.18 / 1.13 |
| 6400 | 50 | 20.37 | 164.01 | 57.62 | 10.10 | 151.90 | 0 | 1.13 / 1.11 |
| 12800 | 50 | 28.50 | 368.51 | 119.59 | 10.50 | 169.80 | 0 | 1.11 / 1.12 |
| 25600 | 50 | 50.71 | 880.91 | 245.92 | 11.20 | 176.20 | 0 | 1.12 / 1.03 |
| 51200 | 50 | 101.73 | 2029.84 | 502.64 | 12.60 | 178.70 | 0 | 1.03 / 1.08 |
| 102400 | 50 | 205.06 | 4372.85 | 1009.36 | 13.80 | 180.60 | 0 | 1.08 / 1.17 |
| 204800 | 50 | 432.41 | 9122.38 | 2056.61 | 14.00 | 185.50 | 0 | 1.17 / 1.22 |
| 409600 | 50 | 886.18 | – | 4164.74 | – | 195.60 | NA | 1.22 / 1.13 |

**Threshold 0.4**

| docs | clusters | TF-IDF | HadathSQL (s) | PL/Python UDF (s) | HadathSQL (MB) | PL/Python (MB) | mismatches | load (start / end) |
|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 25 | 25 | 1.83 | 0.38 | 0.36 | 4.80 | 12.70 | 0 | 1.13 / 1.11 |
| 50 | 50 | 0.24 | 0.81 | 0.63 | 6.00 | 18.20 | 0 | 1.11 / 1.02 |
| 100 | 100 | 0.44 | 1.86 | 1.18 | 7.90 | 26.20 | 0 | 1.02 / 1.01 |
| 200 | 200 | 0.76 | 3.52 | 2.36 | 9.40 | 41.30 | 0 | 1.01 / 0.88 |
| 400 | 397 | 1.41 | 6.80 | 4.82 | 9.50 | 61.90 | 0 | 0.88 / 0.87 |
| 800 | 779 | 2.66 | 14.23 | 10.22 | 9.70 | 78.90 | 0 | 0.87 / 0.94 |
| 1600 | 1479 | 5.17 | 30.51 | 22.65 | 9.70 | 110.70 | 0 | 0.94 / 1.04 |
| 3200 | 2367 | 10.20 | 79.42 | 51.81 | 9.80 | 169.50 | 0 | 1.04 / 1.06 |
| 6400 | 2641 | 20.42 | 221.59 | 115.07 | 9.90 | 238.40 | 0 | 1.06 / 1.18 |
| 12800 | 2580 | 28.51 | 603.79 | 246.90 | 10.20 | 279.60 | 0 | 1.18 / 1.09 |
| 25600 | 2490 | 50.58 | 1714.67 | 512.78 | 10.90 | 289.30 | 0 | 1.09 / 1.11 |
| 51200 | 2357 | 101.76 | 4177.57 | 1037.54 | 12.30 | 286.90 | 0 | 1.11 / 1.04 |
| 102400 | 2362 | 205.39 | 9244.12 | 2091.47 | 13.90 | 289.70 | 0 | 1.04 / 1.09 |
| 204800 | 2269 | 433.09 | – | 4181.19 | – | 291.70 | NA | 1.09 / 1.37 |
| 409600 | 2292 | 888.22 | – | 8414.40 | – | 300.50 | NA | 1.37 / 1.06 |

**Threshold 0.6**

| docs | clusters | TF-IDF | HadathSQL (s) | PL/Python UDF (s) | HadathSQL (MB) | PL/Python (MB) | mismatches | load (start / end) |
|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 25 | 25 | 1.84 | 0.38 | 0.35 | 4.90 | 12.70 | 0 | 1.06 / 0.98 |
| 50 | 50 | 0.23 | 0.81 | 0.63 | 5.70 | 18.20 | 0 | 0.98 / 0.98 |
| 100 | 100 | 0.43 | 1.86 | 1.18 | 7.90 | 26.10 | 0 | 0.98 / 0.91 |
| 200 | 200 | 0.75 | 3.52 | 2.37 | 9.40 | 41.30 | 0 | 0.91 / 1.03 |
| 400 | 400 | 1.41 | 6.80 | 4.83 | 9.50 | 61.90 | 0 | 1.03 / 1.01 |
| 800 | 800 | 2.66 | 14.14 | 10.31 | 9.70 | 79.10 | 0 | 1.01 / 1.15 |
| 1600 | 1600 | 5.16 | 30.13 | 23.14 | 9.70 | 116.10 | 0 | 1.15 / 1.10 |
| 3200 | 3200 | 10.17 | 77.14 | 57.10 | 9.80 | 185.20 | 0 | 1.10 / 1.00 |
| 6400 | 6400 | 20.36 | 225.64 | 155.41 | 9.90 | 317.30 | 0 | 1.00 / 1.02 |
| 12800 | 12800 | 28.53 | 891.29 | 495.58 | 10.30 | 584.10 | 0 | 1.02 / 1.12 |
| 25600 | 25600 | 50.64 | 4507.42 | 1767.33 | 11.00 | 1126.60 | 0 | 1.12 / 1.26 |
| 51200 | 51200 | 101.94 | 20323.51 | 6889.19 | 12.30 | 2225.80 | 0 | 1.26 / 1.32 |
| 102400 | 102400 | 204.59 | – | 28096.01 | – | 4446.70 | NA | 1.32 / 1.29 |

**Threshold 0.8**

| docs | clusters | TF-IDF | HadathSQL (s) | PL/Python UDF (s) | HadathSQL (MB) | PL/Python (MB) | mismatches | load (start / end) |
|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| 25 | 25 | 0.54 | 0.38 | 0.35 | 4.80 | 12.70 | 0 | 1.29 / 1.19 |
| 50 | 50 | 0.23 | 0.81 | 0.63 | 5.70 | 18.20 | 0 | 1.19 / 1.32 |
| 100 | 100 | 0.44 | 1.85 | 1.18 | 7.90 | 26.20 | 0 | 1.32 / 1.19 |
| 200 | 200 | 0.76 | 3.53 | 2.36 | 9.40 | 41.30 | 0 | 1.19 / 1.13 |
| 400 | 400 | 1.41 | 6.81 | 4.82 | 9.60 | 61.90 | 0 | 1.13 / 1.13 |
| 800 | 800 | 2.66 | 14.13 | 10.32 | 9.60 | 79.10 | 0 | 1.13 / 0.99 |
| 1600 | 1600 | 5.17 | 30.18 | 23.12 | 9.70 | 116.10 | 0 | 0.99 / 1.07 |
| 3200 | 3200 | 10.19 | 77.36 | 57.00 | 9.70 | 185.70 | 0 | 1.07 / 1.10 |
| 6400 | 6400 | 20.42 | 225.97 | 155.97 | 9.90 | 317.10 | 0 | 1.10 / 1.10 |
| 12800 | 12800 | 28.48 | 893.65 | 492.67 | 10.30 | 583.90 | 0 | 1.10 / 1.13 |
| 25600 | 25600 | 50.64 | 4501.35 | 1763.54 | 11.00 | 1126.50 | 0 | 1.13 / 1.27 |
| 51200 | 51200 | 101.98 | 20336.47 | 6851.31 | 12.30 | 2225.90 | 0 | 1.27 / 1.23 |
| 102400 | 102400 | 205.11 | – | 28192.34 | – | 4442.90 | NA | 1.23 / 1.18 |

<!-- RESULTS:END -->
