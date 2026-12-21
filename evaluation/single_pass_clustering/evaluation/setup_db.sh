#!/bin/bash
# Prepares an empty PostgreSQL database for the evaluation (e.g. on the remote
# server): installs HadathSQL and every driver
# variant (regenerating the ablation variants from sp_clustering.sql first) and the
# PL/Python UDF of the comparison (if plpython3u is available), sets random_page_cost
# = 1.1 for the database (SSD storage; see below), then records the machine and server configuration in machine.txt.
#
# Usage: setup_db.sh
# Connection: PGHOST, PGPORT, PGUSER, PGDATABASE (defaults as in run_point.sh:
# localhost 54329 test hadath); PSQL for the client path. The database must exist and
# must not contain HadathSQL yet (install.sql does not drop existing objects).
set -e
cd "$(dirname "$0")"
export PGHOST=${PGHOST:-localhost} PGPORT=${PGPORT:-54329} PGUSER=${PGUSER:-test} PGDATABASE=${PGDATABASE:-hadath}
APP_BIN=/Applications/Postgres.app/Contents/Versions/latest/bin
if [ -z "$PSQL" ]; then if [ -x "$APP_BIN/psql" ]; then PSQL=$APP_BIN/psql; else PSQL=$(command -v psql); fi; fi
# A full path: the wrapper function below is itself named psql.
[ -n "$PSQL" ] || { echo "psql not found; set PSQL or add it to the PATH" >&2; exit 1; }
psql() { $PSQL -X -q -v ON_ERROR_STOP=1 "$@"; }
REPO=$(cd ../../.. && pwd)

python3 make_ablation_variants.py
(cd "$REPO" && psql -f install.sql >/dev/null)
files=(); for f in driver_variant_*.sql; do files+=(-f "$f"); done
psql -c "SET client_min_messages = warning" "${files[@]}" >/dev/null
echo "installed: HadathSQL, $(ls driver_variant_*.sql | wc -l | tr -d ' ') driver variants"
# The PL/Python UDFs of the comparisons (PLPYTHON_UDF.md): need the plpython3u extension
# (PostgreSQL configured --with-python, or the package postgresql-plpython3-<version>)
# and a superuser; the TF-IDF one also needs scikit-learn and PyStemmer installed for
# the Python that PL/Python is linked against. Without them, the comparisons cannot
# run, but the ablation can.
for udf in udf_plpython_clustering.sql:hsql_spc_plpython udf_plpython_tfidf.sql:hsql_tfidf_plpython; do
  if psql -c "SET client_min_messages = warning" -f "${udf%%:*}" >/dev/null 2>"${TMPDIR:-/tmp}/plpy_err.$$"; then
    echo "installed: ${udf#*:} (PL/Python UDF)"
  else
    echo "WARNING: ${udf#*:} not installed (needs plpython3u and a superuser):" >&2
    cat "${TMPDIR:-/tmp}/plpy_err.$$" >&2
  fi
done
rm -f "${TMPDIR:-/tmp}/plpy_err.$$"
# Fails if PL/Python cannot load its compiled modules (e.g. math): see ABLATION.md,
# The server, on PYTHONHOME.
psql -c "DO \$\$ import math, sklearn, Stemmer \$\$ LANGUAGE plpython3u" >/dev/null 2>&1 \
  || echo "WARNING: PL/Python cannot import math, sklearn, or Stemmer" >&2

# The one change to PostgreSQL's default configuration: the database holds its data on
# an SSD, where a random page read costs little more than a sequential one, so the
# planner's random_page_cost is set to 1.1 instead of the default 4.0 (which models a
# spinning disk) for every session of the evaluation database. HadathSQL itself sets
# no planner parameter. measure_random_page_cost.sh measures what the setting is worth.
psql -c "ALTER DATABASE \"$PGDATABASE\" SET random_page_cost = 1.1"
echo "set: random_page_cost = 1.1 on database $PGDATABASE"

# Machine and server configuration, for the setup section of the paper. Home directory
# paths are written as ~ (the repository is public).
{
  echo "date: $(date '+%F %T %z')"
  echo "host: $(uname -srvmo)"
  if command -v lscpu >/dev/null; then lscpu | grep -E 'Model name|^CPU\(s\)|Thread|Core|Socket'
  else sysctl -n machdep.cpu.brand_string hw.ncpu 2>/dev/null; fi
  if [ -r /proc/meminfo ]; then grep MemTotal /proc/meminfo
  else echo "memory bytes: $(sysctl -n hw.memsize 2>/dev/null)"; fi
  command -v lsblk >/dev/null && echo "disk: $(lsblk -dno MODEL,SIZE "$(df --output=source . | tail -1 | sed 's/[0-9]*$//')" 2>/dev/null | xargs)"
  psql -At -c "SELECT version()"
  command -v pg_config >/dev/null && echo "configure: $(pg_config --configure)"
  echo "plpython3u: $(psql -At -c "SELECT extversion FROM pg_extension WHERE extname = 'plpython3u'"), $(psql -At -c "DO \$\$
import sys
try:
    import sklearn, Stemmer, numpy, scipy
    libs = ', scikit-learn %s, PyStemmer %s, NumPy %s, SciPy %s' % (sklearn.__version__, Stemmer.version(), numpy.__version__, scipy.__version__)
except ImportError:
    libs = ', scikit-learn not installed'
plpy.notice('Python ' + sys.version.split()[0] + libs)
\$\$ LANGUAGE plpython3u" 2>&1 | sed 's/.*NOTICE: *//')"
  psql -At -c "SELECT name || ' = ' || setting || COALESCE(' ' || unit, '') FROM pg_settings
               WHERE name IN ('shared_buffers','work_mem','effective_cache_size','maintenance_work_mem',
                              'random_page_cost','max_parallel_workers_per_gather','max_worker_processes','jit')
               ORDER BY name"
} | sed "s#$HOME/#~/#g; s#/home/[^/]*/#~/#g" > machine.txt
echo "wrote machine.txt"
