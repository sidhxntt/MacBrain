#!/usr/bin/env bash
# Index diagnostics for the NotchBrain database (answer-accuracy handoff, step 4a).
#
# Prints aggregate counts only: live chunks against stored embeddings, embeddings
# per index identifier, indexing jobs by kind and state, and the same per source.
# It never selects document text, titles, source names, paths, or job detail
# text. Sources are identified by connector kind and the first 8 characters of
# their ID.
#
# The database is only ever opened read-only, it is never copied, and every
# statement is a SELECT. Nothing is created beside it:
#   - No write-ahead log beside the database (the app is not running): it is
#     opened immutable (`mode=ro&immutable=1`), which reads the one file and
#     needs no -wal or -shm.
#   - A write-ahead log and its shared-memory file are both present (the app
#     is running): it is opened `mode=ro` and uses the files that are there.
#   - A write-ahead log without its shared-memory file (the app did not quit
#     cleanly): the script stops, because reading it would mean creating one.
#
# Usage:
#   scripts/index-diagnostics.sh [--db PATH] [--identifier INDEX_IDENTIFIER]
#
#   --db          Database to inspect. Default: the app's database,
#                 ~/Library/Application Support/MacBrain/macbrain.sqlite
#   --identifier  The current embedding index identifier. Default: the one the
#                 app last recorded in the database (model, prefix scheme,
#                 header scheme and storage format), or, for a database the
#                 app has not indexed with yet, the selected model name.

set -euo pipefail

DB="${HOME}/Library/Application Support/MacBrain/macbrain.sqlite"
IDENTIFIER=""

while [ $# -gt 0 ]; do
    case "$1" in
        --db)
            [ $# -ge 2 ] || { echo "error: --db needs a path" >&2; exit 2; }
            DB="$2"; shift 2 ;;
        --identifier)
            [ $# -ge 2 ] || { echo "error: --identifier needs a value" >&2; exit 2; }
            IDENTIFIER="$2"; shift 2 ;;
        -h|--help)
            sed -n '2,27p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *)
            echo "error: unknown argument: $1" >&2; exit 2 ;;
    esac
done

SQLITE="/usr/bin/sqlite3"
[ -x "$SQLITE" ] || SQLITE="$(command -v sqlite3)"

if [ ! -f "$DB" ]; then
    echo "error: no database at: $DB" >&2
    exit 1
fi


# SQLite reads the database through a file: URI so the open mode can be
# stated exactly. The path is made absolute and the characters a URI treats
# specially are percent-encoded.
DB_DIR="$(cd "$(dirname "$DB")" && pwd -P)"
DB="$DB_DIR/$(basename "$DB")"
URI_PATH="${DB//\%/%25}"
URI_PATH="${URI_PATH//\?/%3F}"
URI_PATH="${URI_PATH//\#/%23}"
URI_PATH="${URI_PATH// /%20}"

if [ -e "$DB-wal" ] && [ -e "$DB-shm" ]; then
    OPEN_ARGS=(-readonly "file:${URI_PATH}?mode=ro")
    OPEN_MODE="read-only (using the write-ahead log that is present)"
elif [ -s "$DB-wal" ]; then
    echo "error: a write-ahead log is present without its shared-memory file: $DB" >&2
    echo "Reading it would create files beside the database, which this script never does." >&2
    echo "Launch NotchBrain, or launch it and quit it, then run this again." >&2
    exit 1
else
    OPEN_ARGS=(-readonly "file:${URI_PATH}?mode=ro&immutable=1")
    OPEN_MODE="read-only, immutable (no write-ahead log present)"
fi

if ! "$SQLITE" "${OPEN_ARGS[@]}" "SELECT COUNT(*) FROM sqlite_master;" >/dev/null 2>&1; then
    echo "error: could not open the database read-only: $DB" >&2
    exit 1
fi

query() {
    "$SQLITE" "${OPEN_ARGS[@]}" -header -column "$1"
}

scalar() {
    "$SQLITE" "${OPEN_ARGS[@]}" "$1"
}

if [ "$(scalar "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name IN ('chunks', 'embeddings', 'indexing_jobs', 'sources', 'documents');")" != "5" ]; then
    echo "error: this does not look like a NotchBrain database (index tables are missing)" >&2
    exit 1
fi

if [ -z "$IDENTIFIER" ]; then
    # The indexing pass records the identifier it writes vectors under.
    IDENTIFIER="$(scalar "SELECT value FROM app_metadata WHERE key = 'embedding_index_identifier';" 2>/dev/null || true)"
fi
if [ -z "$IDENTIFIER" ]; then
    IDENTIFIER="$(defaults read com.macbrain.app "MacBrain.Ollama.selectedEmbeddingModel" 2>/dev/null || true)"
    [ -n "$IDENTIFIER" ] || IDENTIFIER="nomic-embed-text"
fi
case "$IDENTIFIER" in
    *"'"*) echo "error: the identifier must not contain a single quote" >&2; exit 2 ;;
esac

# A chunk is live when neither it nor its document is soft-deleted. Written
# this way so SQLite never has to load a document's text to test the flag.
LIVE="c.is_deleted = 0 AND c.document_id NOT IN (SELECT id FROM documents WHERE is_deleted != 0)"

echo "NotchBrain index diagnostics (counts only)"
echo "open mode:                $OPEN_MODE"
echo "schema version:           $(scalar "PRAGMA user_version;")"
echo "current index identifier: $IDENTIFIER"
echo

