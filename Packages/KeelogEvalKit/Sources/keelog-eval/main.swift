// keelog-eval — WI-015 eval CLI. `make eval` → replay (zero network);
// `--live` is the flagged, cost-estimated human run (docs/04 §5/§9).
import Foundation
import KeelogEvalKit

let code = await EvalCLI.main(CommandLine.arguments)
exit(code)
