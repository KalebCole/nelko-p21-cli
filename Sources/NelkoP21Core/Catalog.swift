import Foundation

enum Command: String, CaseIterable {
    case version, schema, devices, status, preview, encode, print, printBatch = "print-batch", doctor

    var operation: String { "p21." + rawValue }

    var summary: String {
        switch self {
        case .version: return "Show the CLI version."
        case .schema: return "Describe commands, flags, and errors as data."
        case .devices: return "List matching paired P21 devices without connecting."
        case .status: return "Read readiness and battery bytes over Bluetooth."
        case .preview: return "Render an offline monochrome landscape PNG."
        case .encode: return "Write an offline P21 job file."
        case .print: return "Submit one job and wait for acknowledgement."
        case .printBatch: return "Submit jobs from a local NDJSON file in one session."
        case .doctor: return "Check the OS, Bluetooth transport availability, and paired P21 count without connecting."
        }
    }

    var flags: [Flag] {
        switch self {
        case .version, .schema, .devices, .doctor: return []
        case .preview, .encode: return [.png, .text, .out]
        case .status: return [.yes, .device, .aclTimeout]
        case .print: return [.png, .text, .yes, .device, .aclTimeout, .ackTimeout]
        case .printBatch: return [.file, .maxCount, .yes, .device, .aclTimeout, .readyTimeout, .ackTimeout]
        }
    }
}

enum Flag: String, CaseIterable {
    case json, plain, dryRun = "dry-run", resultsOnly = "results-only", noInput = "no-input", color, help
    case device, yes, png, text, out, file, maxCount = "max-count"
    case ackTimeout = "ack-timeout", readyTimeout = "ready-timeout", aclTimeout = "acl-timeout"

    static let global: [Flag] = [.json, .plain, .dryRun, .resultsOnly, .noInput, .color, .help]

    var names: [String] {
        let long = "--" + rawValue
        switch self {
        case .json: return [long, "-j"]
        case .plain: return [long, "-p"]
        case .dryRun: return [long, "-n"]
        case .help: return [long, "-h"]
        default: return [long]
        }
    }

    var value: String? {
        switch self {
        case .device: return "NAME_OR_ID_OR_ADDRESS"
        case .png, .out, .file: return "FILE"
        case .text: return "LINE"
        case .ackTimeout, .readyTimeout, .aclTimeout: return "SECONDS"
        case .color: return "auto|always|never"
        case .maxCount: return "COUNT"
        default: return nil
        }
    }

    var summary: String {
        switch self {
        case .json: return "Emit one JSON document to stdout. Default when stdout is not a TTY."
        case .plain: return "Emit stable TSV without color."
        case .dryRun: return "Describe the action without opening Bluetooth or writing output files."
        case .resultsOnly: return "Emit only the result object on JSON success."
        case .noInput: return "Never prompt. This CLI always requires explicit --yes to connect."
        case .color: return "Control color in human mode. Default: auto."
        case .help: return "Show help."
        case .device: return "Select a paired device. Overrides NELKO_P21_DEVICE."
        case .yes: return "Authorize opening Bluetooth for this invocation."
        case .png: return "Use a static PNG as the label input."
        case .text: return "Add a centered bold text line. Repeat up to 8 times."
        case .out: return "Write to a new file at this path."
        case .file: return "Read label requests from this NDJSON file."
        case .maxCount: return "Maximum batch size (1 to 500). Default: 50."
        case .ackTimeout: return "Wait for the first acknowledgement byte (0.05 to 60 s). Default: 3."
        case .readyTimeout: return "Readiness polling budget for subsequent batch jobs (0.05 to 60 s). Default: 15."
        case .aclTimeout: return "Wait for the Bluetooth transport to clear and retry a busy open (0.05 to 60 s). Default: 5."
        }
    }

