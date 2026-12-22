#!/bin/bash
# What a failure leaves behind when the pass commits every COMMIT_EVERY documents
# (the driver, the procedure hsql_single_pass_clustering_tfidf in
# single_pass_clustering/sp_clustering.sql). The procedure is interrupted
# partway through, in two ways:
#   cancel     pg_cancel_backend (the statement fails, as with statement_timeout or a
#              user's cancel request; the session survives)
#   terminate  pg_terminate_backend (the session ends, as when a client disconnects or
#              an administrator ends it)
# as soon as 3 batches are committed (so, in the middle of the 4th), and the output
# tables are then checked:
#   committed   documents assigned, and whether that is a multiple of COMMIT_EVERY (only
#               whole batches survive)
#   prefix      whether they are the first documents in processing order (ts, doc_id)
#   same        documents whose cluster differs from an uninterrupted run of the function
#               (must be 0: the committed part is exactly what the full run computes)
#   counts      clusters whose doc_count differs from their number of assignments
#   centroids   centroid entries that differ from the sum of the TF-IDF weights of the
#               cluster's assigned documents (or are missing or extra)
#   norms       clusters whose sum_sq_norm differs from the sum of their squared weights
# All of the last four must be 0 for a consistent state.
#
# Usage: test_commit_failure.sh [setting n threshold]   (default: synthetic_tweets 12800 0.2)
cd "$(dirname "$0")"
export PGHOST=${PGHOST:-localhost} PGPORT=${PGPORT:-54329} PGUSER=${PGUSER:-test} PGDATABASE=${PGDATABASE:-hadath}
APP_BIN=/Applications/Postgres.app/Contents/Versions/latest/bin
if [ -z "$PSQL" ]; then if [ -x "$APP_BIN/psql" ]; then PSQL=$APP_BIN/psql; else PSQL=$(command -v psql); fi; fi
psql() { $PSQL -X -q -v ON_ERROR_STOP=1 "$@"; }
now() { perl -MTime::HiRes=time -e 'printf "%.3f", time'; }
COMMIT_EVERY=${COMMIT_EVERY:-1000}
SETTING=${1:-synthetic_tweets}; N=${2:-12800}; TH=${3:-0.2}

case $SETTING in
  synthetic_tweets) GEN="-v topic_words=8 -v vocab=12 -v bg_words=4 -v bg_vocab=2000" ;;
  synthetic_news)   GEN="-v topic_words=200 -v vocab=200 -v bg_words=200 -v bg_vocab=20000" ;;
esac
psql -v n="$N" -v topics=50 -v seed=0.42 $GEN -f gen_synthetic_data.sql >/dev/null 2>&1
psql -c "VACUUM ANALYZE sp_docs" -c "SET client_min_messages = warning" \
     -c "SELECT hsql_create_tf_idf_tbl('sp_docs','doc_id','txt','sp_tfidf',TRUE)" \
     -c "CREATE INDEX ON sp_tfidf (doc_id)" -c "ANALYZE sp_tfidf" >/dev/null

# Reference: the function (one transaction), uninterrupted.
t0=$(now)
psql -c "SET client_min_messages = warning" -c "SET random_page_cost = 1.1" \
     -c "SELECT hsql_single_pass_clustering_tfidf_atomic('sp_docs','doc_id','ts','sp_tfidf','drv',$TH,TRUE)" >/dev/null
full=$(echo "$(now) - $t0" | bc)
echo "reference: function, $SETTING $N threshold $TH, $(psql -At -c "SELECT COUNT(*) FROM drv_assignments") documents in $full s"

for how in cancel terminate; do
  app="hsql_commit_fail_$$"
  # No output tables from an earlier run: until the first commit, they would be visible.
  psql -c "SET client_min_messages = warning" -c "DROP TABLE IF EXISTS dcom_assignments, dcom_summed_centroids, dcom_clusters"
  PGAPPNAME=$app PGOPTIONS="-c client_min_messages=warning -c random_page_cost=1.1" \
    psql -c "CALL hsql_single_pass_clustering_tfidf('sp_docs','doc_id','ts','sp_tfidf','dcom',$TH,TRUE,$COMMIT_EVERY)" >/dev/null 2>"/tmp/commit_fail_$$.err" &
  cpid=$!
  # Interrupt in the middle of a batch: as soon as 3 batches are committed.
  until [ "$(psql -At -c "SELECT COUNT(*) FROM dcom_assignments" 2>/dev/null || echo 0)" -ge $((3 * COMMIT_EVERY)) ] \
        || ! kill -0 $cpid 2>/dev/null; do sleep 0.02; done
  sleep 0.1
  fn=$([ $how = cancel ] && echo pg_cancel_backend || echo pg_terminate_backend)
  psql -At -c "SELECT $fn(pid) FROM pg_stat_activity WHERE application_name = '$app'" >/dev/null
  wait $cpid
  err=$(head -1 "/tmp/commit_fail_$$.err"); rm -f "/tmp/commit_fail_$$.err"
  psql -At -F ' ' -c "
    WITH asg AS (SELECT a.doc_id, a.cid, d.ts FROM dcom_assignments a JOIN sp_docs d USING (doc_id)),
         ord AS (SELECT doc_id, row_number() OVER (ORDER BY ts, doc_id) AS rn FROM sp_docs),
         sums AS (SELECT a.cid, t.term, SUM(t.weight) AS w
                  FROM dcom_assignments a JOIN sp_tfidf t USING (doc_id) WHERE t.weight > 0
                  GROUP BY a.cid, t.term)
    SELECT 'committed=' || (SELECT COUNT(*) FROM asg)
        || ' whole_batches=' || ((SELECT COUNT(*) FROM asg) % $COMMIT_EVERY = 0)
        || ' prefix=' || ((SELECT COALESCE(MAX(rn), 0) FROM ord JOIN asg USING (doc_id)) = (SELECT COUNT(*) FROM asg))
        || ' same=' || (SELECT COUNT(*) FROM asg JOIN drv_assignments r USING (doc_id) WHERE r.cid <> asg.cid)
        || ' counts=' || (SELECT COUNT(*) FROM dcom_clusters c
                          WHERE c.doc_count <> (SELECT COUNT(*) FROM dcom_assignments a WHERE a.cid = c.cid))
        || ' centroids=' || (SELECT COUNT(*) FROM dcom_summed_centroids e FULL JOIN sums s USING (cid, term)
                             WHERE e.weight IS NULL OR s.w IS NULL OR abs(e.weight - s.w) > 1e-9)
        || ' norms=' || (SELECT COUNT(*) FROM dcom_clusters c
                         WHERE abs(c.sum_sq_norm - COALESCE((SELECT SUM(weight * weight) FROM dcom_summed_centroids e
                                                             WHERE e.cid = c.cid), 0)) > 1e-9 * GREATEST(1, c.sum_sq_norm))
        || ' empty_clusters=' || (SELECT COUNT(*) FROM dcom_clusters c WHERE c.doc_count = 0)" \
    | sed "s/^/$how: /"
  echo "$how: error reported to the caller: ${err:-none}"
done
