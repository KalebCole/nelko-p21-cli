import Foundation

public struct CLIReply {
    public let stdout: String
    public let stderr: String
    public let exitCode: Int32
}

private enum OutputMode { case human, json, plain }

private struct Invocation {
    var command: Command?
    var flags: [Flag: [String]] = [:]
    var help = false

    func has(_ flag: Flag) -> Bool { flags[flag] != nil }
    func value(_ flag: Flag) -> String? { flags[flag]?.first }

    func request(environment: [String: String]) throws -> OperationRequest {
        guard let command else { throw OperationFailure(.invalidRequest, "Choose a command.") }
        switch command {
        case .version: return .version
        case .schema: return .schema
        case .devices: return .devices
        case .doctor: return .doctor
        case .status: return .status(try connection(environment))
        case .battery: return .battery(try connection(environment))
        case .config: return .config(try settings(), try connection(environment))
        case .preview: return .preview(try label(), try file(.out))
        case .encode: return .encode(try label(), try file(.out))
        case .print: return .print(try label(), try connection(environment))
        case .printBatch:
            let count: Int
            if let raw = value(.maxCount) {
                guard let parsed = Int(raw), (1...500).contains(parsed) else {
                    throw OperationFailure(.invalidRequest, "--max-count must be an integer from 1 to 500.")
                }
                count = parsed
            } else {
                count = 50
            }
            return .batch(try file(.file), maximum: count, try connection(environment))
        }
    }

    private func settings() throws -> P21Settings {
        var settings = P21Settings()
        if let value = value(.timeout) {
            guard let timer = AutoOffTimer.allCases.first(where: { String($0.minutes) == value }) else {
                throw OperationFailure(.invalidRequest, "--timeout must be 0, 15, 30, or 60 minutes.")
            }
            settings.timer = timer
        }
        if let value = value(.beep) {
            guard value == "on" || value == "off" else {
                throw OperationFailure(.invalidRequest, "--beep must be on or off.")
            }
            settings.beep = value == "on"
        }
        return settings
    }

    private func connection(_ environment: [String: String]) throws -> ConnectionOptions {
        if value(.device) == "" { throw OperationFailure(.invalidRequest, "--device cannot be empty.") }
        let envValue = environment["NELKO_P21_DEVICE"].flatMap { $0.isEmpty ? nil : $0 }
        var timing = ProtocolTiming()
        timing.openTimeout = try seconds(.aclTimeout) ?? timing.openTimeout
        timing.ackTimeout = try seconds(.ackTimeout) ?? timing.ackTimeout
        timing.readinessTimeout = try seconds(.readyTimeout) ?? timing.readinessTimeout
        return ConnectionOptions(selector: value(.device) ?? envValue, confirmed: has(.yes), timing: timing)
    }

    private func seconds(_ flag: Flag) throws -> TimeInterval? {
        guard let raw = value(flag) else { return nil }
        guard let number = Double(raw), (0.05...60).contains(number) else {
            throw OperationFailure(.invalidRequest, "\(flag.names[0]) must be between 0.05 and 60 seconds.")
        }
        return number
    }

    private func file(_ flag: Flag) throws -> URL {
        guard let path = value(flag), OperationCatalog.validPath(path) else {
            throw OperationFailure(.invalidRequest, "Supply a nonempty file path with \(flag.names[0]).")
        }
        return URL(fileURLWithPath: path).absoluteURL
    }

    private func label() throws -> LabelRequest {
        if has(.png), !has(.text) { return .png(try file(.png)) }
        if let text = flags[.text], !has(.png) { return .text(text) }
        throw OperationFailure(.invalidRequest, "Supply exactly one label input: --png or one or more --text flags.")
    }
}

public struct CommandLineAdapter {
    private let catalog: OperationCatalog
    private static let optionNames = Dictionary(uniqueKeysWithValues:
        Flag.allCases.flatMap { flag in flag.names.map { ($0, flag) } })

    public init(catalog: OperationCatalog) { self.catalog = catalog }

    public func run(_ arguments: [String], environment: [String: String] = [:],
                    stdoutIsTTY: Bool = false, stderrIsTTY: Bool = false) -> CLIReply {
        var invocation = Invocation()
        var invalid: OperationFailure?
        var index = 0

        // Collect recognized output flags even when an earlier argument is invalid.
        while index < arguments.count {
            let argument = arguments[index]
            index += 1
            if let flag = Self.optionNames[argument] {
                if flag.value != nil {
                    guard index < arguments.count else {
                        invalid = invalid ?? OperationFailure(.invalidRequest, "Missing a value for \(flag.names[0]).")
                        continue
                    }
                    if invocation.has(flag), flag != .text {
                        invalid = invalid ?? OperationFailure(.invalidRequest, "Pass \(flag.names[0]) only once.")
                    }
                    invocation.flags[flag, default: []].append(arguments[index])
                    index += 1
                } else {
                    invocation.flags[flag] = []
                }
            } else if argument == "help", invocation.command == nil, !invocation.help {
                invocation.help = true
            } else if let command = Command.allCases.first(where: { $0.names.contains(argument) }), invocation.command == nil {
                invocation.command = command
            } else {
                invalid = invalid ?? OperationFailure(.invalidRequest, "Unrecognized command, flag, or positional argument.")
            }
        }

        let mode: OutputMode = invocation.has(.json) ? .json : invocation.has(.plain) ? .plain : stdoutIsTTY ? .human : .json
        let color = invocation.value(.color) ?? "auto"
        let dryRun = invocation.has(.dryRun)
        let help = invocation.help || invocation.has(.help) || arguments.isEmpty
        let operation = invocation.command?.operation ?? "p21.cli"

        do {
            if let invalid { throw invalid }
            if invocation.has(.plain), invocation.has(.json) {
                throw OperationFailure(.invalidRequest, "Choose either JSON or plain output.")
            }
            guard ["auto", "always", "never"].contains(color) else {
                throw OperationFailure(.invalidRequest, "--color accepts auto, always, or never.")
            }
            guard Set(invocation.flags.keys).isSubset(of: Set(Flag.global + (invocation.command?.flags ?? []))) else {
                throw OperationFailure(.invalidRequest, "A flag does not apply to this command.")
            }
            let result: OperationResult
            if help {
                let helpText = Self.help(invocation.command)
                result = OperationResult(fields: ["help": .string(helpText)], human: helpText)
            } else {
                result = try catalog.run(invocation.request(environment: environment), dryRun: dryRun)
            }
            return Self.success(result, operation: operation, mode: mode, dryRun: dryRun,
                                resultsOnly: invocation.has(.resultsOnly), color: color == "always" || (color == "auto" && stdoutIsTTY))
        } catch {
            let failure = error as? OperationFailure ?? OperationFailure(.internalError, "Unexpected CLI failure.")
            return Self.failure(failure, operation: operation, mode: mode,
                                color: color == "always" || (color == "auto" && stderrIsTTY))
        }
    }

