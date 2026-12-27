# Single-pass clustering, evaluation 1: ablation of the HadathSQL driver

This file covers the ablation: the HadathSQL driver against variants of it that each
lack one optimization, to be run on the remote server. The comparison of HadathSQL
with standard SQL (the Standard SQL CTE) is a separate
evaluation, in `STANDARD_SQL_COMPARISON.md`; both use the datasets and the server setup described
here.

**Earlier results (removed 2026-12-20).** The first full ablation run (server,
2026-10-23 to 2026-10-25), the diagnosis of the driver's growth (`diag_growth.sh`,
2026-10-26), the pilot, and the preliminary laptop runs with the drivers that preceded
the HadathSQL driver were measured with earlier code. Their results files and the
sections of this file that described them were removed, since the ablation will be
re-run; they are in the repository's history (last in commit f18dd00). The diagnosis is
not repeated, and its script was removed too (last in commit c6ab45e).

## Design

Questions: how much does each optimization of the HadathSQL driver contribute, and how
much do the three contribute together? Three variants each remove exactly one
optimization, and a fourth removes all three; otherwise every variant is the HadathSQL
driver's code:
the variants are generated from `single_pass_clustering/sp_clustering.sql` by
`make_ablation_variants.py` (run by `setup_db.sh`; rerun it whenever
`sp_clustering.sql` changes).

| Driver | Key | What is removed | File (procedure) |
|---|---|---|---|
| HadathSQL | `driver` | nothing | `single_pass_clustering/sp_clustering.sql` (`hsql_single_pass_clustering_tfidf`, run with `CALL`; the variants are procedures too) |
| without indexes | `noidx` | the index on the TF-IDF table's `doc_id` (the driver reads an unindexed copy) and the term index of the centroid table, so every document scans both tables; the primary keys stay, since the upsert needs the one on (cid, term) | `driver_variant_hadathsql_no_index.sql` (`hsql_spc_hadathsql_noidx`) |
| without summed centroids | `mean` | centroids stored as running means instead of sums, so adding a document rewrites the whole centroid and recomputes its norm from it | `driver_variant_hadathsql_mean.sql` (`hsql_spc_hadathsql_mean`) |
| without prepared statements | `noprep` | the per-document statements are parsed and planned at every execution | `driver_variant_hadathsql_no_prepared.sql` (`hsql_spc_hadathsql_noprep`) |
| without all three | `noopt` | all three of the above (unindexed TF-IDF copy, no term index, running means, no prepared statements) | `driver_variant_hadathsql_no_optimizations.sql` (`hsql_spc_hadathsql_noopt`) |

Comparisons: each single-removal variant against HadathSQL gives the contribution of
that optimization with the other two present; the variant without all three against
HadathSQL gives their combined effect; comparing the combined effect with the single
contributions shows whether the optimizations interact (e.g. summed centroids save
little while every document scans the whole centroid table anyway).

Kept in every variant: merged per-document statements (2 per document, 3 for a new
cluster), stored norms, and the statistics refresh during the pass.

**What is measured.**
- Clustering time only: the TF-IDF table is built once per dataset and size by
  `hsql_create_tf_idf_tbl`, indexed on `doc_id`, and timed separately (column TF-IDF).
- Driver time: the whole clustering call (output tables, ordering of the documents,
  and the loop; the summed centroids are left as they are, with no final division).
- Wall-clock time measured by the client; the median of up to 3 runs per point, and a
  single run when a run takes 60 s or more.
- Time limit: 30 minutes per run (`statement_timeout`). Within a (dataset, threshold)
  series, a driver that hits the limit is not run at larger sizes. The variant without
  all three is expected to hit it early at threshold 0.2 (few, large clusters).
- Correctness: after each point, the number of documents whose cluster differs from
  the HadathSQL driver's, summed over the variants (column mismatches; expected 0).
- Load: the machine's 1-minute load average at the start and end of each point
  (columns `load_start`, `load_end`), to detect interference from other users' jobs on
  the shared server. The benchmark itself keeps one core busy, so a load of about 1 is
  normal during a run; a load clearly above 1 means other jobs were running.

**Parameters** (`ablation.conf`):
- Datasets: Synthetic-Tweets and Synthetic-News (see *Datasets* below).
- Thresholds: 0.2, 0.4, 0.6, 0.8, as in the comparison (the driver rejects 0, and 1 gives
  the same clusters as 0.8, one per document, on both datasets).
