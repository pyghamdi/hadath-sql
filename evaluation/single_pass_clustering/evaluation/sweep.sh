#!/bin/bash
# Evaluation sweep: for each data setting, threshold, and size, run run_point.sh with
# the selected methods and append one CSV line per point to <PREFIX><setting>.csv.
# Within each (setting, threshold) series, a method whose run reaches the time limit
# (TIME_LIMIT; the run itself is not stopped unless TIMEOUT is set), is stopped by
# TIMEOUT, or fails is not run at larger sizes; a point during which the machine slept is measured again (up to
# twice); a sweep that is interrupted resumes where it stopped (points already in the
# CSV file are skipped), unless the code that defines a measurement changed since the
# file was written: then the file is started over (see FINGERPRINT below). The results sections of ABLATION.md and STANDARD_SQL_COMPARISON.md are
# regenerated after
# every point.
#
# Usage: sweep.sh [config]        (default config: ablation.conf)
# The config file sets the variables below; any of them can also be overridden from
# the environment, e.g.  METHODS=sum,sumidx PREFIX=results_test_ bash sweep.sh
#   METHODS      comma-separated method keys (see run_point.sh)
#   SETTINGS     data settings (synthetic_tweets, synthetic_news)
#   THRESHOLDS   similarity thresholds
#   SIZES_SYNTHETIC_TWEETS, SIZES_SYNTHETIC_NEWS   numbers of documents per setting
#   TIMEOUT      hard limit per SQL statement, in seconds (statement_timeout); 0: none,
#                every run completes
#   TIME_LIMIT   a method whose run takes TIME_LIMIT seconds or more (or reaches TIMEOUT,
#                or fails) is not run at larger sizes of the same setting and threshold;
#                default: TIMEOUT; 0: no method is dropped for its time
#   REPS, REP_MAX  repetitions per point (median reported) while a run takes < REP_MAX s
#   PREFIX       prefix of the result files
cd "$(dirname "$0")"
CONFIG=${1:-ablation.conf}
# Environment values take precedence over the config file (bash 3.2: no associative arrays).
VARS="METHODS SETTINGS THRESHOLDS SIZES_SYNTHETIC_TWEETS SIZES_SYNTHETIC_NEWS TIMEOUT TIME_LIMIT REPS REP_MAX PREFIX"
for v in $VARS; do [ -n "${!v+x}" ] && eval "ENV_$v=\"\${$v}\""; done
if [ -f "$CONFIG" ]; then source "$CONFIG"; else echo "config $CONFIG not found" >&2; exit 1; fi
for v in $VARS; do e="ENV_$v"; [ -n "${!e+x}" ] && printf -v "$v" '%s' "${!e}"; done
export REPS REP_MAX
TIME_LIMIT=${TIME_LIMIT:-$TIMEOUT}

# Keep macOS awake for the whole sweep (idle sleep; system sleep on AC power). Lid-close
# sleep on battery cannot be prevented, so run_point.sh also detects sleeps.
if command -v caffeinate >/dev/null && [ -z "$SWEEP_CAFFEINATED" ]; then
  SWEEP_CAFFEINATED=1 exec caffeinate -i -s bash "$0" "$@"
fi
export PGHOST=${PGHOST:-localhost} PGPORT=${PGPORT:-54329}
APP_BIN=/Applications/Postgres.app/Contents/Versions/latest/bin
if [ -z "$PG_ISREADY" ]; then if [ -x "$APP_BIN/pg_isready" ]; then PG_ISREADY=$APP_BIN/pg_isready; else PG_ISREADY=$(command -v pg_isready); fi; fi
if ! $PG_ISREADY -h "$PGHOST" -p "$PGPORT" >/dev/null 2>&1; then
  echo "PostgreSQL is not reachable at $PGHOST:$PGPORT; start it first (see ABLATION.md)." >&2
  exit 1
fi
# The PL/Python UDF is not installed with HadathSQL; check for it before starting.
if [[ ",$METHODS," == *",plpython,"* ]]; then
  if [ -z "$PSQL" ]; then if [ -x "$APP_BIN/psql" ]; then PSQL=$APP_BIN/psql; else PSQL=$(command -v psql); fi; fi
  if [ "$(PGUSER=${PGUSER:-test} PGDATABASE=${PGDATABASE:-hadath} $PSQL -X -At -c "SELECT to_regproc('hsql_spc_plpython') IS NOT NULL")" != t ]; then
    echo "hsql_spc_plpython is not installed (udf_plpython_clustering.sql; see PLPYTHON_UDF.md)." >&2
    exit 1
  fi
fi

