import Foundation
import KeelogDomain

/// `learned_chunks` table (SchemaV2) — the per-chunk completion ledger of
/// one document's `manualLearn` job (architecture §11 resume-from-checkpoint).
///
/// One row per finished chunk, keyed `UNIQUE(document_id, chunk_hash)` so a
/// resumed run sees exactly which chunks are done and skips them; a crash
/// *between* a chunk's draft inserts and its ledger row just re-runs that
/// chunk, where the pipeline's dedupe/merge pass keeps duplicates out.
/// Deleting the document removes its ledger (DocumentRepo.delete).
public struct LearnedChunkRepo: Sendable {
    public struct Chunk: Sendable, Equatable, Identifiable {
        public var id: UUID
        public var documentId: UUID
        public var chunkHash: String
        /// Human-readable page span ("6-8") for diagnostics.
        public var pages: String
        public var completedAt: Date

        public init(
            id: UUID = UUID(), documentId: UUID, chunkHash: String,
            pages: String, completedAt: Date
        ) {
            self.id = id
            self.documentId = documentId
            self.chunkHash = chunkHash
            self.pages = pages
            self.completedAt = completedAt
        }
    }

    public let db: SQLDB

    public init(db: SQLDB) { self.db = db }

    /// Idempotent insert (`ON CONFLICT DO NOTHING`) — re-recording a done
    /// chunk after a crash is a no-op, never an error.
    public func record(_ chunk: Chunk) async throws {
        try await db.run(
            "INSERT INTO learned_chunks(id, document_id, chunk_hash, pages, completed_at)"
                + " VALUES(?, ?, ?, ?, ?) ON CONFLICT(document_id, chunk_hash) DO NOTHING;",
            params: [
                chunk.id.uuidString, chunk.documentId.uuidString, chunk.chunkHash,
                chunk.pages, KeelogDate.formatDateTime(chunk.completedAt),
            ]
        )
    }

    /// Hashes already finished for this document (resume filter).
    public func completedHashes(documentID: UUID) async throws -> Set<String> {
        let rows = try await db.rows(
            "SELECT chunk_hash FROM learned_chunks WHERE document_id = ?;",
            params: [documentID.uuidString]
        )
        var hashes: Set<String> = []
        for row in rows {
            hashes.insert(try row.requireText("chunk_hash", rowID: row.rowID()))
        }
        return hashes
    }

    /// Re-learn (fresh start): drop the whole ledger for a document.
    @discardableResult
    public func delete(documentID: UUID) async throws -> Int {
        return try await db.runReturningChanges(
            "DELETE FROM learned_chunks WHERE document_id = ?;",
            params: [documentID.uuidString]
        )
   }
}