    private static func help(_ command: Command?) -> String {
        let options = (Flag.global + (command?.flags ?? [])).map { flag in
            "  " + flag.names.joined(separator: ", ") + (flag.value.map { " " + $0 } ?? "") + "\n      " + flag.summary
        }.joined(separator: "\n")
        if let command {
            return "Usage: nelko-p21 \(command.rawValue) [options]\n\n\(command.summary)\n\nOptions:\n\(options)"
        }
        let commands = Command.allCases.map { "  \($0.names.joined(separator: ", "))\t\($0.summary)" }.joined(separator: "\n")
        return "Usage: nelko-p21 COMMAND [options]\n\nCommands:\n\(commands)\n  help [COMMAND]\n\nGlobal options:\n\(options)"
    }

    private static func json(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Catalog values contain only finite numbers and JSON primitives.
        return String(decoding: try! encoder.encode(value), as: UTF8.self)
    }

    private static func tsv(_ value: String) -> String {
        var clean = ""
        for scalar in Privacy.redact(value).unicodeScalars {
            switch scalar {
            case "\\": clean += "\\\\"
            case "\t": clean += "\\t"
            case "\n": clean += "\\n"
            case "\r": clean += "\\r"
            default: clean += Privacy.terminalSafe(String(scalar))
            }
        }
        return clean
    }

    private static func human(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { Privacy.terminalSafe(String($0)) }.joined(separator: "\n")
    }

    private static func success(_ result: OperationResult, operation: String, mode: OutputMode,
                                dryRun: Bool, resultsOnly: Bool, color: Bool) -> CLIReply {
        var output: String
        var diagnostics = ""
        switch mode {
        case .json:
            let value: JSONValue = resultsOnly ? .object(result.fields) : .object([
                "ok": .bool(true), "operation": .string(operation), "dry_run": .bool(dryRun),
                "result": .object(result.fields), "warnings": .array(result.warnings.map(JSONValue.string))
            ])
            output = json(value)
        case .plain:
            var fields = result.fields
            for key in result.plainExpandedFields {
                if case .object(let children) = fields[key] {
                    fields.removeValue(forKey: key)
                    for (name, value) in children { fields["\(key).\(name)"] = value }
                }
            }
            output = fields.keys.sorted().map { key in
                let field = fields[key]!
                if case .string(let value) = field { return "\(key)\t\(tsv(value))" }
                return "\(key)\t\(json(field))"
            }.joined(separator: "\n")
            diagnostics = result.warnings.map { "warning\t\(tsv($0))\n" }.joined()
        case .human:
            output = human(result.human)
            if color { output = "\u{1b}[1m\(output)\u{1b}[0m" }
            diagnostics = result.warnings.map { "Warning: \(Privacy.terminalSafe($0))\n" }.joined()
        }
        return CLIReply(stdout: output + "\n", stderr: diagnostics, exitCode: 0)
    }

    private static func failure(_ failure: OperationFailure, operation: String, mode: OutputMode, color: Bool) -> CLIReply {
        let code = failure.code.rawValue
        let status = failure.exitClass.status
        if mode == .json {
            let envelope: JSONValue = .object(["ok": .bool(false), "operation": .string(operation), "error": failure.json])
            return CLIReply(stdout: json(envelope) + "\n", stderr: "", exitCode: status)
        }
        if mode == .plain {
            return CLIReply(stdout: "", stderr: "error\t\(json(failure.json))\n", exitCode: status)
        }
        var reason = Privacy.terminalSafe(failure.message)
        if case .array(let candidates) = failure.details["candidates"] {
            let choices = candidates.compactMap { candidate -> String? in
                guard case .object(let fields) = candidate, case .string(let name) = fields["name"],
                      case .string(let id) = fields["id"] else { return nil }
                return "\(Privacy.terminalSafe(name)) (\(id))"
            }
            if !choices.isEmpty { reason += " Candidates: " + choices.joined(separator: ", ") + "." }
        }
        if case .integer(let index) = failure.details["stopped_at"],
           case .integer(let count) = failure.details["completed_count"] {
            reason += " Stopped at job \(index); \(count) acknowledged."
        }
        let label = color ? "\u{1b}[31m\(code)\u{1b}[0m" : code
        return CLIReply(stdout: "", stderr: "\(label): \(reason) \(failure.code.hint)\n", exitCode: status)
    }
}
