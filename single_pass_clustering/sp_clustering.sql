/*
################################################################################
Single-pass clustering with built-in TF-IDF (sp_clustering.sql)
################################################################################
Implements the classic single-pass / leader clustering algorithm. TF-IDF
weights are materialized automatically via `hsql_create_tf_idf_tbl` (from
`tf_idf/tf_idf.sql`) into `<output_tbl>_tfidf` before clustering runs.

Algorithm (one pass over documents, ordered by `ts_col`):
  1. The first document becomes cluster 1; its TF-IDF vector is the centroid.
  2. For each subsequent document d:
       a. Compute cosine similarity between d and every existing centroid.
       b. Let (c*, sim*) be the best (centroid, similarity) pair.
       c. If sim* >= threshold: assign d to c* and update c*'s centroid, the
          sum (equivalently, the mean) of the TF-IDF vectors of the documents in c*.
       d. Otherwise: open a new cluster seeded with d's TF-IDF vector.

Each centroid is stored as the SUM of its documents' vectors rather than their
mean. The cosine similarity does not depend on the length of a vector, so the
sum gives the same similarities, and hence the same clusters, as the mean, but
adding a document changes only the entries of the document's own terms, instead
of every entry of the centroid. The summed centroids are the driver's working
state and are left as they are at the end of the pass, in
`<output_tbl>_summed_centroids`; nothing is lost by not dividing them: the mean
centroid of a cluster is its sum divided by doc_count, and ranking the terms of a
cluster by their summed weight gives the same order as ranking them by their mean
weight (e.g. to list the top terms of an event).

This module avoids PostgreSQL composite types entirely; all vectors are stored
as normal rows so they can be indexed and queried with plain SQL.

Output tables (all created by `hsql_create_tbls_for_single_pass_clustering`);
`output_tbl` is the prefix of their names:
  <output_tbl>_clusters                 (cid SERIAL PK, doc_count INT,
                                         sum_sq_norm FLOAT)
  <output_tbl>_summed_centroids         (cid FK, term, weight = summed weight,
                                         PK(cid, term), index on (term, cid))
  <output_tbl>_assignments              (doc_id PK, cid FK)

Public routines:
  hsql_create_tbls_for_single_pass_clustering(clusters_tbl, centroid_tbl,
                                              assignments_tbl, overwrite_tbl)
      (the driver passes <output_tbl>_clusters, <output_tbl>_summed_centroids,
      and <output_tbl>_assignments)

  The driver (procedures, run with CALL; commit during the pass):
  hsql_single_pass_clustering(input_tbl, doc_id_col, text_col, ts_col,
                              output_tbl, threshold, overwrite_output,
                              commit_every)
      Builds the TF-IDF table, then clusters (calls the procedure below).
  hsql_single_pass_clustering_tfidf(input_tbl, doc_id_col, ts_col, tfidf_tbl,
                                    output_tbl, threshold, overwrite_output,
                                    commit_every)
      Clusters using an existing TF-IDF table, e.g. to re-cluster with another
      threshold without rebuilding TF-IDF.

  The alternative (functions, run with SELECT; the whole pass is one transaction):
  hsql_single_pass_clustering_atomic(input_tbl, doc_id_col, text_col, ts_col,
                                     output_tbl, threshold, overwrite_output)
  hsql_single_pass_clustering_tfidf_atomic(input_tbl, doc_id_col, ts_col,
                                           tfidf_tbl, output_tbl, threshold,
                                           overwrite_output)
      The same as the two procedures, without commit_every.

Procedure or function
---------------------
Both compute the same clusters with the same code (the functions call the
procedures with commit_every => 0) and write them to the same three output
tables, with the same columns and contents. They differ only in how the pass is
split into transactions:

  Procedure (the driver)                 Function (..._atomic)
  CALL hsql_single_pass_clustering(...)  SELECT hsql_single_pass_clustering_atomic(...)
  Commits after every commit_every       Runs the whole pass in the caller's
  documents (default 1000).              transaction.

Use the procedure, unless one of the cases below applies. Why it is faster: each
time a document is added to a cluster, the entries of its terms in the centroid
table are updated, and PostgreSQL keeps the previous version of every updated row
until no running transaction can see it. Within one transaction that is never the
case before the pass ends, so the centroid table and its indexes fill with old
versions that every later lookup passes over. After a commit, the old versions
can be removed (page pruning, index scans, autovacuum) while the pass goes on.
This matters where centroid entries are updated many times, i.e. at low
thresholds (few, large clusters): measured on 51,200 synthetic tweets at
threshold 0.2, the procedure took 62 s and the function 595 s. At high thresholds
(most documents start their own cluster, so entries are inserted and rarely
updated) both take the same time. The overhead of the commits themselves is
negligible.

What the procedure gives up, and when to use the function instead:
  - All or nothing. If the function fails or is cancelled, its transaction is
    rolled back and nothing of the pass remains (the output tables of an earlier
    run, if overwrite_output was TRUE, are back as they were). If the procedure
    fails, the batches it has committed remain: the output tables hold the
    clusters of the first k * commit_every documents (a consistent state: the
    clusters, centroids, and assignments of exactly those documents). The pass is
    not resumed from there; run it again with overwrite_output => TRUE.
  - Isolation. Other sessions see the output tables grow during the pass; with
    the function they see the tables only once the pass has committed.
  - Where it can be called. A procedure that commits must be called with CALL as
    a statement of its own, outside an explicit transaction: not inside
    BEGIN ... COMMIT, not from a function or a SELECT, and not from a client
    that wraps statements in a transaction (psql with AUTOCOMMIT off; Python's
    psycopg unless autocommit is on). Otherwise its first COMMIT fails with
    "invalid transaction termination". Use the function to cluster as one step
    of a larger transaction, or from code that can only call functions. (The
    procedure with commit_every => 0 never commits and can be called anywhere a
    CALL is allowed.)

Both raise an exception if the output tables already exist and
overwrite_output is FALSE, including the partial tables left by a failed
procedure run.

Dependencies:
  - `hsql_table_exists_any_schema(text)` from `util/table_utils.sql`
  - `hsql_create_tf_idf_tbl` from `tf_idf/tf_idf.sql`
################################################################################
*/


