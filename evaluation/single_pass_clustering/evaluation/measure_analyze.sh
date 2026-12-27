#!/bin/bash
# What the driver's periodic statistics refresh is worth, with the whole pass in one
# transaction: the function hsql_single_pass_clustering_tfidf_atomic, which runs ANALYZE on its cluster and centroid
# tables each time the number of processed documents doubles, against a copy of it
# without that refresh (hsql_spc_no_analyze, run with commit_every => 0), and against a
# copy that refreshes each time the number of documents grows by 10% instead of
# doubling (hsql_spc_analyze_11: the next refresh comes after
# GREATEST(next + 50, ceil(1.1 * next)) documents, a relative rule like autovacuum's
# 50 rows + 10%), both generated from the procedure hsql_single_pass_clustering_tfidf
# in the current sp_clustering.sql. The 1.1 copy tests whether refreshing more often
# than at each doubling gains anything (added 2026-12-27).
#
# Two more runs (added 2026-12-27) use the default mode, which commits every 1,000
# documents: the driver procedure, and the copy without the refresh. They measure what
# the driver's own refresh is worth when the pass commits, and whether autovacuum
# analyzes the tables during such a pass. A session reports its counts of changed rows,
# from which autovacuum decides, only when it goes idle between statements, so during
# a CALL that runs the whole pass autovacuum is expected never to analyze them, despite
# the commits (observed locally on PostgreSQL 18.6, 51,200 tweets, threshold 0.2).
# autoanalyzed_nc records whether it did, read right after the pass.
# (The results in results_analyze.csv were measured on 2026-12-20, when the driver was
# the function; the function runs the same code.) Everything else is the same, including the ANALYZE of the TF-IDF
# table when the driver creates its index.
#
# The whole pass runs in one transaction, so autovacuum neither sees the new rows nor
# learns how much the tables changed until the pass ends: without the refresh, the
# planner plans against the statistics of empty tables for the whole pass.
#
# Both runs use random_page_cost = 1.1, the setting of the evaluation (setup_db.sh),
# set for the session.
#
# For each point (dataset, number of documents, threshold):
#   - times five runs (one each, on the same TF-IDF table; time limit TIMEOUT seconds
#     per run): in one transaction, the driver, the copy without the refresh, and the
#     copy with the 1.1 schedule; committing every 1,000 documents, the driver and the
#     copy without the refresh. Checks that every copy assigns every document to the
#     same cluster as the driver;
#   - right after each run, plans the driver's search query (best_cluster_query, q2 in
#     the paper) on that run's output tables for the last document, prepared and run 6
#     times (so that PostgreSQL may switch to a generic plan, as the driver's prepared
#     statement can), and records how the plan reaches the centroid table (index or seq
#     scan) and the time of one more execution. The tables of the copy keep the
#     statistics they had during the pass unless autovacuum has analyzed them in the
#     meantime (recorded as autoanalyzed = yes).
# Appends one line per point to results_analyze.csv. A file with the header of the
# earlier version (without the 1.1 columns) is not appended to: move it aside first,
# or set OUT.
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
OUT=${OUT:-results_analyze.csv}
HDR="setting,n,threshold,clusters,centroid_entries,driver_s,no_analyze_s,slowdown,mismatches,q2_plan_driver,q2_plan_no_analyze,q2_ms_driver,q2_ms_no_analyze,autoanalyzed,analyze11_s,analyze11_ratio,mismatches11,q2_plan_analyze11,q2_ms_analyze11,driver_commit_s,no_analyze_commit_s,slowdown_commit,mismatches_nc,q2_plan_driver_commit,q2_plan_no_analyze_commit,q2_ms_driver_commit,q2_ms_no_analyze_commit,autoanalyzed_nc"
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

# The driver with a refresh each time the number of documents grows by 10% (at least 50).
sed -n '/^CREATE OR REPLACE PROCEDURE hsql_single_pass_clustering_tfidf(/,/^\$\$ LANGUAGE plpgsql;/p' \
    "$REPO/single_pass_clustering/sp_clustering.sql" \
  | sed 's/hsql_single_pass_clustering_tfidf(/hsql_spc_analyze_11(/; s/next_analyze := next_analyze \* 2;/next_analyze := GREATEST(next_analyze + 50, ceil(next_analyze * 1.1)::integer);/' \
  | psql -c "SET client_min_messages = warning" -f -
