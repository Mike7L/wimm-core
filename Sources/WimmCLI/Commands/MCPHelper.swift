import ArgumentParser
import CoreGraphics
import Foundation
import WimmDomain
import WimmInfrastructure

/// What the Rust MCP server cannot do itself (`Rust/crates/wimm-core/src/helper.rs`): draw a
/// picture or a PDF page, read the model chosen in Settings, and find the document open in Studio. The answer is one line of JSON.
/// The server decides which file belongs to a note and refuses everything in private mode.
struct MCPHelper: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mcp-helper",
        abstract: "Internal: what the Rust MCP server leaves to Swift",
        shouldDisplay: false,
        subcommands: [Picture.self, HearModel.self, Document.self]
    )

    struct Picture: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "picture", abstract: "Draw a picture or a PDF page")

        @Argument(help: "The picture or PDF") var file: String
        @Option(help: "Page of a PDF, from 1") var page = 1
        @Option(help: "x,y,width,height from the bottom left corner, as parts of the page") var crop: String?

        func run() throws {
            // The server refuses too; this keeps the command itself from becoming a way around it.
            guard !PrivateMode.isEnabled else { throw ValidationError("Wimm is in private mode") }
            let area = try crop.map { text in
                let sides = text.split(separator: ",", omittingEmptySubsequences: false).compactMap { Double($0) }
                guard sides.count == 4 else { throw ValidationError("--crop needs x,y,width,height") }
                return CGRect(x: sides[0], y: sides[1], width: sides[2], height: sides[3])
            }
            let picture = try NotePicture.draw(URL(fileURLWithPath: file), page: page, crop: area)
            try MCPHelper.answer(["receipt": picture.receipt, "data": picture.jpeg.base64EncodedString()])
        }
    }

    struct HearModel: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "hear-model", abstract: "The transcription model of Settings")

        func run() throws { try MCPHelper.answer(["model": Config.transcribeModel]) }
    }

    struct Document: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "document", abstract: "Where the personal document is")

        func run() throws { try MCPHelper.answer(MCP.personalDocument().map { ["path": $0.path] } ?? [:]) }
    }

    private static func answer(_ fields: [String: String]) throws {
        FileHandle.standardOutput.write(try JSONEncoder().encode(fields) + Data([10]))
    }
}
