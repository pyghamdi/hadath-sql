#!/bin/bash
# What the planner setting random_page_cost = 1.1, which the evaluation uses on its
# SSD-backed server (setup_db.sh), is worth to the driver: the driver
# (as the function hsql_single_pass_clustering_tfidf_atomic, the whole pass in one
# transaction, as when this was measured; it sets no planner parameter) run with
# random_page_cost = 1.1 and with PostgreSQL's default, 4.0, set for the session, so
# the database's own value does not matter.
#
# The results in results_random_page_cost.csv were measured on 2026-12-20, when the
# driver still set random_page_cost = 1.1 itself (SET clause of the function): the 1.1
# run used the driver, the 4.0 run a copy without the clause. A function's SET clause
# and the session setting have the same effect while the function runs.
#
# For each point (dataset, number of documents, threshold):
#   - times both runs (one each, on the same TF-IDF table; time limit
#     TIMEOUT seconds per run) and checks that they assign every document to the same
#     cluster;
#   - on the final output tables of the 1.1 run, prepares the driver's search query
#     (best_cluster_query, q2 in the paper) under random_page_cost 1.1 and 4.0, runs it
#     6 times for the last document (so that PostgreSQL may switch to a generic plan,
#     as the driver's prepared statement can), and records how its plan reaches the
#     centroid table (index or seq scan) and the time of one more execution.
# Appends one line per point to results_random_page_cost.csv.
#
# Usage: measure_random_page_cost.sh "<setting> <n> <thresholds...>" ...
#   default: the points below. Connection as in run_point.sh.
cd "$(dirname "$0")"
export PGHOST=${PGHOST:-localhost} PGPORT=${PGPORT:-54329} PGUSER=${PGUSER:-test} PGDATABASE=${PGDATABASE:-hadath}
APP_BIN=/Applications/Postgres.app/Contents/Versions/latest/bin
if [ -z "$PSQL" ]; then if [ -x "$APP_BIN/psql" ]; then PSQL=$APP_BIN/psql; else PSQL=$(command -v psql); fi; fi
psql() { $PSQL -X -q -v ON_ERROR_STOP=1 "$@"; }
now() { perl -MTime::HiRes=time -e 'printf "%.3f", time'; }
TIMEOUT=${TIMEOUT:-3600}
OUT=results_random_page_cost.csv
HDR="setting,n,threshold,clusters,centroid_entries,rpc11_s,rpc_default_s,slowdown,mismatches,q2_plan_rpc11,q2_plan_rpc4,q2_ms_rpc11,q2_ms_rpc4"
[ -f "$OUT" ] || echo "$HDR" > "$OUT"

POINTS=("$@")
[ ${#POINTS[@]} -eq 0 ] && POINTS=("synthetic_tweets 6400 0.2 0.8" "synthetic_news 800 0.2 0.8"
                                   "synthetic_tweets 51200 0.2 0.8" "synthetic_news 6400 0.2 0.8")

# timed <random_page_cost> <sql>: seconds, or TIMEOUT
timed() {
  local t0 t1
  t0=$(now)
  if PGOPTIONS="-c statement_timeout=${TIMEOUT}s -c client_min_messages=warning -c random_page_cost=$1" psql -c "$2" >/dev/null 2>/dev/null; then
    t1=$(now); echo "$t1 - $t0" | bc
  else echo TIMEOUT; fi
}

# probe <prefix> <random_page_cost> <doc id>: "<plan> <ms>" of the search query
probe() {
  local p=$1 rpc=$2 d=$3 q plan
  q="WITH a AS (SELECT term, weight FROM sp_tfidf WHERE doc_id = \$1),
       a_norm AS (SELECT SQRT(COALESCE(SUM(weight * weight), 0.0)) AS norm FROM a),
       dot_val AS (SELECT b.cid, SUM(a.weight * b.weight) AS prod FROM a JOIN ${p}_summed_centroids b ON a.term = b.term GROUP BY b.cid),
       candidates AS (SELECT cid, prod FROM dot_val UNION ALL SELECT MAX(cid), NULL FROM ${p}_summed_centroids)
     SELECT c.cid, COALESCE(c.prod / NULLIF(a_norm.norm * SQRT(r.sum_sq_norm), 0.0), 0.0) AS sim
     FROM candidates c JOIN ${p}_clusters r ON r.cid = c.cid CROSS JOIN a_norm
     ORDER BY sim DESC, c.cid DESC LIMIT 1"
  local runs=()
  for i in 1 2 3 4 5 6; do runs+=(-c "EXECUTE q($d)"); done
  plan=$(psql -At -c "SET random_page_cost = $rpc" -c "PREPARE q(integer) AS $q" "${runs[@]}" \
              -c "EXPLAIN (ANALYZE, COSTS OFF, TIMING OFF) EXECUTE q($d)" | grep -v '^[0-9]*|')
  local how ms
  # How the join with the centroid table reads it (the scan of the dot_val join).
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
    t1=$(timed 1.1 "SELECT hsql_single_pass_clustering_tfidf_atomic('sp_docs','doc_id','ts','sp_tfidf','drv',$TH,TRUE)")
    t4=$(timed 4 "SELECT hsql_single_pass_clustering_tfidf_atomic('sp_docs','doc_id','ts','sp_tfidf','drpc',$TH,TRUE)")
    clusters=NA; entries=NA; mism=NA; p11="NA NA"; p4="NA NA"; slow=NA
    if [[ "$t1" =~ ^[0-9.]+$ ]]; then
      clusters=$(psql -At -c "SELECT COUNT(*) FROM drv_clusters")
      entries=$(psql -At -c "SELECT COUNT(*) FROM drv_summed_centroids")
      p11=$(probe drv 1.1 "$last"); p4=$(probe drv 4 "$last")
      if [[ "$t4" =~ ^[0-9.]+$ ]]; then
        mism=$(psql -At -c "SELECT COUNT(*) FROM drv_assignments r FULL JOIN drpc_assignments x USING (doc_id) WHERE x.cid IS DISTINCT FROM r.cid")
        slow=$(echo "scale=2; $t4 / $t1" | bc)
      fi
    fi
    line="$SETTING,$N,$TH,$clusters,$entries,$t1,$t4,$slow,$mism,${p11% *},${p4% *},${p11#* },${p4#* }"
    echo "$line" >> "$OUT"; echo "$line"
  done
done
echo DONE