/* ##############################################################################
hsql_create_tbls_for_single_pass_clustering
--------------------------------------------------------------------------------
Creates (or recreates) the three tables used by single-pass clustering:

  <clusters_tbl>        Cluster registry.
                        Columns: cid SERIAL PRIMARY KEY, doc_count INTEGER,
                                 sum_sq_norm FLOAT (squared norm of the summed
                                 centroid, kept up to date during clustering).
  <centroid_tbl>        Summed cluster centroids in long form.
                        Columns: cid -> clusters_tbl(cid) ON DELETE CASCADE,
                                 term TEXT, weight FLOAT (sum of the term's
                                 weights over the documents of the cluster),
                                 PRIMARY KEY (cid, term).
                        Index on (term, cid), so that the clusters that share a
                        term with a document are found without a scan. weight is
                        left out of the index so that updating a weight does not
                        update the index (it can be a HOT update).
  <assignments_tbl>     Document-to-cluster assignments.
                        Columns: doc_id INTEGER PRIMARY KEY,
                                 cid -> clusters_tbl(cid) ON DELETE CASCADE.

Parameters:
  clusters_tbl       - Name of the cluster registry table to create.
  centroid_tbl     - Name of the centroid table to create.
  assignments_tbl  - Name of the assignments table to create.
  overwrite_tbl    - If TRUE and ANY of the three target tables already exists,
                     drop all three (CASCADE) and recreate them. If FALSE and
                     any of them exists, raise an exception.

Returns: void

Notes:
  - Existence is checked for all three tables, not just `clusters_tbl`, so
    orphan sibling tables left from a previous run cannot survive an
    `overwrite_tbl=TRUE` rebuild.
############################################################################## */
-- Its first parameter was formerly named output_tbl, and CREATE OR REPLACE cannot
-- rename a parameter, so an earlier version is dropped first.
DROP FUNCTION IF EXISTS hsql_create_tbls_for_single_pass_clustering(text, text, text, boolean);
CREATE OR REPLACE FUNCTION hsql_create_tbls_for_single_pass_clustering(
    clusters_tbl text,
    centroid_tbl text,
    assignments_tbl text,
    overwrite_tbl boolean DEFAULT FALSE
)
RETURNS VOID AS $$
DECLARE
    any_exists boolean := hsql_table_exists_any_schema(clusters_tbl)
                       OR hsql_table_exists_any_schema(centroid_tbl)
                       OR hsql_table_exists_any_schema(assignments_tbl);
