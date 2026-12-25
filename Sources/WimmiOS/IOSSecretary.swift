#if os(iOS)
import Foundation
import SwiftUI
import UIKit
import WimmDomain
import WimmInfrastructure
import WimmSecretary

/// The secretary on this phone (docs/Secretary_On_iPhone.md): off until switched on in
/// Settings, paid per token with the owner's Anthropic key, one packet per tap.
enum IOSSecretarySettings {
    static let enabledKey = "Secretary.phone.enabled"
    static let modelKey = "Secretary.phone.model"
    static let budgetKey = "Secretary.phone.budgetUSD"
    /// Haiku first: packet passes stay on it unless the owner picks another.
    static let models = [SecretaryModel.defaultAPIModel, "claude-sonnet-5-5", "claude-opus-5-5"]
    static let budgets: [Double] = [0.25, 0.5, 1, 2, 5]
    static let defaultBudget = 1.0

    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }
    static var model: String {
        let stored = UserDefaults.standard.string(forKey: modelKey) ?? ""
        return models.contains(stored) ? stored : SecretaryModel.defaultAPIModel
    }
    static var budgetUSD: Double {
        let stored = UserDefaults.standard.double(forKey: budgetKey)
        return stored > 0 ? stored : defaultBudget
    }

    static func name(of model: String) -> String {
        switch model {
        case "claude-haiku-5-5": "Claude Haiku 5.5"
        case "claude-sonnet-5-5": "Claude Sonnet 5.5"
        case "claude-opus-5-5": "Claude Opus 5.5"
        default: model
        }
    }
}

/// The document this phone shows: the Mac's published copy, or the newer one the
/// secretary made here while the Mac has not installed its passes yet.
enum IOSDocumentCopy {
    static func load() -> (info: PersonalDocumentSnapshotInfo, text: String)? {
        guard let snapshot = PersonalDocumentSnapshotCache().load() else { return nil }
        guard IOSSecretarySettings.isEnabled, let ahead = IOSSecretaryModel.workspace.aheadTexts() else { return snapshot }
        return (snapshot.info, ahead.document)
    }

    /// The secretary's open questions, by the same rule.
    static func queue() -> String? {
        let ahead = IOSSecretarySettings.isEnabled ? IOSSecretaryModel.workspace.aheadTexts()?.queue : nil
        return ahead ?? PersonalDocumentSnapshotCache(channel: .reviewQueue).load()?.text
    }
}

@MainActor
final class IOSSecretaryModel: ObservableObject {
    static let shared = IOSSecretaryModel()

    nonisolated static let workspace = SecretaryPhoneWorkspace(core: RustCore.shared)
    nonisolated static let sync = SecretaryWorkspaceSync.live(role: .phone(workspace), core: RustCore.shared)

    @Published private(set) var status: SecretaryPhoneWorkspace.Status?
    @Published private(set) var pending: SecretaryPassScan?
    /// Why it is unknown what waits: the marks or the notes on this phone cannot be read.
    @Published private(set) var pendingProblem: String?
    @Published private(set) var estimateUSD: Double?
    @Published private(set) var hasKey = false
    @Published private(set) var isRunning = false
    @Published private(set) var isRefreshing = false
    @Published private(set) var lastReport: SecretaryPhoneWorkspace.PassReport?
    @Published var errorMessage: String?
    /// Bumped when a pass or a fresh copy changed the document this phone shows.
    @Published private(set) var documentRevision = 0

    /// The workspace rides on every sync, but only while the switch is on and the app is
    /// in front: unpacking the Mac's copy is too heavy for a background wake-up.
    static func registerSync() {
        guard let sync else { return }
        CloudRecordingSyncService.addSyncCompanion {
            guard IOSSecretarySettings.isEnabled,
                  await MainActor.run(body: { UIApplication.shared.applicationState == .active }) else { return }
            await sync.syncNow()
        }
    }

    /// How recent an exchange may be for opening "Лента" to skip another one.
    static let tabExchangeInterval: TimeInterval = 180
    /// When the last exchange of this launch succeeded.
    private var lastExchangeAt: Date?

    /// `exchange`: also send what waits for the Mac and fetch its newer copy now,
    /// unless one succeeded less than `skipExchangeWithin` seconds ago.
    func refresh(exchange: Bool, skipExchangeWithin: TimeInterval = 0) async {
        guard IOSSecretarySettings.isEnabled, !isRefreshing, !isRunning else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        let before = status
        let recent = lastExchangeAt.map { Date().timeIntervalSince($0) < skipExchangeWithin } ?? false
        if exchange, !recent, let sync = Self.sync {
            // Offline: the copy this phone holds stays; the next sync retries.
            if (try? await sync.exchangeNow()) != nil { lastExchangeAt = Date() }
        }
        await readState()
        if before != nil, before?.adoptedAt != status?.adoptedAt { documentRevision += 1 }
    }

