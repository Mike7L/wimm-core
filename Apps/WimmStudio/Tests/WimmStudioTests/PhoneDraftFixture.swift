import Foundation
import WimmDomain
import WimmInfrastructure
import XCTest

/// One invented task draft the way the phone leaves it: a marked note with its sidecar, in the open test library.
func putPhoneDraft(_ text: String, at date: Date) throws -> PhoneTaskDraft.Item {
    let identity = RecordingIdentity(createdAt: date)
    let file = FileStore.recordingsDirectory().appendingPathComponent(identity.fileName(extension: "md", idLength: 32))
    try Data(text.utf8).write(to: file)
    try putSidecar([
        RecordingIdentity.metadataKey: identity.id.uuidString,
        "createdAt": ISO8601.string(from: date),
        "origin": ["source": "agent-discussion", "channel": "phone-relay", "kind": "task-draft", "client": "claude"],
    ], for: file)
    return try XCTUnwrap(PhoneTaskDraft.waiting().first { $0.id == identity.id })
}