BEGIN
    IF any_exists AND NOT overwrite_tbl THEN
        RAISE EXCEPTION
            'One of %, %, % already exists. Set overwrite_tbl=TRUE to overwrite.',
            clusters_tbl, centroid_tbl, assignments_tbl;
    ELSIF any_exists AND overwrite_tbl THEN
        EXECUTE format('DROP TABLE IF EXISTS %I, %I, %I CASCADE', clusters_tbl, centroid_tbl, assignments_tbl);
    END IF;

    -- Cluster registry: one row per cluster, with a running document count and the
    -- squared norm of the summed centroid (kept up to date during clustering).
    EXECUTE format(
        'CREATE TABLE IF NOT EXISTS %I (
            cid SERIAL PRIMARY KEY,
            doc_count integer NOT NULL DEFAULT 0,
            sum_sq_norm float NOT NULL DEFAULT 0.0
        )',
        clusters_tbl
    );

    -- Centroid table: long-format (cid, term, weight); one row per term per cluster;
    -- weight is the sum of the term's weights over the documents of the cluster.
    EXECUTE format(
        'CREATE TABLE IF NOT EXISTS %I (
            cid integer NOT NULL REFERENCES %I(cid) ON DELETE CASCADE,
            term text NOT NULL,
            weight float NOT NULL,
            PRIMARY KEY (cid, term)
        )',
        centroid_tbl,
        clusters_tbl
    );

    -- Term index: finds the clusters that share a term with a document.
    EXECUTE format('CREATE INDEX ON %I (term, cid)', centroid_tbl);

    -- Document-to-cluster assignments (each doc belongs to exactly one cluster).
    EXECUTE format(
        'CREATE TABLE IF NOT EXISTS %I (
            doc_id integer PRIMARY KEY,
            cid integer NOT NULL REFERENCES %I(cid) ON DELETE CASCADE
        )',
        assignments_tbl,
        clusters_tbl
    );
END;
$$ LANGUAGE plpgsql;


