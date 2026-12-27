#!/bin/bash
# What the driver's periodic statistics refresh is worth: the driver, the procedure
# hsql_single_pass_clustering_tfidf, which runs ANALYZE on its cluster and centroid
# tables each time the number of processed documents doubles, against a copy of it
# without that refresh (hsql_spc_no_analyze), generated from the current
# sp_clustering.sql. Everything else is the same, including the ANALYZE of the TF-IDF
# table when the driver creates its index. Both run in the default mode, which commits
# every 1,000 documents.
#
# Without the refresh, the planner plans against the statistics of empty tables for the
# whole pass: a session reports its counts of changed rows, from which autovacuum
# decides, only when it goes idle between statements, so during a CALL that runs the
# whole pass autovacuum is expected never to analyze the tables, despite the commits
# (observed locally on PostgreSQL 18.6, 51,200 tweets, threshold 0.2). autoanalyzed
# records whether it did, read right after the pass.
#
# The results in results_analyze.csv without the column commit_every were measured on
# 2026-12-20 with the whole pass in one transaction.
#
# Both runs use random_page_cost = 1.1, the setting of the evaluation (setup_db.sh),
# set for the session.
#
# For each point (dataset, number of documents, threshold):
#   - times both runs (one each, on the same TF-IDF table; time limit TIMEOUT seconds
#     per run) and checks that they assign every document to the same cluster;
#   - right after each run, plans the driver's search query (best_cluster_query, q2 in
#     the paper) on that run's output tables for the last document, prepared and run 6
#     times (so that PostgreSQL may switch to a generic plan, as the driver's prepared
#     statement can), and records how the plan reaches the centroid table (index or seq
#     scan) and the time of one more execution. The tables of the copy keep the
#     statistics they had during the pass unless autovacuum has analyzed them
#     (autoanalyzed = yes).
# Appends one line per point to results_analyze.csv. A file with the header of an
# earlier version is not appended to: move it aside first, or set OUT.
#
# Usage: measure_analyze.sh "<setting> <n> <thresholds...>" ...
#   default: the points below. Connection as in run_point.sh.
cd "$(dirname "$0")"
export PGHOST=${PGHOST:-localhost} PGPORT=${PGPORT:-54329} PGUSER=${PGUSER:-test} PGDATABASE=${PGDATABASE:-hadath}
APP_BIN=/Applications/Postgres.app/Contents/Versions/latest/bin
if [ -z "$PSQL" ]; then if [ -x "$APP_BIN/psql" ]; then PSQL=$APP_BIN/psql; else PSQL=$(command -v psql); fi; fi
psql() { $PSQL -X -q -v ON_ERROR_STOP=1 "$@"; }
now() { perl -MTime::HiRes=time -e 'printf "%.3f", time'; }
TIMEOUT=${TIMEOUT:-3600}
RPC=1.1
COMMIT_EVERY=1000
OUT=${OUT:-results_analyze.csv}
HDR="setting,n,threshold,commit_every,clusters,centroid_entries,driver_s,no_analyze_s,slowdown,mismatches,q2_plan_driver,q2_plan_no_analyze,q2_ms_driver,q2_ms_no_analyze,autoanalyzed"
[ -f "$OUT" ] || echo "$HDR" > "$OUT"
if [ "$(head -1 "$OUT")" != "$HDR" ]; then
  echo "$OUT has the header of an earlier version; move it aside or set OUT" >&2; exit 1
fi