    var schema: JSONValue {
        .object([
            "names": .array(names.map(JSONValue.string)), "value": value.map(JSONValue.string) ?? .null,
            "repeatable": .bool(self == .text), "description": .string(summary)
        ])
    }
}

struct OperationResult {
    let fields: [String: JSONValue]
    let human: String
    var warnings: [String] = []
}

struct ConnectionOptions {
    let selector: String?
    let confirmed: Bool
    let timing: ProtocolTiming
}

enum OperationRequest {
    case version, schema, devices, doctor
    case status(ConnectionOptions)
    case preview(LabelRequest, URL), encode(LabelRequest, URL)
    case print(LabelRequest, ConnectionOptions)
    case batch(URL, maximum: Int, ConnectionOptions)
}

public struct OperationCatalog {
    static let version = "0.0.1"
    private let transport: any Transport
    private let clock: ProtocolClock

    public init(transport: any Transport) {
        self.init(transport: transport, clock: ProtocolClock())
    }

    init(transport: any Transport, clock: ProtocolClock) {
        self.transport = transport
        self.clock = clock
    }

    func run(_ request: OperationRequest, dryRun: Bool) throws -> OperationResult {
        switch request {
        case .version:
            return OperationResult(fields: ["version": .string(Self.version)], human: "nelko-p21 \(Self.version)")
        case .schema:
            return OperationResult(fields: Self.schema, human: "CLI schema \(Self.version). Run schema --json for the full contract.")
        case .devices:
            if dryRun { return plan("list_paired_candidates", human: "Would list paired P21 candidates.") }
            let candidates = Discovery.candidates(transport)
            let lines = candidates.map { "\($0.name) (\($0.id))" }
            return OperationResult(fields: ["devices": .array(candidates.map { .object($0.fields) })],
                                   human: lines.isEmpty ? "No paired P21 candidates." : lines.joined(separator: "\n"))
        case .doctor:
            if dryRun { return plan("check_environment", human: "Would check the local environment.") }
            let available = transport.isAvailable
            let count = available ? Discovery.candidates(transport).count : 0
            return OperationResult(fields: [
                "macos_version": .string(ProcessInfo.processInfo.operatingSystemVersionString),
                "bluetooth_framework_available": .bool(available), "paired_p21_count": .integer(count)
            ], human: "\(ProcessInfo.processInfo.operatingSystemVersionString); Bluetooth transport " +
                "\(available ? "available" : "unavailable"); paired P21 candidates: \(count).")
        case .preview(let label, let output):
            let data = try Renderer.previewPNG(Renderer.render(label))
            if !dryRun { try Self.writeNew(data, to: output, failure: .renderFailed) }
            return OperationResult(fields: [
                "output": .string(output.path), "png_bytes": .integer(data.count),
                "width": .integer(Renderer.width), "height": .integer(Renderer.height)
            ], human: "\(dryRun ? "Would write" : "Wrote") a 284 by 96 preview to \(output.path).")
        case .encode(let label, let output):
            let job = try PreparedJob(label)
            if !dryRun { try Self.writeNew(job.data, to: output, failure: .encodeFailed) }
            return OperationResult(fields: job.fields.merging(["output": .string(output.path)]) { _, new in new },
                                   human: "\(dryRun ? "Would write" : "Wrote") \(job.data.count) job bytes to \(output.path). SHA-256: \(job.sha256)")
        case .status(let options):
            if dryRun { return plan("query_readiness_and_battery", human: "Would query readiness and battery over Bluetooth.") }
            let (target, proto, session) = try connect(options)
            defer { session.close() }
            let mtu = session.mtu
            let status = try proto.status(session)
            let ready = status.fields["ready"] == .bool(true)
            return OperationResult(fields: status.fields.merging(["device": .object(target.fields), "mtu": .integer(mtu)]) { _, new in new },
                                   human: "\(target.name) (\(target.id)): \(ready ? "ready" : "not ready"). \(status.batterySummary)",
                                   warnings: status.warnings)
        case .print(let label, let options):
            let job = try PreparedJob(label)
            if dryRun {
                return OperationResult(fields: job.fields.merging(["state": .string("planned")]) { _, new in new },
                                       human: "Would submit \(job.data.count) job bytes. SHA-256: \(job.sha256)")
            }
            let (target, proto, session) = try connect(options)
            defer { session.close() }
            let result = try proto.submit(job, session: session, poll: false)
            return OperationResult(fields: result.merging(["device": .object(target.fields)]) { _, new in new },
                                   human: "\(target.name) (\(target.id)): job acknowledged.")
        case .batch(let url, let maximum, let options):
            return try batch(url, maximum: maximum, options: options, dryRun: dryRun)
        }
    }