    private func readState() async {
        let workspace = Self.workspace, model = IOSSecretarySettings.model
        let read = await Task.detached(priority: .utility) { () -> (SecretaryPhoneWorkspace.Status?, SecretaryPassScan?, String?, Double?, Bool) in
            let status = workspace.status()
            var pending: SecretaryPassScan?, problem: String?
            if status != nil {
                do { pending = try workspace.pending() } catch is AgentMarkStore.Unreadable {
                    problem = L10n.iOS.Secretary.marksUnreadable
                } catch { problem = L10n.iOS.Secretary.waitingUnknown }
            }
            let estimate = pending.flatMap { $0.pending > 0 ? workspace.estimate(pendingBytes: $0.pendingBytes, model: model) : nil }
            return (status, pending, problem, estimate, AnthropicKey.current() != nil)
        }.value
        (status, pending, pendingProblem, estimateUSD, hasKey) = read
    }

    /// One packet. Only a tap starts it; nothing here runs by itself.
    func run(isRecording: () -> Bool) async {
        guard !isRunning else { return }
        guard canStartPass(isRecording: isRecording()) else { return }
        isRunning = true
        errorMessage = nil
        UIApplication.shared.isIdleTimerDisabled = true
        // A short grace if the app is left mid-request; a pass still wants the app in front.
        let background = UIApplication.shared.beginBackgroundTask(withName: "secretary-pass")
        defer {
            UIApplication.shared.isIdleTimerDisabled = false
            UIApplication.shared.endBackgroundTask(background)
            isRunning = false
        }
        let workspace = Self.workspace, model = IOSSecretarySettings.model, budget = IOSSecretarySettings.budgetUSD
        do {
            // The newest copy first: a pass on a stale one could not be installed on the Mac.
            if let sync = Self.sync { _ = try await sync.exchangeNow() }
            // A shortcut can start recording while the workspace is syncing.
            guard canStartPass(isRecording: isRecording()) else { return }
            let report = try await Task.detached(priority: .utility) {
                try await workspace.runPass(model: model, budgetUSD: budget)
            }.value
            lastReport = report
            if report.committed { documentRevision += 1 }
            if let sync = Self.sync { _ = try? await sync.exchangeNow() }
        } catch {
            errorMessage = Self.describe(error)
        }
        await readState()
    }

    private func canStartPass(isRecording: Bool) -> Bool {
        guard !isRecording else {
            errorMessage = L10n.iOS.Secretary.recordingFirst
            return false
        }
        return IOSSecretarySettings.isEnabled && UIApplication.shared.applicationState == .active
    }

    func acknowledgeDroppedPasses() {
        Self.workspace.acknowledgeDroppedPasses()
        status?.acknowledge()
    }

    private static func describe(_ error: Error) -> String {
        if let error = error as? SecretaryError {
            switch error {
            case .nothingToDo: return L10n.iOS.Secretary.nothingWaiting
            case .privateMode: return L10n.iOS.Secretary.privateMode
            default: break
            }
        }
        if let failure = error as? SecretaryPhoneWorkspace.Failure {
            switch failure {
            case .noWorkspace: return L10n.iOS.Secretary.noWorkspace
            case .openThreads(let count): return L10n.iOS.Secretary.openThreads(count)
            }
        }
        if error is AgentMarkStore.Unreadable { return L10n.iOS.Secretary.marksUnreadable }
        return error.localizedDescription
    }
}

