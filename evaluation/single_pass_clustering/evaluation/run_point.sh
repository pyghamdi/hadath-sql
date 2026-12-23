#!/bin/bash
# One experiment point: generate the data, build TF-IDF once, then time the
# clustering of each method on the same TF-IDF table and check that every method's
# assignments equal those of the HadathSQL driver.
#
# Usage: run_point.sh <setting> <n> <threshold> <methods> [timeout_s]
#   setting: synthetic_tweets | synthetic_news (datasets of gen_synthetic_data.sql)
#   methods: comma-separated subset of
#            driver,noidx,mean,noprep,noopt,cte-standard
#     driver = HadathSQL driver, the procedure hsql_single_pass_clustering_tfidf
#              (sp_clustering.sql; commits every 1000 documents)
#     noidx  = HadathSQL driver without indexes (reads the unindexed copy)
#     mean   = HadathSQL driver without summed centroids (running means)
#     noprep = HadathSQL driver without prepared statements
#     noopt  = HadathSQL driver without all three (reads the unindexed copy)
#     cte-standard = Standard SQL CTE (input preparation included in its time)
#     plpython = single-pass clustering in one PL/Python UDF, hsql_spc_plpython
#                (udf_plpython_clustering.sql; evaluation only, see PLPYTHON_UDF.md)
# Prints one CSV line (the columns d1_s, sum_s, sumidx_s, sumidxp_s, d2_s, and cte-array_s
# belong to the drivers and the Array CTE of the preliminary runs, which were removed from the repository; they are
# kept, always NA, so that the results files keep one format):
#   setting,n,threshold,clusters,tfidf_s,d1_s,sum_s,sumidx_s,sumidxp_s,d2_s,driver_s,noidx_s,mean_s,noprep_s,noopt_s,cte-array_s,cte-standard_s,plpython_s,driver_mb,cte-standard_mb,plpython_mb,mismatches,load_start,load_end
# <method>_mb: peak private memory (RssAnon) of the server process that ran the
# method, in MB, sampled every 0.1 s over all its runs (Linux only; NA elsewhere). For
# plpython it includes the Python heap (centroids, term dictionary, assignments).
# mismatches: documents assigned to another cluster than by the reference (below), over
# all methods compared with it; NA if fewer than two methods completed.
# Each method is run REPS times (default 3) while its runs take less than REP_MAX
# seconds (default 60), and the median time is reported; slower runs are measured once.
# A method not run prints NA; one that exceeds the timeout prints TIMEOUT (timeout 0: no
# timeout, every run completes); one that fails prints ERROR (e.g. out of memory); one
# during which the machine slept prints SLEPT (its wall-clock time would include the sleep).
# Connection: PGHOST, PGPORT, PGUSER, PGDATABASE (defaults: localhost 54329 test hadath).
SETTING=$1; N=$2; TH=$3; METHODS=$4; TIMEOUT=${5:-300}   # TIMEOUT 0: no limit
cd "$(dirname "$0")"
export PGHOST=${PGHOST:-localhost} PGPORT=${PGPORT:-54329} PGUSER=${PGUSER:-test} PGDATABASE=${PGDATABASE:-hadath}
# Client: $PSQL if set, else Postgres.app's psql on macOS, else psql on the PATH.
APP_BIN=/Applications/Postgres.app/Contents/Versions/latest/bin
if [ -z "$PSQL" ]; then if [ -x "$APP_BIN/psql" ]; then PSQL=$APP_BIN/psql; else PSQL=$(command -v psql); fi; fi
# A full path: the wrapper function below is itself named psql.
[ -n "$PSQL" ] || { echo "psql not found; set PSQL or add it to the PATH" >&2; exit 1; }
psql() { $PSQL -X -q -v ON_ERROR_STOP=1 "$@"; }
now() { perl -MTime::HiRes=time -e 'printf "%.3f", time'; }
has() { [[ ",$METHODS," == *",$1,"* ]]; }
# 1-minute load average of the machine, recorded at the start and end of the point so
# that interference from other jobs on a shared machine can be seen afterwards.
loadavg() { if [ -r /proc/loadavg ]; then cut -d' ' -f1 /proc/loadavg; else sysctl -n vm.loadavg | awk '{print $2}'; fi; }
load_start=$(loadavg)
TMPD=$(mktemp -d); ERR=$TMPD/err
trap 'rm -rf "$TMPD"' EXIT
# slept_between <t0> <t1>: true if macOS logged a sleep between the two epoch times
# (`pmset -g log`; on other systems this check is skipped).
slept_between() {
  command -v pmset >/dev/null || return 1
  pmset -g log 2>/dev/null | python3 -c '
import sys, datetime
t0, t1 = float(sys.argv[1]), float(sys.argv[2])
for line in sys.stdin:
    if " Sleep " not in line or "Entering Sleep" not in line: continue
    try: ts = datetime.datetime.strptime(line[:25], "%Y-%m-%d %H:%M:%S %z").timestamp()
    except ValueError: continue
    if t0 - 1 <= ts <= t1 + 1: sys.exit(0)
sys.exit(1)' "$1" "$2"
}
# mem_sampler <application_name> <file>: finds the server process of the session with
# that application_name and, every 0.05 s, writes the peak of its private memory
# (RssAnon of /proc/<pid>/status, in kB) to <file>. Runs until killed. Linux only.
mem_sampler() {
  local app=$1 out=$2 pid="" k v rest peak=0
  while :; do
    [ -z "$pid" ] && pid=$(psql -At -c "SELECT pid FROM pg_stat_activity WHERE application_name = '$app' LIMIT 1" 2>/dev/null)
    if [ -n "$pid" ] && [ -r "/proc/$pid/status" ]; then
      # The process can exit between the test and the read: ignore that error.
      { while read -r k v rest; do
          if [ "$k" = RssAnon: ]; then
            if (( v > peak )); then peak=$v; echo "$peak" > "$out"; fi
            break
          fi
        done < "/proc/$pid/status"; } 2>/dev/null
    fi
    sleep 0.05
  done
}