    private func plan(_ action: String, human: String) -> OperationResult {
        OperationResult(fields: ["action": .string(action), "state": .string("planned")], human: human)
    }

    private func connect(_ options: ConnectionOptions) throws -> (Device, P21Protocol, any Session) {
        guard options.confirmed else {
            throw OperationFailure(.confirmationRequired, "Opening Bluetooth requires --yes.")
        }
        guard transport.isAvailable else {
            throw OperationFailure(.unsupportedTarget, "No Bluetooth transport is available on this platform.")
        }
        let target = try Discovery.resolve(transport, selector: options.selector)
        let proto = P21Protocol(transport: transport, timing: options.timing, clock: clock)
        return (target, proto, try proto.open(target))
    }

    private func batch(_ url: URL, maximum: Int, options: ConnectionOptions, dryRun: Bool) throws -> OperationResult {
        var index = 1
        var results: [JSONValue] = []
        do {
            let jobs = try prepareBatch(url, maximum: maximum, index: &index)
            if dryRun {
                results = jobs.enumerated().map { position, job in
                    .object(job.fields.merging(["index": .integer(position + 1), "state": .string("planned")]) { _, new in new })
                }
                let lines = jobs.enumerated().map { position, job in
                    "\(position + 1): \(job.data.count) job bytes. SHA-256: \(job.sha256)"
                }
                return OperationResult(fields: ["jobs": .array(results), "planned_count": .integer(jobs.count)],
                                       human: (["Would submit \(jobs.count) jobs in one session."] + lines).joined(separator: "\n"))
            }

            index = 1
            let (target, proto, session) = try connect(options)
            defer { session.close() }
            for job in jobs {
                var fields = try proto.submit(job, session: session, poll: index > 1)
                fields["index"] = .integer(index)
                results.append(.object(fields))
                index += 1
            }
            return OperationResult(fields: [
                "jobs": .array(results), "completed_count": .integer(results.count), "device": .object(target.fields)
            ], human: "\(target.name) (\(target.id)): \(results.count) jobs acknowledged.")
        } catch var failure as OperationFailure {
            failure.details["stopped_at"] = .integer(index)
            failure.details["completed_count"] = .integer(results.count)
            failure.details["completed_jobs"] = .array(results)
            failure.details["failed_job_may_have_printed"] = .bool(failure.jobMayHavePrinted)
            failure.jobMayHavePrinted = failure.jobMayHavePrinted || !results.isEmpty
            throw failure
        }
    }

