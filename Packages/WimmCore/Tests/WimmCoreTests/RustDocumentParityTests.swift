import Foundation
import XCTest
@testable import WimmInfrastructure
@testable import WimmSecretary

/// Run via Rust/scripts/check-recall.sh. Invented text only.
///
/// Exports what the five document tools answer for fixed Markdown, errors included. The Rust
/// port must give the same bytes: Rust/crates/wimm-core/tests/document_parity.rs reads the
/// frozen copy (`swift_document.json`). The tools trim every query and drop empty ones, so
/// raw queries as Alyona sends them (`VikContextTools`) are not covered here.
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

    /// A document as the reader meets it: text, or a file it cannot read.
    private enum Source {
        case text(String), bytes([UInt8]), missing, folder, unconfigured
    }

    private struct Document {
        let name: String
        let source: Source
        let calls: [Call]
    }

    private struct Call {
        let tool: String
        /// JSON as the client would send it.
        let arguments: String

        init(_ tool: String, _ arguments: String = "{}") {
            self.tool = "document_" + tool
            self.arguments = arguments
        }
    }

    /// Each document's structure: headings, every block with its ID and path, open matters.
    private static let structure = [
        Call("outline"), Call("open_items"),
        Call("blocks", "{\"ids\":[\((0..<45).map { "\"b\($0)\"" }.joined(separator: ","))]}"),
    ]

    private static func text(_ name: String, _ body: String, _ calls: [Call] = []) -> Document {
        Document(name: name, source: .text(body), calls: structure + calls)
    }

    private static let search = """
    # Дом

    ## Ремонт

    Краску «Тиккурила» купили в марте, кисти тоже.

    Валик и кисти лежат в кладовке.

    ## Ремонт

    Второй раздел с тем же именем: плитка из Лиссабона.

    ## Счета/оплата "вода"

    Счёт за воду оплатили, счёт за свет нет. См. [S12] и https://example.org/a/b

    # Поездки

    Поезд в Лиссабон 14 мая, билеты у Ларисы.

    ### Багаж

    Чемодан и палатка. Ёлка тоже поедет.

    #### Мелочи

    Паспорт

    [S12]: recordings/a.m4a
    """

    private static func query(_ text: String) -> String {
        "{\"queries\":[\"\(text)\"]}"
    }

    private static func searchCalls() -> [Call] {
        let family = "👨‍👩‍👧"
        return [
            Call("section", #"{"sections":["b1"]}"#),
            Call("section", #"{"sections":["Дом"]}"#),
            Call("section", ##"{"sections":["# Поездки"]}"##),
            Call("section", #"{"sections":["  Багаж  "]}"#),
            Call("section", #"{"sections":["Ремонт"]}"#),
            Call("section", #"{"sections":["ремонт"]}"#),
            Call("section", #"{"sections":["Поезд"]}"#),
            Call("section", #"{"sections":["b999"]}"#),
            Call("section", #"{"sections":["b2"]}"#),
            Call("section", #"{"sections":["Дом","Поездки"],"limit_bytes":1}"#),
            Call("section", #"{"sections":["Дом"],"limit_bytes":200}"#),
            Call("section", #"{"sections":["Дом"],"offset":3}"#),
            Call("section", #"{"sections":["Дом"],"offset":999}"#),
            Call("section", #"{"sections":["Дом","Поездки"],"offset":2}"#),
            Call("section", #"{"sections":"Багаж"}"#),
            Call("section", #"{"sections":[]}"#),
            Call("section", #"{"sections":["", " "]}"#),
            Call("section", #"{"sections":["1","2","3","4","5","6","7","8","9"]}"#),
            Call("section"),
            Call("find", query("Тиккурила")),
            Call("find", query("кисти")),
            Call("find", query("валик кладовке")),
            Call("find", query("елка")),
            Call("find", query("лиссабон")),
            Call("find", query("S12")),
            Call("find", query("[S12]")),
            Call("find", query("мая")),
            Call("find", query("Тиккурила; чемодан")),
            Call("find", query("паспорт; ;палатка")),
            Call("find", query(";")),
            Call("find", query(":")),
            Call("find", query("жираф")),
            Call("find", query("паспорт жираф")),
            Call("find", query("example.org/a/b")),
            Call("find", #"{"queries":["кисти","чемодан"],"limit_bytes":1}"#),
            Call("find", #"{"queries":["кисти","чемодан"],"limit_bytes":120}"#),
            Call("find", #"{"queries":["паспорт","","  "]}"#),
            Call("find", #"{"queries":[]}"#),
            Call("find", #"{"queries":["1","2","3","4","5","6"]}"#),
            Call("find", query(String(repeating: "я", count: 200))),
            Call("find", query(String(repeating: "я", count: 201))),
            Call("find", query(String(repeating: family, count: 60))),
            Call("blocks", #"{"ids":["b4","b2","b4"]}"#),
            Call("blocks", #"{"ids":["b2","нет","b9999"]}"#),
            Call("blocks", #"{"ids":[]}"#),
            Call("blocks", "{\"ids\":[\((0..<51).map { "\"b\($0)\"" }.joined(separator: ","))]}"),
            Call("outline", #"{"version":"000000000000"}"#),
        ]
    }

    /// One suspected difference per document, so that each can be judged alone.
    private static func documents() -> [Document] {
        let flags = String(repeating: "🇩🇪", count: 100)
        let decomposed = "# Чай\n\nМо\u{0438}\u{0306} \u{0435}\u{0308}ж пьёт ча\u{0438}\u{0306}, а за\u{0301}мок закрыт.\n"
        return [
            text("main", main, mainCalls),
            text("empty", ""),
            text("blank", "\n\n \t\n\n"),
            text("adjacent", "# Дела\n\nПозвонить в банк **[D5]**[D6]**\n"),
            text("numbers", "Огромный номер **[D9223372036854775808]** и обычный **[D3]**\n\nДругие цифры **[D١٢]**\n"),
            text("crlf", "# Дела\r\n\r\nПозвонить **[D1]**\r\n\r\nНаписать **[D2]**\r\n"),
            text("mixed", "Первое **[D1]**\r\n\nВторое **[D2]**\n"),
            text("bom", "\u{FEFF}# Дела\n\nПозвонить **[D1]**\n"),
            text("separators", "Позвонить **[D5]**\u{2028}[S1]: recordings/a.m4a\n\nНаписать **[D6]**\r[S2]: recordings/b.m4a\n"),
            text("trim", "Дело **[D1]**\u{200B}\n\nДело **[D2]**\u{A0}\n\n\u{3000}Дело **[D3]**\n\n#\u{A0}Не заголовок **[D4]**\n"),
            text("long-heading", "# " + String(repeating: "я", count: 250) + "\n\n## \(flags)\n\nДело **[D1]**\n"),
            text("controls", "Дело\u{01} с управляющим\u{7F} символом, табуляцией\tи \u{1B}[0m **[D1]**\n"),
            text("search", search, searchCalls()),
            text("titles", (1...12).map { "## Встреча \($0)\n\nЗаписка \($0)" }.joined(separator: "\n\n"),
                 [Call("section", #"{"sections":["Встреча"]}"#), Call("section", #"{"sections":["Встреча 1"]}"#)]),
            Document(name: "many-headings", source: .text(String(repeating: "# г\n\n", count: 1_003)),
                     calls: [Call("outline"), Call("outline", #"{"offset":1000}"#), Call("outline", #"{"offset":5000}"#)]),
            text("blank-title", "# \n\nТекст\n\n##\n\nЕщё\n", [Call("section", ##"{"sections":["#"]}"##)]),
            text("decomposed", decomposed, [
                Call("find", query("мой")), Call("find", query("ёж")), Call("find", query("чай")),
                Call("find", query("замок")), Call("section", #"{"sections":["Чай"]}"#),
            ]),
            text("decomposed-words", "# Синии\u{0306} чаи\u{0306}ник\n\nЧаи\u{0306}ник стоит на полке, Mu\u{0308}nchen далеко.\n\n# Полка\n\nСиний чайник и München.\n", [
                Call("find", query("чайник")), Call("find", query("чаи\u{0306}ник")),
                Call("find", query("München")), Call("find", query("Mu\u{0308}nchen")),
                Call("section", #"{"sections":["Синий чайник"]}"#), Call("section", ##"{"sections":["# Синий чайник"]}"##),
                Call("section", #"{"sections":["чаи\#u{0306}ник"]}"#),
            ]),
            text("source-edges", "Первый [S1]² и второй [S2]\u{200B} и S3²\n\nТретий [S1]\n\n[S1]: recordings/a.m4a\n[S2]: recordings/b.m4a\n", [
                Call("find", query("S1")), Call("find", query("S2")), Call("find", query("S3")),
            ]),
            text("marker-edges", "Дело **[D5]**\u{0301}\n\nДело **[D6]**\u{200B}\n\nДело **[D7]**²\n"),
            text("anchor-edges", "<a²>\n# Один\n\n<a\u{0301}>\n# Два\n\n<a\u{200B}>\n# Три\n\n<a id=\"x\">\n# Четыре\n\n<abbr>\n# Пять\n"),
            Document(name: "not-utf8", source: .bytes([0x23, 0x20, 0xFF, 0xFE, 0x0A]), calls: [Call("outline")]),
            Document(name: "missing", source: .missing, calls: [Call("outline")]),
            Document(name: "folder", source: .folder, calls: [Call("outline")]),
            Document(name: "unconfigured", source: .unconfigured, calls: [Call("outline")]),
        ]
    }

    private static let mainCalls = [
        #"{"limit_bytes":1}"#,
        #"{"offset":999}"#,
        #"{"offset":-5,"limit_bytes":700}"#,
        #"{"limit_bytes":"700"}"#,
        #"{"offset":"3"}"#,
    ].map { Call("open_items", $0) } + [
        #"{"max_depth":0}"#, #"{"max_depth":2}"#, #"{"max_depth":7}"#, #"{"max_depth":"2"}"#,
        #"{"max_depth":true}"#, #"{"offset":3}"#, #"{"offset":999}"#,
    ].map { Call("outline", $0) } + [
        Call("section", #"{"sections":["Работа"]}"#), Call("section", #"{"sections":["Дом"]}"#),
        Call("section", #"{"sections":["Счета"]}"#), Call("find", query("D4")), Call("find", query("отчёт пятницы")),
    ]

    func testExportSwiftDocumentTools() async throws {
        guard let output = ProcessInfo.processInfo.environment["WIMM_DOCUMENT_PARITY_OUTPUT"] else {
            throw XCTSkip("Cross-repository comparison only")
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("doc-parity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var exported: [String: Any] = [:]
        for document in Self.documents() {
            // One name for every document: error texts contain it.
            let folder = dir.appendingPathComponent(document.name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("document.md")
            var entry: [String: Any] = [:]
            var configured = true
            switch document.source {
            case .text(let body): try Data(body.utf8).write(to: file); entry["body"] = body
            case .bytes(let bytes): try Data(bytes).write(to: file); entry["bytes"] = bytes.map(Int.init)
            case .missing: entry["state"] = "missing"
            case .folder:
                try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
                entry["state"] = "folder"
            case .unconfigured: configured = false; entry["state"] = "unconfigured"
            }
            let url = configured ? file : nil
            let server = MCPRecallServer(isPrivate: { false },
                                         extraTools: SecretaryDocumentTools.mcpTools(document: { url }),
                                         library: { RecallLibrary([]) })
            var calls: [[String: Any]] = []
            @discardableResult
            func record(_ call: Call) async throws -> [String: Any]? {
                let (text, isError) = try await Self.answer(server, call)
                calls.append(["tool": call.tool, "arguments": try JSONSerialization.jsonObject(with: Data(call.arguments.utf8)),
                              isError ? "error" : "text": text])
                guard !isError else { return nil }
                return (try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])?["result"] as? [String: Any]
            }
            for call in document.calls { try await record(call) }
            if document.name == "main" {
                // Every page of a small limit, as a client follows next_offset.
                var offset: Int? = 0, pages = 0
                while let from = offset {
                    let page = try await record(Call("open_items", #"{"limit_bytes":600,"offset":\#(from)}"#))
                    offset = try XCTUnwrap(page)["next_offset"] as? Int
                    pages += 1
                    XCTAssertLessThan(pages, 40)
                }
                XCTAssertGreaterThan(pages, 2, "the limit must cut the list")
            }
            entry["calls"] = calls
            exported[document.name] = entry
        }
        let data = try JSONSerialization.data(withJSONObject: ["documents": exported],
                                              options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: URL(fileURLWithPath: output), options: .atomic)
    }

    /// The reply text of one tool call and whether it is an error.
    private static func answer(_ server: MCPRecallServer, _ call: Call) async throws -> (String, Bool) {
        let raw = await server.handle(
            line: "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"\(call.tool)\",\"arguments\":\(call.arguments)}}")
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(raw).utf8)) as? [String: Any])
        let result = try XCTUnwrap(reply["result"] as? [String: Any], call.arguments)
        let text = try XCTUnwrap((result["content"] as? [[String: Any]])?.first?["text"] as? String)
        return (text, result["isError"] as? Bool ?? false)
    }
}
