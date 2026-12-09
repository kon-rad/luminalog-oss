import Foundation

/// Schema for the rebuildable, encrypted graph index. Owner-authored data
/// remains in its existing durable repository, never in these tables alone.
enum GraphSchema {
    static let version: Int64 = 1

    @MainActor
    static func migrate(_ database: GraphDatabase) async throws {
        // A failed check rolls back the entire batch. Unknown schemas are not
        // downgraded or silently reused by an older app.
        try await database.execute([
            GraphSQLCommand("CREATE TABLE IF NOT EXISTS graph_schema_info (id INTEGER PRIMARY KEY CHECK (id = 1), version INTEGER NOT NULL)"),
            GraphSQLCommand("INSERT INTO graph_schema_info (id, version) VALUES (1, 1) ON CONFLICT(id) DO NOTHING"),
            GraphSQLCommand("CREATE TABLE IF NOT EXISTS graph_import_guard (ok INTEGER NOT NULL CHECK (ok = 1))"),
            GraphSQLCommand("INSERT INTO graph_import_guard (ok) SELECT CASE WHEN (SELECT version FROM graph_schema_info WHERE id = 1) = 1 THEN 1 ELSE 0 END"),
            GraphSQLCommand("DELETE FROM graph_import_guard"),
            GraphSQLCommand("CREATE TABLE IF NOT EXISTS graph_import_state (stream TEXT PRIMARY KEY NOT NULL, cursor TEXT NOT NULL, last_expected TEXT NOT NULL, batch_digest TEXT NOT NULL)"),
            GraphSQLCommand("CREATE TABLE IF NOT EXISTS graph_import_facts (id TEXT PRIMARY KEY NOT NULL, revision INTEGER NOT NULL, deleted INTEGER NOT NULL CHECK (deleted IN (0, 1)), payload BLOB, batch_id TEXT NOT NULL, CHECK ((deleted = 1 AND payload IS NULL) OR (deleted = 0 AND payload IS NOT NULL)))"),
            GraphSQLCommand("CREATE TABLE IF NOT EXISTS graph_import_evidence (fact_id TEXT NOT NULL, ordinal INTEGER NOT NULL, source_kind TEXT NOT NULL, source_id TEXT NOT NULL, raw_ref TEXT NOT NULL, PRIMARY KEY (fact_id, ordinal))"),
            GraphSQLCommand("CREATE INDEX IF NOT EXISTS graph_import_evidence_source ON graph_import_evidence (source_kind, source_id)"),
            GraphSQLCommand("CREATE TABLE IF NOT EXISTS graph_import_beats (fact_id TEXT NOT NULL, ordinal INTEGER NOT NULL, entry_id TEXT NOT NULL, beat_id TEXT NOT NULL, beat_text TEXT NOT NULL, PRIMARY KEY (fact_id, ordinal))"),
            GraphSQLCommand("CREATE INDEX IF NOT EXISTS graph_import_beats_entry ON graph_import_beats (entry_id, beat_id)"),
            GraphSQLCommand("CREATE TABLE IF NOT EXISTS graph_entities (id TEXT PRIMARY KEY NOT NULL, kind TEXT NOT NULL, display_name TEXT NOT NULL)"),
            GraphSQLCommand("CREATE TABLE IF NOT EXISTS graph_entity_aliases (entity_id TEXT NOT NULL, label TEXT NOT NULL, normalized_label TEXT NOT NULL, PRIMARY KEY (entity_id, label))"),
            GraphSQLCommand("CREATE INDEX IF NOT EXISTS graph_entity_aliases_search ON graph_entity_aliases (normalized_label)"),
            GraphSQLCommand("CREATE TABLE IF NOT EXISTS graph_assertion_entities (assertion_id TEXT NOT NULL, entity_id TEXT NOT NULL, role TEXT NOT NULL, PRIMARY KEY (assertion_id, entity_id, role))"),
            GraphSQLCommand("CREATE INDEX IF NOT EXISTS graph_assertion_entities_entity ON graph_assertion_entities (entity_id, assertion_id)"),
            GraphSQLCommand("CREATE TABLE IF NOT EXISTS graph_edges (id TEXT PRIMARY KEY NOT NULL, from_entity_id TEXT NOT NULL, to_entity_id TEXT NOT NULL, predicate TEXT NOT NULL, assertion_id TEXT NOT NULL)"),
            GraphSQLCommand("CREATE INDEX IF NOT EXISTS graph_edges_from ON graph_edges (from_entity_id)"),
            GraphSQLCommand("CREATE INDEX IF NOT EXISTS graph_edges_to ON graph_edges (to_entity_id)"),
            GraphSQLCommand("CREATE TABLE IF NOT EXISTS graph_pages (id TEXT PRIMARY KEY NOT NULL, entity_id TEXT NOT NULL, generated_markdown TEXT NOT NULL, owner_markdown TEXT NOT NULL, input_digest TEXT NOT NULL, fresh INTEGER NOT NULL CHECK (fresh IN (0, 1)))"),
            GraphSQLCommand("CREATE TABLE IF NOT EXISTS graph_page_dependencies (page_id TEXT NOT NULL, fact_id TEXT NOT NULL, PRIMARY KEY (page_id, fact_id))"),
            GraphSQLCommand("CREATE INDEX IF NOT EXISTS graph_page_dependencies_fact ON graph_page_dependencies (fact_id, page_id)")
        ])
    }
}
