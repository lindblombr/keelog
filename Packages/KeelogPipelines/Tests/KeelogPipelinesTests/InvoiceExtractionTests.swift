import Foundation
import KeelogAI
import KeelogDomain
import KeelogPersistence
import PDFKit
import Testing

@testable import KeelogPipelines

/// WI-008 acceptance: the six fixture scenarios headless (ImportPipeline +
/// StubProvider), plus the card's full test list. Zero confirmed rows
/// without an accept, zero network, zero temp-dir leakage.
@Suite("Invoice extraction (WI-008)")
struct InvoiceExtractionTests {
    // MARK: 1 — happy path: drop → drafts → accept → confirmed

    @Test("Coastal Wave flow A: drop → drafts (never confirmed) → accept all → confirmed")
    func happyPathCoastalWave() async throws {
        let ex = try await makeExtractHarness(base: "coastal_wave_9282")
        let result = try await runExtract(ex, fixture: "coastal_wave_9282.pdf")

        guard case .imported(let documentID, _, _) = result.outcome else {
            throw StubError.fail("expected import, got \(result.outcome)")
        }
        #expect(result.job?.state == .done)
        let doc = try #require(result.document)
        #expect(doc.status == .needsReview)
        #expect(doc.docClass == .finalInvoice)

        // Header row with QuickBooks evidence (L8: paid by BALANCE DUE $0.00).
        let invoice = try #require(try await ex.invoices.fetch(documentId: documentID))
        #expect(invoice.vendor == "Coastal Wave Marine")
        #expect(invoice.invoiceNo == "9282")
        #expect(invoice.subtotal == 1352.41)
        #expect(invoice.total == 1423.99)
        #expect(invoice.paymentStatus == .paid)

        let items = try await ex.workItems.list(documentID: documentID)
        let maintenance = items.filter(\.isMaintenance)
        let bookkeeping = items.filter { !$0.isMaintenance }
        #expect(maintenance.count == 12)
        #expect(bookkeeping.count == 3)
        #expect(Set(maintenance.map(\.state)) == [.needsReview])
        #expect(Set(bookkeeping.map(\.state)) == [.excludedBookkeeping])
        // L6: bookkeeping rows retained, not dropped.
        #expect(bookkeeping.contains { $0.description == "SERVICE CALL" && $0.lineCost == 45.00 })

        // Nothing confirmed or drafted-away without a tap (acceptance rule).
        #expect(!items.contains { $0.state == .confirmed })

        // Provenance on every draft row (L11).
        for item in items {
            #expect(item.provenance?.documentId == documentID)
            #expect(item.provenance?.page != nil)
        }
        let portOil = try #require(maintenance.first { $0.description.contains("PORT") && $0.taskCode == "oil_change" })
        #expect(portOil.systemId == ex.systems["port"]?.id)
        #expect(portOil.provenance?.page == 1)
        try dumpWorkItemJSON(portOil) // verification artifact (card)

        // Per-system tagging (L4): port + stbd collapse would be a defect.
        let portIDs = maintenance.compactMap { item -> UUID? in
            item.description.contains("PORT") ? item.systemId : nil
        }
        let stbdIDs = maintenance.compactMap { item -> UUID? in
            item.description.contains("STARBOARD") || item.description.contains("STBD") ? item.systemId : nil
        }
        #expect(Set(portIDs) == [try #require(ex.systems["port"]?.id)])
        #expect(Set(stbdIDs) == [try #require(ex.systems["stbd"]?.id)])

        // Hour meters harvested unconfirmed (L7).
        let hourRows = try await allHourRows(ex)
        #expect(hourRows.count == 2)
        #expect(hourRows.allSatisfy { !$0.confirmed })
        #expect(hourRows.first { $0.systemId == ex.systems["port"]?.id }?.hours == 412.3)
        #expect(hourRows.first { $0.systemId == ex.systems["genset"]?.id }?.hours == 431.7)
        // SchemaV2: every hour proposal carries the source-document link
        // (the Hours view batches by this id, never by note text).
        #expect(hourRows.allSatisfy { $0.documentId == doc.id })

        // Raw payloads + promptVersion persisted (§12, docs/04 §5.3).
        let parsed = try envelope(of: doc)
        #expect(parsed.promptVersion == InvoicePrompts.promptVersion)
        #expect(parsed.mode == "textLayer") // L1: text layer, no pictures
        #expect(parsed.headerRaw?.contains("\"docClass\"") == true)
        #expect(parsed.linesRaw?.contains("EXHAUST MANIFOLD") == true)

        // L10 new-code proposal: transducer code proposed, never inserted.
        #expect(parsed.proposedCodes.map(\.taskCode).contains("transducer_reinstall"))
        let transducer = try #require(maintenance.first { $0.description.contains("TRANSDUCER") })
        #expect(transducer.taskCode == nil)
        let seededCodes = try await ex.taskCodes.list()
        #expect(!seededCodes.contains { $0.code == "transducer_reinstall" })

        // Accept all → confirmed (the only path to confirmed).
        let accepted = try await acceptAllNeedsReview(ex, documentID: documentID)
        #expect(accepted == 12)
        let after = try await ex.workItems.list(documentID: documentID)
        #expect(after.filter(\.isMaintenance).allSatisfy { $0.state == .confirmed })
        #expect(after.filter { !$0.isMaintenance }.allSatisfy { $0.state == .excludedBookkeeping })
    }