/* ##############################################################################
hsql_single_pass_clustering_tfidf (procedure: the driver)
--------------------------------------------------------------------------------
Runs single-pass clustering over the documents in `input_tbl`, using the TF-IDF
weights already stored in `tfidf_tbl` (as built by `hsql_create_tf_idf_tbl`).
Documents are processed in the order given by `ts_col` (typically a timestamp),
ties broken by `doc_id_col`.
Each document is either assigned to the most similar existing cluster (when
cosine similarity >= threshold) or used to seed a new cluster.

Parameters:
  input_tbl         - Source document table (drives iteration order). Must
                      contain `doc_id_col` and `ts_col` columns.
  doc_id_col        - Column in `input_tbl` holding the document id (INTEGER).
  ts_col            - Column in `input_tbl` used to ORDER BY when iterating.
  tfidf_tbl         - Existing TF-IDF table (doc_id, term, weight). If it has no
                      index on doc_id, one is created (and the table analyzed).
  output_tbl        - Prefix of the names of the output tables (see below).
  threshold         - Minimum cosine similarity in (0, 1] required to attach a
                      document to an existing cluster instead of opening a new
                      one; 0 is rejected, since it would put every document in
                      the first cluster. Default 0.7.
  overwrite_output  - If TRUE, drop and recreate the output tables when they
                      already exist; otherwise raise. Default FALSE.
  commit_every      - Commit after every commit_every documents (and once before
                      the first document, after the output tables are created).
                      Default 1000. 0: never commit, so that the whole pass is
                      one transaction (this is how
                      hsql_single_pass_clustering_tfidf_atomic runs it). See
                      "Procedure or function" at the top of this file.

Side effects (tables created / populated):
  <output_tbl>_clusters              Cluster registry (cid, doc_count, sum_sq_norm).
  <output_tbl>_summed_centroids      Per-cluster summed term weights.
  <output_tbl>_assignments           doc_id -> cid mapping.

Cosine similarity:
                          sum_t  a_t * b_t
        sim(a, b) = ------------------------------
                    sqrt(sum_t a_t^2) * sqrt(sum_t b_t^2)
  where a is the TF-IDF vector of the current document (a row set from
  `tfidf_tbl` filtered by doc_id) and b is the centroid vector of a candidate
  cluster (a row set from `<output_tbl>_summed_centroids` filtered by cid). When either
  norm is 0 the similarity is treated as 0.

Centroid update (centroids are stored as sums):
        sum(term) += doc_weight(term)          for each term of the document
        ||sum||^2 += sum_t doc_w(t) * (2 * old_sum(t) + doc_w(t))
  Only the document's terms are touched, and the squared norm is updated from
  them alone. Since sim(a, sum) = sim(a, sum / n), clustering with sums gives
  the same clusters as clustering with means (up to floating-point rounding).
  The sums are left as they are at the end: the mean centroid is
  weight / doc_count, and its norm is sqrt(sum_sq_norm) / doc_count.
  Terms with a weight of 0 never enter a centroid. (A TF-IDF weight is 0 only
  for a term that occurs in every document.)

Example:
  -- Cluster docs(doc_id, txt, ts) in timestamp order with threshold 0.5
  CALL hsql_single_pass_clustering('docs', 'doc_id', 'txt', 'ts',
                                   'doc_clusters', 0.5, TRUE);

  -- The same as one transaction (the function)
  SELECT hsql_single_pass_clustering_atomic('docs', 'doc_id', 'txt', 'ts',
                                            'doc_clusters', 0.5, TRUE);

  -- Clusters and their sizes
  SELECT cid, doc_count FROM doc_clusters_clusters ORDER BY doc_count DESC;

  -- Cluster of each document
  SELECT doc_id, cid FROM doc_clusters_assignments;

  A runnable example is in demo.sql in this directory.

Notes:
  - All dynamic SQL is formatted and prepared once before the main loop. Each
    document then runs two prepared statements (three if it starts a cluster):
    `best_cluster_query`, which reads the document's vector through the index on
    `tfidf_tbl(doc_id)`, finds the clusters that share a term with it
    through the term index of the centroid table, and reads their norms from
    `<output_tbl>_clusters`; and `add_document_query`, which adds the document to a
    cluster. Neither scans a whole table, and both touch only the entries of the
    document's terms.
  - The statistics of the cluster and centroid tables are refreshed (ANALYZE)
    after 16, 32, 64, ... documents, so that the plans of the prepared statements
    follow the growth of these tables, which start empty.
  - Prepared statements belong to the session, not to a transaction, so they
    survive the commits. The loop over the documents is a cursor, which PL/pgSQL
    keeps open across the commits.
  - Tie-breaks between equally similar clusters go to the largest `cid`,
    i.e. the most recently created cluster
    (`ORDER BY sim DESC, b_norm.cid DESC`), keeping results deterministic.
  - `tfidf_tbl` is only read during clustering; it is not modified (apart from
    the index on doc_id, created if missing).
  - The similarity check tolerates a NULL `max_similarity` (no clusters yet, no
    cluster sharing a term with the document, or all-zero norms) by treating it
    as 0, matching the cosine-formula note above.
############################################################################## */
-- Earlier versions were functions with these names and without commit_every; a call
-- with seven arguments would be ambiguous while they exist, so they are dropped.
DROP FUNCTION IF EXISTS hsql_single_pass_clustering_tfidf(text, text, text, text, text, float, boolean);
DROP FUNCTION IF EXISTS hsql_single_pass_clustering(text, text, text, text, text, float, boolean);
CREATE OR REPLACE PROCEDURE hsql_single_pass_clustering_tfidf(
    input_tbl text,
    doc_id_col text,
    ts_col text,
    tfidf_tbl text,
    output_tbl text,
    threshold float DEFAULT 0.7,
    overwrite_output boolean DEFAULT FALSE,
    commit_every integer DEFAULT 1000
)
AS $$
DECLARE
    -- Dynamic SQL statements; formatted once, then prepared (PREPARE) once, so
    -- that each document executes them without parsing or planning them again.
    retrieve_documents_query text;  -- Iterates doc ids from input_tbl in ts_col order.
    best_cluster_query text;        -- Returns (cid, similarity) of the closest cluster.
    new_cluster_query text;         -- INSERT an empty cluster row, RETURNING cid.
    add_document_query text;        -- Adds a document to a cluster (sums, norm, count,
                                    -- assignment) in one statement.

    -- Derived table names.
    clusters_tbl text := output_tbl || '_clusters';
    centroid_tbl text := output_tbl || '_summed_centroids';
    assignments_tbl text := output_tbl || '_assignments';

    -- Loop state.
    doc_id integer;                 -- Current document id from input_tbl.
    doc_count integer := 0;         -- Number of documents processed so far.
    assigned_cluster_id integer;    -- cid the current document ended up in.
    most_similar_cluster_id integer;-- Best-matching cluster for the current document.
    max_similarity float;           -- Similarity to most_similar_cluster_id.
    final_cluster_count integer;    -- Number of clusters at completion (for the final NOTICE).
    stmt_name text;                 -- Name of a leftover prepared statement to deallocate.
    next_analyze integer := 16;     -- Document count at which statistics are next refreshed.
