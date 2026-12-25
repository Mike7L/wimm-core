import Foundation
import WimmDomain

/// The short "what changed in the notes since you last looked" digest an
/// agent session gets at the start of a turn (Claude Code `UserPromptSubmit`
/// hook). The Rust core (`inbox.rs`) reads the notes and keeps the cursor of
/// each reader; here is when it may.
public enum AgentInbox {
    public enum Outcome: Equatable, Sendable {
        /// Nothing new; the cursor moved to now.
        case nothingNew
        /// Digest written; the cursor moved.
        case reported(Int)
        /// Private mode: nothing read, nothing printed, cursor untouched.
        case privateMode
        /// The digest could not be written; cursor untouched.
        case outputFailed
        case noReader
    }

    private struct Digest: Decodable {
        /// Nil when nothing changed.
        let text: String?
        let total: Int?
        let cursor: Int64
    }

    /// `--reader` / `WIMM_INBOX_READER`, else the Claude Code session, else
    /// the `session_id` of the hook's stdin JSON.
    public static func reader(explicit: String?, environment: [String: String], hookInput: Data) -> String? {
        func clean(_ value: String?) -> String? {
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
            return String(value.prefix(200))
        }
        if let id = clean(explicit) ?? clean(environment["WIMM_INBOX_READER"]) ?? clean(environment["CLAUDE_CODE_SESSION_ID"]) {
            return id
        }
        let json = (try? JSONSerialization.jsonObject(with: hookInput)) as? [String: Any]
        return clean(json?["session_id"] as? String)
    }

    /// One hook call. `write` must return only after the text is written and
    /// flushed; if it throws, the cursor stays where it was and the same
    /// changes are offered again next time. Throws when the notes could not be read.
    public static func run(
        reader: String?, now: Date = Date(), core: @autoclosure () throws -> RustCore, write: (String) throws -> Void
    ) throws -> Outcome {
        // As the MCP reading tools: note text does not leave in private mode.
        // The cursor waits too, so nothing is skipped silently.
        if PrivateMode.isEnabled { return .privateMode }
        guard let reader else { return .noReader }
        let core = try core()
        let digest: Digest
        do {
            digest = try core.call("agent_inbox", object: [
                "private": PrivateMode.isEnabled, "reader": reader, "now": Int64(now.timeIntervalSince1970 * 1000),
            ])
        } catch let error where PrivateMode.isRefusal(error) { return .privateMode }
        if let text = digest.text {
            // Turned on while the notes were read.
            if PrivateMode.isEnabled { return .privateMode }
            do { try write(text) } catch { return .outputFailed }
        }
        // A cursor that could not move shows the same changes once more.
        let _: Empty? = try? core.ask("agent_inbox_seen", ["reader": reader, "cursor": digest.cursor])
        return digest.text == nil ? .nothingNew : .reported(digest.total ?? 0)
    }
}
