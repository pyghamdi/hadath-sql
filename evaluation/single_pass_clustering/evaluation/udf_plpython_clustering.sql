/*
################################################################################
Single-pass clustering in one PL/Python UDF (udf_plpython_clustering.sql)
################################################################################
Evaluation only; not part of HadathSQL (install.sql does not load it). See
PLPYTHON_UDF.md in this folder.

hsql_spc_plpython(input_tbl, doc_id_col, ts_col, tfidf_tbl, output_tbl,
                  threshold, overwrite_output)

Same parameters (without commit_every), output tables, and clusters as the HadathSQL
driver hsql_single_pass_clustering_tfidf (single_pass_clustering/sp_clustering.sql), but
the clustering runs in Python inside the database server process, with no SQL
statement per document. The UDF talks to the database only to move the data:

  read    one query, SELECT d.doc_id, t.term, t.weight FROM input_tbl d LEFT JOIN
          tfidf_tbl t ... ORDER BY d.ts, d.doc_id, read through a cursor in batches
          of FETCH_ROWS rows; the rows of a document are contiguous, so each
          document is clustered as soon as its rows have been read and the input is
          never held in memory as a whole;
  cluster pure Python on dictionaries (below); no database call;
  write   the three output tables, created by
          hsql_create_tbls_for_single_pass_clustering (the driver's schema, keys,
          and indexes), filled with INSERT ... SELECT FROM unnest(arrays) in
          batches of WRITE_ROWS rows.

The clustering follows the driver rule by rule:
  - documents in timestamp order, ties by doc_id; a document without TF-IDF rows has
    an empty vector;
  - candidates: the clusters whose centroid shares a term with the document (a
    dictionary from each term to those clusters, the counterpart of the driver's
    term index); a document that shares no term with any cluster starts a new one;
  - the threshold must be in (0, 1], as in the driver;
  - similarity: dot / (||doc|| * sqrt(sum_sq_norm)), 0 when either norm is 0;
  - the highest similarity wins, ties to the newest cluster (highest cid); the
    document joins it if the similarity reaches the threshold (>=), otherwise it
    starts a new cluster;
  - centroids are summed; adding a document adds its positive weights and updates
    sum_sq_norm by sum(w * (2 * old + w)) (Equation 3 of the paper);
  - the summed centroids and sum_sq_norm are written as the driver leaves them.

State in memory during the call (in the backend process, outside work_mem and
shared_buffers): one dictionary per cluster {term: summed weight}, the term ->
clusters dictionary, and the assignments; it grows with the total number of
centroid entries plus the number of documents, not with the TF-IDF table.

Cancellation: PostgreSQL checks statement_timeout and query cancel only when the
UDF calls back into the database (each fetch of FETCH_ROWS rows and each write
batch); between two fetches the Python code runs uninterrupted.

Requires the plpython3u extension (CREATE EXTENSION plpython3u; an untrusted
language, so a superuser creates the function) and HadathSQL (for
hsql_create_tbls_for_single_pass_clustering).
################################################################################
*/
CREATE EXTENSION IF NOT EXISTS plpython3u;

CREATE OR REPLACE FUNCTION hsql_spc_plpython(
    input_tbl text,
    doc_id_col text,
    ts_col text,
    tfidf_tbl text,
    output_tbl text,
    threshold float DEFAULT 0.7,
    overwrite_output boolean DEFAULT FALSE
)
RETURNS VOID AS $$
import math

FETCH_ROWS = 10000      # rows per fetch from the input cursor
WRITE_ROWS = 100000     # rows per INSERT of the output

if threshold is None or not 0.0 < threshold <= 1.0:
    plpy.error("threshold must be in (0, 1], not %s" % threshold)

q = plpy.quote_ident
clusters_tbl = output_tbl + "_clusters"
centroid_tbl = output_tbl + "_summed_centroids"
assignments_tbl = output_tbl + "_assignments"

if plpy.execute("SELECT to_regclass(%s) IS NULL AS missing" % plpy.quote_literal(q(tfidf_tbl)))[0]["missing"]:
    plpy.error("TF-IDF table %s does not exist; build it with hsql_create_tf_idf_tbl." % tfidf_tbl)

plan = plpy.prepare("SELECT hsql_create_tbls_for_single_pass_clustering($1, $2, $3, $4)",
                    ["text", "text", "text", "boolean"])
plpy.execute(plan, [clusters_tbl, centroid_tbl, assignments_tbl, overwrite_output])

