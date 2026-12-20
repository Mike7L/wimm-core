import Foundation
import XCTest
@testable import WimmInfrastructure
@testable import WimmSecretary

/// Run via Rust/scripts/check-recall.sh. Invented text only.
///
/// Exports what `document_open_items` answers for fixed Markdown. The Rust port must give the
/// same bytes: Rust/crates/wimm-core/tests/document_parity.rs reads the frozen copy
/// (`swift_document.json`).
final class RustDocumentParityTests: XCTestCase {
    /// Every branch of the block, heading, path and marker rules that ordinary Markdown reaches.
    private static let main = """
    Заметка до первого заголовка: позвонить мастеру **[D1]**

    # Личный документ

    Вступление без дел.

    ## Работа

    Отправить отчёт Ларисе до пятницы [S1] **[D4]**

    ### Поиск работы
    Резюме в «Северный маяк» отправлено **[D2]**, напомнить через неделю **[D7]**, см. также **[D2]**

    <a id="dom"></a>
    ## Дом

    - Купить краску "Тиккурила" \\ кисти / валик **[D3]**
    - Второй пункт того же списка

    | Что | Когда |
    | --- | --- |
    | Счёт за воду **[D5]** | март |

    > Цитата с делом **[D6]**

    ```
    код с делом **[D8]**

    # решётка в начале блока внутри кода
    ```

      ### Заголовок с отступом

    Тот же номер второй раз **[D4]**

    Не дела: [D9], **[D]**, **[d10]**, **[D 11]**, *[D12]*.

    Ведущие нули **[D012]**

    ####### Семь решёток **[D13]**

    #БезПробела **[D14]**

    ## Счета **[D15]**

    Абзац вместе с определением **[D16]**
    [S1]: recordings/a.m4a

    [S2]: recordings/b.m4a

    # Второй раздел

    Пробелы в конце **[D17]**\u{20}\u{20}
    \u{20}\t
    После строки из пробела и табуляции **[D18]**



    После трёх пустых строк **[D19]**



    ## Не заголовок: перед ним лишняя пустая строка

    Путь прежний **[D21]**

    ## Закрытые дела

    В документе это обычный раздел **[D20]**
    """

    /// One suspected difference per document, so that each can be judged alone.
    private static func documents() -> [(name: String, body: String)] {
        let flags = String(repeating: "🇩🇪", count: 100)
        return [
            ("main", main),
            ("empty", ""),
            ("blank", "\n\n \t\n\n"),
            ("adjacent", "# Дела\n\nПозвонить в банк **[D5]**[D6]**\n"),
            ("numbers", "Огромный номер **[D9223372036854775808]** и обычный **[D3]**\n\nДругие цифры **[D١٢]**\n"),
            ("crlf", "# Дела\r\n\r\nПозвонить **[D1]**\r\n\r\nНаписать **[D2]**\r\n"),
            ("mixed", "Первое **[D1]**\r\n\nВторое **[D2]**\n"),
            ("bom", "\u{FEFF}# Дела\n\nПозвонить **[D1]**\n"),
            ("separators", "Позвонить **[D5]**\u{2028}[S1]: recordings/a.m4a\n\nНаписать **[D6]**\r[S2]: recordings/b.m4a\n"),
            ("trim", "Дело **[D1]**\u{200B}\n\nДело **[D2]**\u{A0}\n\n\u{3000}Дело **[D3]**\n\n#\u{A0}Не заголовок **[D4]**\n"),
            ("long-heading", "# " + String(repeating: "я", count: 250) + "\n\n## \(flags)\n\nДело **[D1]**\n"),
            ("controls", "Дело\u{01} с управляющим\u{7F} символом, табуляцией\tи \u{1B}[0m **[D1]**\n"),
        ]
    }

    /// Arguments as the client would send them, for the main document.
    private static let mainCalls = [
        #"{}"#,
        #"{"limit_bytes":1}"#,
        #"{"offset":999}"#,
        #"{"offset":-5,"limit_bytes":700}"#,
        #"{"limit_bytes":"700"}"#,
        #"{"offset":"3"}"#,
    ]

    func testExportSwiftOpenItems() async throws {
        guard let output = ProcessInfo.processInfo.environment["WIMM_DOCUMENT_PARITY_OUTPUT"] else {
            throw XCTSkip("Cross-repository comparison only")
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("doc-parity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var exported: [String: Any] = [:]
        for (index, document) in Self.documents().enumerated() {
            let file = dir.appendingPathComponent("\(index).md")
            try Data(document.body.utf8).write(to: file)
            let server = MCPRecallServer(isPrivate: { false },
                                         extraTools: SecretaryDocumentTools.mcpTools(document: { file }),
                                         library: { RecallLibrary([]) })
            var calls: [[String: Any]] = []
            func record(_ arguments: String) async throws -> [String: Any] {
                let text = try await Self.openItems(server, arguments)
                let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
                calls.append(["arguments": try JSONSerialization.jsonObject(with: Data(arguments.utf8)),
                              "text": text, "reply": reply])
                return try XCTUnwrap(reply["result"] as? [String: Any])
            }
            for arguments in document.name == "main" ? Self.mainCalls : [#"{}"#] {
                _ = try await record(arguments)
            }
            if document.name == "main" {
                // Every page of a small limit, as a client follows next_offset.
                var offset: Int? = 0, pages = 0
                while let from = offset {
                    offset = try await record(#"{"limit_bytes":600,"offset":\#(from)}"#)["next_offset"] as? Int
                    pages += 1
                    XCTAssertLessThan(pages, 40)
                }
                XCTAssertGreaterThan(pages, 2, "the limit must cut the list")
            }
            exported[document.name] = ["body": document.body, "calls": calls]
        }
        let data = try JSONSerialization.data(withJSONObject: ["documents": exported],
                                              options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: URL(fileURLWithPath: output), options: .atomic)
    }

    /// The reply text of one successful `document_open_items` call.
    private static func openItems(_ server: MCPRecallServer, _ arguments: String) async throws -> String {
        let raw = await server.handle(
            line: #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"document_open_items","arguments":\#(arguments)}}"#)
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(raw).utf8)) as? [String: Any])
        let result = try XCTUnwrap(reply["result"] as? [String: Any])
        let text = try XCTUnwrap((result["content"] as? [[String: Any]])?.first?["text"] as? String)
        XCTAssertNil(result["isError"], text)
        return text
    }
}
