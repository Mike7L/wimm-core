import Foundation
import WimmDomain
import WimmInfrastructure

/// Runs one secretary task end to end: refuse in private mode, lock, write
/// the task, back up the document, hand over to the executor, verify, record.
/// The agent edits; this type only prepares and checks (`docs/Secretary_Dispatcher.md`).
public struct SecretaryDispatcher: Sendable {
    public let executor: SecretaryExecutor
    public let wimmCLI: URL
    public var budgetUSD: Double
    public var model: String?
    public var timeout: TimeInterval
    /// Overrides the run kind's turn ceiling (`SecretaryRunKind.maxTurns`).
    public var maxTurns: Int?
    public var effort: String?
    /// nil: workspace opt-in for Claude/ChatGPT full passes; false retains the agent workflow.
    public var packetMode: Bool? = nil
    public var packetSourceKB: Int = SecretaryPacketSettings.preferredKB()
    /// What a packet request sends (`SecretaryPacketFormat`); validation always uses the JSON packet.
    public var packetFormat: SecretaryPacketFormat = SecretaryPacketFormat.preferred()
    private var packetSourceBytes: Int { SecretaryPacketSettings.normalize(packetSourceKB) * 1000 }
    /// The Rust core. No run starts without it.
    public var core: RustCore? = nil
    /// What waits for a pass over a document, `true` for counting without a boundary too; tests replace it.
    var waiting: @Sendable (URL, Bool, RustCore?) throws -> SecretaryPassScan? = { document, fromStart, core in
        guard let core else { throw SecretaryCore.Failure.missing }
        return try SecretaryPassPlanner.scan(document: document, fromStart: fromStart, core: core)
    }
    /// Prices for the estimate before each packet request (`SecretaryPacketCostEstimate`); tests replace it.
    public var priceTable: @Sendable () -> PriceTable? = { ModelPricing.loadTable() }
    /// What the CLI lacks for a run of a kind (`SecretaryCLICheck`); tests replace it.
    public var cliCheck: @Sendable (URL, SecretaryRunKind) async -> [String]

