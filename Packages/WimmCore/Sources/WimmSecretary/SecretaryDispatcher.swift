import Foundation
import WimmDomain
import WimmInfrastructure

/// Has an outside agent answer the comments in a document: refuse in private mode, lock, write
/// the task, back up the document, hand over to the executor, verify, record.
/// The agent edits; this type only prepares and checks (`docs/Secretary_Dispatcher.md`).
/// A pass over notes has no agent with tools: `SecretaryAsk.pass`.
public struct SecretaryDispatcher: Sendable {
    public let executor: SecretaryExecutor
    public let wimmCLI: URL
    public var budgetUSD: Double
    public var model: String?
    public var timeout: TimeInterval
    /// Overrides the turn ceiling (`SecretaryTask.maxTurns`).
    public var maxTurns: Int?
    public var effort: String?
    /// The Rust core. No run starts without it.
    public var core: RustCore? = nil
    /// What the CLI lacks for a run (`SecretaryCLICheck`); tests replace it.
    public var cliCheck: @Sendable (URL) async -> [String]

    public init(executor: SecretaryExecutor, wimmCLI: URL, budgetUSD: Double = 2,
                model: String? = nil, timeout: TimeInterval = 20 * 60, maxTurns: Int? = nil, effort: String? = nil,
                cliCheck: @escaping @Sendable (URL) async -> [String] = { cli in
                    await SecretaryCLICheck.missing(cli: cli, environment: SecretaryTask.mcpEnvironment)
                }) {
        self.executor = executor; self.wimmCLI = wimmCLI
        self.budgetUSD = budgetUSD; self.model = model; self.timeout = timeout
        self.maxTurns = maxTurns; self.effort = effort; self.cliCheck = cliCheck
    }