# timed <psql args...>: runs psql under the statement timeout; prints seconds, TIMEOUT,
# SLEPT, or ERROR. If MEMF is set (and /proc exists), the peak private memory of the
# session's server process is sampled and the maximum over runs is kept in $MEMF (kB).
# With sampling, the session waits 0.3 s before the measured statements, so that the
# sampler has found its process when they start (even a run of a few milliseconds is
# then sampled), and 0.1 s after them; psql itself writes the start and end times
# around the measured statements, so these waits are not part of the time.
timed() {
  local t0 t1 res app="hsql_eval_$$_$RANDOM" spid="" pre=() post=() mark="$TMPD/mark"
  if [ -n "$MEMF" ] && [ -d /proc ]; then
    rm -f "$MEMF.run" "$mark.0" "$mark.1"; mem_sampler "$app" "$MEMF.run" & spid=$!
    local stamp="perl -MTime::HiRes=time -e 'printf \"%.3f\", time'"
    pre=(-c "SELECT pg_sleep(0.3)" -c "\\! $stamp > $mark.0")
    post=(-c "\\! $stamp > $mark.1" -c "SELECT pg_sleep(0.1)")
  fi
  t0=$(now)
  if PGAPPNAME=$app PGOPTIONS="-c statement_timeout=${TIMEOUT}s -c client_min_messages=warning" psql "${pre[@]}" "$@" "${post[@]}" >/dev/null 2>"$ERR"; then
    t1=$(now)
    # Only a sampled run writes the marks (those of an earlier run must not be read).
    [ ${#pre[@]} -gt 0 ] && [ -s "$mark.0" ] && [ -s "$mark.1" ] && { t0=$(cat "$mark.0"); t1=$(cat "$mark.1"); }
    if slept_between "$t0" "$t1"; then res=SLEPT; else res=$(echo "$t1 - $t0" | bc); fi
  elif grep -q "statement timeout" "$ERR"; then
    t1=$(now)
    if slept_between "$t0" "$t1"; then res=SLEPT; else res=TIMEOUT; fi
  else
    cat "$ERR" >&2; res=ERROR
  fi
  if [ -n "$spid" ]; then
    kill "$spid" 2>/dev/null; wait "$spid" 2>/dev/null
    local cur prev
    cur=$(cat "$MEMF.run" 2>/dev/null); prev=$(cat "$MEMF" 2>/dev/null)
    [ -n "$cur" ] && { [ -z "$prev" ] || (( cur > prev )); } && echo "$cur" > "$MEMF"
  fi
  echo "$res"
}
# mem_mb <file>: the peak kept in <file>, in MB (NA if none was sampled)
mem_mb() { if [ -s "$1" ]; then awk '{printf "%.1f", $1 / 1024}' "$1"; else echo NA; fi; }

REPS=${REPS:-3}; REP_MAX=${REP_MAX:-60}
# measure <psql args...>: median of up to REPS timed runs (stops repeating once a run
# takes REP_MAX seconds or more, or does not complete)
measure() {
  local times=() t
  for ((r = 1; r <= REPS; r++)); do
    t=$(timed "$@")
    if ! [[ "$t" =~ ^[0-9.]+$ ]]; then echo "$t"; return; fi
    times+=("$t")
    (( $(echo "$t >= $REP_MAX" | bc) )) && break
  done
  printf '%s\n' "${times[@]}" | sort -g | awk '{a[NR]=$1} END {print (NR%2 ? a[(NR+1)/2] : (a[NR/2]+a[NR/2+1])/2)}'
}

case $SETTING in
  synthetic_tweets) GEN="-v topic_words=8 -v vocab=12 -v bg_words=4 -v bg_vocab=2000" ;;
  synthetic_news)   GEN="-v topic_words=200 -v vocab=200 -v bg_words=200 -v bg_vocab=20000" ;;
  *) echo "unknown setting $SETTING" >&2; exit 1 ;;
esac

# Data (not timed).
psql -v n="$N" -v topics=50 -v seed=0.42 $GEN -f gen_synthetic_data.sql >/dev/null 2>&1
psql -c "VACUUM ANALYZE sp_docs" >/dev/null

