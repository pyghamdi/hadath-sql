"""TF-IDF stage: HadathSQL (hsql_create_tf_idf_tbl) against two baselines that compute
the same table inside the database: the same weights in standard SQL only
(tfidf_standard.sql) and in a PL/Python UDF with scikit-learn (udf_plpython_tfidf.sql).
See STANDARD_SQL_COMPARISON.md, "TF-IDF stage".

For each dataset and size: generate sp_docs with gen_synthetic_data.sql (same
settings and seed as run_point.sh), then time

  hadath    SELECT hsql_create_tf_idf_tbl('sp_docs', 'doc_id', 'txt', 'tfidf_sql', true, false)
  standard  psql -f tfidf_standard.sql   (creates tfidf_std)
  plpython  SELECT hsql_tfidf_plpython('sp_docs', 'doc_id', 'txt', 'tfidf_ply', true, false)

All three create a regular (logged) table, since standard SQL has no UNLOGGED tables,
and run with the server's configuration (by default up to 2 parallel workers per
query, chosen by the planner; the PL/Python UDF runs in one process). After the
runs, each baseline's table is compared with HadathSQL's: they must have the same
(doc_id, term) pairs and the same weights (up to 1e-9); the number of differing rows
is recorded as "<method>_mismatches", the largest difference as "<method>_max_abs_diff".

Memory: while a method runs, the private resident memory (RssAnon in
/proc/<pid>/status) of its backend process is sampled every 0.1 s, and the peak over
its runs is recorded as "<method>_mb" (Linux only; NA elsewhere). For the PL/Python
UDF it includes the Python state (token lists, scikit-learn's vocabulary and count
matrix), which is outside work_mem and shared_buffers. Parallel workers are separate
processes and are not included.

The stop-word table std_stopwords(word) is loaded from PostgreSQL's own English list
(<sharedir>/tsearch_data/english.stop, located with pg_config; --stopwords overrides).

Each method is run up to --reps times (median reported) while a run takes less than
--rep-max seconds; slower runs are measured once. A run is stopped after --timeout
seconds, and a method that reaches it is not run at larger sizes of the same dataset
(its time is then "timeout"). The PL/Python UDF can be stopped only when it calls
back into the database (reading a batch of documents or writing a batch of rows), so
it may overrun the timeout by the length of its weights step.

  python3 run_tfidf_comparison.py --timeout 3600
  python3 run_tfidf_comparison.py --settings synthetic_tweets --sizes 100 200 --reps 1
  uv run --no-project --with psycopg2-binary python run_tfidf_comparison.py --timeout 3600

Appends one line per size to results_tfidf_comparison_<setting>.csv and skips sizes
already in it, so an interrupted sweep resumes where it stopped.
Connection: PGHOST, PGPORT, PGUSER, PGDATABASE (defaults as in run_point.sh:
localhost 54329 test hadath). The database must have HadathSQL and
hsql_tfidf_plpython installed (setup_db.sh). Requires psycopg2.
"""
import argparse
import csv
import os
import statistics
import subprocess
import threading
import time
from pathlib import Path

import psycopg2

HERE = Path(__file__).resolve().parent
for k, v in dict(PGHOST="localhost", PGPORT="54329", PGUSER="test", PGDATABASE="hadath").items():
    os.environ.setdefault(k, v)

GEN = {
    "synthetic_tweets": dict(topic_words=8, vocab=12, bg_words=4, bg_vocab=2000),
    "synthetic_news": dict(topic_words=200, vocab=200, bg_words=200, bg_vocab=20000),
}
SIZES = {   # the doubling sequence of the clustering evaluation (driver_vs_plpython.conf)
    "synthetic_tweets": [100 * 2 ** i for i in range(15)],  # 100 .. 1,638,400
    "synthetic_news": [25 * 2 ** i for i in range(15)],     # 25 .. 409,600
}
METHODS = {
    "hadath": ("tfidf_sql", "SELECT hsql_create_tf_idf_tbl('sp_docs', 'doc_id', 'txt', 'tfidf_sql', true, false)"),
    "standard": ("tfidf_std", (HERE / "tfidf_standard.sql").read_text()),
    "plpython": ("tfidf_ply", "SELECT hsql_tfidf_plpython('sp_docs', 'doc_id', 'txt', 'tfidf_ply', true, false)"),
}
BASELINES = ["standard", "plpython"]
HDR = (["setting", "n", "rows"] + [f"{m}_s" for m in METHODS] + [f"{m}_ratio" for m in BASELINES]
       + [f"{m}_mb" for m in METHODS]
       + [f"{m}_{c}" for m in BASELINES for c in ("rows", "mismatches", "max_abs_diff")]
       + ["load_start", "load_end"])


def loadavg():
    try:
        return f"{os.getloadavg()[0]:.2f}"
    except OSError:
        return "NA"


def psql(*args):
    subprocess.run(["psql", "-X", "-q", "-v", "ON_ERROR_STOP=1", *args],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, cwd=HERE)


def generate(setting, n):
    gen = [x for k, v in GEN[setting].items() for x in ("-v", f"{k}={v}")]
    psql("-v", f"n={n}", "-v", "topics=50", "-v", "seed=0.42", *gen, "-f", "gen_synthetic_data.sql")
    psql("-c", "VACUUM ANALYZE sp_docs")