BEGIN
    IF commit_every IS NULL OR commit_every < 0 THEN
        RAISE EXCEPTION 'commit_every must be 0 (never commit) or positive, not %', commit_every;
    END IF;
    -- A threshold of 0 would put every document in the first cluster, since no
    -- cosine similarity of non-negative weights is below 0.
    IF threshold IS NULL OR threshold <= 0 OR threshold > 1 THEN
        RAISE EXCEPTION 'threshold must be in (0, 1], not %', threshold;
    END IF;

    -- Prepared statements live for the whole session; drop any left behind by an
    -- earlier call that failed before it could deallocate them.
    FOR stmt_name IN
        SELECT name FROM pg_prepared_statements WHERE name LIKE 'hsql\_spc\_%'
    LOOP
        EXECUTE format('DEALLOCATE %I', stmt_name);
    END LOOP;

    IF to_regclass(format('%I', tfidf_tbl)) IS NULL THEN
        RAISE EXCEPTION 'TF-IDF table % does not exist; build it with hsql_create_tf_idf_tbl.',
            tfidf_tbl;
    END IF;
    -- Each iteration reads one document's vector; make sure an index on doc_id
    -- exists so that the read is not a scan.
    IF NOT EXISTS (
        SELECT 1
        FROM pg_index i
        JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = i.indkey[0]
        WHERE i.indrelid = to_regclass(format('%I', tfidf_tbl))
          AND a.attname = 'doc_id'
    ) THEN
        RAISE NOTICE 'Indexing %(doc_id)...', tfidf_tbl;
        EXECUTE format('CREATE INDEX ON %I (doc_id)', tfidf_tbl);
        EXECUTE format('ANALYZE %I', tfidf_tbl);
    END IF;

    RAISE NOTICE 'Creating output tables %, %, %...', clusters_tbl, centroid_tbl, assignments_tbl;
    PERFORM hsql_create_tbls_for_single_pass_clustering(clusters_tbl, centroid_tbl, assignments_tbl, overwrite_output);

    -- Drive the main loop: stream document ids in the requested chronological order;
    -- documents with the same timestamp are taken in doc_id order, so the order, and
    -- hence the clusters, are deterministic.
    retrieve_documents_query := format(
        'SELECT %I FROM %I ORDER BY %I, %I',
        doc_id_col, input_tbl, ts_col, doc_id_col
    );

    -- Pick the best-matching cluster for the document whose id is bound to $1.
    --   a       = tfidf_tbl rows for the current document (doc vector).
    --   dot_val = a . b_c for the clusters c that share a term with the document,
    --             found through the term index of centroid_tbl; every other
    --             cluster has similarity 0.
    --   norms   = ||b_c|| = sqrt(sum_sq_norm) read from clusters_tbl, where it is
    --             kept up to date, instead of being recomputed from centroid_tbl.
    --   sim     = cosine similarity using the standard dot/norm formula above.
    -- The query returns (cid, sim) of the single best cluster (LIMIT 1), with
    -- ties broken by larger cid (most recently created cluster) for determinism.
    -- When the document shares no term with any cluster, the query returns no row
    -- and the document opens a new cluster; with threshold > 0 that is what scoring
    -- every cluster (all at similarity 0) would also do.
    best_cluster_query := format(
        'WITH a AS (                       -- document vector
             SELECT term, weight
             FROM %I
             WHERE doc_id = $1
         ),
         a_norm AS (                       -- ||a||
             SELECT SQRT(COALESCE(SUM(weight * weight), 0.0)) AS norm
             FROM a
         ),
         dot_val AS (                      -- a . b_c per cluster c sharing a term
             SELECT b.cid, SUM(a.weight * b.weight) AS prod
             FROM a
             JOIN %I b ON a.term = b.term
             GROUP BY b.cid
         )
         SELECT c.cid,
                COALESCE(
                    c.prod / NULLIF(a_norm.norm * SQRT(r.sum_sq_norm), 0.0),
                    0.0
                ) AS sim
         FROM dot_val c
         JOIN %I r ON r.cid = c.cid
         CROSS JOIN a_norm
         ORDER BY sim DESC, c.cid DESC
         LIMIT 1',
        tfidf_tbl,
        centroid_tbl,
        clusters_tbl
    );

    -- Create an empty cluster (doc_count 0, sum_sq_norm 0); the document that seeds
    -- it is then added with add_document_query, like any other document.
    new_cluster_query := format(
        'INSERT INTO %I DEFAULT VALUES RETURNING cid',
        clusters_tbl
    );

    -- Add the document with id $2 to cluster $1, in one statement:
    --   doc      = the document's positive TF-IDF weights (zero weights never enter
    --              a centroid).
    --   delta    = the change of the squared norm of the summed centroid,
    --              sum_t w_t * (2 * s_t + w_t), where s_t is the current sum of term t
    --              (0 if absent). All parts of the statement see the same snapshot,
    --              so delta reads the sums from before the upsert.
    --   upserted = add each weight to the centroid sum of its term (insert the term
    --              if the centroid lacks it); entries of other terms are untouched.
    --   assigned = record the assignment.
    --   UPDATE   = increment doc_count and add delta to sum_sq_norm.
    add_document_query := format(
        'WITH doc AS (
             SELECT term, weight
             FROM %I
             WHERE doc_id = $2
               AND weight > 0.0
         ),
         delta AS (
             SELECT COALESCE(SUM(d.weight * (2.0 * COALESCE(c.weight, 0.0) + d.weight)), 0.0)
                    AS sq
             FROM doc d
             LEFT JOIN %I c ON c.cid = $1 AND c.term = d.term
         ),
         upserted AS (
             INSERT INTO %I AS ct (cid, term, weight)
             SELECT $1, term, weight FROM doc
             ON CONFLICT (cid, term) DO UPDATE
             SET weight = ct.weight + EXCLUDED.weight
         ),
         assigned AS (
             INSERT INTO %I (doc_id, cid) VALUES ($2, $1)
         )
         UPDATE %I
         SET doc_count = doc_count + 1,
             sum_sq_norm = sum_sq_norm + (SELECT sq FROM delta)
         WHERE cid = $1',
        tfidf_tbl,
        centroid_tbl,
        centroid_tbl,
        assignments_tbl,
        clusters_tbl
    );

    -- Prepare every per-document statement once. Inside the loop, each one is run
    -- with EXECUTE <name>(<integer arguments>), so the server reuses its parse tree
    -- and, after a few executions, its plan.
    EXECUTE format('PREPARE hsql_spc_best(integer) AS %s', best_cluster_query);
    EXECUTE format('PREPARE hsql_spc_new_cluster AS %s', new_cluster_query);
    EXECUTE format('PREPARE hsql_spc_add_document(integer, integer) AS %s', add_document_query);

    -- Commit the (empty) output tables before the first document. Besides starting
    -- the first batch, this fails at once, before any clustering work, when the
    -- procedure is called where it cannot commit (inside an explicit transaction or
    -- from a function), instead of after the first commit_every documents.
    IF commit_every > 0 THEN
        COMMIT;
    END IF;

    RAISE NOTICE '########################################################';
    RAISE NOTICE 'Starting standard SQL single-pass clustering...';
    RAISE NOTICE '########################################################';

    -- All arguments are integers, so formatting them into the EXECUTE command
    -- with %s cannot inject SQL.
    FOR doc_id IN EXECUTE retrieve_documents_query
    LOOP
        most_similar_cluster_id := NULL;
        max_similarity := NULL;
        IF doc_count > 0 THEN
            -- Find the best cluster for this document.
            EXECUTE format('EXECUTE hsql_spc_best(%s)', doc_id)
            INTO most_similar_cluster_id, max_similarity;
        END IF;

        -- NULL: no cluster yet, no cluster shares a term with the document, or
        -- all-zero norms; COALESCE treats it as similarity 0.
        IF most_similar_cluster_id IS NOT NULL
           AND COALESCE(max_similarity, 0.0) >= threshold THEN
            -- Attach to the most similar cluster.
            assigned_cluster_id := most_similar_cluster_id;
        ELSE
            -- First document, or below threshold: open a new cluster.
            EXECUTE 'EXECUTE hsql_spc_new_cluster' INTO assigned_cluster_id;
        END IF;

        EXECUTE format('EXECUTE hsql_spc_add_document(%s, %s)', assigned_cluster_id, doc_id);
        doc_count := doc_count + 1;

        -- The cluster and centroid tables grow from empty during the pass. When the pass
        -- is one transaction (commit_every = 0), autovacuum neither sees their rows nor
        -- learns of the change until the pass ends; when it commits, autovacuum visits
        -- each table at most once a minute (autovacuum_naptime) and analyzes it only
        -- after enough changes, so at the start of the pass, while the tables grow
        -- fastest relative to their size, it lags behind. ANALYZE runs inside the
        -- transaction. Without it, the planner keeps planning for (nearly) empty tables
        -- and, once the centroid table is large, chooses (and the prepared statements
        -- keep) a plan that scans the whole centroid table for every document instead
        -- of using the term index. Refreshing the statistics each time the number of
        -- documents doubles costs only about log2(N) ANALYZE runs, and each one
        -- invalidates the cached plans, so the prepared statements are planned again
        -- with the current sizes.
        IF doc_count >= next_analyze THEN
            EXECUTE format('ANALYZE %I, %I', clusters_tbl, centroid_tbl);
            next_analyze := next_analyze * 2;
        END IF;

        -- End the batch: from here on, the old versions of the centroid entries the
        -- batch updated can be removed, and the batch survives a later failure.
        IF commit_every > 0 AND doc_count % commit_every = 0 THEN
            COMMIT;
        END IF;
    END LOOP;

    -- Release the prepared statements.
    FOR stmt_name IN
        SELECT name FROM pg_prepared_statements WHERE name LIKE 'hsql\_spc\_%'
    LOOP
        EXECUTE format('DEALLOCATE %I', stmt_name);
    END LOOP;

    EXECUTE format('SELECT COUNT(*) FROM %I', clusters_tbl) INTO final_cluster_count;
    RAISE NOTICE 'Completed. Documents processed: %, clusters created: %', doc_count, final_cluster_count;
