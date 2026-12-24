import Foundation
import WimmDomain
@testable import WimmInfrastructure

/// An invented note as the phone relay leaves it (`phone_create.rs`), a task
/// draft unless `kind` is nil.
@discardableResult
func putRelayNote(_ text: String, title: String = "Поручение", kind: String? = PhoneTaskDraft.kind,
                  client: String? = "claude", at date: Date = Date(),
                  in directory: URL = FileStore.recordingsDirectory()) throws -> URL {
    let file = try MarkdownNoteCapture.save(title: title, markdown: text, directory: directory, date: date)
    try FileStore.mutateSidecar(at: FileStore.metadataURL(forRecordingURL: file)) { metadata in
        var origin = ["source": "agent-discussion", "channel": PhoneTaskDraft.channel]
        origin["kind"] = kind
        origin["client"] = client
        metadata["origin"] = origin
        return true
    }
    return file
}