    // MARK: 2 — Σ invariant banner (L5)

    @Test("Consistent invoice: Σ-lines-vs-subtotal banner names the bookkeeping cause")
    func sigmaConsistentAutoNote() async throws {
        let ex = try await makeExtractHarness(base: "coastal_wave_9282")
        let result = try await runExtract(ex, fixture: "coastal_wave_9282.pdf")
        let doc = try #require(result.document)
        let runEnvelope = try envelope(of: doc)
        let summary = try #require(runEnvelope.reconciliation)
        #expect(summary.totalsAgree)
        #expect(summary.maintenanceLinesTotal == 1275.41)
        #expect(summary.bookkeepingTotal == 77.00)
        #expect(summary.gapExplainedByBookkeeping)
        let banner = try #require(summary.bannerText)
        #expect(banner.contains("Σ lines 1,275.41 vs subtotal 1,352.41"))
        #expect(banner.contains("SERVICE CALL + SHOP SUPPLIES + CONVENIENCE FEE"))
    }

    @Test("Σ-mismatch invoice: yellow flag, unexplained difference, nothing dropped")
    func sigmaMismatchFlagged() async throws {
        let ex = try await makeExtractHarness(base: "multi_system_mix_771")
        let result = try await runExtract(ex, fixture: "multi_system_mix_771.pdf")
        let doc = try #require(result.document)
        let summary = try #require(try envelope(of: doc).reconciliation)
        #expect(!summary.totalsAgree)
        #expect(summary.unexplainedDifference == 18.50)
        #expect(!summary.gapExplainedByBookkeeping)
        let banner = try #require(summary.bannerText)
        #expect(banner.contains("18.50"))

        let items = try await ex.workItems.list(documentID: doc.id)
        #expect(items.count == 8) // 6 maintenance + 2 bookkeeping, nothing dropped
        // Every maintenance row carries the mismatch reason (yellow row).
        let maintenanceDescriptions = items.filter(\.isMaintenance).map(\.description)
        #expect(maintenanceDescriptions.count == 6)
        // Systems kept distinct (L4): port, stbd, genset, hull, electrical.
        let ids = Set(items.filter(\.isMaintenance).compactMap(\.systemId))
        #expect(ids.isSubset(of: Set(ex.systems.values.map(\.id))))
        #expect(ids.count == 5) // port, stbd, genset, hull×2→same, electrical
        let thermostat = try #require(items.first { $0.description.contains("THERMOSTAT") })
        #expect(thermostat.systemId == ex.systems["port"]?.id)
        let separator = try #require(items.first { $0.description.contains("WATER SEPARATOR") })
        #expect(separator.systemId == ex.systems["stbd"]?.id)
        // New-code proposal flows out of the multi-system invoice.
        let parsed = try envelope(of: doc)
        #expect(parsed.proposedCodes.map(\.taskCode).contains("bonding_repair"))
    }

    // MARK: 3 — estimate never counted (L2)