END;
$$ LANGUAGE plpgsql;


/* ##############################################################################
hsql_single_pass_clustering (procedure: the driver)
--------------------------------------------------------------------------------
Builds the TF-IDF weights of the documents in `input_tbl` into
`<output_tbl>_tfidf` with `hsql_create_tf_idf_tbl`, indexes them on doc_id, and
then clusters the documents with the procedure
`hsql_single_pass_clustering_tfidf`.

Parameters:
  input_tbl         - Source document table. Must contain `doc_id_col`,
                      `text_col`, and `ts_col` columns.
  doc_id_col        - Column in `input_tbl` holding the document id (INTEGER).
  text_col          - Column in `input_tbl` holding document text for TF-IDF.
  ts_col            - Column in `input_tbl` used to ORDER BY when iterating.
  output_tbl        - Prefix of the names of the output tables.
  threshold         - Similarity threshold (see hsql_single_pass_clustering_tfidf).
                      Default 0.7.
  overwrite_output  - If TRUE, drop and recreate the output tables (including
                      `<output_tbl>_tfidf`) when they already exist; otherwise
                      raise. Default FALSE.
  commit_every      - Commit after every commit_every documents (see
                      hsql_single_pass_clustering_tfidf). Default 1000. The TF-IDF
                      table is committed before the first document.

Side effects: `<output_tbl>_tfidf` (doc_id, term, weight), plus the output tables
of hsql_single_pass_clustering_tfidf.

Example:
  -- Cluster docs(doc_id, txt, ts) in timestamp order with threshold 0.5
  CALL hsql_single_pass_clustering('docs', 'doc_id', 'txt', 'ts',
                                   'doc_clusters', 0.5, TRUE);

  -- Re-cluster with another threshold, reusing the TF-IDF table
  CALL hsql_single_pass_clustering_tfidf('docs', 'doc_id', 'ts', 'doc_clusters_tfidf',
                                         'doc_clusters_07', 0.7, TRUE);
############################################################################## */
CREATE OR REPLACE PROCEDURE hsql_single_pass_clustering(
    input_tbl text,
    doc_id_col text,
    text_col text,
    ts_col text,
    output_tbl text,
    threshold float DEFAULT 0.7,
    overwrite_output boolean DEFAULT FALSE,
    commit_every integer DEFAULT 1000
)
AS $$
DECLARE
    tfidf_tbl text := output_tbl || '_tfidf';