    private func prepareBatch(_ url: URL, maximum: Int, index: inout Int) throws -> [PreparedJob] {
        let input = try readBoundedFile(url, limit: 1_048_576, code: .invalidRequest, kind: "batch")
        guard let text = String(data: input, encoding: .utf8), !text.isEmpty else {
            throw OperationFailure(.invalidRequest, "Expected a nonempty UTF-8 NDJSON batch file.")
        }
        var records = text.utf8.split(separator: 10, omittingEmptySubsequences: false)
        if records.last?.isEmpty == true { records.removeLast() }
        var jobs: [PreparedJob] = []
        for record in records {
            index = jobs.count + 1
            guard index <= maximum else {
                throw OperationFailure(.invalidRequest, "Batch exceeds the configured job count limit.")
            }
            guard record.count <= 16_384,
                  let object = (try? JSONSerialization.jsonObject(with: Data(record))) as? [String: Any],
                  object.count == 1 else {
                throw OperationFailure(.invalidRequest, "Each NDJSON line must be an object with exactly one png or text field.")
            }
            let label: LabelRequest
            if let png = object["png"] as? String, Self.validPath(png) {
                let base = url.deletingLastPathComponent()
                let resolved = URL(fileURLWithPath: png, relativeTo: base).absoluteURL
                label = .png(resolved)
            } else if let lines = object["text"] as? [String] {
                label = .text(lines)
            } else {
                throw OperationFailure(.invalidRequest, "Each NDJSON line needs a png path or an array of text lines.")
            }
            jobs.append(try PreparedJob(label))
        }
        guard !jobs.isEmpty else { throw OperationFailure(.invalidRequest, "The batch has no requests.") }
        return jobs
    }

    static func validPath(_ path: String) -> Bool { !path.isEmpty && !path.utf8.contains(0) }

    private static func writeNew(_ data: Data, to output: URL, failure: ErrorCode) throws {
        let files = FileManager.default
        do {
            // Stage next to the destination and publish a complete file with an exclusive hard link.
            let staging = output.deletingLastPathComponent().appendingPathComponent(".nelko-p21-\(UUID().uuidString)")
            try files.createDirectory(at: staging, withIntermediateDirectories: false)
            defer { try? files.removeItem(at: staging) }
            let artifact = staging.appendingPathComponent("output")
            try data.write(to: artifact)
            do {
                try files.linkItem(at: artifact, to: output)
            } catch let error as NSError where
                        (error.domain == NSCocoaErrorDomain && error.code == NSFileWriteFileExistsError) ||
                        (error.domain == NSPOSIXErrorDomain && error.code == Int(EEXIST)) {
                throw OperationFailure(.outputConflict, "The output path already exists.")
            }
        } catch let error as OperationFailure {
            throw error
        } catch {
            throw OperationFailure(failure, "Could not write a new output file.")
        }
    }

    private static var schema: [String: JSONValue] {
        [
            "version": .string(version),
            "commands": .array(Command.allCases.map { command in
                .object([
                    "name": .string(command.rawValue), "operation": .string(command.operation),
                    "description": .string(command.summary), "flags": .array(command.flags.map(\.schema))
                ])
            }),
            "global_flags": .array(Flag.global.map(\.schema)),
            "help_command": .string("help [COMMAND]"),
            "errors": .array(ErrorCode.allCases.map {
                .object(["code": .string($0.rawValue), "exit_code": .integer(Int($0.exitClass.status)), "hint": .string($0.hint)]
                    .merging($0 == .transportWriteFailed ? ["ambiguous_exit_code": .integer(Int(ExitClass.ambiguous.status))] : [:]) { _, new in new })
            }),
            "exit_codes": .array(ExitClass.allCases.map {
                .object(["code": .integer(Int($0.status)), "description": .string($0.description)])
            }),
            "label_input": .object([
                "exactly_one": .array([.string("--png"), .string("--text")]),
                "png_max_width": .integer(Renderer.width), "png_max_height": .integer(Renderer.height),
                "png_max_bytes": .integer(Renderer.pngLimit),
                "text_max_lines": .integer(8), "text_max_utf8_bytes_per_line": .integer(512)
            ]),
            "batch_input": .object([
                "format": .string("ndjson"), "exactly_one_key": .array([.string("png"), .string("text")]),
                "png_type": .string("path"), "text_type": .string("array of strings"),
                "max_bytes": .integer(1_048_576), "max_bytes_per_line": .integer(16_384),
                "default_max_jobs": .integer(50), "max_configurable_jobs": .integer(500)
            ]),
            "device_environment_variable": .string("NELKO_P21_DEVICE")
        ]
    }
}