- Documents, doubling from one size to the next, so that the time ratio between
  neighboring sizes shows the growth rate (about 2: linear; about 4: quadratic), in the
  sequence shared with the comparison (`STANDARD_SQL_COMPARISON.md`):
  Synthetic-Tweets 100 to 102,400 (11 sizes); Synthetic-News 25 to 25,600 (11 sizes).

Results (to be run): `results_ablation_synthetic_tweets.csv`,
`results_ablation_synthetic_news.csv`.

## How to run (remote server)

Requirements: PostgreSQL with `psql` and `pg_isready`, bash, python3, perl, and bc.

1. Copy the repository to the server, including `evaluation/single_pass_clustering/`.
2. Create an empty database and set `PGHOST`, `PGPORT`, `PGUSER`, `PGDATABASE` (the
   defaults are those of the laptop's test instance: localhost, 54329, test, hadath),
   and `PSQL`/`PG_ISREADY` if the client tools are not on the `PATH`.
3. `bash setup_db.sh`: generates the ablation variants, installs HadathSQL and all
   driver variants, sets `random_page_cost = 1.1` for the database (the server's
   storage is an SSD; the default 4.0 models a spinning disk; HadathSQL itself sets no
   planner parameter), and writes the machine and server configuration
   to `machine.txt` (for the setup section of the paper).
4. `nohup bash sweep.sh > sweep_ablation.log 2>&1 &` runs the ablation (`ablation.conf`,
   the default config). Do not run another sweep (e.g. the comparison of
   `STANDARD_SQL_COMPARISON.md`) at the same time: sweeps use the same tables and would also distort
   each other's times.
5. A sweep resumes where it stopped when rerun with the same command (points already in
   the CSV files are skipped). Next to each CSV file, `<file>.version` holds a
   fingerprint of the code that defines a measurement (the HadathSQL driver, its
   variants, the Standard SQL CTE, the TF-IDF stage, the data generator, and
   `run_point.sh`); if that code changed since the file was written, or the file has no
   fingerprint, the sweep starts the file over, so results of earlier code are
   overwritten rather than mixed with new ones. It checks the server before every point; if the server
   is down, or went down during a point (whose result is then discarded), it stops with
   exit code 2. Any setting of a config can be overridden from the environment
   (`METHODS`, `PREFIX`, `TIMEOUT`, ...).
6. Copy back `results_ablation_*.csv` with their `.version` files, `machine.txt`, and
   the log, and run
   `python3 render_results.py` to update the results tables here.

### The server (set up 2026-10-22)

`ssh hadath-eval` (alias in `~/.ssh/config` on the laptop) logs in to
the evaluation server: Ubuntu 22.04, Intel Xeon Silver 4114 (10 cores /
20 threads), 92 GB of memory, SSD. Everything lives in `~/hadath-eval/`, built and
installed without sudo:

- `pg18/`: PostgreSQL 18.6, built from source (`--without-icu --with-python`, rebuilt
  with Python on 2026-12-13 for the PL/Python baseline; the build without Python is kept
  in `pg18-without-python/`); `tools/`: m4, bison, and flex, built because PostgreSQL's
  build requires them.
- `python/`: CPython 3.12.16, installed and managed by uv (`~/.local/bin/uv`); PostgreSQL's
  `plpython3u` is linked against it, and scikit-learn and PyStemmer are installed into it
  for the PL/Python TF-IDF UDF (`uv pip install --python <python/...>/bin/python3.12
  --break-system-packages scikit-learn PyStemmer`). Run Python scripts with
  `uv run --no-project python <script>` (add `--with psycopg2-binary` where needed).
- `pgdata/`: the instance, on `localhost:54329` (user `test`, database `hadath`, locale
  C, UTF-8, `english` text search), with PostgreSQL's default settings except
  `random_page_cost = 1.1` on the database (`setup_db.sh`).
- `hadath-sql/`: a mirror of the laptop's working tree, made with
  `rsync -a --delete --exclude .git --exclude .venv --exclude .DS_Store --exclude local --exclude pgdata --exclude '*.log'`
  (copy results back to the laptop before mirroring again: `--delete` removes files that exist only on the server).
- `env.sh`: source it first (`. ~/hadath-eval/env.sh`): it puts `pg18/bin` and uv on
  the `PATH`, sets the `PG*` variables, and points uv at `python/` (`UV_PYTHON=3.12`).

The instance does not start by itself after a reboot. Start it with
`. ~/hadath-eval/env.sh && PYTHONHOME=$(ls -d ~/hadath-eval/python/cpython-3.12.16-*) pg_ctl -D $PGDATA -o "-p 54329 -c listen_addresses=localhost -c unix_socket_directories=" -l ~/hadath-eval/pgdata.log start`.
`PYTHONHOME` is needed: without it, the Python embedded in PL/Python takes its
`exec_prefix` to be `/usr` and cannot load its compiled modules (`import math` fails).
It is set only for the server, since it would break other Python programs in the shell.
Run sweeps inside `tmux` so they survive a disconnect.

## Datasets: Synthetic-Tweets and Synthetic-News

Both datasets are synthetic, generated by `gen_synthetic_data.sql` with a fixed seed
(0.42) for every size; the setting names in the scripts are `synthetic_tweets` and
`synthetic_news` (`tweets` and `news` in the preliminary runs).

- 50 topics; each document gets a topic uniformly at random.
- A document is a bag of words: some words drawn with replacement from its topic's own
  vocabulary, the rest drawn with replacement from a background vocabulary shared by
  all topics. Topic vocabularies are disjoint.
- Words are letter strings (`x...` for topic words, `y...` for background words),
  chosen so PostgreSQL's English text search keeps every one of them as a term.
- Timestamps are one minute apart in document order; topics are interleaved uniformly
  over time.

| Setting | Words per document | Topic vocabulary | Background vocabulary | Distinct terms per document |
|---|---|---|---|---|
| Synthetic-Tweets | 8 topic + 4 background = 12 | 12 per topic | 2,000 | about 10 (7–12; 6 topic + 4 background) |
| Synthetic-News | 200 topic + 200 background = 400 | 200 per topic | 20,000 | about 326 (311–341; 127 topic + 199 background) |

What this produces:
- Topic words are common (each in about 1/50 of the documents), so their IDF is
  moderate; background words are rare, so they get the higher TF-IDF weights. Two
  documents of the same topic are therefore only partly similar.
- Clusters can only share background words, since topic vocabularies are disjoint.
- Each document that joins a cluster brings new background words, so centroids keep
  growing toward the whole background vocabulary.
- The threshold controls the number of clusters. At 0 every document joins the most
  similar cluster even with no shared term, giving one cluster; at 1 a document joins
  only if it points in exactly the same direction as a centroid, giving about one
  cluster per document. Calibration at 1,000 documents: Synthetic-Tweets give about 63 clusters
  at 0.2 and 794 at 0.5; Synthetic-News give 50 clusters (one per topic) up to 0.2 and 62 at 0.3.

### How real data would differ

- **Word frequencies.** Real vocabularies follow a Zipf-like distribution: a few words
  are very common and most are rare. Common words that survive stop-word removal
  ("said", "new", "people") appear in almost every centroid, so a document's terms
  match many more clusters than here. That makes the similarity search (the
  dot-product join of the HadathSQL driver) more expensive than in this data.
- **Shared vocabulary between events.** Different events share words (two earthquakes
  both mention "earthquake"; two matches share team names), whereas topics here share
  none.
- **Event sizes.** Real events are heavy-tailed: a few large events and many small
  ones. Here every topic has about the same size.
- **Time.** Real events are bursty: they start, peak, and fade within a time window.
  Here every topic is active over the whole timeline.
- **Noise.** Much of a social media stream reports no event at all (chatter, ads), and
  forms many small or singleton clusters.
- **Duplicates.** Retweets and syndicated news stories produce exact or near
  duplicates, i.e. similarities of 1, which matter at threshold 1.
- **Length.** Real documents vary in length (tweets about 5–30 terms; news stories a
  few hundred to over a thousand words); here every document has the same length.
- **Text.** Real text has punctuation, numbers, misspellings, hashtags, URLs, and
  multiple languages, which change the terms that text search produces.

## Results

Generated from the CSV files by `render_results.py` after every point. "> limit": the
run hit the time limit; "–": not run (the method had already hit the limit at a
smaller size). Times are seconds of clustering.

<!-- RESULTS:BEGIN -->
_No results yet._
<!-- RESULTS:END -->

