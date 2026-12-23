/*
################################################################################
TF-IDF stage in one PL/Python UDF with scikit-learn (udf_plpython_tfidf.sql)
################################################################################
Evaluation only; not part of HadathSQL (install.sql does not load it). See
PLPYTHON_UDF.md in this folder.

hsql_tfidf_plpython(input_tbl, doc_id_col, text_col, output_tbl,
                    overwrite_output_tbl, unlogged)

Same parameters, output table (doc_id INTEGER, term TEXT, weight FLOAT), rows, and
weights as hsql_create_tf_idf_tbl (tf_idf/tf_idf.sql), but computed in Python inside
the database server process, with scikit-learn, the standard Python library for
TF-IDF. The UDF talks to the database only to move the data:

  read      one query, SELECT doc_id, text FROM input_tbl, read through a cursor in
            batches of FETCH_ROWS rows; each text is tokenized as soon as it is read;
  tokenize  the counterpart of to_tsvector('english', ...): lowercase, split on
            non-alphanumeric characters, drop PostgreSQL's English stop words (the
            server's own tsearch_data/english.stop), stem with the Snowball English
            stemmer (PyStemmer, the algorithm of PostgreSQL's english_stem). On the
            synthetic datasets this yields exactly the terms and counts of
            to_tsvector; on real text it differs for tokens that PostgreSQL's parser
            treats specially (URLs, e-mail addresses, hyphenated words, decimals);
  weights   scikit-learn's CountVectorizer builds the sparse document x term count
            matrix; the weights are computed from it with HadathSQL's formula,
            (count / total terms of the document) * log10(N / df), with N the number
            of rows of input_tbl, so that both produce the same table. (scikit-learn's
            TfidfVectorizer has a different formula: smoothed natural-log IDF and
            unit-length rows.) Every (document, term) pair is kept, also those with
            weight 0 (a term in every document), as in HadathSQL;
  write     CREATE [UNLOGGED] TABLE output_tbl, filled with INSERT ... SELECT FROM
            unnest(arrays) in batches of WRITE_ROWS rows.

State in memory during the call (in the backend process, outside work_mem and
shared_buffers): the token lists of all documents, scikit-learn's vocabulary and
count matrix, and the output arrays; it grows with the total number of terms of
the input.

Cancellation: PostgreSQL checks statement_timeout and query cancel only when the
UDF calls back into the database (each fetch of FETCH_ROWS rows and each write
batch); the tokenizing of a batch and the whole weights step run uninterrupted.

Requires the plpython3u extension (an untrusted language, so a superuser creates
the function), and scikit-learn and PyStemmer installed for the Python that
PostgreSQL's PL/Python is linked against.
################################################################################
*/
CREATE EXTENSION IF NOT EXISTS plpython3u;

CREATE OR REPLACE FUNCTION hsql_tfidf_plpython(
    input_tbl text,
    doc_id_col text,
    text_col text,
    output_tbl text,
    overwrite_output_tbl boolean DEFAULT FALSE,
    unlogged boolean DEFAULT FALSE
)
RETURNS VOID AS $$
import os
import re
import numpy as np
import Stemmer
from sklearn.feature_extraction.text import CountVectorizer

FETCH_ROWS = 10000      # rows per fetch from the input cursor
WRITE_ROWS = 100000     # rows per INSERT of the output

q = plpy.quote_ident

if plpy.execute("SELECT to_regclass(%s) IS NOT NULL AS found"
                % plpy.quote_literal(q(output_tbl)))[0]["found"]:
    if overwrite_output_tbl:
        plpy.execute("DROP TABLE %s" % q(output_tbl))
    else:
        plpy.error("Output table %s already exists. Use a different output table name "
                   "or set overwrite_output_tbl=TRUE." % output_tbl)

# ---- tokenizer: the counterpart of to_tsvector('english', ...) --------------
sharedir = plpy.execute("SELECT setting FROM pg_config WHERE name = 'SHAREDIR'")[0]["setting"]
with open(os.path.join(sharedir, "tsearch_data", "english.stop")) as f:
    stop = set(f.read().split())
stem = Stemmer.Stemmer("english").stemWord
split = re.compile(r"[^0-9a-z]+").split

def tokens(text):
    return [stem(w) for w in split((text or "").lower()) if w and w not in stop]

# ---- read and tokenize: one query, streamed in batches ----------------------
doc_ids, token_lists = [], []
cursor = plpy.cursor("SELECT {did} AS doc_id, {txt} AS txt FROM {inp}".format(
    did=q(doc_id_col), txt=q(text_col), inp=q(input_tbl)))
while True:
    rows = cursor.fetch(FETCH_ROWS)
    if not rows:
        break
    for r in rows:
        doc_ids.append(r["doc_id"])
        token_lists.append(tokens(r["txt"]))
cursor.close()
n_docs = len(doc_ids)

# ---- weights: scikit-learn counts, HadathSQL's formula -----------------------
out_doc, out_term, out_w = [], [], []
if n_docs:
    vectorizer = CountVectorizer(analyzer=lambda t: t)
    counts = vectorizer.fit_transform(token_lists).tocoo()   # documents x terms
    del token_lists
    terms = vectorizer.get_feature_names_out()
    row, col = counts.row, counts.col
    cnt = counts.data.astype(np.float64)
    total = np.bincount(row, weights=cnt, minlength=n_docs)  # terms per document
    df = np.bincount(col, minlength=len(terms))              # documents per term
    weight = cnt / total[row] * np.log10(n_docs / df[col])
    ids = np.asarray(doc_ids)
    out_doc = ids[row].tolist()
    out_term = terms[col].tolist()
    out_w = weight.tolist()

# ---- write: bulk inserts from arrays ----------------------------------------
plpy.execute("CREATE %s TABLE %s (doc_id INTEGER, term TEXT, weight FLOAT)"
             % ("UNLOGGED" if unlogged else "", q(output_tbl)))
plan = plpy.prepare("INSERT INTO %s (doc_id, term, weight) "
                    "SELECT * FROM unnest($1::int[], $2::text[], $3::float8[])" % q(output_tbl),
                    ["int[]", "text[]", "float8[]"])
for start in range(0, len(out_doc), WRITE_ROWS):
    end = start + WRITE_ROWS
    plpy.execute(plan, [out_doc[start:end], out_term[start:end], out_w[start:end]])

plpy.notice("TF-IDF (PL/Python, scikit-learn) complete: %d documents, %d rows"
            % (n_docs, len(out_doc)))
$$ LANGUAGE plpython3u;