BEGIN
    RAISE NOTICE 'Building TF-IDF table %...', tfidf_tbl;
    PERFORM hsql_create_tf_idf_tbl(input_tbl, doc_id_col, text_col, tfidf_tbl, overwrite_output);
    EXECUTE format('CREATE INDEX ON %I (doc_id)', tfidf_tbl);
    EXECUTE format('ANALYZE %I', tfidf_tbl);

    CALL hsql_single_pass_clustering_tfidf(
        input_tbl, doc_id_col, ts_col, tfidf_tbl, output_tbl, threshold, overwrite_output,
        commit_every
    );
END;
$$ LANGUAGE plpgsql;


/* ##############################################################################
hsql_single_pass_clustering_tfidf_atomic (function: the alternative)
hsql_single_pass_clustering_atomic       (function: the alternative)
--------------------------------------------------------------------------------
The two procedures above as functions: the same parameters without
commit_every, the same output tables and contents, but the whole pass runs in
the caller's transaction (they call the procedures with commit_every => 0). Use
them to cluster as one step of a larger transaction, from a client or code that
can only call functions, or when a failed pass must leave nothing behind. They
are slower than the procedures where centroid entries are updated many times
(low thresholds), because no old row version can be removed before the
transaction ends. See "Procedure or function" at the top of this file.

Returns: void

Example:
  BEGIN;
  SELECT hsql_single_pass_clustering_atomic('docs', 'doc_id', 'txt', 'ts',
                                            'doc_clusters', 0.5, TRUE);
  -- ... further statements that use doc_clusters_* ...
  COMMIT;

  SELECT hsql_single_pass_clustering_tfidf_atomic('docs', 'doc_id', 'ts',
                                                  'doc_clusters_tfidf',
                                                  'doc_clusters_07', 0.7, TRUE);
############################################################################## */
CREATE OR REPLACE FUNCTION hsql_single_pass_clustering_tfidf_atomic(
    input_tbl text,
    doc_id_col text,
    ts_col text,
    tfidf_tbl text,
    output_tbl text,
    threshold float DEFAULT 0.7,
    overwrite_output boolean DEFAULT FALSE
)
RETURNS VOID AS $$
BEGIN
    CALL hsql_single_pass_clustering_tfidf(
        input_tbl, doc_id_col, ts_col, tfidf_tbl, output_tbl, threshold, overwrite_output,
        commit_every => 0
    );
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION hsql_single_pass_clustering_atomic(
    input_tbl text,
    doc_id_col text,
    text_col text,
    ts_col text,
    output_tbl text,
    threshold float DEFAULT 0.7,
    overwrite_output boolean DEFAULT FALSE
)
RETURNS VOID AS $$
BEGIN
    CALL hsql_single_pass_clustering(
        input_tbl, doc_id_col, text_col, ts_col, output_tbl, threshold, overwrite_output,
        commit_every => 0
    );
END;
$$ LANGUAGE plpgsql;