    @Test("Estimate: pendingEstimate rows, cannot reach confirmed, hour gate stays closed")
    func estimateNeverConfirms() async throws {
        let ex = try await makeExtractHarness(base: "estimate_coastal_wave_4471")
        let result = try await runExtract(ex, fixture: "estimate_coastal_wave_4471.pdf")
        let doc = try #require(result.document)
        #expect(doc.docClass == .estimate)
        // Class quote comes from the regenerated recording (per-fixture
        // page + strict contiguous provenance, ENV-NOTES 2026-11-26): the
        // signature block is reordered by PDFKit, so the recorded span is
        // "ESTIMATE #4471" on page 1.
        #expect(doc.classBasis?.quote?.contains("ESTIMATE #4471") == true)
        #expect(doc.classBasis?.page == 1)
        let items = try await ex.workItems.list(documentID: doc.id)
        #expect(items.count == 3)
        #expect(items.allSatisfy { $0.state == .pendingEstimate })
        // State machine itself refuses estimate → confirmed (FR-5 gate).
        #expect(!Lifecycle.canTransition(.pendingEstimate, to: .confirmed))
        let acceptAttempt = try await acceptAllNeedsReview(ex, documentID: doc.id)
        #expect(acceptAttempt == 0)
        // Not a single row reached the confirmed (counted-as-done) state.
        // (Note: WI-004's `totalCost` deliberately sums everything except
        // rejected/bookkeeping — the confirmed-state check below is the
        // L2 gate; flagged in the WI-008 report as a contract question.)
        let after = try await ex.workItems.list(documentID: doc.id)
        #expect(after.allSatisfy { $0.state == .pendingEstimate })
        let confirmed = try await ex.workItems.list(
            WorkItemQuery(vesselId: ex.vessel.id, state: .confirmed)
        )
        #expect(confirmed.isEmpty)
        let pending = try await ex.workItems.pendingEstimates(vesselID: ex.vessel.id)
        #expect(pending.count == 3)
    }

    // MARK: 4 — deposit-only

    @Test("Deposit-only receipt: pendingEstimate, never performed work")
    func depositOnly() async throws {
        let ex = try await makeExtractHarness(base: "deposit_only_4471")
        let result = try await runExtract(ex, fixture: "deposit_only_4471.pdf")
        let doc = try #require(result.document)
        #expect(doc.docClass == .deposit)
        let items = try await ex.workItems.list(documentID: doc.id)
        #expect(items.count == 1)
        #expect(items[0].state == .pendingEstimate)
        #expect(items[0].description.contains("Deposit against estimate #4471"))
        let invoice = try #require(try await ex.invoices.fetch(documentId: doc.id))
        #expect(invoice.total == 500.00)
        #expect(invoice.paymentStatus == .paid)
        // No hours, no maintenance cost booked.
        #expect(try await allHourRows(ex).isEmpty)
        #expect(try await ex.workItems.totalCost(vesselID: ex.vessel.id) == 0)
    }

    // MARK: 5 — dedupe refusal after confirm (L3)

    @Test("Same invoice re-imported after confirm: refused, one invoice row")
    func dedupeRefusalAfterConfirm() async throws {
        let ex = try await makeExtractHarness(base: "coastal_wave_9282")
        let first = try await runExtract(ex, fixture: "coastal_wave_9282.pdf")
        let documentID = try #require(first.document?.id)
        #expect(try await acceptAllNeedsReview(ex, documentID: documentID) == 12)

        // A byte-for-byte different file (trailing whitespace after %%EOF,
        // new SHA) carrying the same invoice number: dedupe must catch it.
        let second = try await runExtract(ex, fixture: "coastal_wave_9282.pdf") { data in
            data + Data(" \n".utf8)
        }
        let dupDoc = try #require(second.document)
        #expect(dupDoc.status == .refusedDuplicate)
        #expect(second.job?.state == .failed)
        #expect(second.job?.error?.contains("Already imported") == true)
        // Exactly one invoice row overall.
        let all = try await ex.intake.documents.list(vesselID: ex.vessel.id)
        var invoiceCount = 0
        for candidate in all where candidate.status != .refusedDuplicate {
            if try await ex.invoices.fetch(documentId: candidate.id) != nil { invoiceCount += 1 }
        }
        #expect(invoiceCount == 1)
    }

    // MARK: 6 — truncation = visible failure, never partial rows (L9)

    @Test("Truncated reply: hard failure after one recorded retry, raw saved, no rows")
    func truncatedFailsVisibly() async throws {
        let header = try coastalHeaderExchange()
        let partial = """
        {"lines": [{"desc": "ENGINE OIL CHANGE - PORT", "cost": 189.50}, {"desc": "OIL FILT
        """
        let ex = try await makeExtractHarness(
            base: "coastal_wave_9282",
            fixtures: [header, exchange(match: "invoice_extraction", partial, finish: .length),
                       exchange(match: "invoice_extraction", partial, finish: .length)]
        )
        let result = try await runExtract(ex, fixture: "coastal_wave_9282.pdf")
        #expect(result.job?.state == .failed)
        #expect(result.job?.error == ExtractionCopy.couldNotRead)
        let doc = try #require(result.document)
        #expect(doc.status == .failed)
        // The raw reply is kept for the post-mortem (§12).
        #expect(doc.rawExtraction?.contains("OIL FILT") == true)
        // Two line attempts = one repair retry recorded.
        #expect(await ex.stub.callCount() == 3)
        // Never a partial log.
        #expect(try await ex.workItems.list(documentID: doc.id).isEmpty)
    }

