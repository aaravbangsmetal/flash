import Foundation

let registry = CheckRegistry()
registerAllChecks(in: registry)

var renderDirectory: String?
let arguments = CommandLine.arguments
if let index = arguments.firstIndex(of: "--render") {
    guard arguments.indices.contains(index + 1) else {
        print("usage: flash-app-test [--render <dir>]")
        exit(2)
    }
    renderDirectory = arguments[index + 1]
}

let exitCode = await runAppTests(registry: registry, renderDirectory: renderDirectory)
exit(exitCode)