HDR="setting,n,threshold,clusters,tfidf_s,d1_s,sum_s,sumidx_s,sumidxp_s,d2_s,driver_s,noidx_s,mean_s,noprep_s,noopt_s,cte-array_s,cte-standard_s,plpython_s,driver_mb,cte-standard_mb,plpython_mb,mismatches,load_start,load_end"
IFS=, read -r -a HDR_COLS <<< "$HDR"

# Stop (without recording anything) if the server is down; the sweep resumes from the
# next missing point once the server is started again and the sweep is rerun.
server_up() { $PG_ISREADY -h "$PGHOST" -p "$PGPORT" >/dev/null 2>&1; }
server_down_exit() {
  echo "$(date '+%F %T') PostgreSQL at $PGHOST:$PGPORT is down before $1; sweep stopped." \
       "Start the server and rerun the same command to resume." >&2
  exit 2
}

# Fingerprint of the code that defines a measurement: the HadathSQL driver, its
# ablation variants, the Standard SQL CTE, the TF-IDF stage, the data generator, and the
# runner. It is stored next to each results file (<file>.version). A results file whose
# fingerprint differs (or is missing) was measured with other code, so it is started
# over instead of resumed: its points are overwritten, never mixed with new ones.
REPO=$(cd ../../.. && pwd)
FINGERPRINT=$(cat "$REPO/single_pass_clustering/sp_clustering.sql" "$REPO/tf_idf/tf_idf.sql" \
                  driver_variant_hadathsql_*.sql prep_cte_standard.sql run_cte_standard.sql \
                  udf_plpython_clustering.sql \
                  gen_synthetic_data.sql run_point.sh | cksum | cut -d' ' -f1)

echo "sweep: methods=$METHODS settings=$SETTINGS thresholds=$THRESHOLDS timeout=${TIMEOUT}s time_limit=${TIME_LIMIT}s reps=$REPS prefix=$PREFIX"
for SETTING in $SETTINGS; do
  OUT=$PREFIX$SETTING.csv
  VERSION=${OUT%.csv}.version
  if [ -f "$OUT" ] && [ "$(cat "$VERSION" 2>/dev/null)" != "$FINGERPRINT" ]; then
    echo "$OUT was measured with other code (driver, variants, CTE, or runner); starting it over."
    rm -f "$OUT"
  fi
  echo "$FINGERPRINT" > "$VERSION"
  [ -f "$OUT" ] || echo "$HDR" > "$OUT"
  # A results file written with other columns cannot take lines in the current format.
  if [ "$(head -1 "$OUT")" != "$HDR" ]; then
    echo "$OUT has other columns than the current runner; use another PREFIX." >&2
    exit 1
  fi
  sizes_var="SIZES_$(echo "$SETTING" | tr a-z A-Z)"
  for TH in $THRESHOLDS; do
    methods=$METHODS
    for N in ${!sizes_var}; do
      if grep -q "^$SETTING,$N,$TH," "$OUT"; then
        line=$(grep "^$SETTING,$N,$TH," "$OUT" | tail -1)
      else
        server_up || server_down_exit "$SETTING,$N,$TH"
        for attempt in 1 2 3; do
          line=$(bash run_point.sh "$SETTING" "$N" "$TH" "$methods" "$TIMEOUT")
          [[ "$line" == *SLEPT* ]] || break
        done
        # Errors caused by the server stopping during the point are not results.
        if [[ "$line" == *ERROR* || -z "$line" ]] && ! server_up; then
          server_down_exit "the end of $SETTING,$N,$TH (point discarded)"
        fi
        echo "$line" >> "$OUT"
        python3 render_results.py
      fi
      echo "$line"
      # Drop from the rest of this series every method whose run reached the time limit,
      # was stopped by the timeout, or failed (e.g. out of memory).
      IFS=, read -r -a f <<< "$line"
      for m in ${methods//,/ }; do
        v=NA
        for i in "${!HDR_COLS[@]}"; do [ "${HDR_COLS[$i]}" = "${m}_s" ] && v=${f[$i]}; done
        if [ "$v" = TIMEOUT ] || [ "$v" = ERROR ] ||
           { [ "$TIME_LIMIT" != 0 ] && [[ "$v" =~ ^[0-9.]+$ ]] && (( $(echo "$v >= $TIME_LIMIT" | bc) )); }; then
          echo "  $m: $v at $N documents; not run at larger sizes (threshold $TH)"
          methods=$(echo ",$methods," | sed "s/,$m,/,/; s/^,//; s/,$//")
        fi
      done
      [ -z "$methods" ] && break
    done
  done
done
echo DONE