ok=$(psql -At -c "SELECT prosrc LIKE '%ceil(next_analyze * 1.1)%' AND prosrc NOT LIKE '%next_analyze * 2%' FROM pg_proc WHERE proname = 'hsql_spc_analyze_11'")
[ "$ok" = t ] || { echo "the 1.1 schedule was not substituted into hsql_spc_analyze_11" >&2; exit 1; }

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
    mism11=NA; p11="NA NA"; ratio11=NA
    mismnc=NA; pdc="NA NA"; pnc="NA NA"; slownc=NA; autonc=NA
    t1=$(timed "SELECT hsql_single_pass_clustering_tfidf_atomic('sp_docs','doc_id','ts','sp_tfidf','drv',$TH,TRUE)")
    [[ "$t1" =~ ^[0-9.]+$ ]] && pd=$(probe drv "$last")
    t2=$(timed "CALL hsql_spc_no_analyze('sp_docs','doc_id','ts','sp_tfidf','dnoan',$TH,TRUE,0)")
    if [[ "$t2" =~ ^[0-9.]+$ ]]; then
      pn=$(probe dnoan "$last")
      auto=$(psql -At -c "SELECT CASE WHEN COALESCE(SUM(autoanalyze_count), 0) > 0 THEN 'yes' ELSE 'no' END
                          FROM pg_stat_user_tables WHERE relname IN ('dnoan_clusters', 'dnoan_summed_centroids')")
    fi
    t3=$(timed "CALL hsql_spc_analyze_11('sp_docs','doc_id','ts','sp_tfidf','d11',$TH,TRUE,0)")
    [[ "$t3" =~ ^[0-9.]+$ ]] && p11=$(probe d11 "$last")
    t4=$(timed "CALL hsql_single_pass_clustering_tfidf('sp_docs','doc_id','ts','sp_tfidf','dc',$TH,TRUE,1000)")
    [[ "$t4" =~ ^[0-9.]+$ ]] && pdc=$(probe dc "$last")
    t5=$(timed "CALL hsql_spc_no_analyze('sp_docs','doc_id','ts','sp_tfidf','dnc',$TH,TRUE,1000)")
    if [[ "$t5" =~ ^[0-9.]+$ ]]; then
      autonc=$(psql -At -c "SELECT CASE WHEN COALESCE(SUM(autoanalyze_count), 0) > 0 THEN 'yes' ELSE 'no' END
                            FROM pg_stat_user_tables WHERE relname IN ('dnc_clusters', 'dnc_summed_centroids')")
      pnc=$(probe dnc "$last")
    fi
    if [[ "$t4" =~ ^[0-9.]+$ && "$t5" =~ ^[0-9.]+$ ]]; then
      slownc=$(echo "scale=2; $t5 / $t4" | bc)
      mismnc=$(psql -At -c "SELECT COUNT(*) FROM dc_assignments r FULL JOIN dnc_assignments x USING (doc_id) WHERE x.cid IS DISTINCT FROM r.cid")
      [[ "$t1" =~ ^[0-9.]+$ ]] && mismnc=$(( mismnc + $(psql -At -c "SELECT COUNT(*) FROM drv_assignments r FULL JOIN dc_assignments x USING (doc_id) WHERE x.cid IS DISTINCT FROM r.cid") ))
    fi
    if [[ "$t1" =~ ^[0-9.]+$ ]]; then
      clusters=$(psql -At -c "SELECT COUNT(*) FROM drv_clusters")
      entries=$(psql -At -c "SELECT COUNT(*) FROM drv_summed_centroids")
      if [[ "$t2" =~ ^[0-9.]+$ ]]; then
        mism=$(psql -At -c "SELECT COUNT(*) FROM drv_assignments r FULL JOIN dnoan_assignments x USING (doc_id) WHERE x.cid IS DISTINCT FROM r.cid")
        slow=$(echo "scale=2; $t2 / $t1" | bc)
      fi
      if [[ "$t3" =~ ^[0-9.]+$ ]]; then
        mism11=$(psql -At -c "SELECT COUNT(*) FROM drv_assignments r FULL JOIN d11_assignments x USING (doc_id) WHERE x.cid IS DISTINCT FROM r.cid")
        ratio11=$(echo "scale=2; $t3 / $t1" | bc)
      fi
    fi
    line="$SETTING,$N,$TH,$clusters,$entries,$t1,$t2,$slow,$mism,${pd% *},${pn% *},${pd#* },${pn#* },$auto,$t3,$ratio11,$mism11,${p11% *},${p11#* },$t4,$t5,$slownc,$mismnc,${pdc% *},${pnc% *},${pdc#* },${pnc#* },$autonc"
    echo "$line" >> "$OUT"; echo "$line"
  done
done
psql -c "DROP PROCEDURE hsql_spc_no_analyze" -c "DROP PROCEDURE hsql_spc_analyze_11" >/dev/null
echo DONE