/// The secretary's card at the top of "Лента".
struct SecretaryCard: View {
    @ObservedObject var model: IOSSecretaryModel
    let isRecording: @MainActor () -> Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(L10n.iOS.Secretary.title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(WimmTheme.graphite)
                Spacer()
                Text(IOSSecretarySettings.name(of: IOSSecretarySettings.model))
                    .font(.system(size: 11))
                    .foregroundStyle(WimmTheme.secondaryText)
            }
            Text(stateLine)
                .font(.system(size: 14))
                .foregroundStyle(WimmTheme.graphite)
                .fixedSize(horizontal: false, vertical: true)
            if let status = model.status, status.unsentPasses > 0 {
                note(L10n.iOS.Secretary.unsent(status.unsentPasses))
            }
            if let status = model.status, status.droppedPasses > 0 || status.stateLost {
                VStack(alignment: .leading, spacing: 6) {
                    Text(status.stateLost ? L10n.iOS.Secretary.stateLost : L10n.iOS.Secretary.dropped(status.droppedPasses))
                        .font(.system(size: 13))
                        .foregroundStyle(WimmTheme.changeEdited)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(L10n.Common.ok) { model.acknowledgeDroppedPasses() }
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(WimmTheme.cobalt)
                        .buttonStyle(.plain)
                }
            }
            if let report = model.lastReport { reportView(report) }
            if let error = model.errorMessage {
                Text(error)
                    .font(.system(size: 13))
                    .foregroundStyle(WimmTheme.cinnabar)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.isRunning {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(L10n.iOS.Secretary.running)
                        .font(.system(size: 13))
                        .foregroundStyle(WimmTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Button {
                    Task { await model.run(isRecording: isRecording) }
                } label: {
                    Text(buttonTitle)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .frame(height: 40)
                        .background(canRun ? WimmTheme.cobalt : WimmTheme.secondaryText.opacity(0.5), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!canRun)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WimmTheme.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var waiting: Int { model.pending?.pending ?? 0 }
    private var canRun: Bool { model.status != nil && model.hasKey && waiting > 0 && (model.status?.openThreads ?? 0) == 0 }

    private var stateLine: String {
        guard let status = model.status else { return L10n.iOS.Secretary.noWorkspace }
        if !model.hasKey { return L10n.iOS.Secretary.needKey }
        if status.openThreads > 0 { return L10n.iOS.Secretary.openThreads(status.openThreads) }
        if let problem = model.pendingProblem { return problem }
        guard let pending = model.pending, pending.pending > 0 else { return L10n.iOS.Secretary.nothingWaiting }
        return L10n.iOS.Secretary.waiting(pending.pending, max(1, pending.pendingBytes / 1000))
    }

    private var buttonTitle: String {
        guard canRun, let estimate = model.estimateUSD else { return L10n.iOS.Secretary.run }
        return L10n.iOS.Secretary.runUpTo(Self.dollars(min(estimate, IOSSecretarySettings.budgetUSD)))
    }

    private static func dollars(_ value: Double) -> String { String(format: "$%.2f", value) }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(WimmTheme.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func reportView(_ report: SecretaryPhoneWorkspace.PassReport) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let rejection = report.rejection, !report.committed {
                Text(L10n.iOS.Secretary.rejected + " " + rejection)
                    .font(.system(size: 13))
                    .foregroundStyle(WimmTheme.cinnabar)
            } else {
                Text(L10n.iOS.Secretary.result(report.used.count, report.reviewed.count, report.unfinished))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(WimmTheme.graphite)
                if !report.summary.isEmpty {
                    Text(report.summary)
                        .font(.system(size: 13))
                        .foregroundStyle(WimmTheme.secondaryText)
                        .lineLimit(6)
                }
            }
            if !report.findings.isEmpty {
                Text(report.findings.joined(separator: "\n"))
                    .font(.system(size: 12))
                    .foregroundStyle(WimmTheme.cinnabar)
            }
            note(report.costUSD.map { L10n.iOS.Secretary.cost(Self.dollars($0)) } ?? L10n.iOS.Secretary.costUnknown)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WimmTheme.paper, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// Settings: the switch, the model, the ceiling of one pass and the Anthropic key.
struct SecretarySettingsSection: View {
    @AppStorage(IOSSecretarySettings.enabledKey) private var enabled = false
    @AppStorage(IOSSecretarySettings.modelKey) private var model = SecretaryModel.defaultAPIModel
    @AppStorage(IOSSecretarySettings.budgetKey) private var budget = IOSSecretarySettings.defaultBudget
    @State private var key = ""
    @State private var hasKey = false

    var body: some View {
        Section {
            Toggle(L10n.iOS.Secretary.enable, isOn: $enabled)
            if enabled {
                Picker(L10n.iOS.Secretary.model, selection: $model) {
                    ForEach(IOSSecretarySettings.models, id: \.self) { Text(IOSSecretarySettings.name(of: $0)).tag($0) }
                }
                Picker(L10n.iOS.Secretary.budget, selection: $budget) {
                    ForEach(IOSSecretarySettings.budgets, id: \.self) { Text(String(format: "$%.2f", $0)).tag($0) }
                }
                if hasKey {
                    Label(L10n.iOS.Settings.keySaved, systemImage: "checkmark.seal.fill")
                        .foregroundStyle(.green)
                    Button(L10n.iOS.Settings.removeKey, role: .destructive) {
                        APIKeySecureStore.delete(AnthropicKey.keychainAccount)
                        refresh()
                    }
                } else {
                    SecureField(L10n.iOS.Secretary.pasteKey, text: $key)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button(L10n.iOS.Settings.saveKey) {
                        APIKeySecureStore.write(key, for: AnthropicKey.keychainAccount)
                        key = ""
                        refresh()
                    }
                    .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).count < 20)
                }
            }
        } header: {
            Text(L10n.iOS.Secretary.title)
        } footer: {
            Text(L10n.iOS.Secretary.settingsFooter)
        }
        .onAppear(perform: refresh)
        .onChange(of: enabled) { _, on in
            if on { Task { await IOSSecretaryModel.shared.refresh(exchange: true) } }
        }
    }

    private func refresh() { hasKey = AnthropicKey.current() != nil }
}
#endif
