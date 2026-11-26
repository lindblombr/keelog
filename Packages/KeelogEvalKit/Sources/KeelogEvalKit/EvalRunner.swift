import Foundation
import KeelogAI
import KeelogPipelines

/// CLI configuration for one `keelog-eval` invocation.
public struct EvalConfig: Sendable, Equatable {
    public var live: Bool
    public var baseUrl: String?
    public var model: String?
    public var keyEnv: String          // ENV VAR NAME holding the key — never the key itself
    public var visionModel: String?
    public var repeats: Int
    public var fixturesFilter: String?
    public var fixturesDir: URL?
    public var jsonOut: URL?
    public var priceInPerMTok: Double? // optional price for the cost estimate
    public var priceOutPerMTok: Double?

    public init(live: Bool = false, baseUrl: String? = nil, model: String? = nil,
                keyEnv: String = "MODEL_API_KEY", visionModel: String? = nil,
                repeats: Int = 1, fixturesFilter: String? = nil, fixturesDir: URL? = nil,
                jsonOut: URL? = nil, priceInPerMTok: Double? = nil, priceOutPerMTok: Double? = nil) {
        self.live = live; self.baseUrl = baseUrl; self.model = model; self.keyEnv = keyEnv
        self.visionModel = visionModel; self.repeats = repeats
        self.fixturesFilter = fixturesFilter; self.fixturesDir = fixturesDir
        self.jsonOut = jsonOut; self.priceInPerMTok = priceInPerMTok
        self.priceOutPerMTok = priceOutPerMTok
    }
}

public enum EvalOutcome: Sendable, Equatable {
    case pass(EvalReport)
    case gateFailure(EvalReport)
    case configError(String)
}

/// Suite orchestration: discover fixtures, run the real pipeline per
/// fixture × repeat, score, median, gate, report, exit code.
public enum EvalRunner {
    /// FR-11-shaped cost guard for `--live`: prints the estimated
    /// token/price **before** any provider call (card: "Cost guard:
    /// --live requires explicit flag; prints estimated token/price before
    /// running").
    public struct CostEstimate: Sendable, Equatable {
        public struct Row: Sendable, Equatable {
            public var fixture: String
            public var input: Int
            public var output: Int
            public init(fixture: String, input: Int, output: Int) {
                self.fixture = fixture; self.input = input; self.output = output
            }
        }
        public var rows: [Row]
        public var totalInput: Int
        public var totalOutput: Int
        public var costUSD: Double?

        public init(rows: [Row], totalInput: Int, totalOutput: Int, costUSD: Double?) {
            self.rows = rows; self.totalInput = totalInput
            self.totalOutput = totalOutput; self.costUSD = costUSD
        }

        public func render(repeats: Int) -> String {
            var lines = ["LIVE cost estimate (before ANY provider call), ×\(repeats) repeat(s):"]
            for row in rows {
                lines.append("  \(row.fixture.padding(toLength: 28, withPad: " ", startingAt: 0)) "
                    + "in \(String(row.input).padding(toLength: 6, withPad: " ", startingAt: 0)) "
                    + "out \(String(row.output).padding(toLength: 6, withPad: " ", startingAt: 0))")
            }
            lines.append("  TOTAL ≈ \(totalInput * repeats) input + \(totalOutput * repeats) output tokens")
            if let costUSD {
                lines.append(String(format: "  ESTIMATED PRICE ≈ $%.4f", costUSD * Double(repeats)))
            } else {
                lines.append("  (no --price-in-per-mtok/--price-out-per-mtok given → price not computed)")
            }
            return lines.joined(separator: "\n")
        }
    }

