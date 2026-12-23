/*
################################################################################
TF-IDF Utilities (tf_idf.sql)
################################################################################
This script defines reusable PostgreSQL UDFs for:
  - tokenizing text into `(term, count)` pairs (`hsql_term_counts`)
  - building a full TF-IDF output table (`hsql_create_tf_idf_tbl`)

Text is preprocessed with PostgreSQL full-text search, `to_tsvector('english', ...)`,
which lowercases the text, removes English stop words, and stems the remaining words.
The output table created by `hsql_create_tf_idf_tbl` has the schema
  `(doc_id INTEGER, term TEXT, weight FLOAT)`.

Examples:
  -- Terms of one text: returns (fire, 2) and (downtown, 1)
  SELECT * FROM hsql_term_counts('Fires and a fire downtown');

  -- Build the table docs_tfidf from docs(doc_id, txt), replacing it if it exists
  SELECT hsql_create_tf_idf_tbl('docs', 'doc_id', 'txt', 'docs_tfidf', TRUE);
  SELECT * FROM docs_tfidf ORDER BY doc_id, weight DESC;
################################################################################
*/


/* ################################################################################
hsql_term_counts
--------------------------------------------------------------------------------
Converts one text value into its terms and the number of times each term occurs.
Uses PostgreSQL full-text tokenization (`to_tsvector`) with the English
configuration, so stop words are removed and the remaining words are stemmed.

Parameters:
  input - Document text to tokenize (NULL is treated as empty text), or
  tsv   - its terms, as returned by to_tsvector('english', input)

Returns: TABLE(term text, count integer)

Notes:
  - Output has one row per distinct term of `input`
  - Call it in FROM, for example with a lateral join:
      SELECT d.doc_id, t.term, t.count
      FROM docs AS d CROSS JOIN LATERAL hsql_term_counts(d.txt) AS t;
  - Marked `PARALLEL SAFE`; the text version is `STABLE` (to_tsvector depends on
    the text search configuration), the tsvector version `IMMUTABLE`
  - The terms are read from the tsvector with unnest(tsvector), which returns
    each lexeme with the array of its positions; the count of a term is the
    length of that array. (to_tsvector keeps at most 255 positions per lexeme,
    so a term that occurs more than 255 times in one text is counted as 255.)
################################################################################ */
CREATE OR REPLACE FUNCTION hsql_term_counts(
    tsv tsvector
)
RETURNS TABLE(term text, count integer)
AS $$
    SELECT
        lexeme AS term,
        array_length(positions, 1) AS count
    FROM unnest(tsv)
$$ LANGUAGE SQL IMMUTABLE PARALLEL SAFE;

CREATE OR REPLACE FUNCTION hsql_term_counts(
    input text
)
RETURNS TABLE(term text, count integer)
AS $$
    SELECT * FROM hsql_term_counts(to_tsvector('english', coalesce(input, '')))
$$ LANGUAGE SQL STABLE PARALLEL SAFE;


