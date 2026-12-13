import Darwin
import Foundation
import NelkoP21Bluetooth
import NelkoP21Core

let reply = CommandLineAdapter(catalog: OperationCatalog(transport: BluetoothTransport())).run(
    Array(CommandLine.arguments.dropFirst()), environment: ProcessInfo.processInfo.environment,
    stdoutIsTTY: isatty(STDOUT_FILENO) == 1, stderrIsTTY: isatty(STDERR_FILENO) == 1
)
if !reply.stdout.isEmpty { FileHandle.standardOutput.write(Data(reply.stdout.utf8)) }
if !reply.stderr.isEmpty { FileHandle.standardError.write(Data(reply.stderr.utf8)) }
exit(reply.exitCode)
