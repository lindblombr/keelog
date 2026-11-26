import Foundation
import KeelogPipelines
import Testing

@testable import KeelogEvalKit

/// The shipped gold set must be internally consistent AND pass every
/// harness rule against the shipped documents — otherwise the CI replay
/// gate is being satisfied by gold errors, not extraction quality.
struct GoldSetTests {
    static let invoices = EvalLayout.invoicesDir()
    static let fixtures: [InvoiceFixture] = try! FixtureLoader.loadInvoiceFixtures(
        from: invoices, requireRecording: true
    )

    @Test("all six WI-008 fixtures discover with gold + recording")
    func discovery() throws {
        #expect(Self.fixtures.count == 6)
        let names = Self.fixtures.map(\.name)
        #expect(names == names.sorted())
        for expected in ["coastal_wave_9282", "deposit_only_4471",
                         "estimate_coastal_wave_4471", "multi_system_mix_771",
                         "scanned_harbor_point_2091", "southeastern_ro_5412"] {
            #expect(names.contains(expected))
        }
    }

    @Test("adding a fixture = drop document + gold JSON, zero code changes")
    func dropInFixture() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("keelog-eval-dropin-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let goldDir = tmp.appendingPathComponent("gold", isDirectory: true)
        let recDir = tmp.appendingPathComponent("stub_recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: goldDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: recDir, withIntermediateDirectories: true)
        let source = Self.fixtures[0]
        try FileManager.default.copyItem(at: source.documentURL,
                                         to: tmp.appendingPathComponent("clone_doc.pdf"))
        try FileManager.default.copyItem(at: source.recordingURL,
                                         to: recDir.appendingPathComponent("clone_doc.stub.json"))
        var gold = source.gold
        gold.fixture = "clone_doc"
        gold.document = "clone_doc.pdf"
        try JSONEncoder().encode(gold)
            .write(to: goldDir.appendingPathComponent("clone_doc.gold.json"))
        let loaded = try FixtureLoader.loadInvoiceFixtures(from: tmp, requireRecording: true)
        #expect(loaded.count == 1)
        #expect(loaded[0].name == "clone_doc")
    }

    @Test("missing recording is a hard discovery error (no silent skip)")
    func missingRecordingThrows() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("keelog-eval-missing-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(
            at: tmp.appendingPathComponent("gold", isDirectory: true),
            withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: Self.fixtures[0].documentURL,
                                         to: tmp.appendingPathComponent("coastal_wave_9282.pdf"))
        try JSONEncoder().encode(Self.fixtures[0].gold)
            .write(to: tmp.appendingPathComponent("gold/coastal_wave_9282.gold.json"))
        #expect(throws: EvalFixtureError.self) {
            _ = try FixtureLoader.loadInvoiceFixtures(from: tmp, requireRecording: true)
        }
    }

    @Test("gold Σ relations match the fixture generator ground truth")
    func sumRelations() throws {
        let coastal = try fixture(named: "coastal_wave_9282")
        let coastalMaint = coastal.gold.goldMaintenanceSubtotal
        let coastalBkpg = coastal.gold.lines.filter { !$0.isMaintenance }
            .reduce(0) { $0 + $1.cost }
        #expect(abs(coastalMaint + coastalBkpg - coastal.gold.header.subtotal!) < 0.005)
        #expect(abs(coastalMaint - 1275.41) < 0.005)

        let multi = try fixture(named: "multi_system_mix_771")
        let multiAll = multi.gold.lines.reduce(0) { $0 + $1.cost }
        #expect(abs(multi.gold.header.subtotal! - multiAll - 18.50) < 0.005) // yellow gap

        let estimate = try fixture(named: "estimate_coastal_wave_4471")
        let rows = estimate.gold.lines.reduce(0) { $0 + $1.cost }
        #expect(abs(rows - estimate.gold.header.total!) > 0.02) // rows deliberately don't sum
        #expect(estimate.gold.docClass == "estimate")

        let deposit = try fixture(named: "deposit_only_4471")
        #expect(deposit.gold.docClass == "deposit")
        #expect(deposit.gold.lines.count == 1)

        let scanned = try fixture(named: "scanned_harbor_point_2091")
        #expect(!scanned.gold.textLayer)
        let scannedSum = scanned.gold.lines.reduce(0) { $0 + $1.cost }
        #expect(abs(scannedSum - scanned.gold.header.total!) < 0.005)
    }

    @Test("every recorded quote is findable on its cited page (provenance gold-check)")
    func recordedQuotesOnPage() throws {
        // Header/class quotes recorded in the WI-008 recordings + every gold
        // line desc must satisfy the deterministic checker against the real
        // document page text (text layer, or Vision OCR for the scan).
        for fixture in Self.fixtures {
            let mime = fixture.documentURL.pathExtension.lowercased() == "pdf"
                ? "application/pdf" : "image/png"
            var pageTexts: [Int: String] = [:]
            for page in DocReading.read(fileURL: fixture.documentURL, mime: mime).pages {
                pageTexts[page.pageNumber] = page.text
            }
            var claims: [ExtractedDoc.QuoteClaim] = fixture.gold.lines.map { line in
                .init(quote: line.desc, page: line.page, field: "line:\(line.desc.prefix(20))")
            }
            // Header/class quotes come straight from the recording.
            let exchanges = try JSONDecoder().decode(
                [StubExchangeShim].self,
                from: Data(contentsOf: fixture.recordingURL))
            for exchange in exchanges where exchange.requestMatch?.contains("invoice_header_extract") == true {
                let header = try JSONDecoder().decode(HeaderEnvelopeShim.self,
                                                      from: Data(exchange.response.text.utf8))
                if let quote = header.classQuote {
                    claims.append(.init(quote: quote, page: header.classPage,
                                        field: "class", pageStrict: false))
                }
                if let fields = header.header {
                    claims.append(contentsOf: Self.claimsOf(fields))
                }
            }
            let result = ProvenanceCheck.verify(claims: claims, pageTexts: pageTexts)
            #expect(result.checked > 0)
            #expect(result.violations.isEmpty, "\(fixture.name): \(result.violations)")
            #expect(result.validity == 1.0, "\(fixture.name)")
        }
    }

    // Minimal decoders for the recording shape (keep this test independent
    // of StubProvider's Codable layout on purpose).
    struct StubExchangeShim: Codable {
        let requestMatch: [String]?
        struct Response: Codable { let text: String }
        let response: Response
    }
    struct HeaderEnvelopeShim: Codable {
        // Only the provenance wrappers matter here; extra `value` keys
        // (String or number) are ignored by JSONDecoder.
        struct Provenanced: Codable {
            let quote: String?
            let page: Int?
        }
        struct Fields: Codable {
            let vendor: Provenanced?
            let invoiceNo: Provenanced?
            let date: Provenanced?
            let subtotal: Provenanced?
            let paymentStatus: Provenanced?
        }
        let docClass: String?
        let classQuote: String?
        let classPage: Int?
        let header: Fields?
    }

    static func claimsOf(_ fields: HeaderEnvelopeShim.Fields) -> [ExtractedDoc.QuoteClaim] {
        var out: [ExtractedDoc.QuoteClaim] = []
        func add(_ field: HeaderEnvelopeShim.Provenanced?, _ name: String) {
            guard let quote = field?.quote else { return }
            out.append(.init(quote: quote, page: field?.page,
                             field: "header.\(name)", pageStrict: false))
        }
        add(fields.vendor, "vendor")
        add(fields.invoiceNo, "invoiceNo")
        add(fields.date, "date")
        add(fields.subtotal, "subtotal")
        add(fields.paymentStatus, "paymentStatus")
        return out
    }

    func fixture(named: String) throws -> InvoiceFixture {
        try #require(Self.fixtures.first { $0.name == named })
    }
}