/* ################################################################################
hsql_create_tf_idf_tbl
--------------------------------------------------------------------------------
Builds a TF-IDF output table from a source document table.

Parameters:
  input_tbl             - Name of the source table, one row per document
  doc_id_col            - Name of the column with the unique document id (INTEGER)
  text_col              - Name of the column with the document text
  output_tbl            - Name of the table to create, `(doc_id, term, weight)`
  overwrite_output_tbl  - If TRUE, drop and recreate the output table when it
                          already exists; if FALSE (the default), raise an error
  unlogged              - If FALSE (the default), create a regular (logged) table.
                          If TRUE, create the output table as UNLOGGED: it is not
                          written to the write-ahead log, which makes building it
                          faster, but it is emptied after a crash and not
                          replicated to standby servers. The table holds derived
                          data that can be rebuilt from input_tbl.

Example:
  SELECT hsql_create_tf_idf_tbl('docs', 'doc_id', 'txt', 'docs_tfidf', TRUE);

Steps:
  1. Create the empty output table
  2. Count the documents (N, the constant total_docs of the query)
  3. Fill the table with one INSERT ... SELECT statement, whose CTEs are
       term_count_per_doc   (doc_id, term, term_count): each document's terms and
                            counts, from to_tsvector and hsql_term_counts
       total_terms_per_doc  (doc_id, total_terms): number of terms per document
       document_frequency   (term, df): number of documents containing each term
     and whose final SELECT joins them and computes the weights

Returns:
  void

Formula:
  weight = (term_count_in_doc / total_terms_in_doc) * LOG(total_docs / docs_with_term)
  LOG is the base-10 logarithm, computed in double precision (FLOAT): computing
  it in NUMERIC, as LOG(1.0 * total_docs / df) would, made the query several
  times slower, since it is evaluated once per (document, term) row.
  A term that occurs in every document gets weight 0.
################################################################################ */
CREATE OR REPLACE FUNCTION hsql_create_tf_idf_tbl(
    input_tbl text,
    doc_id_col text,
    text_col text,
    output_tbl text,
    overwrite_output_tbl boolean DEFAULT FALSE,
    unlogged boolean DEFAULT FALSE
)
RETURNS VOID AS $$
DECLARE
    output_tbl_exists boolean := FALSE;
    total_docs integer := 0;
BEGIN
    -- Check whether the output table already exists.
    EXECUTE format(
        'SELECT EXISTS(
            SELECT 1 FROM information_schema.tables WHERE table_name = %L)', output_tbl) INTO output_tbl_exists;

    IF output_tbl_exists THEN
        IF overwrite_output_tbl THEN
            RAISE NOTICE 'Output table % already exists. Dropping it.', output_tbl;
            EXECUTE format('DROP TABLE %I', output_tbl);
        ELSE
            RAISE EXCEPTION 'Output table % already exists. Use a different output table name or set overwrite_output_tbl=TRUE to overwrite the existing table.', output_tbl;
        END IF;
    END IF;

    -- Get corpus size (total_docs), used in the IDF calculation.
    EXECUTE format('SELECT COUNT(*) FROM %I', input_tbl) INTO total_docs;
    RAISE NOTICE 'Building TF-IDF table % from % documents of %', output_tbl, total_docs, input_tbl;

    EXECUTE format(
        'CREATE %s TABLE %I (doc_id INTEGER, term TEXT, weight FLOAT)',
        CASE WHEN unlogged THEN 'UNLOGGED' ELSE '' END,
        output_tbl
    );

    -- The number of documents N enters the query as a constant (total_docs).
    EXECUTE format(
        'INSERT INTO %I (doc_id, term, weight)
         WITH term_count_per_doc AS (
             SELECT d.%I AS doc_id, tc.term, tc.term_count
             FROM %I AS d
             CROSS JOIN LATERAL hsql_term_counts(
                 to_tsvector(''english'', coalesce(d.%I, '''')))
                 AS tc(term, term_count)
         ),
         total_terms_per_doc AS (
             SELECT doc_id, SUM(term_count) AS total_terms
             FROM term_count_per_doc
             GROUP BY doc_id
         ),
         document_frequency AS (
             SELECT term, COUNT(*) AS df
             FROM term_count_per_doc
             GROUP BY term
         )
         SELECT tcpd.doc_id, tcpd.term,
             (tcpd.term_count::FLOAT / tt.total_terms)
             * LOG(%s::FLOAT / df.df) AS weight
         FROM term_count_per_doc AS tcpd
         JOIN total_terms_per_doc AS tt
             ON tcpd.doc_id = tt.doc_id
         JOIN document_frequency AS df
             ON tcpd.term = df.term',
        output_tbl,
        doc_id_col,
        input_tbl,
        text_col,
        total_docs
    );
END;
$$ LANGUAGE plpgsql;
