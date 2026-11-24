import ArgumentParser
import Foundation

struct Notes: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Note maintenance: split attachments, lost media, Voice Memos import, trash",
        subcommands: [NotesSplitAttachments.self, NotesSplitSameBase.self, NotesInheritSplitMarks.self, NotesLostToText.self, NotesImportVoiceMemos.self, NotesMergeVoiceMemosDuplicates.self, NotesDedupeExact.self, NotesFillVoiceMemosFields.self, NotesTrash.self]
    )
}
