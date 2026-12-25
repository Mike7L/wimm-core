import ArgumentParser
import Foundation

struct Notes: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Note maintenance: lost media, Voice Memos import",
        subcommands: [NotesLostToText.self, NotesImportVoiceMemos.self]
    )
}
