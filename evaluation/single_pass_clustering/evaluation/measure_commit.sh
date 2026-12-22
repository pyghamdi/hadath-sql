#!/bin/bash
# What committing during the pass is worth: the function
# hsql_single_pass_clustering_tfidf_atomic (one transaction for the whole pass, run with
# SELECT) against the driver, the procedure hsql_single_pass_clustering_tfidf, which
# commits every COMMIT_EVERY documents and is run with CALL. Both are in
# single_pass_clustering/sp_clustering.sql and run the same code (the function calls the
# procedure with commit_every => 0). The results in results_commit.csv were measured
# on 2026-12-21 with a prototype of the procedure, generated from the then function by
# adding the commit; the loop is the same as in the procedure now.
#
# Why: during the pass, every update of a centroid entry leaves the previous version of
# the row behind. Within one transaction PostgreSQL can remove none of them (the writing
# transaction is still running), so the centroid table and its indexes grow with every
# update, and every lookup passes over the old versions. After a commit, the old
# versions are dead to every transaction: page pruning, index scans (which mark dead
# entries), and autovacuum can remove them during the pass.
#
# For each point (dataset, number of documents, threshold):
#   - times both (one run each, function first, on the same TF-IDF table; time limit
#     TIMEOUT seconds per run), with random_page_cost = 1.1 (the evaluation's setting);
#   - checks that both give the same result: the same cluster for every document
#     (mismatches), and the same clusters and centroids (cluster_mismatches: clusters
#     whose doc_count or sum_sq_norm differ; centroid_mismatches: centroid entries
#     that are missing on one side or whose weights differ by more than 1e-9);
#   - records the number of centroid entries and the size on disk of the centroid table
#     with its indexes right after each run (function_mb, procedure_mb), which shows how many
#     old row versions each left behind.
# Appends one line per point to results_commit.csv (OUT overrides).
#
# Usage: measure_commit.sh "<setting> <n> <thresholds...>" ...
#   default: the points below. COMMIT_EVERY (default 1000). Connection as in run_point.sh.
cd "$(dirname "$0")"
export PGHOST=${PGHOST:-localhost} PGPORT=${PGPORT:-54329} PGUSER=${PGUSER:-test} PGDATABASE=${PGDATABASE:-hadath}
APP_BIN=/Applications/Postgres.app/Contents/Versions/latest/bin
if [ -z "$PSQL" ]; then if [ -x "$APP_BIN/psql" ]; then PSQL=$APP_BIN/psql; else PSQL=$(command -v psql); fi; fi
psql() { $PSQL -X -q -v ON_ERROR_STOP=1 "$@"; }
now() { perl -MTime::HiRes=time -e 'printf "%.3f", time'; }
TIMEOUT=${TIMEOUT:-3600}
COMMIT_EVERY=${COMMIT_EVERY:-1000}
RPC=1.1
OUT=${OUT:-results_commit.csv}
HDR="setting,n,threshold,commit_every,clusters,centroid_entries,function_s,procedure_s,speedup,mismatches,cluster_mismatches,centroid_mismatches,function_mb,procedure_mb"
[ -f "$OUT" ] || echo "$HDR" > "$OUT"

POINTS=("$@")
[ ${#POINTS[@]} -eq 0 ] && POINTS=("synthetic_tweets 6400 0.2 0.8" "synthetic_news 800 0.2 0.8"
                                   "synthetic_tweets 51200 0.2 0.8" "synthetic_news 6400 0.2 0.8")

# timed <sql>: seconds, or TIMEOUT
timed() {
  local t0 t1
  t0=$(now)
  if PGOPTIONS="-c statement_timeout=${TIMEOUT}s -c client_min_messages=warning -c random_page_cost=$RPC" psql -c "$1" >/dev/null 2>/dev/null; then
    t1=$(now); echo "$t1 - $t0" | bc
  else echo TIMEOUT; fi
}
# size_mb <centroid table>: its size on disk with its indexes, in MB
size_mb() { psql -At -c "SELECT round(pg_total_relation_size('$1') / 1048576.0, 1)"; }

for point in "${POINTS[@]}"; do
  read -r SETTING N THS <<< "$point"
  case $SETTING in
    synthetic_tweets) GEN="-v topic_words=8 -v vocab=12 -v bg_words=4 -v bg_vocab=2000" ;;
    synthetic_news)   GEN="-v topic_words=200 -v vocab=200 -v bg_words=200 -v bg_vocab=20000" ;;
  esac
  psql -v n="$N" -v topics=50 -v seed=0.42 $GEN -f gen_synthetic_data.sql >/dev/null 2>&1
  psql -c "VACUUM ANALYZE sp_docs" -c "SET client_min_messages = warning" \
       -c "SELECT hsql_create_tf_idf_tbl('sp_docs','doc_id','txt','sp_tfidf',TRUE)" \
       -c "CREATE INDEX ON sp_tfidf (doc_id)" -c "ANALYZE sp_tfidf" >/dev/null
  for TH in $THS; do
    grep -q "^$SETTING,$N,$TH,$COMMIT_EVERY," "$OUT" && { echo "skip $SETTING $N $TH"; continue; }
    clusters=NA; entries=NA; mism=NA; cmism=NA; emism=NA; slow=NA; dmb=NA; cmb=NA
    t1=$(timed "SELECT hsql_single_pass_clustering_tfidf_atomic('sp_docs','doc_id','ts','sp_tfidf','drv',$TH,TRUE)")
    [[ "$t1" =~ ^[0-9.]+$ ]] && dmb=$(size_mb drv_summed_centroids)
    t2=$(timed "CALL hsql_single_pass_clustering_tfidf('sp_docs','doc_id','ts','sp_tfidf','dcom',$TH,TRUE,$COMMIT_EVERY)")
    [[ "$t2" =~ ^[0-9.]+$ ]] && cmb=$(size_mb dcom_summed_centroids)
    if [[ "$t1" =~ ^[0-9.]+$ ]]; then
      clusters=$(psql -At -c "SELECT COUNT(*) FROM drv_clusters")
      entries=$(psql -At -c "SELECT COUNT(*) FROM drv_summed_centroids")
      if [[ "$t2" =~ ^[0-9.]+$ ]]; then
        mism=$(psql -At -c "SELECT COUNT(*) FROM drv_assignments r FULL JOIN dcom_assignments x USING (doc_id) WHERE x.cid IS DISTINCT FROM r.cid")
        cmism=$(psql -At -c "SELECT COUNT(*) FROM drv_clusters r FULL JOIN dcom_clusters x USING (cid)
                             WHERE x.doc_count IS DISTINCT FROM r.doc_count OR abs(x.sum_sq_norm - r.sum_sq_norm) > 1e-9
                                OR x.sum_sq_norm IS NULL OR r.sum_sq_norm IS NULL")
        emism=$(psql -At -c "SELECT COUNT(*) FROM drv_summed_centroids r FULL JOIN dcom_summed_centroids x USING (cid, term)
                             WHERE x.weight IS NULL OR r.weight IS NULL OR abs(x.weight - r.weight) > 1e-9")
        slow=$(echo "scale=2; $t1 / $t2" | bc)
      fi
    fi
    line="$SETTING,$N,$TH,$COMMIT_EVERY,$clusters,$entries,$t1,$t2,$slow,$mism,$cmism,$emism,$dmb,$cmb"
    echo "$line" >> "$OUT"; echo "$line"
  done
done
echo DONE