# TF-IDF, built once and indexed on doc_id (timed separately, not part of any method).
tfidf=$(MEMF= timed -c "SELECT hsql_create_tf_idf_tbl('sp_docs','doc_id','txt','sp_tfidf',TRUE)" \
              -c "CREATE INDEX ON sp_tfidf (doc_id)" -c "ANALYZE sp_tfidf")
# Unindexed copy for the variants without indexes (not timed).
psql -c "DROP TABLE IF EXISTS sp_tfidf_noidx" -c "CREATE TABLE sp_tfidf_noidx AS SELECT * FROM sp_tfidf" \
     -c "ANALYZE sp_tfidf_noidx" >/dev/null

d1=NA; sum=NA; sumidx=NA; sumidxp=NA; d2=NA; driver=NA; noidx=NA; mean=NA; noprep=NA; noopt=NA; cte_array=NA; cte_standard=NA; plpython=NA
# The memory of the compared methods is sampled; that of the ablation variants is not.
has driver && driver=$(MEMF=$TMPD/driver measure -c "CALL hsql_single_pass_clustering_tfidf('sp_docs','doc_id','ts','sp_tfidf','drv',$TH,TRUE)")
has noidx && noidx=$(measure -c "CALL hsql_spc_hadathsql_noidx('sp_docs','doc_id','ts','sp_tfidf_noidx','dnoidx',$TH,TRUE)")
has mean && mean=$(measure -c "CALL hsql_spc_hadathsql_mean('sp_docs','doc_id','ts','sp_tfidf','dmean',$TH,TRUE)")
has noprep && noprep=$(measure -c "CALL hsql_spc_hadathsql_noprep('sp_docs','doc_id','ts','sp_tfidf','dnoprep',$TH,TRUE)")
has noopt && noopt=$(measure -c "CALL hsql_spc_hadathsql_noopt('sp_docs','doc_id','ts','sp_tfidf_noidx','dnoopt',$TH,TRUE)")
has cte-standard && cte_standard=$(MEMF=$TMPD/cte measure -v th="$TH" -f prep_cte_standard.sql -f run_cte_standard.sql)
has plpython && plpython=$(MEMF=$TMPD/plpython measure -c "SELECT hsql_spc_plpython('sp_docs','doc_id','ts','sp_tfidf','dplpy',$TH,TRUE)")
driver_mb=$(mem_mb "$TMPD/driver"); cte_mb=$(mem_mb "$TMPD/cte"); plpython_mb=$(mem_mb "$TMPD/plpython")

# Equivalence with a reference for every method that completed: the HadathSQL driver if it ran,
# otherwise the first of its ablation variants (without prepared statements, with mean
# centroids, without indexes, without all three) that ran, otherwise the PL/Python UDF.
num='^[0-9.]+$'
clusters=NA; mism=0; compared=0; ref=""
if [[ "$driver" =~ $num ]]; then ref=drv; elif [[ "$noprep" =~ $num ]]; then ref=dnoprep; elif [[ "$mean" =~ $num ]]; then ref=dmean; elif [[ "$noidx" =~ $num ]]; then ref=dnoidx; elif [[ "$noopt" =~ $num ]]; then ref=dnoopt; elif [[ "$plpython" =~ $num ]]; then ref=dplpy; fi
# Assignments table of a driver's output prefix.
asg() { echo "${1}_assignments"; }
if [ -n "$ref" ]; then
  clusters=$(psql -At -c "SELECT COUNT(DISTINCT cid) FROM $(asg $ref)")
  chk() { psql -At -c "SELECT COUNT(*) FROM $(asg $ref) r FULL JOIN $1 x ON x.$2 = r.doc_id WHERE x.cid IS DISTINCT FROM r.cid"; }
  # cmp <table> <doc id column>: adds its mismatches with the reference
  compare_ref() { local m; m=$(chk "$1" "$2"); mism=$((mism + m)); compared=$((compared + 1)); }
  [[ "$ref" != dnoidx && "$noidx" =~ $num ]] && compare_ref $(asg dnoidx) doc_id
  [[ "$ref" != dmean && "$mean" =~ $num ]] && compare_ref $(asg dmean) doc_id
  [[ "$ref" != dnoprep && "$noprep" =~ $num ]] && compare_ref $(asg dnoprep) doc_id
  [[ "$ref" != dnoopt && "$noopt" =~ $num ]] && compare_ref $(asg dnoopt) doc_id
  [[ "$cte_standard" =~ $num ]] && compare_ref cte_rows_out doc_id
  [[ "$ref" != dplpy && "$plpython" =~ $num ]] && compare_ref $(asg dplpy) doc_id
fi
[ "$compared" -eq 0 ] && mism=NA
echo "$SETTING,$N,$TH,$clusters,$tfidf,$d1,$sum,$sumidx,$sumidxp,$d2,$driver,$noidx,$mean,$noprep,$noopt,$cte_array,$cte_standard,$plpython,$driver_mb,$cte_mb,$plpython_mb,$mism,$load_start,$(loadavg)"