    /// The Wimm CLI an agent may run: `WIMM_CLI_PATH`, `WimmCLI.app` beside
    /// the app, the running CLI itself, then the MCP install. Never the copy
    /// inside `Wimm.app` — its iCloud entitlements get it killed outside the app.
    public static func locateWimmCLI(environment: [String: String] = ProcessInfo.processInfo.environment,
                                     appBundle: URL? = Bundle.main.bundleURL,
                                     runningExecutable: URL? = Bundle.main.executableURL,
                                     home: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)) -> URL? {
        var candidates: [URL] = []
        if let explicit = environment["WIMM_CLI_PATH"], !explicit.isEmpty { candidates.append(URL(fileURLWithPath: explicit)) }
        // A CLI hands out itself. An app takes the one installed copy
        // (`make_cli.sh`), the same one MCP is registered with: a `WimmCLI.app`
        // beside an app installed outside the checkout is whatever was left
        // there, and was once two days older than the code Studio ran.
        if let runningExecutable, runningExecutable.lastPathComponent == "WimmCLI",
           !runningExecutable.path.contains("/Wimm.app/") {
            candidates.append(runningExecutable)
        }
        candidates.append(home.appendingPathComponent(".local/share/wimm/WimmCLI"))
        if let appBundle, appBundle.pathExtension == "app" {
            candidates.append(appBundle.deletingLastPathComponent().appendingPathComponent("WimmCLI.app/Contents/MacOS/WimmCLI"))
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }?.standardizedFileURL
    }

    /// The pending comment threads of a document, ready to run (writes nothing).
    public func prepareComments(document: URL, now: Date = Date()) async throws -> SecretaryTask {
        guard let workspace = SecretaryWorkspace(document: document) else { throw SecretaryError.notAWorkspace(document.path) }
        let snapshot = try await DocumentCommentStore(document: workspace.document).load()
        let pending = snapshot.threads.filter { $0.status == .open }
        guard !pending.isEmpty else { throw SecretaryError.nothingToDo }
        return SecretaryTask(id: SecretaryClock.runID(now), workspace: workspace,
                             threads: pending, wimmCLI: wimmCLI.path, createdAt: now)
    }

    /// Runs a prepared task. Throws only before the agent starts (private
    /// mode, busy, I/O); everything after is reported in the record.
    public func run(_ task: SecretaryTask,
                    onEvent: @escaping @Sendable (SecretaryEvent) -> Void = { _ in }) async throws -> SecretaryRunRecord {
        guard !PrivateMode.isEnabled else { throw SecretaryError.privateMode }
        guard core != nil else { throw SecretaryCore.Failure.missing }
        let clock = SecretaryStageClock()
        let missing = await cliCheck(wimmCLI)
        clock.mark("cli_check")
        guard missing.isEmpty else { throw SecretaryError.wimmCLIStale(wimmCLI.path, missing) }
        let workspace = task.workspace
        let lock = try SecretaryRunLock.acquire(in: workspace.runsDirectory, runID: task.id)
        defer { lock.release() }

        let directory = workspace.runDirectory(task.id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if workspace.hasManagedProtocol { try SecretaryContext.write(task: task, directory: directory) }
        try task.markdown().write(to: directory.appendingPathComponent("task.md"), atomically: true, encoding: .utf8)
        let backup = try Self.backUp(workspace.document, at: task.createdAt)

        var record = SecretaryRunRecord(id: task.id, kind: .comments, doc: workspace.doc, executor: executor.name,
                                        model: model, threadIDs: task.threads.map(\.id),
                                        startedAt: SecretaryClock.stamp(Date()), backup: workspace.relative(backup))
        record.workflow = "agent"
        try Self.write(record, to: directory)
        let before = SecretarySnapshot.take(workspace)
        onEvent(.init(.info, "run \(task.id): \(task.threads.count) thread(s)\(record.backup.map { ", backup \($0)" } ?? "")"))

        var request = SecretaryExecutionRequest(workspaceRoot: workspace.root, runDirectory: directory, prompt: task.prompt,
                                                wimmCLI: wimmCLI.path, budgetUSD: budgetUSD,
                                                model: model, timeout: timeout, maxTurns: maxTurns, effort: effort)
        request.reviewBackup = backup
        request.reviewDocument = workspace.doc
        clock.mark("setup")
        do {
            let receipts = SecretaryReadReceipt.logURL(runID: task.id)
            for url in [receipts, receipts.appendingPathExtension("review")] where FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            let execution = try await executor.run(request, onEvent: onEvent)
            clock.mark("model_agent")
            record.exitStatus = execution.exitStatus
            record.model = execution.model ?? model
            record.costUSD = execution.costUSD
            record.tokensIn = execution.tokensIn
            record.tokensOut = execution.tokensOut
            record.turns = execution.turns
            record.sessionID = execution.sessionID
            record.finalText = execution.finalText
            record.error = execution.error
            record.outcome = execution.isError || execution.exitStatus != 0 ? .failed : .succeeded
        } catch is CancellationError {
            record.outcome = .cancelled
            record.error = "Cancelled"
        } catch {
            record.outcome = .failed
            record.error = error.localizedDescription
        }
        clock.mark("interrupted") // Only a thrown run leaves time here; a completed one marked its last stage.

        let (result, resultError) = Self.readResult(directory.appendingPathComponent("result.json"))
        record.result = result
        record.findings = SecretaryVerification.findings(task: task, before: before, after: .take(workspace), result: result, resultError: resultError)
            + SecretaryCompletion.findings(task: task, backup: backup)
        clock.mark("verification")
        // An agent that edits the file itself opens a matter with a `**[D]**` placeholder and may
        // erase a marker; Wimm numbers the placeholders and journals erased markers «без источника».
        if record.outcome == .succeeded, record.findings.isEmpty {
            do {
                guard let core else { throw SecretaryCore.Failure.missing }
                let items = try SecretaryOpenItems.number(document: workspace.document, previous: try? String(contentsOf: backup, encoding: .utf8),
                                                          run: task.id, core: core)
                if !items.opened.isEmpty || !items.vanished.isEmpty {
                    onEvent(.init(.info, "open items: numbered \(items.opened.map { "D\($0)" }.joined(separator: ", ")); "
                        + "erased without a source \(items.vanished.map { "D\($0)" }.joined(separator: ", "))"))
                }
            } catch {
                record.findings.append("Open-item markers were not settled: \(error.localizedDescription)")
            }
        }
        if Task.isCancelled {
            record.outcome = .cancelled
            record.error = "Cancelled"
        }
        if record.outcome == .succeeded, !record.findings.isEmpty { record.outcome = .failed }
        record.finishedAt = SecretaryClock.stamp(Date())
        clock.mark("wrap_up")
        record.timingsMS = clock.durations().filter { $0.value >= 0.5 || $0.key == "total" }
        try? Self.write(record, to: directory)
        SecretaryRunRecord.log(record)
        record.tellEnd(onEvent)
        return record
    }

    private struct Reconcile: RustCoreRequest {
        let op = "secretary_reconcile", `private` = PrivateMode.isEnabled
        let document: String, apply: Bool, relink: [String], utcOffset = TimeZone.current.secondsFromGMT()
        enum CodingKeys: String, CodingKey { case op, `private`, document, apply, relink, utcOffset = "utc_offset" }
    }

    private struct Reconciled: Decodable { let bookkeeping: SecretaryBookkeepingReport?, refused: String? }

    /// Repairs that need no model: notes proven deleted, renamed media files, missing links (`src/reconcile.rs` in the Rust core).
    /// `relink` names hidden sources to bind to the visible note that owns their sidecar. Dry run unless `apply`.
    public static func reconcile(document: URL, apply: Bool = false, relink: [String] = [], core: RustCore) throws -> SecretaryBookkeepingReport {
        guard !PrivateMode.isEnabled else { throw SecretaryError.privateMode }
        let answer: Reconciled = try core.call(Reconcile(document: document.path, apply: apply, relink: relink))
        guard let report = answer.bookkeeping else { throw SecretaryCore.Failure.refused(answer.refused ?? "The core gave no report.") }
        return report
    }

    /// `docs/.backups/<name>.<stamp>-before-secretary.md`, the `_ME` habit.
    /// Never replaces a backup: a second one in the same second ends in `-before-secretary_2.md`,
    /// which sorts after the first by name.
    static func backUp(_ document: URL, at date: Date) throws -> URL {
        let directory = document.deletingLastPathComponent().appendingPathComponent(".backups", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let name = "\(document.deletingPathExtension().lastPathComponent).\(formatter.string(from: date))-before-secretary"
        var target = directory.appendingPathComponent("\(name).\(document.pathExtension)"), number = 2
        while FileManager.default.fileExists(atPath: target.path) {
            target = directory.appendingPathComponent("\(name)_\(number).\(document.pathExtension)")
            number += 1
        }
        try FileManager.default.copyItem(at: document, to: target)
        return target
    }

    static func readResult(_ url: URL) -> (SecretaryResult?, String?) {
        guard let data = try? Data(contentsOf: url) else { return (nil, "The agent wrote no result.json.") }
        do { return (try JSONDecoder().decode(SecretaryResult.self, from: data), nil) }
        catch { return (nil, "result.json is not valid: \(error.localizedDescription)") }
    }

    public static func readRecord(_ directory: URL) -> SecretaryRunRecord? {
        (try? Data(contentsOf: directory.appendingPathComponent("run.json")))
            .flatMap { try? JSONDecoder().decode(SecretaryRunRecord.self, from: $0) }
    }

    static func write(_ record: SecretaryRunRecord, to directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(record).write(to: directory.appendingPathComponent("run.json"), options: .atomic)
    }
}
