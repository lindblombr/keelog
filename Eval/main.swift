// WI-015 launcher: delegates to KeelogEvalKit (workspace KeelogEval entry).
import Foundation
import KeelogEvalKit
await exit(EvalCLI.main(CommandLine.arguments))