POINTS=("$@")
[ ${#POINTS[@]} -eq 0 ] && POINTS=("synthetic_tweets 6400 0.2 0.8" "synthetic_news 800 0.2 0.8"
                                   "synthetic_tweets 51200 0.2 0.8" "synthetic_news 6400 0.2 0.8")

# The driver without the periodic refresh, from the current sp_clustering.sql.
REPO=$(cd ../../.. && pwd)
sed -n '/^CREATE OR REPLACE PROCEDURE hsql_single_pass_clustering_tfidf(/,/^\$\$ LANGUAGE plpgsql;/p' \
    "$REPO/single_pass_clustering/sp_clustering.sql" \
  | sed 's/hsql_single_pass_clustering_tfidf(/hsql_spc_no_analyze(/; /IF doc_count >= next_analyze THEN/,/END IF;/d' \
  | psql -c "SET client_min_messages = warning" -f -
psql -At -c "SELECT 'periodic ANALYZE in copy: ' || (prosrc LIKE '%next_analyze * 2%') FROM pg_proc WHERE proname = 'hsql_spc_no_analyze'"

# timed <sql>: seconds, or TIMEOUT
timed() {
  local t0 t1
  t0=$(now)
  if PGOPTIONS="-c statement_timeout=${TIMEOUT}s -c client_min_messages=warning -c random_page_cost=$RPC" psql -c "$1" >/dev/null 2>/dev/null; then
    t1=$(now); echo "$t1 - $t0" | bc
  else echo TIMEOUT; fi
}

# probe <prefix> <doc id>: "<plan> <ms>" of the search query on that run's tables
probe() {
  local p=$1 d=$2 q plan
  q="WITH a AS (SELECT term, weight FROM sp_tfidf WHERE doc_id = \$1),
       a_norm AS (SELECT SQRT(COALESCE(SUM(weight * weight), 0.0)) AS norm FROM a),
       dot_val AS (SELECT b.cid, SUM(a.weight * b.weight) AS prod FROM a JOIN ${p}_summed_centroids b ON a.term = b.term GROUP BY b.cid)
     SELECT c.cid, COALESCE(c.prod / NULLIF(a_norm.norm * SQRT(r.sum_sq_norm), 0.0), 0.0) AS sim
     FROM dot_val c JOIN ${p}_clusters r ON r.cid = c.cid CROSS JOIN a_norm
     ORDER BY sim DESC, c.cid DESC LIMIT 1"
  local runs=()
  for i in 1 2 3 4 5 6; do runs+=(-c "EXECUTE q($d)"); done
  plan=$(psql -At -c "SET random_page_cost = $RPC" -c "PREPARE q(integer) AS $q" "${runs[@]}" \
              -c "EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF) EXECUTE q($d)" | grep -v '^[0-9]*|')
  local how ms
  if echo "$plan" | grep -q "Seq Scan on ${p}_summed_centroids b"; then how=seqscan
  elif echo "$plan" | grep -qE "Index (Only )?Scan using .* on ${p}_summed_centroids b|Bitmap Heap Scan on ${p}_summed_centroids b"; then how=index
  else how=other; fi
  ms=$(echo "$plan" | sed -n 's/^Execution Time: \([0-9.]*\) ms/\1/p')
  echo "$how $ms"
}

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
  last=$(psql -At -c "SELECT doc_id FROM sp_docs ORDER BY ts DESC, doc_id DESC LIMIT 1")
  for TH in $THS; do
    grep -q "^$SETTING,$N,$TH," "$OUT" && { echo "skip $SETTING $N $TH"; continue; }
    clusters=NA; entries=NA; mism=NA; pd="NA NA"; pn="NA NA"; slow=NA; auto=NA
    t1=$(timed "CALL hsql_single_pass_clustering_tfidf('sp_docs','doc_id','ts','sp_tfidf','drv',$TH,TRUE,$COMMIT_EVERY)")
    if [[ "$t1" =~ ^[0-9.]+$ ]]; then
      pd=$(probe drv "$last")
      clusters=$(psql -At -c "SELECT COUNT(*) FROM drv_clusters")
      entries=$(psql -At -c "SELECT COUNT(*) FROM drv_summed_centroids")
    fi
    t2=$(timed "CALL hsql_spc_no_analyze('sp_docs','doc_id','ts','sp_tfidf','dnoan',$TH,TRUE,$COMMIT_EVERY)")
    if [[ "$t2" =~ ^[0-9.]+$ ]]; then
      auto=$(psql -At -c "SELECT CASE WHEN COALESCE(SUM(autoanalyze_count), 0) > 0 THEN 'yes' ELSE 'no' END
                          FROM pg_stat_user_tables WHERE relname IN ('dnoan_clusters', 'dnoan_summed_centroids')")
      pn=$(probe dnoan "$last")
    fi
    if [[ "$t1" =~ ^[0-9.]+$ && "$t2" =~ ^[0-9.]+$ ]]; then
      mism=$(psql -At -c "SELECT COUNT(*) FROM drv_assignments r FULL JOIN dnoan_assignments x USING (doc_id) WHERE x.cid IS DISTINCT FROM r.cid")
      slow=$(echo "scale=2; $t2 / $t1" | bc)
    fi
    line="$SETTING,$N,$TH,$COMMIT_EVERY,$clusters,$entries,$t1,$t2,$slow,$mism,${pd% *},${pn% *},${pd#* },${pn#* },$auto"
    echo "$line" >> "$OUT"; echo "$line"
  done
done
psql -c "DROP PROCEDURE hsql_spc_no_analyze" >/dev/null
echo DONE
