import Foundation
#if canImport(Darwin)
import Darwin
#endif

let cliResult = PendantCLI().run(Array(CommandLine.arguments.dropFirst()))

do {
    if !cliResult.standardOutput.isEmpty {
        try FileHandle.standardOutput.write(contentsOf: Data(cliResult.standardOutput.utf8))
    }
    if !cliResult.standardError.isEmpty {
        try FileHandle.standardError.write(contentsOf: Data(cliResult.standardError.utf8))
    }
} catch {
    let diagnostic = Data("error: unable to write command output\n".utf8)
    try? FileHandle.standardError.write(contentsOf: diagnostic)
    #if canImport(Darwin)
    Darwin.exit(4)
    #endif
}

#if canImport(Darwin)
Darwin.exit(cliResult.exitCode)
#endif