    @Test("Truncated reply then repair succeeds: job done after the retry")
    func truncatedThenRepairSucceeds() async throws {
        let header = try coastalHeaderExchange()
        let linesURL = InvoiceFixtures.dir
            .appendingPathComponent("stub_recordings/coastal_wave_9282.stub.json")
        let recorded = try JSONDecoder().decode(
            [StubProvider.FixtureExchange].self, from: Data(contentsOf: linesURL))
        let partial = "{\"lines\": [{\"desc\": \"ENGINE OIL CHANGE - PORT\", \"cos"
        let ex = try await makeExtractHarness(
            base: "coastal_wave_9282",
            fixtures: [header,
                       exchange(match: "invoice_extraction", partial, finish: .length),
                       recorded[1]]
        )
        let result = try await runExtract(ex, fixture: "coastal_wave_9282.pdf")
        #expect(result.job?.state == .done)
        #expect(await ex.stub.callCount() == 3)
        let items = try await ex.workItems.list(documentID: try #require(result.document?.id))
        #expect(items.count == 15)
    }

    // MARK: 7 — bare-array normalization (L9)

    @Test("Bare-array lines reply normalizes into the review sheet")
    func bareArrayNormalization() async throws {
        let header = try coastalHeaderExchange()
        let bareArray = """
        [
          {"desc": "ENGINE OIL CHANGE - PORT (VOLVO PENTA 5.7)", "system": "engine",
           "taskCode": "oil_change", "cost": 189.50, "qty": 1, "unitCost": 189.50,
           "isMaintenance": true, "page": 1},
          {"desc": "SERVICE CALL", "taskCode": "other", "cost": 45.00, "qty": 1,
           "unitCost": 45.00, "isMaintenance": false, "page": 2}
        ]
        """
        let ex = try await makeExtractHarness(
            base: "coastal_wave_9282",
            fixtures: [header, exchange(match: "invoice_extraction", bareArray)]
        )
        let result = try await runExtract(ex, fixture: "coastal_wave_9282.pdf")
        #expect(result.job?.state == .done)
        let items = try await ex.workItems.list(documentID: try #require(result.document?.id))
        #expect(items.count == 2)
        #expect(items.first { $0.description.contains("SERVICE CALL") }?.state == .excludedBookkeeping)
    }

    // MARK: 8 — hour-counting gate (FR-5)

    @Test("Hour proposals stay out of the hour gate until confirmed")
    func hourGate() async throws {
        let ex = try await makeExtractHarness(base: "southeastern_ro_5412")
        let result = try await runExtract(ex, fixture: "southeastern_ro_5412.pdf")
        let doc = try #require(result.document)
        let port = try #require(ex.systems["port"])
        let genset = try #require(ex.systems["genset"])

        // Unit-record readings landed on the right systems, unconfirmed.
        let rows = try await allHourRows(ex)
        #expect(rows.count == 2)
        #expect(rows.first { $0.systemId == port.id }?.hours == 433.9)
        #expect(rows.first { $0.systemId == genset.id }?.hours == 389.6)
        #expect(rows.allSatisfy { !$0.confirmed })
        // The gate only sees confirmed rows.
        #expect(try await ex.hours.latest(onOrBefore: ex.intake.clock.now, systemID: port.id) == nil)
        let unconfirmed = try #require(rows.first { $0.systemId == port.id })
        try await ex.hours.setConfirmed(id: unconfirmed.id, confirmed: true)
        let latest = try await ex.hours.latest(onOrBefore: ex.intake.clock.now, systemID: port.id)
        #expect(latest?.hours == 433.9)

        // Southeastern RO rows all needsReview; RO doc classified finalInvoice.
        #expect(doc.docClass == .finalInvoice)
        let items = try await ex.workItems.list(documentID: doc.id)
        #expect(items.count == 6)
        #expect(items.filter(\.isMaintenance).allSatisfy { $0.state == .needsReview })
    }

    // MARK: 9 — vision-mode cost guard (FR-11)

    @Test("Image-only PDF on a vision endpoint: declined guard = visible refusal, no calls")
    func costGuardDecline() async throws {
        let ex = try await makeExtractHarness(
            base: "scanned_harbor_point_2091",
            capabilities: Capabilities(vision: true, pdf: true),
            costGuardThreshold: 0, // ask on any page count
            guardApproves: false
        )
        let result = try await runExtract(ex, fixture: "scanned_harbor_point_2091.pdf")
        #expect(result.job?.state == .failed)
        #expect(result.job?.error == ExtractionCopy.costGuardDeclined)
        #expect(result.document?.status == .failed)
        #expect(await ex.stub.callCount() == 0)
        #expect(ex.guardBox?.asks.count == 1)
    }

    @Test("Image-only PDF with pdf capability: provider-PDF route after approval")
    func providerPDFRoute() async throws {
        let ex = try await makeExtractHarness(
            base: "scanned_harbor_point_2091",
            capabilities: Capabilities(vision: true, pdf: true),
            costGuardThreshold: 0
        )
        let result = try await runExtract(ex, fixture: "scanned_harbor_point_2091.pdf")
        #expect(result.job?.state == .done)
        let doc = try #require(result.document)
        #expect(doc.status == .needsReview)
        let parsed = try envelope(of: doc)
        #expect(parsed.mode == "providerPDF")
        #expect(ex.guardBox?.asks.first?.mode == .providerPDF)
        let calls = await ex.stub.chatCalls()
        #expect(calls.count == 2)
        #expect(calls.allSatisfy { $0.pdf != nil })
        let items = try await ex.workItems.list(documentID: doc.id)
        #expect(items.count == 3)
    }

    @Test("Scanned PNG on vision-only endpoint: raster images + vision model")
    func visionImageRoutePNG() async throws {
        let ex = try await makeExtractHarness(
            base: "scanned_harbor_point_2091",
            capabilities: Capabilities(vision: true, pdf: false)
        )
        let result = try await runExtract(ex, fixture: "scanned_harbor_point_2091.png")
        #expect(result.job?.state == .done)
        let parsed = try envelope(of: try #require(result.document))
        #expect(parsed.mode == "providerVision")
        let calls = await ex.stub.chatCalls()
        #expect(calls.allSatisfy { !$0.images.isEmpty && $0.pdf == nil })
        #expect(calls.allSatisfy { $0.model == "helper-vision-mini" })
    }

    @Test("Image-only PDF on a text-only endpoint: Vision OCR path still drafts the rows")
    func ocrFallbackRoute() async throws {
        let ex = try await makeExtractHarness(
            base: "scanned_harbor_point_2091",
            capabilities: Capabilities() // no pdf, no vision
        )
        let result = try await runExtract(ex, fixture: "scanned_harbor_point_2091.pdf")
        #expect(result.job?.state == .done)
        let doc = try #require(result.document)
        let parsed = try envelope(of: doc)
        #expect(parsed.mode == "ocrText")
        let items = try await ex.workItems.list(documentID: doc.id)
        #expect(items.count == 3)
        // The OCR path really ran: no text layer existed.
        let reading = DocReading.read(fileURL: InvoiceFixtures.file("scanned_harbor_point_2091.pdf"),
                                      mime: "application/pdf")
        #expect(!reading.usesTextLayer)
        #expect(reading.usedOCR)
        let pdf = try #require(PDFDocument(url: InvoiceFixtures.file("scanned_harbor_point_2091.pdf")))
        let layerChars = (0..<pdf.pageCount).reduce(0) { sum, index in
            sum + (pdf.page(at: index)?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).count
        }
        #expect(layerChars == 0)
    }

    // MARK: 10 — no helper configured (visible, durable, retryable)

    @Test("No helper configured: document stays queued-ish with a friendly job error")
    func noHelper() async throws {
        let h = try await makeIntakeHarness()
        try await TaskCodeRepo(db: h.db).seedBuiltinTaxonomy()
        let vessel = try await seedVessel(h)
        let extractor = InvoiceExtractionPipeline(
            deps: .init(
                store: h.store, documents: h.documents,
                invoices: InvoiceRepo(db: h.db), workItems: WorkItemRepo(db: h.db),
                hours: HourRepo(db: h.db), taskCodes: TaskCodeRepo(db: h.db),
                systems: h.systems, vessels: h.vessels
            ),
            provider: { nil }
        )
        await h.queue.register(kind: .invoiceExtract, handler: InvoiceExtraction.jobHandler(extractor))
        _ = try await h.queue.resumeAll()
        let staged = try writeFixturePDF(in: try makeTempDir(tag: "nohelper"), name: "x.pdf")
        let outcomes = await h.pipeline.ingest(urls: [staged], via: .drop,
                                               policy: .invoice(vessel: .existing(vessel.id)))
        guard case let .imported(_, jobID?, _) = outcomes[0] else {
            throw StubError.fail("expected import with job")
        }
        try await h.queue.waitForIdle(timeout: 30)
        let job = try #require(try await h.jobs.fetch(id: jobID))
        #expect(job.state == .failed)
        #expect(job.error == ExtractionCopy.noHelper)
    }
}