echo "== Totals =="
query "
SELECT
    (SELECT COUNT(*) FROM sources) AS sources,
    (SELECT COUNT(*) FROM documents WHERE is_deleted = 0) AS live_documents,
    (SELECT COUNT(*) FROM chunks c WHERE $LIVE) AS live_chunks,
    (SELECT COUNT(*) FROM embeddings) AS embeddings_stored,
    (SELECT COUNT(*) FROM chunks c JOIN embeddings e ON e.chunk_id = c.id
      WHERE $LIVE AND e.index_identifier = '$IDENTIFIER') AS live_chunks_embedded_current,
    (SELECT COUNT(*) FROM chunks c JOIN embeddings e ON e.chunk_id = c.id
      WHERE $LIVE AND e.index_identifier != '$IDENTIFIER') AS live_chunks_embedded_stale,
    (SELECT COUNT(*) FROM chunks c LEFT JOIN embeddings e ON e.chunk_id = c.id
      WHERE $LIVE AND e.chunk_id IS NULL) AS live_chunks_never_embedded;
"
echo

echo "== Embedding coverage (current identifier) =="
query "
SELECT
    COUNT(e.chunk_id) AS embedded,
    COUNT(*) AS live_chunks,
    CASE WHEN COUNT(*) = 0 THEN '-' ELSE printf('%.1f%%', 100.0 * COUNT(e.chunk_id) / COUNT(*)) END AS coverage
FROM chunks c
LEFT JOIN embeddings e ON e.chunk_id = c.id AND e.index_identifier = '$IDENTIFIER'
WHERE $LIVE;
"
echo

echo "== Embeddings by index identifier =="
query "
SELECT index_identifier, COUNT(*) AS embeddings
FROM embeddings
GROUP BY index_identifier
ORDER BY embeddings DESC;
"
echo

echo "== Indexing jobs by kind and state =="
query "
SELECT kind, state, COUNT(*) AS jobs, MIN(attempts) AS min_attempts, MAX(attempts) AS max_attempts
FROM indexing_jobs
GROUP BY kind, state
ORDER BY kind, state;
"
echo

echo "== Failed embedding jobs by error category =="
query "
SELECT
    CASE
        WHEN detail LIKE '%could not reach Ollama%' THEN 'ollama unreachable'
        WHEN detail LIKE '%connection reset%' THEN 'runner connection reset'
        WHEN detail LIKE '%EOF%' THEN 'runner closed connection (EOF)'
        WHEN detail LIKE '%in time%' OR detail LIKE '%timed out%' THEN 'timed out'
        WHEN detail LIKE '%not found%' THEN 'model not found'
        WHEN detail LIKE '%incomplete results%' THEN 'incomplete results'
        ELSE 'other'
    END AS category,
    COUNT(*) AS jobs
FROM indexing_jobs
WHERE kind = 'embedding' AND state = 'failed'
GROUP BY category
ORDER BY jobs DESC;
"
echo

if [ "$(scalar "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'embedding_failures';")" = "1" ]; then
    echo "== Chunks set aside (the model could not embed them on their own) =="
    query "
    SELECT
        substr(c.source_id, 1, 8) AS source,
        f.category AS category,
        COUNT(*) AS chunks,
        SUM(CASE WHEN f.index_identifier = '$IDENTIFIER' THEN 1 ELSE 0 END) AS current_identifier,
        MAX(f.attempts) AS max_attempts
    FROM embedding_failures f
    JOIN chunks c ON c.id = f.chunk_id
    GROUP BY c.source_id, f.category
    ORDER BY chunks DESC, source;
    "
    echo
fi

echo "== Embedding coverage per source =="
query "
SELECT
    substr(s.id, 1, 8) AS source,
    s.kind AS kind,
    COALESCE(v.live_chunks, 0) AS live_chunks,
    COALESCE(v.embedded_current, 0) AS embedded_current,
    COALESCE(v.embedded_stale, 0) AS embedded_stale,
    COALESCE(v.live_chunks, 0) - COALESCE(v.embedded_current, 0) AS missing_current,
    CASE WHEN COALESCE(v.live_chunks, 0) = 0 THEN '-'
         ELSE printf('%.1f%%', 100.0 * v.embedded_current / v.live_chunks) END AS coverage
FROM sources s
LEFT JOIN (
    SELECT
        c.source_id AS source_id,
        COUNT(*) AS live_chunks,
        SUM(CASE WHEN e.index_identifier = '$IDENTIFIER' THEN 1 ELSE 0 END) AS embedded_current,
        SUM(CASE WHEN e.chunk_id IS NOT NULL AND e.index_identifier != '$IDENTIFIER' THEN 1 ELSE 0 END) AS embedded_stale
    FROM chunks c
    LEFT JOIN embeddings e ON e.chunk_id = c.id
    WHERE $LIVE
    GROUP BY c.source_id
) v ON v.source_id = s.id
ORDER BY live_chunks DESC, source;
"
echo

echo "== Indexing jobs per source =="
query "
SELECT
    substr(s.id, 1, 8) AS source,
    s.kind AS kind,
    j.kind AS job_kind,
    j.state AS state,
    COUNT(*) AS jobs,
    MAX(j.attempts) AS max_attempts
FROM indexing_jobs j
JOIN sources s ON s.id = j.source_id
GROUP BY s.id, j.kind, j.state
ORDER BY source, job_kind, state;
"
