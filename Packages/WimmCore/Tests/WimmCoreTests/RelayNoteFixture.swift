import Foundation
import WimmDomain
import XCTest
@testable import WimmInfrastructure

/// An invented note as the phone relay leaves it (`phone_create.rs`), a task
/// draft unless `kind` is nil.
@discardableResult
func putRelayNote(_ text: String, title: String = "Поручение", kind: String? = PhoneTaskDraft.kind,
                  client: String? = "claude", at date: Date = Date(),
                  in directory: URL = FileStore.recordingsDirectory()) throws -> URL {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let identity = RecordingIdentity(createdAt: date)
    let name = identity.fileName(extension: "md", idLength: 32)
    try Data(text.utf8).write(to: directory.appendingPathComponent(name))
    // Spelled as a listing of the folder spells it: a recall id is made of the path.
    let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        .first { $0.lastPathComponent == name })
    var origin = ["source": "agent-discussion", "channel": PhoneTaskDraft.channel]
    origin["kind"] = kind
    origin["client"] = client
    try putSidecar([
        RecordingIdentity.metadataKey: identity.id.uuidString,
        RecordingIdentity.createdAtMetadataKey: ISO8601.string(from: identity.createdAt),
        RecordingIdentity.fileExtensionMetadataKey: "md",
        "title": title, "origin": origin, "document": ["title": title],
    ], for: file)
    return file
}