# ---- clustering state (pure Python) ----------------------------------------
centroids = []      # centroids[cid - 1]: {term: summed weight}
sum_sq = []         # sum_sq[cid - 1]: squared norm of the summed centroid
sizes = []          # sizes[cid - 1]: number of documents
term_index = {}     # term -> list of the cids whose centroid contains the term
asg_doc = []        # assignments, in processing order
asg_cid = []

def add(doc_id, doc):
    """Clusters one document; doc is a list of (term, weight)."""
    best_cid = None
    if centroids:
        doc_norm = math.sqrt(sum(w * w for _, w in doc))
        dots = {}
        for term, w in doc:
            for cid in term_index.get(term, ()):
                dots[cid] = dots.get(cid, 0.0) + w * centroids[cid - 1][term]
        best_sim = -math.inf
        for cid, prod in dots.items():
            denom = doc_norm * math.sqrt(sum_sq[cid - 1])
            sim = prod / denom if denom != 0.0 else 0.0
            if sim > best_sim or (sim == best_sim and cid > best_cid):
                best_cid, best_sim = cid, sim
        if not best_sim >= threshold:
            best_cid = None
    if best_cid is None:                       # new, empty cluster
        centroids.append({})
        sum_sq.append(0.0)
        sizes.append(0)
        best_cid = len(centroids)
    centroid = centroids[best_cid - 1]
    delta = 0.0
    for term, w in doc:
        if w > 0.0:
            old = centroid.get(term)
            if old is None:
                centroid[term] = w
                term_index.setdefault(term, []).append(best_cid)
                delta += w * w
            else:
                centroid[term] = old + w
                delta += w * (2.0 * old + w)
    sum_sq[best_cid - 1] += delta
    sizes[best_cid - 1] += 1
    asg_doc.append(doc_id)
    asg_cid.append(best_cid)

# ---- read: one ordered query, streamed in batches ---------------------------
cursor = plpy.cursor(
    "SELECT d.{did} AS doc_id, t.term, t.weight "
    "FROM {inp} d LEFT JOIN {tf} t ON t.doc_id = d.{did} "
    "ORDER BY d.{ts}, d.{did}".format(did=q(doc_id_col), inp=q(input_tbl),
                                      tf=q(tfidf_tbl), ts=q(ts_col)))
cur_doc, cur_vec = None, []
while True:
    rows = cursor.fetch(FETCH_ROWS)
    if not rows:
        break
    for r in rows:
        d = r["doc_id"]
        if d != cur_doc:
            if cur_doc is not None:
                add(cur_doc, cur_vec)
            cur_doc, cur_vec = d, []
        if r["term"] is not None:
            cur_vec.append((r["term"], r["weight"]))
if cur_doc is not None:
    add(cur_doc, cur_vec)
cursor.close()

# ---- write: bulk inserts from arrays ----------------------------------------
def insert(table, columns, types, cols):
    plan = plpy.prepare(
        "INSERT INTO {t} ({c}) SELECT * FROM unnest({a})".format(
            t=q(table), c=", ".join(columns),
            a=", ".join("$%d::%s" % (i + 1, ty) for i, ty in enumerate(types))),
        types)
    n = len(cols[0])
    for start in range(0, n, WRITE_ROWS):
        plpy.execute(plan, [c[start:start + WRITE_ROWS] for c in cols])

k = len(centroids)
insert(clusters_tbl, ["cid", "doc_count", "sum_sq_norm"], ["int[]", "int[]", "float8[]"],
       [list(range(1, k + 1)), sizes, sum_sq])
# The cids were given explicitly; move the SERIAL sequence past them, as the
# driver's inserts leave it.
if k:
    plpy.execute("SELECT setval(pg_get_serial_sequence(%s, 'cid'), %d)"
                 % (plpy.quote_literal(q(clusters_tbl)), k))
c_cid, c_term, c_w = [], [], []
for i, c in enumerate(centroids):
    c_cid.extend([i + 1] * len(c))
    c_term.extend(c.keys())
    c_w.extend(c.values())
insert(centroid_tbl, ["cid", "term", "weight"], ["int[]", "text[]", "float8[]"],
       [c_cid, c_term, c_w])
insert(assignments_tbl, ["doc_id", "cid"], ["int[]", "int[]"], [asg_doc, asg_cid])

plpy.notice("Single-pass clustering (PL/Python) complete: %d documents, %d clusters"
            % (len(asg_doc), k))
$$ LANGUAGE plpython3u;