    public init(executor: SecretaryExecutor, wimmCLI: URL, budgetUSD: Double = 2,
                model: String? = nil, timeout: TimeInterval = 20 * 60, maxTurns: Int? = nil, effort: String? = nil,
                cliCheck: @escaping @Sendable (URL, SecretaryRunKind) async -> [String] = { cli, kind in
                    await SecretaryCLICheck.missing(cli: cli, kind: kind, environment: kind.mcpEnvironment)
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
        if executor.name == "gemini" {
            throw SecretaryPacket.Failure("Gemini supports pass packets only. To answer comments, use Claude or ChatGPT (Codex).")
        }
        let snapshot = try await DocumentCommentStore(document: workspace.document).load()
        let pending = snapshot.threads.filter { $0.status == .open }
        guard !pending.isEmpty else { throw SecretaryError.nothingToDo }
        return SecretaryTask(id: SecretaryClock.runID(now), kind: .comments, workspace: workspace,
                             threads: pending, wimmCLI: wimmCLI.path, createdAt: now)
    }

    /// A full pass started by hand: open threads first, then new and changed
    /// notes. With no open thread and no pending note (`SecretaryPassPlanner`)
    /// it throws `nothingToDo` instead of paying a model to find that out;
    /// `force` runs it anyway.
    public func preparePass(document: URL, now: Date = Date(), force: Bool = false) async throws -> SecretaryTask {
        guard let workspace = SecretaryWorkspace(document: document) else { throw SecretaryError.notAWorkspace(document.path) }
        let snapshot = try await DocumentCommentStore(document: workspace.document).load()
        if !force, !snapshot.threads.contains(where: { $0.status == .open }),
           let found = try waiting(workspace.document, false, core), found.pending == 0 {
            throw SecretaryError.nothingToDo
        }
        let open = snapshot.threads.filter { $0.status == .open }
        if !open.isEmpty, executor.name == "gemini" {
            throw SecretaryPacket.Failure("Open comment threads exist. Gemini supports pass packets only; answer comments with Claude or Codex first.")
        }
        let packet = packetMode ?? (["claude-code", "codex", "gemini"].contains(executor.name) && open.isEmpty && FileManager.default.fileExists(atPath: workspace.root.appendingPathComponent("secretary/protocol/packet.md").path))
        if packet, !["claude-code", "codex", "gemini"].contains(executor.name) { throw SecretaryPacket.Failure("Packet workflow requires Claude, ChatGPT (Codex), or Gemini.") }
        return SecretaryTask(id: SecretaryClock.runID(now), kind: .pass, workspace: workspace,
                             threads: open, wimmCLI: wimmCLI.path, createdAt: now, packetMode: packet)
    }

    /// A pass reads many notes; it gets an hour however short the comments limit is.
    public func timeout(for kind: SecretaryRunKind) -> TimeInterval {
        kind == .pass ? max(timeout, 60 * 60) : timeout
    }

    /// Read-only local estimate; no prompt, receipt, mark or model call is written.
    public func packetPreview(_ task: SecretaryTask) async throws -> String {
        let packet = try SecretaryPacket.prepare(task: task, core: core, sourceByteLimit: packetSourceBytes)
        let prompt = try packetFormat.wire(packet.prompt())
        let solo = packet.payload["solo_large_source"] as? Bool == true ? " Solo packet for a complete long source." : ""
        return "Packet: \(packet.selected.count) complete sources (\(packet.selected.joined(separator: ", "))); \(prompt.utf8.count) input bytes (\(packetFormat.rawValue)) + \(packetFormat.system(packet.system).utf8.count) policy bytes; \(packet.payload["remaining"] ?? "?") left.\(solo) No model call or workspace changes."
    }

    /// Runs a prepared task. Throws only before the agent starts (private
    /// mode, busy, I/O); everything after is reported in the record.
    public func run(_ task: SecretaryTask,
                    onEvent: @escaping @Sendable (SecretaryEvent) -> Void = { _ in }) async throws -> SecretaryRunRecord {
        guard !PrivateMode.isEnabled else { throw SecretaryError.privateMode }
        guard core != nil else { throw SecretaryCore.Failure.missing }
        // A pass ends in marks and a new boundary: what makes either impossible is refused before
        // the agent costs anything.
        if task.kind == .pass { _ = try waiting(task.workspace.document, true, core) }
        let clock = SecretaryStageClock()
        let missing = await cliCheck(wimmCLI, task.kind)
        clock.mark("cli_check")
        guard missing.isEmpty else { throw SecretaryError.wimmCLIStale(wimmCLI.path, missing) }
        let workspace = task.workspace
        let lock = try SecretaryRunLock.acquire(in: workspace.runsDirectory, runID: task.id)
        defer { lock.release() }

        let directory = workspace.runDirectory(task.id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if workspace.hasManagedProtocol || task.packetMode { try SecretaryContext.write(task: task, directory: directory, core: core) }
        try task.markdown().write(to: directory.appendingPathComponent("task.md"), atomically: true, encoding: .utf8)
        // A packet is applied by the core, which copies the document right before it.
        let backup = task.packetMode ? nil : try Self.backUp(workspace.document, at: task.createdAt)

        var record = SecretaryRunRecord(id: task.id, kind: task.kind, doc: workspace.doc, executor: executor.name,
                                        model: model, threadIDs: task.threads.map(\.id),
                                        startedAt: SecretaryClock.stamp(Date()), backup: backup.map(workspace.relative))
        record.workflow = task.packetMode ? "packet" : "agent"
        try Self.write(record, to: directory)
        let before = SecretarySnapshot.take(workspace)
        onEvent(.init(.info, "run \(task.id): \(task.threads.count) thread(s)\(record.backup.map { ", backup \($0)" } ?? "")"))

        var request = SecretaryExecutionRequest(workspaceRoot: workspace.root, runDirectory: directory, prompt: task.prompt,
                                                kind: task.kind, wimmCLI: wimmCLI.path, budgetUSD: budgetUSD,
                                                model: model, timeout: timeout(for: task.kind), maxTurns: maxTurns, effort: effort)
        request.reviewBackup = backup
        request.reviewDocument = workspace.doc
        clock.mark("setup")
        var applied: SecretaryPacket.Applied?
        do {
            if !task.packetMode {
                let receipts = SecretaryReadReceipt.logURL(runID: task.id)
                for url in [receipts, receipts.appendingPathExtension("queue"), receipts.appendingPathExtension("review")] {
                    if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
                }
            }
            let execution: SecretaryExecution
            if task.packetMode {
                execution = try await runPacket(task: task, before: before, clock: clock, applied: &applied, onEvent: onEvent)
            } else {
                execution = try await executor.run(request, onEvent: onEvent)
                clock.mark("model_agent")
            }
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
        if let applied {
            record.backup = applied.backup; record.findings = applied.findings; record.remainingNotes = applied.remaining
            if let result = applied.result {
                let report = applied.bookkeeping
                record.result = result; record.bookkeeping = report
                onEvent(.init(.info, "Wimm bookkeeping: \(report.stored)/\(report.requested) sources marked; registry \(report.registryUpdated ?? 0), references \(report.referencesAdded ?? 0)"))
            }
            if let stopped = applied.stopped {
                record.outcome = .failed; record.error = stopped
            } else if record.outcome == .succeeded, record.findings.isEmpty, let remaining = applied.remaining, remaining > 0 {
                record.outcome = .incomplete
                onEvent(.init(.info, "Pass applied a batch; \(remaining) notes remain pending."))
            }
        } else {
            record.findings = SecretaryVerification.findings(task: task, before: before, after: .take(workspace),
                                                             result: result, resultError: resultError)
            if let backup { record.findings += SecretaryCompletion.findings(task: task, backup: backup) }
        }
        clock.mark("verification")
        // An agent that edits the file itself opens a matter with a `**[D]**` placeholder and may
        // erase a marker; Wimm numbers the placeholders and journals erased markers «без источника».
        // After a packet the core has done all of this and what follows (`src/apply.rs`).
        if let backup, record.outcome == .succeeded, record.findings.isEmpty {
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
        if task.kind == .pass, !task.packetMode, record.outcome == .succeeded, record.findings.isEmpty, let result {
            let report = await SecretaryBookkeeping.finish(task: task, result: result)
            record.bookkeeping = report
            record.findings += report.findings
            clock.mark("bookkeeping")
            onEvent(.init(.info, "Wimm bookkeeping: \(report.stored)/\(report.requested) reviewed sources marked; registry \(report.registryUpdated ?? 0), references \(report.referencesAdded ?? 0)"))
        }
        // What was written stays the run's result, however late the cancel came.
        if Task.isCancelled, applied?.result == nil {
            record.outcome = .cancelled
            record.error = "Cancelled"
        }
        if let data = try? Data(contentsOf: directory.appendingPathComponent(SecretaryHostQueues.fileName)) {
            record.hostQueues = try? JSONDecoder().decode(SecretaryHostQueues.self, from: data)
        }
        if task.kind == .pass, !task.packetMode, record.outcome == .succeeded, record.findings.isEmpty {
            do {
                let remaining = try advanceBoundary(startedAt: task.createdAt, document: workspace.document)
                record.remainingNotes = remaining
                if remaining > 0 {
                    record.outcome = .incomplete
                    onEvent(.init(.info, "Pass applied a batch; \(remaining) notes remain pending."))
                }
            } catch {
                record.findings.append("Cannot determine remaining queue coverage after the pass: \(error.localizedDescription)")
            }
            clock.mark("boundary_scan")
        }
        if record.outcome == .succeeded, !record.findings.isEmpty { record.outcome = .failed }
        record.finishedAt = SecretaryClock.stamp(Date())
        clock.mark("wrap_up")
        record.timingsMS = clock.durations().filter { $0.value >= 0.5 || $0.key == "total" }
        try? Self.write(record, to: directory)
        Self.log(record)
        for finding in record.findings { onEvent(.init(.error, finding)) }
        onEvent(.init(.info, "\(record.outcome?.rawValue ?? "?")\(record.costUSD.map { String(format: " · $%.2f", $0) } ?? "")"))
        if let line = SecretaryRunLog.timingLine(record.timingsMS) { onEvent(.init(.info, line)) }
        return record
    }

    /// The caller holds the run's lock. `before`: the workspace at the start, to see what others change meanwhile.
    /// `applied` is set as soon as the reply is written, whatever happens after that.
    func runPacket(task: SecretaryTask, before: SecretarySnapshot?, clock: SecretaryStageClock = SecretaryStageClock(),
                   applied: inout SecretaryPacket.Applied?,
                   onEvent: @escaping @Sendable (SecretaryEvent) -> Void) async throws -> SecretaryExecution {
        defer { clock.mark("packet_apply") } // Whatever follows the last model reply: decode, validate, apply.
        let packet = try SecretaryPacket.prepare(task: task, core: core, sourceByteLimit: packetSourceBytes)
        var prompt = try packet.prompt(), aggregate = SecretaryExecution(exitStatus: 0, costUSD: 0)
        let system = packetFormat.system(packet.system)
        clock.mark("packet_prepare")
        let queues = packet.hostQueues, runDirectory = task.workspace.runDirectory(task.id)
        try FileManager.default.createDirectory(at: runDirectory, withIntermediateDirectories: true)
        try SecretaryJSON.encode(queues).write(to: runDirectory.appendingPathComponent(SecretaryHostQueues.fileName), options: .atomic)
        onEvent(.init(.info, "kept out of the packet: \(queues.waitingForText) waiting for text, \(queues.waitingForViewing) waiting for viewing, \(queues.skipped) skipped"))
        let maxRounds = 2
        var firstRound: (session: String, directory: URL, cost: Double?)?
        /// What the second round adds to the first, for that session.
        var addition: String?
        // The Claude Code session the last reply came from, with the session total it reported.
        var latestSession: PacketSession?
        let directory = task.workspace.runDirectory(task.id)
        for round in 1...maxRounds {
            guard !Task.isCancelled else { throw CancellationError() }
            guard !PrivateMode.isEnabled else {
                aggregate.isError = true; aggregate.error = SecretaryError.privateMode.localizedDescription
                return aggregate
            }
            // Codex uses the ChatGPT plan and reports tokens, not a dollar cost.
            // Keep unknown cost unknown; metered executors still fail closed.
            let spent = aggregate.costUSD ?? 0
            guard aggregate.costUSD != nil || executor.name == "codex" else {
                aggregate.isError = true; aggregate.error = "Packet cost is unknown; refusing an additional paid request."
                return aggregate
            }
            guard executor.name == "codex" || budgetUSD - spent >= 0.01 else {
                aggregate.isError = true; aggregate.error = "Packet budget exhausted before context expansion."
                return aggregate
            }
            // The JSON prompt is the validation record; the wire form is what the model is sent.
            let wire = try packetFormat.wire(prompt)
            // Refused before anything is written: not a paid attempt.
            if executor.name != "codex", let refusal = SecretaryPacketCostEstimate.refusal(
                inputBytes: wire.utf8.count + system.utf8.count, model: model, executor: executor.name,
                table: priceTable(), remainingUSD: budgetUSD - spent) {
                onEvent(.init(.error, refusal))
                aggregate.isError = true; aggregate.error = refusal
                return aggregate
            }
            let roundDirectory = directory.appendingPathComponent("packet-\(round)")
            try FileManager.default.createDirectory(at: roundDirectory, withIntermediateDirectories: true)
            try Data(prompt.utf8).write(to: roundDirectory.appendingPathComponent("input.json"), options: .atomic)
            if packetFormat == .text { try Data(wire.utf8).write(to: roundDirectory.appendingPathComponent("input.txt"), options: .atomic) }
            onEvent(.init(.info, "packet \(round): \(packet.selected.count) sources, \(wire.utf8.count) input bytes (\(packetFormat.rawValue))"))
            func request(_ text: String, resume: (session: String, directory: URL)?) -> SecretaryExecutionRequest {
                // A continued Claude Code session is found by the directory it was started in.
                var request = SecretaryExecutionRequest(workspaceRoot: resume?.directory ?? roundDirectory, runDirectory: roundDirectory,
                    prompt: text, kind: .pass, wimmCLI: wimmCLI.path, budgetUSD: budgetUSD - spent, model: model,
                    timeout: timeout(for: .pass), maxTurns: 1, effort: packetEffort())
                request.systemPrompt = system
                request.packetSession = resume != nil
                request.resumeSessionID = resume?.session
                return request
            }
            // A read round continues the first round's session with only what it adds: the first
            // request is then a cached prefix instead of a second full-price packet.
            var continuation: String?
            if firstRound != nil, let json = addition {
                try Data(json.utf8).write(to: roundDirectory.appendingPathComponent("continuation.json"), options: .atomic)
                continuation = try packetFormat.wireContinuation(json)
                if packetFormat == .text, let text = continuation {
                    try Data(text.utf8).write(to: roundDirectory.appendingPathComponent("continuation.txt"), options: .atomic)
                }
            }
            try packetAudit(directory, stage: "packet_request",
                detail: "round=\(round); format=\(packetFormat.rawValue); input_bytes=\(wire.utf8.count)" + (continuation.map { "; continued_bytes=\($0.utf8.count)" } ?? ""))
            clock.mark("packet_apply")
            var execution: SecretaryExecution
            if let continuation, let first = firstRound {
                execution = try await executor.run(request(continuation, resume: (first.session, first.directory)), onEvent: onEvent)
                // Claude Code reports a continued session's cost as the session total: this
                // request is that total less the first round's. Totals that do not add up are unknown.
                let total = execution.costUSD
                if let total, total != 0 {
                    if let earlier = first.cost, total >= earlier { execution.costUSD = total - earlier } else { execution.costUSD = nil }
                }
                // A session that could not be continued and reports a zero cost: send the whole packet
                // as before. Unknown cost is not zero, so that failure stands.
                if execution.isError || execution.exitStatus != 0, execution.costUSD == 0 {
                    try SecretaryJSON.encode(execution).write(to: roundDirectory.appendingPathComponent("continuation-execution.json"), options: .atomic)
                    try packetAudit(directory, stage: "continuation_failed", detail: execution.error ?? "exit \(execution.exitStatus)")
                    onEvent(.init(.info, "could not continue the first round's session; sending the whole packet"))
                    execution = try await executor.run(request(wire, resume: nil), onEvent: onEvent)
                    latestSession = PacketSession(started: execution, in: roundDirectory, executor: executor.name)
                } else {
                    latestSession = PacketSession(continued: execution, total: total, of: first.session, in: first.directory)
                }
            } else {
                execution = try await executor.run(request(wire, resume: nil), onEvent: onEvent)
                latestSession = PacketSession(started: execution, in: roundDirectory, executor: executor.name)
            }
            if round == 1, executor.name == "claude-code", let session = execution.sessionID, UUID(uuidString: session) != nil {
                firstRound = (session, roundDirectory, execution.costUSD)
            }
            clock.mark("model_round_\(round)")
            try SecretaryJSON.encode(execution).write(to: roundDirectory.appendingPathComponent("execution.json"), options: .atomic)
            aggregate.exitStatus = execution.exitStatus; aggregate.isError = execution.isError
            aggregate.finalText = execution.finalText; aggregate.error = execution.error; aggregate.model = execution.model
            aggregate.sessionID = execution.sessionID
            aggregate.costUSD = aggregate.costUSD.flatMap { total in execution.costUSD.map { total + $0 } }
            aggregate.tokensIn = round == 1 ? execution.tokensIn : aggregate.tokensIn.flatMap { total in execution.tokensIn.map { total + $0 } }
            aggregate.tokensOut = round == 1 ? execution.tokensOut : aggregate.tokensOut.flatMap { total in execution.tokensOut.map { total + $0 } }
            aggregate.turns = round == 1 ? execution.turns : aggregate.turns.flatMap { total in execution.turns.map { total + $0 } }
            // Persist each paid round before decoding/applying; failures must retain their cost.
            try SecretaryJSON.encode(aggregate).write(to: directory.appendingPathComponent("packet-execution.json"), options: .atomic)
            if aggregate.isError || execution.exitStatus != 0 { return aggregate }
            do {
                guard let core else { throw SecretaryCore.Failure.missing }
                let reply = execution.finalText ?? ""
                // One read round: the sections the reply asks for, or those it could not reach (an edit next
                // to an unsupplied section, a source left unfinished for want of one). They are supplied once
                // and the complete answer is asked for again, rather than rejecting the good edits or
                // leaving the source queued.
                if round == 1, let more = try packet.moreSections(for: .reply(reply), input: prompt, core: core) {
                    prompt = more.input; addition = more.continuation
                    let ids = more.sections.joined(separator: ", ")
                    try packetAudit(directory, stage: "sections_read", detail: (more.isAsked ? "" : "implicit: ") + ids)
                    onEvent(.init(.info, more.isAsked ? "secretary read sections \(ids)" : "edits targeted unsupplied sections \(ids); reading them once"))
                    continue
                }
                var resolution = try packet.check(reply, input: prompt, core: core), completion: SecretaryPacket.Completion?
                if let session = latestSession, let completed = await completeUndecided(
                    reply: reply, check: resolution, packet: packet, input: prompt, core: core, session: session,
                    aggregate: &aggregate, directory: directory, clock: clock, onEvent: onEvent) {
                    completion = completed.completion; resolution = completed.check
                }
                // The edits stand. One more short request (no sources, its own contract) rewrites the
                // status lines of the topics they touched; whatever goes wrong there, the edits still apply.
                let spentNow = aggregate.costUSD ?? 0
                if let statusPrompt = resolution.statusPrompt, !PrivateMode.isEnabled, !Task.isCancelled,
                   executor.name == "codex" || (aggregate.costUSD != nil && budgetUSD - spentNow >= 0.01) {
                    do {
                        let needed = (resolution.report.statusNeeded ?? []).joined(separator: ", ")
                        if executor.name != "codex", let refusal = SecretaryPacketCostEstimate.refusal(
                            inputBytes: statusPrompt.utf8.count + SecretaryPacket.statusContract.utf8.count, model: model,
                            executor: executor.name, table: priceTable(), remainingUSD: budgetUSD - spentNow) {
                            throw SecretaryPacket.Failure(refusal)
                        }
                        let statusDirectory = directory.appendingPathComponent("packet-status")
                        try FileManager.default.createDirectory(at: statusDirectory, withIntermediateDirectories: true)
                        try Data(statusPrompt.utf8).write(to: statusDirectory.appendingPathComponent("input.json"), options: .atomic)
                        var request = SecretaryExecutionRequest(workspaceRoot: statusDirectory, runDirectory: statusDirectory, prompt: statusPrompt,
                            kind: .pass, wimmCLI: wimmCLI.path, budgetUSD: budgetUSD - spentNow, model: model,
                            timeout: timeout(for: .pass), maxTurns: 1, effort: packetEffort())
                        request.systemPrompt = SecretaryPacket.statusContract
                        request.packetSession = false
                        request.resumeSessionID = nil
                        try packetAudit(directory, stage: "status_request", detail: "lines=\(needed); input_bytes=\(statusPrompt.utf8.count)")
                        onEvent(.init(.info, "status lines \(needed): \(statusPrompt.utf8.count) input bytes"))
                        clock.mark("packet_apply")
                        let execution = try await executor.run(request, onEvent: onEvent)
                        clock.mark("model_status")
                        try SecretaryJSON.encode(execution).write(to: statusDirectory.appendingPathComponent("execution.json"), options: .atomic)
                        // The main reply's text and status stay the run's; only the usage adds up.
                        aggregate.costUSD = aggregate.costUSD.flatMap { total in execution.costUSD.map { total + $0 } }
                        aggregate.tokensIn = aggregate.tokensIn.flatMap { total in execution.tokensIn.map { total + $0 } }
                        aggregate.tokensOut = aggregate.tokensOut.flatMap { total in execution.tokensOut.map { total + $0 } }
                        aggregate.turns = aggregate.turns.flatMap { total in execution.turns.map { total + $0 } }
                        try SecretaryJSON.encode(aggregate).write(to: directory.appendingPathComponent("packet-execution.json"), options: .atomic)
                        guard !execution.isError, execution.exitStatus == 0 else { throw SecretaryPacket.Failure(execution.error ?? "status request failed") }
                        let second = try packet.check(reply, completion: completion, status: execution.finalText ?? "", input: prompt, core: core)
                        if let rejection = second.report.rejection { throw SecretaryPacket.Failure(rejection) }
                        resolution = second
                        for outcome in second.report.statusUpdates ?? [] where !outcome.accepted {
                            onEvent(.init(.info, "status line \(outcome.block) kept as it was: \(outcome.reason ?? "")"))
                        }
                    } catch {
                        try packetAudit(directory, stage: "status_skipped", detail: error.localizedDescription)
                        onEvent(.init(.info, "status lines not refreshed: \(error.localizedDescription)"))
                    }
                }
                let data = try SecretaryJSON.encode(resolution.report)
                try data.write(to: directory.appendingPathComponent(SecretaryPacket.editsReportName), options: .atomic)
                try packetAudit(directory, stage: "edits_validated", detail: String(decoding: data, as: UTF8.self))
                if let rejection = resolution.report.rejection {
                    try packetAudit(directory, stage: "blocked", detail: rejection)
                    onEvent(.init(.error, "packet reply rejected as a whole: \(rejection)"))
                    aggregate.isError = true; aggregate.error = rejection
                    try SecretaryJSON.encode(aggregate).write(to: directory.appendingPathComponent("packet-execution.json"), options: .atomic)
                    return aggregate
                }
                onEvent(.init(.info, resolution.plan.summary.prefix(300) + (resolution.report.lazyReply ? " (lists without edits not trusted)" : "")))
                for rejected in resolution.report.rejectedEdits ?? [] {
                    onEvent(.init(.info, "edit dropped with its sources: \(rejected.reason)"))
                }
                guard !Task.isCancelled else { throw CancellationError() }
                let changes = before.map {
                    SecretaryVerification.findings(task: task, before: $0, after: .take(task.workspace), result: nil, resultError: nil)
                } ?? []
                let written = try packet.apply(resolution, findings: changes, comment: "advanced by Wimm after a verified secretary batch", core: core)
                // A note changed since the check, and nothing of the reply is left to write.
                if let rejection = written.report.rejection { throw SecretaryPacket.Failure(rejection) }
                applied = written
                if written.result == nil {
                    let result = SecretaryResult(summary: written.report.summary, reviewedSources: [], sourceDecisions: [], changedFiles: [], questions: [])
                    try SecretaryJSON.encode(result).write(to: directory.appendingPathComponent("result.json"), options: .atomic)
                }
                try? packetAudit(directory, stage: "applied", detail: written.report.summary)
                return aggregate
            } catch {
                try packetAudit(directory, stage: "blocked", detail: error.localizedDescription)
                onEvent(.init(.error, "packet blocked: \(error.localizedDescription)"))
                aggregate.isError = true; aggregate.error = error.localizedDescription
                try SecretaryJSON.encode(aggregate).write(to: directory.appendingPathComponent("packet-execution.json"), options: .atomic)
                return aggregate
            }
        }
        return aggregate
    }

    /// A Claude Code session a packet reply came from: the directory it was started in (how
    /// `--resume` finds it) and the session total it last reported.
    struct PacketSession {
        let id: String
        let directory: URL
        let total: Double

        /// A fresh request's session; nil when it cannot be continued at a known price.
        init?(started execution: SecretaryExecution, in directory: URL, executor: String) {
            guard executor == "claude-code", !execution.isError, execution.exitStatus == 0, let id = execution.sessionID,
                  UUID(uuidString: id) != nil, let total = execution.costUSD else { return nil }
            self.id = id; self.directory = directory; self.total = total
        }

        /// A continued request of session `id`, with the session total Claude Code reported for it.
        init?(continued execution: SecretaryExecution, total: Double?, of id: String, in directory: URL) {
            guard !execution.isError, execution.exitStatus == 0, execution.sessionID == id, let total, total != 0 else { return nil }
            self.id = id; self.directory = directory; self.total = total
        }
    }

    /// Sources a reply named in no edit and no list are asked about once more, in the same session:
    /// the packet is then a cached prefix, so the follow-up costs a fraction of the first request
    /// (continued read rounds cost $0.044–0.066 against $0.39–0.47 for the full request, Sonnet,
    /// 2026-11-19/20). The merged reply replaces the first only when it is accepted and leaves every
    /// source the first reply had decided as it was; otherwise the first reply applies unchanged and
    /// the undecided sources stay queued, as before.
    private func completeUndecided(reply: String, check: SecretaryPacket.ReplyCheck, packet: SecretaryPacket, input: String,
                                   core: RustCore, session: PacketSession, aggregate: inout SecretaryExecution, directory: URL,
                                   clock: SecretaryStageClock, onEvent: @escaping @Sendable (SecretaryEvent) -> Void) async
        -> (completion: SecretaryPacket.Completion, check: SecretaryPacket.ReplyCheck)? {
        guard let prompt = check.completionPrompt, !PrivateMode.isEnabled, !Task.isCancelled,
              let spent = aggregate.costUSD, budgetUSD - spent >= 0.01 else { return nil }
        let undecided = check.undecided
        do {
            let packetBytes = try packetFormat.wire(input).utf8.count
            if let refusal = SecretaryPacketCostEstimate.refusal(
                inputBytes: packetBytes + prompt.utf8.count + packetFormat.system(packet.system).utf8.count, model: model,
                executor: executor.name, table: priceTable(), remainingUSD: budgetUSD - spent) {
                throw SecretaryPacket.Failure(refusal)
            }
            let completionDirectory = directory.appendingPathComponent("packet-completion")
            try FileManager.default.createDirectory(at: completionDirectory, withIntermediateDirectories: true)
            try Data(prompt.utf8).write(to: completionDirectory.appendingPathComponent("continuation.json"), options: .atomic)
            var request = SecretaryExecutionRequest(workspaceRoot: session.directory, runDirectory: completionDirectory,
                prompt: prompt, kind: .pass, wimmCLI: wimmCLI.path, budgetUSD: budgetUSD - spent, model: model,
                timeout: timeout(for: .pass), maxTurns: 1, effort: packetEffort())
            request.systemPrompt = packetFormat.system(packet.system)
            request.packetSession = true
            request.resumeSessionID = session.id
            try packetAudit(directory, stage: "completion_request",
                            detail: "undecided=\(undecided.joined(separator: ", ")); input_bytes=\(prompt.utf8.count)")
            onEvent(.init(.info, "the reply decided nothing for \(undecided.count) source(s); asking once more in the same session"))
            clock.mark("packet_apply")
            var execution = try await executor.run(request, onEvent: onEvent)
            clock.mark("model_completion")
            // The session total less what the session had cost before; a total that does not add up is unknown.
            if let total = execution.costUSD { execution.costUSD = total >= session.total ? total - session.total : nil }
            try SecretaryJSON.encode(execution).write(to: completionDirectory.appendingPathComponent("execution.json"), options: .atomic)
            aggregate.costUSD = aggregate.costUSD.flatMap { total in execution.costUSD.map { total + $0 } }
            aggregate.tokensIn = aggregate.tokensIn.flatMap { total in execution.tokensIn.map { total + $0 } }
            aggregate.tokensOut = aggregate.tokensOut.flatMap { total in execution.tokensOut.map { total + $0 } }
            aggregate.turns = aggregate.turns.flatMap { total in execution.turns.map { total + $0 } }
            try SecretaryJSON.encode(aggregate).write(to: directory.appendingPathComponent("packet-execution.json"), options: .atomic)
            guard !execution.isError, execution.exitStatus == 0 else {
                throw SecretaryPacket.Failure(execution.error ?? "the completion request failed (exit \(execution.exitStatus))")
            }
            var completion = SecretaryPacket.Completion(reply: execution.finalText ?? "", undecided: undecided,
                before: Dictionary(uniqueKeysWithValues: check.report.sources.map { ($0.id, $0.outcome) }))
            let second = try packet.check(reply, completion: completion, input: input, core: core)
            completion.before = nil
            let decided = second.report.sources.filter { undecided.contains($0.id) && $0.outcome != "unmentioned" }.count
            try packetAudit(directory, stage: "completion_merged", detail: "decided \(decided) of \(undecided.count)")
            onEvent(.init(.info, "the follow-up decided \(decided) of \(undecided.count) source(s)"))
            return (completion, second)
        } catch {
            try? packetAudit(directory, stage: "completion_skipped", detail: error.localizedDescription)
            onEvent(.init(.info, "undecided sources stay queued: \(error.localizedDescription)"))
            return nil
        }
    }

    /// Format-2 packet passes on Haiku think only when asked: at the default effort 4 of 6 replies
    /// had no reasoning and returned an empty shortcut; at `high` all six reasoned (2026-10-31,
    /// `docs/Secretary_Format2_Haiku_AB_2026-10-31.md`). An explicit effort always wins.
    func packetEffort() -> String? {
        if let effort { return effort }
        return (model ?? "").lowercased().contains("haiku") ? "high" : nil
    }

    /// An append-only local audit, also surfaced through the live run event stream.
    private func packetAudit(_ directory: URL, stage: String, detail: String) throws {
        let url = directory.appendingPathComponent("packet-validation.jsonl")
        var data = FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : Data()
        data.append(try JSONSerialization.data(withJSONObject: ["at": ISO8601DateFormatter().string(from: Date()),
                                                               "stage": stage, "detail": detail], options: [.sortedKeys]))
        data.append(10)
        try data.write(to: url, options: .atomic)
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

    /// After a clean pass the boundary moves up to where the pass started, but
    /// never past a note that is still pending (the agent may have left some).
    /// Returns how many are.
    private func advanceBoundary(startedAt: Date, document: URL) throws -> Int {
        guard let scan = try waiting(document, true, core) else { throw NoteReadError(code: "bad_reply") }
        if let next = SecretaryPassPlanner.advancedBoundary(after: scan, started: startedAt) {
            try AgentMarkStore().setPass(.init(asOf: next, cursor: nil, comment: "advanced by Wimm after a verified secretary batch", setAt: Date()))
        }
        return scan.pending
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

    /// The token counters use the event log's `tokens_*` keys, which survive redaction.
    static func log(_ record: SecretaryRunRecord) {
        var attributes = ["run": record.id, "run_kind": record.kind.rawValue, "executor": record.executor,
                          "outcome": record.outcome?.rawValue ?? "unknown", "threads": String(record.threadIDs.count),
                          "findings": String(record.findings.count)]
        if let model = record.model { attributes["model"] = model }
        if let cost = record.costUSD { attributes["cost_usd"] = String(format: "%.4f", cost) }
        if let tokens = record.tokensIn { attributes["tokens_in"] = String(tokens) }
        if let tokens = record.tokensOut { attributes["tokens_out"] = String(tokens) }
        UnifiedEventLogger.shared.logAppEvent(kind: "secretary", phase: record.outcome?.rawValue, origin: record.doc,
                                              message: record.result?.summary ?? record.finalText,
                                              attributes: attributes, error: record.error, source: "SecretaryDispatcher")
    }
}
