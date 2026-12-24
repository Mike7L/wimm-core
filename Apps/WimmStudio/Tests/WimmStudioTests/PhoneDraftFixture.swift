import Foundation
import WimmDomain
import WimmInfrastructure
import XCTest

/// One invented task draft the way the phone leaves it: a marked note with its sidecar.
func putPhoneDraft(_ text: String, at date: Date, in recordings: URL) throws -> PhoneTaskDraft.Item {
    try FileManager.default.createDirectory(at: recordings, withIntermediateDirectories: true)
    let identity = RecordingIdentity(createdAt: date)
    let file = recordings.appendingPathComponent(identity.fileName(extension: "md", idLength: 32))
    try Data(text.utf8).write(to: file)
    try FileStore.mutateSidecar(at: FileStore.metadataURL(forRecordingURL: file)) { metadata in
        metadata[RecordingIdentity.metadataKey] = identity.id.uuidString
        metadata[RecordingIdentity.createdAtMetadataKey] = ISO8601.string(from: date)
        metadata["origin"] = ["source": "agent-discussion", "channel": "phone-relay", "kind": "task-draft", "client": "claude"]
        return true
    }
    return try XCTUnwrap(PhoneTaskDraft.waiting(in: recordings).first { $0.id == identity.id })
}
