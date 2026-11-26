import Foundation

/// Argument parsing + stdout/stderr policy for the `keelog-eval` binary.
/// Exit codes: 0 all gates pass · 1 gate violation · 2 config/harness error.
public enum EvalCLI {
    public static let usage = """
    keelog-eval — Keelog extraction eval harness (WI-015, docs/04 §5)

      (default)              replay mode: StubProvider recordings, ZERO network,
                             non-zero exit on any docs/04 §5.4 gate violation
      --live                 real provider (requires --base-url + --model; prints
                             the token/price estimate before the first call)
      --base-url <url>       OpenAI-wire endpoint (http:// allowed only for --live)
      --model <name>         model id sent to the endpoint
      --key-env <VAR>        name of the env var holding the API key (default MODEL_API_KEY)
      --vision-model <name>  optional vision model for image routes
      --repeats <n>          runs per fixture; medians reported (live regressions: 3)
      --fixtures <dir>       fixtures root (default Eval/Fixtures/invoices)
      --filter <substring>   run only fixtures whose name contains <substring>
      --json-out <path>      also write the JSON report to <path>
      --price-in-per-mtok <n> / --price-out-per-mtok <n>   $/MTok for the cost estimate
      --help                 this text

    Human table → stderr · JSON report → stdout.
    """

    public struct Parsed {
        public var config: EvalConfig
        public var help: Bool
        public var error: String?
    }

    /// Takes the FULL argv (program name dropped here — tests and `main`
    /// both hand in `CommandLine.arguments`-style lists).
    public static func parse(_ argv: [String]) -> Parsed {
        let args = Array(argv.dropFirst())
        var config = EvalConfig()
        var help = false
        var i = 0
        func next(_ flag: String) -> String? {
            i += 1
            return i < args.count ? args[i] : nil
        }
        while i < args.count {
            switch args[i] {
            case "--help", "-h": help = true
            case "--live": config.live = true
            case "--base-url": config.baseUrl = next(args[i])
            case "--model": config.model = next(args[i])
            case "--key-env": config.keyEnv = next(args[i]) ?? config.keyEnv
            case "--vision-model": config.visionModel = next(args[i])
            case "--repeats":
                guard let v = next(args[i]), let n = Int(v), n >= 1 else {
                    return Parsed(config: config, help: false, error: "--repeats needs an integer ≥ 1")
                }
                config.repeats = n
            case "--fixtures":
                if let v = next(args[i]) { config.fixturesDir = URL(fileURLWithPath: v) }
            case "--filter": config.fixturesFilter = next(args[i])
            case "--json-out":
                if let v = next(args[i]) { config.jsonOut = URL(fileURLWithPath: v) }
            case "--price-in-per-mtok":
                guard let v = next(args[i]), let d = Double(v) else {
                    return Parsed(config: config, help: false, error: "--price-in-per-mtok needs a number")
                }
                config.priceInPerMTok = d
            case "--price-out-per-mtok":
                guard let v = next(args[i]), let d = Double(v) else {
                    return Parsed(config: config, help: false, error: "--price-out-per-mtok needs a number")
                }
                config.priceOutPerMTok = d
            default:
                return Parsed(config: config, help: false,
                              error: "unknown argument: \(args[i])")
            }
            i += 1
        }
        return Parsed(config: config, help: help, error: nil)
    }

    /// Entry point. Prints the human table (stderr) and the JSON report
    /// (stdout); returns the process exit code.
    public static func main(_ args: [String]) async -> Int32 {
        let parsed = parse(args)
        if parsed.help {
            print(usage)
            return 0
        }
        if let error = parsed.error {
            FileHandle.standardError.write("error: \(error)\n\n\(usage)\n".data(using: .utf8)!)
            return 2
        }
        switch await EvalRunner.run(config: parsed.config) {
        case let .configError(message):
            FileHandle.standardError.write("error: \(message)\n".data(using: .utf8)!)
            return 2
        case let .pass(report), let .gateFailure(report):
            let table = ReportTable.render(report)
            FileHandle.standardError.write((table + "\n").data(using: .utf8)!)
            if let json = try? report.encodedJSON() {
                print(json)
            }
            return report.passed ? 0 : 1
        }
    }
}
