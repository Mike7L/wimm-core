import AppKit
import Foundation

/// Studio starts whole (main window, document, Алёна, voices) or light: the HUD, capture,
/// hotkeys, quick notes, catch-ups and sync only. One process holds the global hotkeys and
/// the sync ledger, so the two never run together and changing the mode is a relaunch.
enum StudioLaunchMode: String, Equatable {
    case full, light

    static let defaultsKey = "WimmStudio.launchMode"
    static let pendingNoteKey = "WimmStudio.launchOpenNote"

    static let current = resolve(arguments: Array(CommandLine.arguments.dropFirst()),
                                 stored: UserDefaults.standard.string(forKey: defaultsKey))

    /// `--full` / `--hud` win over the stored mode; no or an unknown stored value is `full`.
    static func resolve(arguments: [String], stored: String?) -> StudioLaunchMode {
        if arguments.contains("--full") { return .full }
        if arguments.contains("--hud") { return .light }
        return stored.flatMap(StudioLaunchMode.init(rawValue:)) ?? .full
    }

    /// What the next launch reads. The mode travels in defaults, not in arguments: the
    /// install script finds the running app by its bare executable path.
    static func store(_ mode: StudioLaunchMode, openNote: URL?, in defaults: UserDefaults = .standard) {
        defaults.set(mode.rawValue, forKey: defaultsKey)
        if let openNote { defaults.set(openNote.path, forKey: pendingNoteKey) }
        else { defaults.removeObject(forKey: pendingNoteKey) }
    }

    /// The note a light Studio was asked to open; read once.
    static func takePendingNote(from defaults: UserDefaults = .standard) -> URL? {
        guard let path = defaults.string(forKey: pendingNoteKey) else { return nil }
        defaults.removeObject(forKey: pendingNoteKey)
        return URL(fileURLWithPath: path)
    }

    /// Starts a second copy of this app; the caller quits once it is running.
    @MainActor static func launchAnotherInstance(_ done: @escaping @MainActor (Bool) -> Void) {
        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app" else {
            // A bare build product (`swift run`): no bundle for Launch Services to open.
            let process = Process()
            process.executableURL = Bundle.main.executableURL
            do { try process.run(); done(true) } catch { done(false) }
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: bundle, configuration: configuration) { app, _ in
            let launched = app != nil
            Task { @MainActor in done(launched) }
        }
    }
}
