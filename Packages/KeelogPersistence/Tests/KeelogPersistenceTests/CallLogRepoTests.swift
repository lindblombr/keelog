import Foundation
import Testing

@testable import KeelogPersistence
import KeelogKeychain

/// WI-014: the rolling call log behind "What Keelog sends" — the rules
/// the card pins down (30-day horizon, secrets NEVER, newest-first) are
/// tested at the write boundary, where they are actually enforced.
@Suite("CallLogRepo (WI-014)")
struct CallLogRepoTests {
    private func makeRepo(
        redaction: SecretRedaction = SecretRedaction()
    ) async throws -> (SQLDB, CallLogRepo) {
        let db = try await migratedMemoryDB()
        return (db, CallLogRepo(db: db, redaction: redaction))
    }

    private func makeEntry(
        purpose: String = "Reading an invoice",
        estimatedCostUSD: Double? = 0.02
    ) -> CallLogRepo.Entry {
        CallLogRepo.Entry(
            helper: "Claude",
            purpose: purpose,
            systemSummary: "Standing instructions for reading a document.",
            userSummary: "1 document (PDF), about 3,200 characters.",
            attachmentCount: 1,
            estimatedCostUSD: estimatedCostUSD
        )
    }

    @Test("records, reads newest-first, and totals for the disclosure screen")
    func recordAndRead() async throws {
        let (db, repo) = try await makeRepo()
        try await repo.record(makeEntry(purpose: "First"))
        try await repo.record(makeEntry(purpose: "Second", estimatedCostUSD: nil))
        try await repo.record(makeEntry(purpose: "Third"))

        let recent = try await repo.recent(limit: 3)
        #expect(recent.map(\.purpose) == ["Third", "Second", "First"])
        #expect((recent.first?.calledAt.timeIntervalSinceNow ?? 1) <= 1)

        let stats = try await repo.stats()
        #expect(stats.calls == 3)
        #expect(stats.attachments == 3)
        #expect(stats.estimatedCostUSD == 0.04)   // the nil row contributes nothing

        // Limit respected.
        #expect(try await repo.recent(limit: 2).count == 2)
        try await db.close()
    }

    @Test("rolling horizon: a 40-day-old row is pruned on the next write")
    func thirtyDayHorizon() async throws {
        let (db, repo) = try await makeRepo()
        let old = KeelogDate.formatDateTime(Date(timeIntervalSinceNow: -40 * 86_400))
        try await db.run(
            """
            INSERT INTO provider_call_log(
              called_at, helper, purpose, system_summary, user_summary,
              attachment_count, estimated_cost_usd)
            VALUES(?, 'Claude', 'Ancient', 's', 'u', 0, NULL);
            """,
            params: [old]
        )
        #expect(try await repo.recent(limit: 10).count == 1)
        try await repo.record(makeEntry())
        let purposes = try await repo.recent(limit: 10).map(\.purpose)
        #expect(purposes == ["Reading an invoice"])  // ancient row pruned
        try await db.close()
    }

    @Test("size cap: the log never outgrows its cap, newest rows survive")
    func sizeCap() async throws {
        let (db, repo) = try await makeRepo()
        for index in 0...CallLogRepo.sizeCap {   // 101 writes against a 100 cap
            try await repo.record(makeEntry(purpose: "call \(index)"))
        }
        let rows = try await repo.recent(limit: CallLogRepo.sizeCap + 10)
        #expect(rows.count == CallLogRepo.sizeCap)
        #expect(rows.first?.purpose == "call \(CallLogRepo.sizeCap)")
        #expect(!rows.contains { $0.purpose == "call 0" })
        try await db.close()
    }

    /// The card's redaction fixture test, one layer down: even if a caller
    /// builds a summary that embeds a registered secret, what persists is
    /// `[REDACTED]`, never the secret.
    @Test("write path redacts registered secrets out of every string column")
    func writePathRedacts() async throws {
        let redaction = SecretRedaction()
        let sentinel = "sk-sentinel-ABCD1234-never-persist"
        redaction.register(sentinel)
        let (db, repo) = try await makeRepo(redaction: redaction)
        var leaky = makeEntry()
        leaky.helper = "Claude \(sentinel)"
        leaky.userSummary = "text: \(sentinel) plus 2 page images"
        leaky.systemSummary = "sentinel \(sentinel)? no"
        leaky.purpose = "Reading an invoice"
        try await repo.record(leaky)

        let row = try #require(try await repo.recent(limit: 1).first)
        // Every field that actually carried the sentinel loses it; the one
        // that never did stays untouched.
        for field in [row.helper, row.userSummary, row.systemSummary] {
            #expect(!field.contains(sentinel), "secret reached the call log: \(field)")
            #expect(field.contains(SecretRedaction.placeholder))
        }
        #expect(row.purpose == "Reading an invoice")

        // Belt-and-braces: the whole table, raw, carries no sentinel.
        let dump = try await db.rows("SELECT * FROM provider_call_log;")
        let flat = dump.map { row in row.values.map(String.init(describing:)).joined(separator: " ") }
            .joined(separator: " | ")
        #expect(!flat.contains(sentinel))
        try await db.close()
    }
}