    public static func costEstimate(for fixtures: [InvoiceFixture],
                                    priceIn: Double?, priceOut: Double?) -> CostEstimate {
        var rows: [CostEstimate.Row] = []
        for fixture in fixtures {
            let recorded = RecordingUsage.tokens(recording: fixture.recordingURL)
            let input: Int
            let output: Int
            if let recorded, recorded.input > 0 {
                input = recorded.input
                output = recorded.output
            } else {
                let mime = fixture.documentURL.pathExtension.lowercased() == "pdf"
                    ? "application/pdf" : "image/png"
                input = TokenEstimate.estimateInput(documentURL: fixture.documentURL, mime: mime)
                output = TokenEstimate.defaultOutput
            }
            rows.append(CostEstimate.Row(fixture: fixture.name, input: input, output: output))
        }
        let totalIn = rows.reduce(0) { $0 + $1.input }
        let totalOut = rows.reduce(0) { $0 + $1.output }
        var cost: Double?
        if let priceIn, let priceOut {
            cost = Double(totalIn) * priceIn / 1_000_000 + Double(totalOut) * priceOut / 1_000_000
        }
        return CostEstimate(rows: rows, totalInput: totalIn, totalOutput: totalOut, costUSD: cost)
    }

    public static func run(config: EvalConfig, gates: GateSet = .defaults) async -> EvalOutcome {
        let started = Date()
        let repeats = max(1, config.repeats)
        let invoices = config.fixturesDir ?? EvalLayout.invoicesDir()
        let fixtures: [InvoiceFixture]
        do {
            fixtures = try FixtureLoader.loadInvoiceFixtures(
                from: invoices,
                requireRecording: !config.live, // replay is the only recorded mode
                filter: config.fixturesFilter
            )
        } catch {
            return .configError("\(error)")
        }
        guard !fixtures.isEmpty else {
            return .configError("no fixtures matched (filter: \(config.fixturesFilter ?? "—"))")
        }

        let estimate = costEstimate(for: fixtures,
                                    priceIn: config.priceInPerMTok,
                                    priceOut: config.priceOutPerMTok)
        var providerInfo = EvalReport.ProviderInfo(kind: "stub-replay", model: nil,
                                                   baseUrl: nil, probedVision: nil, probedPdf: nil)
        var liveSource: EvalProviderSource?

        if config.live {
            guard let baseUrl = config.baseUrl, let model = config.model else {
                return .configError("--live requires --base-url and --model")
            }
            guard let url = URL(string: baseUrl) else {
                return .configError("--base-url is not a URL: \(baseUrl)")
            }
            let key = ProcessInfo.processInfo.environment[config.keyEnv] ?? ""
            if key.isEmpty {
                // Report only the variable NAME — the value never surfaces.
                return .configError("--live: key env var \(config.keyEnv) is unset/empty")
            }
            print(estimate.render(repeats: repeats))
            let client = OpenAIClient(config: ProviderConfig(
                baseURL: url, apiKey: key, defaultModel: model,
                visionModel: config.visionModel,
                // Cleartext http is an explicit, visible eval choice (§10).
                allowInsecure: url.scheme == "http",
                capabilities: Capabilities(vision: true, pdf: true)
            ))
            // §5.3: capability flags verified live once, recorded in report
            // (ping + listModels — non-fatal when the endpoint is offline).
            let prober = CapabilityProbe()
            var probed = Capabilities()
            if await prober.ping(client) {
                probed.vision = true // carried flags: the eval flags the endpoint
                probed.pdf = true
                probed.listModels = await prober.listModels(client) != nil
            } else {
                print("⚠️  capability probe ping failed — assuming text-only "
                    + "(image fixtures will use the on-device OCR-text path)")
            }
            providerInfo = EvalReport.ProviderInfo(kind: "openai-wire", model: model,
                                                   baseUrl: baseUrl, probedVision: probed.vision,
                                                   probedPdf: probed.pdf)
            liveSource = .live(client, probed, visionModel: config.visionModel)
        }

        let usage = UsageRecorder()
        var runsPerRepeat: [[DocMetrics]] = []
        for _ in 0..<repeats {
            var docs: [DocMetrics] = []
            for fixture in fixtures {
                let source = liveSource ?? .replay(recording: fixture.recordingURL)
                let extracted: ExtractedDoc
                do {
                    extracted = try await EvalHarness.runInvoiceFixture(
                        fixture, source: source, usageCounter: usage
                    )
                } catch {
                    // A harness-level refusal is a visible failure, never
                    // silently dropped (docs/04 §4.4 "no silent failure").
                    extracted = ExtractedDoc(
                        fixture: fixture.name, documentStatus: "failed",
                        predictedClass: nil, header: nil, items: [], hours: [],
                        claims: [], mode: nil, pageTexts: [:],
                        autoConfirmedRows: 0, failureMessage: "\(error)"
                    )
                }
                docs.append(DocScorer.score(gold: fixture.gold, extracted: extracted))
            }
            runsPerRepeat.append(docs)
        }
        let docs = SuiteAggregator.median(runsPerRepeat)
        let hardFailures = docs.filter(\.hardFailure).count

        let agg = SuiteAggregator.aggregate(docs)
        let gateResults = GateEvaluator.evaluate(agg, hardFailures: hardFailures,
                                                 gates: gates, live: config.live)

        // Manual axis (WI-012, docs/04 §5.2): recordings replay is
        // recorded-mode-only EVEN IN --live (the manual gold axis has no
        // live baseline yet) and fully deterministic, so it runs ONCE per
        // invocation regardless of --repeats.
        let manualFixtures: [ManualFixture]
        do {
            manualFixtures = try ManualFixtureLoader.loadManualFixtures(
                from: config.fixturesDir.map { $0.appendingPathComponent("manuals", isDirectory: true) }
                    ?? EvalLayout.manualsDir(),
                requireRecording: true,
                filter: config.fixturesFilter
            )
        } catch {
            return .configError("manual fixtures: \(error)")
        }
        var manualDocs: [ManualDocMetrics] = []
        for fixture in manualFixtures {
            do {
                let extracted = try await ManualEvalHarness.runManualFixture(
                    fixture, source: .replay(recording: fixture.recordingURL),
                    usageCounter: usage
                )
                let score = ManualScorer.score(
                    gold: fixture.gold, proposed: extracted.proposed,
                    pageTexts: extracted.pageTexts
                )
                manualDocs.append(ManualDocMetrics(
                    fixture: fixture.name, score: score,
                    drafted: extracted.drafted, confirmedRows: extracted.confirmedRows,
                    failure: extracted.failureMessage
                ))
            } catch {
                // Visible refusal, never a silently green axis.
                manualDocs.append(ManualDocMetrics(fixture: fixture.name, failure: "\(error)"))
            }
        }
        let allGates = gateResults + ManualSuite.gates(manualDocs)
        let passed = allGates.allSatisfy { $0.pass }

        let (actIn, actOut) = await usage.totals()
        let estIn = estimate.totalInput * repeats
        let estOut = estimate.totalOutput * repeats
        var estCost: Double?
        if let pin = config.priceInPerMTok, let pout = config.priceOutPerMTok {
            estCost = Double(estIn) * pin / 1_000_000 + Double(estOut) * pout / 1_000_000
        }

        let report = EvalReport(
            mode: config.live ? "live" : "replay",
            provider: providerInfo,
            promptVersion: InvoicePrompts.promptVersion,
            startedAt: EvalReportDate.utc.string(from: started),
            elapsedMs: Int(Date().timeIntervalSince(started) * 1000),
            repeats: repeats,
            fixtures: fixtures.count,
            metrics: agg,
            docs: docs,
            gates: allGates,
            lineErrorSpread: SuiteAggregator.lineErrorSpread(runsPerRepeat),
            estimatedInputTokens: estIn,
            estimatedOutputTokens: estOut,
            actualInputTokens: actIn,
            actualOutputTokens: actOut,
            estimatedCostUSD: estCost,
            passed: passed,
            manuals: manualDocs
        )

        if let jsonOut = config.jsonOut {
            try? report.encodedJSON().write(to: jsonOut, atomically: true, encoding: .utf8)
        }
        return passed ? .pass(report) : .gateFailure(report)
    }
}

enum EvalReportDate {
    static let utc: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        f.timeZone = TimeZone(identifier: "UTC")
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()
}
