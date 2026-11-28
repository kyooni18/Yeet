import Foundation
import YeetCore
import YeetService

// `yeet` runs the subcommands `CLICommands` ports. It prints each result line on stdout. A failure prints on stderr and exits 1,
// as the Rust binary prints it: `yeet: <message>` when `cli::run` handles it, `Error: <message>` for an unknown subcommand.
do {
    let lines = try await CLICommands(config: ConfigStore()).run(Array(CommandLine.arguments.dropFirst()))
    for line in lines {
        print(line)
    }
} catch {
    let text = (error as? CLIError)?.description ?? "yeet: \(error)"
    FileHandle.standardError.write(Data("\(text)\n".utf8))
    exit(1)
}