def load_stopwords(path):
    words = sorted({w.strip() for w in Path(path).read_text().splitlines() if w.strip()})
    with psycopg2.connect("") as conn, conn.cursor() as cur:
        cur.execute("DROP TABLE IF EXISTS std_stopwords")
        cur.execute("CREATE TABLE std_stopwords (word VARCHAR(64) PRIMARY KEY)")
        cur.executemany("INSERT INTO std_stopwords VALUES (%s)", [(w,) for w in words])
    print(f"loaded {len(words)} stop words from {path}")


def stopword_file():
    share = subprocess.run(["pg_config", "--sharedir"], capture_output=True, text=True,
                           check=True).stdout.strip()
    return Path(share) / "tsearch_data" / "english.stop"


class MemSampler(threading.Thread):
    """Peak RssAnon (MB) of process pid, sampled every 0.1 s; None if not available."""

    def __init__(self, pid):
        super().__init__(daemon=True)
        self.path, self.peak, self.stop = Path(f"/proc/{pid}/status"), None, threading.Event()

    def run(self):
        while not self.stop.is_set():
            try:
                for line in self.path.read_text().splitlines():
                    if line.startswith("RssAnon:"):
                        kb = int(line.split()[1])
                        self.peak = max(self.peak or 0, kb)
            except OSError:
                return
            self.stop.wait(0.1)

    def finish(self):
        self.stop.set()
        self.join()
        return None if self.peak is None else self.peak / 1024


def run_once(sql, timeout):
    """(seconds, peak MB) for one run of sql; seconds is None if it reaches the timeout."""
    conn = psycopg2.connect("", options=f"-c statement_timeout={timeout}s -c client_min_messages=warning")
    conn.autocommit = True
    sampler = MemSampler(conn.get_backend_pid())
    sampler.start()
    try:
        with conn.cursor() as cur:
            t = time.perf_counter()
            try:
                cur.execute(sql)
            except psycopg2.errors.QueryCanceled:
                return None, sampler.finish()
            return time.perf_counter() - t, sampler.finish()
    finally:
        sampler.stop.set()
        conn.close()


def timed(sql, reps, rep_max, timeout):
    """(median seconds or None at the timeout, peak MB over the runs or None)."""
    times, peak = [], None
    for _ in range(reps):
        s, mb = run_once(sql, timeout)
        if mb is not None:
            peak = max(peak or 0, mb)
        if s is None:
            return None, peak
        times.append(s)
        if s >= rep_max:
            break
    return statistics.median(times), peak


def count(table):
    with psycopg2.connect("") as conn, conn.cursor() as cur:
        cur.execute(f"SELECT COUNT(*) FROM {table}")
        return cur.fetchone()[0]


def compare(table):
    """(rows of table, rows differing from HadathSQL's table, largest weight difference)."""
    rows = count(table)
    with psycopg2.connect("") as conn, conn.cursor() as cur:
        cur.execute(f"""
            SELECT COUNT(*) FILTER (WHERE h.weight IS NULL OR s.weight IS NULL
                                    OR abs(h.weight - s.weight) > 1e-9),
                   COALESCE(MAX(abs(h.weight - s.weight)), 0)
            FROM tfidf_sql AS h FULL JOIN {table} AS s USING (doc_id, term)""")
        mismatches, max_diff = cur.fetchone()
    return rows, mismatches, f"{max_diff:.2e}"


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--settings", nargs="+", default=list(GEN), choices=list(GEN))
    ap.add_argument("--sizes", nargs="+", type=int)
    ap.add_argument("--reps", type=int, default=3)
    ap.add_argument("--rep-max", type=float, default=60)
    ap.add_argument("--timeout", type=int, default=3600)
    ap.add_argument("--stopwords", help="stop-word file (default: PostgreSQL's english.stop)")
    ap.add_argument("--prefix", default="results_tfidf_comparison_")
    args = ap.parse_args()

    load_stopwords(args.stopwords or stopword_file())
    for setting in args.settings:
        out = HERE / f"{args.prefix}{setting}.csv"
        done = set()
        if out.exists():
            with out.open() as f:
                done = {int(r["n"]) for r in csv.DictReader(f)}
        else:
            with out.open("w", newline="") as f:
                csv.writer(f).writerow(HDR)
        stopped = set()
        for n in args.sizes or SIZES[setting]:
            if n in done:
                continue
            if stopped == set(METHODS):
                break
            start = loadavg()
            generate(setting, n)
            times, mem = {}, {}
            for m, (_, sql) in METHODS.items():
                if m in stopped:
                    times[m] = mem[m] = None
                    continue
                times[m], mem[m] = timed(sql, args.reps, args.rep_max, args.timeout)
                if times[m] is None:
                    stopped.add(m)
            fmt = lambda s: "timeout" if s is None else f"{s:.3f}"
            rows = count("tfidf_sql") if times["hadath"] is not None else "NA"
            row = [setting, n, rows] + [fmt(times[m]) for m in METHODS]
            row += [f"{times[m] / times['hadath']:.1f}" if times[m] and times["hadath"] else "NA"
                    for m in BASELINES]
            row += ["NA" if mem[m] is None else f"{mem[m]:.0f}" for m in METHODS]
            for m in BASELINES:
                row += (list(compare(METHODS[m][0])) if times[m] is not None and times["hadath"] is not None
                        else ["NA"] * 3)
            row += [start, loadavg()]
            with out.open("a", newline="") as f:
                csv.writer(f).writerow(row)
            print(*row, sep=",", flush=True)


if __name__ == "__main__":
    main()
