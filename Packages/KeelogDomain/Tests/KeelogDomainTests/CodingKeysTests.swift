import Foundation
import Testing

@testable import KeelogDomain

/// WI-002 AC: "CodingKeys match JSON spec casing (camelCase, spec §4 field
/// names) so persistence/interchange share them." Decodes the docs/05 §7
/// example fragments into the domain types.
///
/// Note for dependents (also in the WI-002 report): JSON spec §4 objects omit
/// `vesselId` (implied by nesting under the vessel) and `storedPath`/
/// `dedupeKey`/`documentId` on some objects. The domain types mirror the DDL
/// (NOT NULL columns), so these tests inject those fields — that is exactly
/// what the WI-004 repos do when decoding rows, and what the WI-010 importer
/// does when flattening nested JSON.
@Suite("CodingKeys — JSON spec §4/§7 conformance")
struct CodingKeysTests {
    // MARK: helpers

    /// Accepts both `YYYY-MM-DD` and full `...T...Z` UTC strings.
    /// NOTE for WI-004/WI-010: the persist layer needs this same strategy —
    /// plain `.iso8601` cannot parse the spec's date-only fields.
    static func dateStrategy() -> JSONDecoder.DateDecodingStrategy {
        .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            let formatter = ISO8601DateFormatter()
            if let date = formatter.date(from: text) { return date }
            let dayFormatter = DateFormatter()
            dayFormatter.dateFormat = "yyyy-MM-dd"
            dayFormatter.timeZone = TimeZone(identifier: "UTC")
            guard let date = dayFormatter.date(from: text) else {
                throw DecodingError.dataCorruptedError(
                    in: container, debugDescription: "Unrecognized ISO-8601 date: \(text)")
            }
            return date
        }
    }

    private func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = Self.dateStrategy()
        return d
    }

    private func object(_ json: String) throws -> [String: Any] {
        let data = Data(json.utf8)
        guard let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.propertyListReadCorrupt)
        }
        return dict
    }

    private func data(_ dict: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: dict)
    }

    // MARK: §3 vessel + systems

    @Test("vessel object decodes (extra nested arrays ignored, §1 forward-compat)")
    func vessel() throws {
        let json = """
        { "id": "6e0c4a10-2b47-4a1b-9a5f-9a52f0f6d3aa",
          "name": "Second Wind", "make": "Sea Ray", "model": "280 Sundancer",
          "year": 2007, "hullId": null, "notes": null, "archived": false,
          "createdAt": "2026-01-04T12:00:00Z",
          "systems": [], "documents": [], "workItems": [], "hourEntries": [],
          "maintenanceItems": [], "partsIndex": [], "matches": [] }
        """
        let vessel = try decoder().decode(Vessel.self, from: Data(json.utf8))
        #expect(vessel.id == UUID(uuidString: "6E0C4A10-2B47-4A1B-9A5F-9A52F0F6D3AA"))
        #expect(vessel.name == "Second Wind")
        #expect(vessel.make == "Sea Ray")
        #expect(vessel.model == "280 Sundancer")
        #expect(vessel.year == 2007)
        #expect(vessel.hullId == nil)
        #expect(vessel.notes == nil)
        #expect(vessel.archived == false)
    }

    @Test("systems[] fields match spec §3 (vesselId injected from parent)")
    func system() throws {
        var dict = try object("""
        {"id":"11111111-1111-4111-8111-111111111111","kind":"engine","name":"Port — Volvo Penta 5.7","sort":10}
        """)
        dict["vesselId"] = UUID().uuidString
        let node = try decoder().decode(SystemNode.self, from: data(dict))
        #expect(node.kind == .engine)
        #expect(node.name == "Port — Volvo Penta 5.7")
        #expect(node.sort == 10)
    }

    // MARK: §4.a documents + invoice

    @Test("documents[] fields match spec §4.a (storedPath injected, data/extraction ignored)")
    func document() throws {
        var dict = try object("""
        { "id": "33333333-3333-4333-8333-333333333333",
          "kind": "invoice", "manualKind": null,
          "filename": "Invoice 9282.pdf", "mime": "application/pdf",
          "sha256": "9f2c", "importedAt": "2026-06-12T14:02:11Z",
          "status": "done", "docClass": "finalInvoice",
          "invoice": null, "extraction": null, "data": "JVBERi0xLjQK" }
        """)
        dict["storedPath"] = "33/33333333-3333-4333-8333-333333333333.pdf"
        let doc = try decoder().decode(VesselDocument.self, from: data(dict))
        #expect(doc.kind == .invoice)
        #expect(doc.manualKind == nil)
        #expect(doc.status == .done)
        #expect(doc.docClass == .finalInvoice)
        #expect(doc.mime == "application/pdf")
    }

    @Test("invoice object decodes with defaults for absent currency/paymentStatus")
    func invoiceHeader() throws {
        var full = try object("""
        {"vendor": "Coastal Wave Marine", "invoiceNo": "9282", "invoiceDate": "2026-06-05",
         "subtotal": 1352.41, "tax": 144.98, "total": 1497.39, "currency": "USD", "paymentStatus": "paid"}
        """)
        full["documentId"] = "33333333-3333-4333-8333-333333333333"
        full["dedupeKey"] = "coastalwavemarine|9282|2026-06-05|1497.39"
        let header = try decoder().decode(InvoiceHeader.self, from: data(full))
        #expect(header.vendor == "Coastal Wave Marine")
        #expect(header.invoiceNo == "9282")
        #expect(header.total == 1497.39)
        #expect(header.paymentStatus == .paid)

        var sparse = full
        sparse.removeValue(forKey: "currency")
        sparse.removeValue(forKey: "paymentStatus")
        let defaulted = try decoder().decode(InvoiceHeader.self, from: data(sparse))
        #expect(defaulted.currency == "USD")
        #expect(defaulted.paymentStatus == .unknown)
    }

    // MARK: §4.b–d

    @Test("workItems[] fields match spec §4.b exactly (provenance{documentId,page,quote})")
    func workItem() throws {
        var dict = try object("""
        { "id": "44444444-4444-4444-8444-444444444444",
          "systemId": "11111111-1111-4111-8111-111111111111",
          "documentId": "33333333-3333-4333-8333-333333333333",
          "performedOn": "2026-06-05",
          "description": "Replace exhaust manifold drain fittings",
          "partNumber": "710-22-863786A1", "qty": 2, "unitCost": 118.50, "lineCost": 237.00,
          "taskCode": "exhaust_manifold_service",
          "state": "confirmed", "isMaintenance": true, "source": "extraction",
          "provenance": {"documentId": "33333333-3333-4333-8333-333333333333",
                          "page": 1, "quote": "FITTING, DRAIN 710-22-863786A1"},
          "createdAt": "2026-06-12T14:05:40Z", "updatedAt": "2026-06-12T14:09:02Z" }
        """)
        dict["vesselId"] = UUID().uuidString
        let item = try decoder().decode(WorkItem.self, from: data(dict))
        #expect(item.provenance != nil)
        #expect(item.description == "Replace exhaust manifold drain fittings")
        #expect(item.unitCost == 118.50)
        #expect(item.lineCost == 237.00)
        #expect(item.taskCode == "exhaust_manifold_service")
        #expect(item.state == .confirmed)
        #expect(item.isMaintenance == true)
        #expect(item.source == .extraction)
        #expect(item.provenance?.page == 1)
        #expect(item.provenance?.quote == "FITTING, DRAIN 710-22-863786A1")
        #expect(item.provenance?.documentId
            == UUID(uuidString: "33333333-3333-4333-8333-333333333333"))
    }

    @Test("hourEntries[] fields match spec §4.c")
    func hourEntry() throws {
        var dict = try object("""
        {"id":"55555555-5555-4555-8555-555555555555","systemId":"22222222-2222-4222-8222-222222222222",
         "hours":4.8,"recordedOn":"2026-09-30","source":"manual","note":"genset hour meter","confirmed":true}
        """)
        dict["vesselId"] = UUID().uuidString
        let entry = try decoder().decode(HourEntry.self, from: data(dict))
        #expect(entry.hours == 4.8)
        #expect(entry.source == .manual)
        #expect(entry.note == "genset hour meter")
        #expect(entry.confirmed == true)
    }

    @Test("maintenanceItems[] fields match spec §4.d incl. interval bundle")
    func maintenanceItem() throws {
        var dict = try object("""
        { "id": "66666666-6666-4666-8666-666666666666", "systemId": "11111111-1111-4111-8111-111111111111",
          "title": "Engine oil & filter change", "detail": null, "taskCode": "oil_change",
          "partNumbers": ["863777T"], "intervalMonths": 12, "intervalHours": 100, "dueMonth": null,
          "warnDays": 30, "baselineDate": null, "baselineHours": null,
          "basis": "manual", "state": "confirmed", "enabled": true,
          "provenance": {"documentId": "77777777-7777-4777-8777-777777777777", "page": 42,
                          "quote": "Change engine oil and filter every 100 hours or annually, whichever occurs first."} }
        """)
        dict["vesselId"] = UUID().uuidString
        let item = try decoder().decode(MaintenanceItem.self, from: data(dict))
        #expect(item.title == "Engine oil & filter change")
        #expect(item.detail == nil)
        #expect(item.partNumbers == ["863777T"])
        #expect(item.warnDays == 30)
        #expect(item.baselineDate == nil)
        #expect(item.basis == .manual)
        #expect(item.state == .confirmed)
        #expect(item.enabled == true)
        #expect(item.interval == Interval(months: 12, hours: 100, calendarMonth: nil))
        #expect(item.interval.triggers() == [.months(12), .hours(100)])
        #expect(item.provenance?.page == 42)
    }

    // MARK: encode side — key names as persistence/interchange will see them

    @Test("encoded key sets are exactly the DDL/JSON camelCase names")
    func encodedKeyNames() throws {
        // NOTE: synthesized Encodable omits nil/absent optionals; feed fully
        // populated values so every CodingKey is exercised. The canonical
        // JSON writer (null-vs-omit rules, docs/05 §Canonical form) is a
        // WI-010 concern — these names are what it must use.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let now = Date(timeIntervalSince1970: 0)
        let u = UUID()

        func keys<T: Encodable>(of value: T) throws -> Set<String> {
            let dict = try JSONSerialization.jsonObject(with: encoder.encode(value)) as? [String: Any]
            return Set(dict.map { Array($0.keys) } ?? [])
        }
        let prov = Provenance(documentId: u, page: 1, quote: "q", url: "http://x", sourceName: "s")

        #expect(try keys(of: Vessel(
            name: "x", make: "m", model: "mo", year: 2007, hullId: "h", notes: "n", createdAt: now
        )) == [
            "id", "name", "make", "model", "year", "hullId", "notes", "archived", "createdAt",
        ])
        #expect(try keys(of: SystemNode(vesselId: UUID(), kind: .engine, name: "e", sort: 1)) == [
            "id", "vesselId", "kind", "name", "sort",
        ])
        #expect(try keys(of: VesselDocument(
            vesselId: u, kind: .invoice, manualKind: .engine, filename: "f", mime: "m",
            sha256: "s", storedPath: "p", importedAt: now, status: .done,
            docClass: .finalInvoice, classBasis: prov, rawExtraction: "{}"
        )) == [
            "id", "vesselId", "kind", "manualKind", "filename", "mime", "sha256",
            "storedPath", "importedAt", "status", "docClass", "classBasis", "rawExtraction",
        ])
        #expect(try keys(of: InvoiceHeader(
            documentId: UUID(), vendor: "v", invoiceNo: "1", invoiceDate: now,
            subtotal: 1, tax: 1, total: 2, currency: "USD", paymentStatus: .paid, dedupeKey: "k"
        )) == [
            "documentId", "vendor", "invoiceNo", "invoiceDate", "subtotal", "tax",
            "total", "currency", "paymentStatus", "dedupeKey",
        ])
        #expect(try keys(of: WorkItem(
            vesselId: u, systemId: u, documentId: u, performedOn: now, description: "d",
            partNumber: "p", qty: 1, unitCost: 1, lineCost: 1, taskCode: "other",
            state: .draft, source: .manual, provenance: prov, createdAt: now, updatedAt: now
        )) == [
            "id", "vesselId", "systemId", "documentId", "performedOn", "description",
            "partNumber", "qty", "unitCost", "lineCost", "taskCode", "state",
            "isMaintenance", "source", "provenance", "createdAt", "updatedAt",
        ])
        #expect(try keys(of: HourEntry(
            vesselId: u, systemId: u, hours: 1, recordedOn: now, source: .manual, note: "n", confirmed: true
        )) == ["id", "vesselId", "systemId", "hours", "recordedOn", "source", "note", "confirmed"])
        #expect(try keys(of: MaintenanceItem(
            vesselId: u, systemId: u, title: "t", detail: "d", taskCode: "oil_change",
            partNumbers: ["p"], intervalMonths: 1, intervalHours: 1, dueMonth: 4, warnDays: 30,
            baselineDate: now, baselineHours: 1, basis: .user, state: .draft, provenance: prov, enabled: true
        )) == [
            "id", "vesselId", "systemId", "title", "detail", "taskCode", "partNumbers",
            "intervalMonths", "intervalHours", "dueMonth", "warnDays", "baselineDate",
            "baselineHours", "basis", "state", "provenance", "enabled",
        ])
        #expect(try keys(of: PartRef(
            vesselId: u, documentId: u, partNumber: "p", name: "n", systemId: u, provenance: prov
        )) == [
            "id", "vesselId", "documentId", "partNumber", "name", "systemId", "provenance",
        ])
        #expect(try keys(of: WorkMatch(
            maintenanceItemId: u, workItemId: u, method: .partNumber, score: 1, confirmed: true
        )) == ["id", "maintenanceItemId", "workItemId", "method", "score", "confirmed"])
        #expect(try keys(of: JobRecord(
            vesselId: u, kind: .invoiceExtract, state: .queued, progressDone: 0, progressTotal: 1,
            detail: "d", error: "e", payload: "{}", createdAt: now, updatedAt: now
        )) == [
            "id", "vesselId", "kind", "state", "progressDone", "progressTotal",
            "detail", "error", "payload", "createdAt", "updatedAt",
        ])
        #expect(try keys(of: ProviderEndpoint(
            label: "l", wire: .openai, baseUrl: "x", enabled: true, allowInsecure: false,
            defaultModel: "m", visionModel: "v",
            capabilities: .init(vision: true, pdf: true, webSearch: false, listModels: true)
        )) == [
            "id", "label", "wire", "baseUrl", "enabled", "allowInsecure",
            "defaultModel", "visionModel", "capabilities",
        ])
        #expect(try keys(of: ProviderEndpoint.Capabilities(vision: true, pdf: true, webSearch: true, listModels: true)) == [
            "vision", "pdf", "webSearch", "listModels",
        ])
        // DDL column name kept for TaskCode.group (not a JSON-spec entity):
        #expect(try keys(of: TaskCode(code: "oil_change", label: "l", group: "Engine")) == ["code", "label", "grp", "builtin"])
    }
}

/// Enum raw values are wire contracts (DDL §5 comments + docs/05 §3/§4).
/// Unknown strings must throw so the importer can refuse+report (docs/05 §1).
@Suite("Enum raw values + strict decoding")
struct EnumContractTests {
    @Test("raw values match DDL/JSON spec exactly")
    func rawValues() {
        #expect(SystemNode.SystemKind.drivetrain.rawValue == "drivetrain")
        #expect(Set(SystemNode.SystemKind.allCases.map(\.rawValue)) ==
            Set(["engine", "genset", "drivetrain", "hull", "electrical", "fuel", "steering", "safety", "other"]))
        #expect(Set(VesselDocument.DocumentStatus.allCases.map(\.rawValue)) ==
            Set(["pending", "queued", "running", "needsReview", "done", "failed", "refusedDuplicate"]))
        #expect(Set(VesselDocument.DocumentClass.allCases.map(\.rawValue)) ==
            Set(["finalInvoice", "estimate", "deposit", "manual", "unclear"]))
        #expect(Set(VesselDocument.ManualKind.allCases.map(\.rawValue)) ==
            Set(["owner", "engine", "generator", "parts", "wiring", "other"]))
        #expect(Set(InvoiceHeader.PaymentStatus.allCases.map(\.rawValue)) ==
            Set(["paid", "unpaid", "unknown"]))
        #expect(Set(WorkItem.State.allCases.map(\.rawValue)) ==
            Set(["draft", "needsReview", "confirmed", "rejected", "excludedBookkeeping", "pendingEstimate"]))
        #expect(Set(WorkItem.Source.allCases.map(\.rawValue)) ==
            Set(["extraction", "manual", "estimateConfirmed"]))
        #expect(Set(HourEntry.Source.allCases.map(\.rawValue)) == Set(["manual", "extracted"]))
        #expect(Set(MaintenanceItem.Basis.allCases.map(\.rawValue)) ==
            Set(["manual", "web", "user", "modelInferred"]))
        #expect(Set(MaintenanceItem.State.allCases.map(\.rawValue)) ==
            Set(["draft", "needsReview", "confirmed", "rejected"]))
        #expect(Set(WorkMatch.Method.allCases.map(\.rawValue)) ==
            Set(["partNumber", "taxonomy", "model", "user"]))
        #expect(Set(JobRecord.Kind.allCases.map(\.rawValue)) ==
            Set(["invoiceExtract", "manualLearn", "scheduleLookup", "partEnrich"]))
        #expect(Set(JobRecord.State.allCases.map(\.rawValue)) ==
            Set(["queued", "running", "paused", "done", "failed", "cancelled"]))
        #expect(Set(ProviderEndpoint.WireFormat.allCases.map(\.rawValue)) == Set(["anthropic", "openai"]))
        #expect(Set(ScheduleStatus.allCases.map(\.rawValue)) ==
            Set(["upcoming", "due", "overdue", "needsInput", "disabled"]))
        // WI-013 adds the model-assist toggle (default off); WI-014 adds
        // the first-run tour flag (default off ⇒ a fresh install sees it).
        #expect(Set(SettingsKey.allCases.map(\.rawValue)) ==
            Set(["currentVesselId", "askEveryImport", "matchingModelAssist", "onboardingCompleted"]))
    }

    @Test("unknown enum strings throw (importer refuses per spec §1)")
    func unknownThrows() {
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(WorkItem.State.self, from: Data("\"bogus\"".utf8))
        }
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(ScheduleStatus.self, from: Data("\"partial\"".utf8))
        }
        #expect(throws: (any Error).self) {
            try JSONDecoder().decode(SystemNode.SystemKind.self, from: Data("\"drvetrain\"".utf8))
        }
    }
}
