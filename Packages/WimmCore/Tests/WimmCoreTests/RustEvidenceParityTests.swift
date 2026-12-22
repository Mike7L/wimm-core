import Foundation
import WimmDomain
import XCTest
@testable import WimmInfrastructure

/// The export runs via Rust/scripts/check-recall.sh. Invented text only.
///
/// Exports what `get_note` answers for fixed files and sidecars, and each note's fingerprints and
/// change kinds. The Rust port reads the frozen copy
/// (`Rust/crates/wimm-core/tests/swift_evidence.json`). The fingerprints are also checked on every
/// test run: they are stored in the secretary's marks, so a silent change would make processed
/// notes look changed.
final class RustEvidenceParityTests: XCTestCase {
    private enum Body {
        case text(String), bytes([UInt8]), empty
    }

    private struct Fixture {
        let name: String
        let body: Body
        /// The sidecar's fields as they were written, without the outer braces; nil for no sidecar.
        let meta: String?
        /// The whole sidecar when it is not an object with fields.
        var raw: String?

        init(_ name: String, _ meta: String?, body: Body = .empty, raw: String? = nil) {
            self.name = name
            self.body = body
            self.meta = meta
            self.raw = raw
        }

        /// The extension is what a mirror without the media file names the note by.
        var sidecar: String? {
            if let raw { return raw }
            return meta.map { "{\"fileExtension\":\"\((name as NSString).pathExtension)\"" + ($0.isEmpty ? "" : ",") + $0 + "}" }
        }
    }

    private static func audio(_ id: String, _ meta: String?, at time: String = "2026-12-01_10-00-00") -> Fixture {
        Fixture("Wimm_\(time)_\(id).m4a", meta)
    }

    private static func typed(_ id: String, _ body: Body, _ meta: String? = nil) -> Fixture {
        Fixture("Wimm_2026-12-02_10-00-00_\(id).md", meta, body: body)
    }

    private static func picture(_ id: String, _ meta: String, ext: String = "jpg") -> Fixture {
        Fixture("Wimm_2026-12-03_10-00-00_\(id).\(ext)", meta)
    }

    private static let family = "👨‍👩‍👧"

    // MARK: - Recordings

    private static var recordings: [Fixture] {
        [
            // Every transcript variant at once, with an archived failure that is not a text.
            audio("A0000001", #"""
            "duration":150,"origin":{"platform":"iPhone","device":"iPhone15,2"},
            "transcription":{"transcript":"Позвонить на маяк, спросить про лодку.","localTranscript":"позвонить на маяк спросить про лодки",
              "provider":"gemini","model":"gemini-2.5-flash","startedAt":"2026-12-01T09:05:00Z","speechStatus":"speech",
              "quality":{"status":"suspect","issues":["loop:repeated","Плохое имя","coverage:low"],"checks":{"loop":"checked","coverage":"checked","density":"странно"},"confidence":0.98765,"p10Confidence":0.5,"lowConfidenceWordShare":0,"repeated6GramShare":0.1234},
              "previousRuns":[
                {"transcript":"Самый первый текст про маяк","provider":"gemini","model":"gemini-flash-lite-latest","startedAt":"2026-11-30T10:00:00Z","replacedAt":"2026-11-30T11:00:00Z"},
                {"transcript":"Transcription failed (network)","replacedAt":"2026-11-30T12:00:00Z"},
                {"transcript":"Позвонить на маяк про лодку","provider":"parakeet","model":"parakeet:ultra","startedAt":"2026-12-01T09:01:00Z","replacedAt":"2026-12-01T09:05:00Z","quality":{"status":"ok","checks":{"loop":"checked","silence":"checked","density":"checked","confidence":"checked","word_confidence":"checked","coverage":"checked"},"confidence":0.9,"lowConfidenceWordShare":0}}]}
            """#),
            audio("A0000002", #""duration":12.5,"transcription":"старая строка с телефона""#),
            audio("A0000003", #""duration":20,"transcription":{"transcript":"только живой текст","localTranscript":"только живой текст"}"#),
            audio("A0000004", #""duration":20,"transcription":{"transcript":"Тот же текст.","localTranscript":"тот же текст","provider":"parakeet","model":"parakeet:ultra"}"#),
            // A placeholder that is the newest run of the other kind is printed as that run.
            audio("A0000005", #""duration":20,"transcription":{"transcript":"Текст из облака","provider":"gemini","previousRuns":[{"transcript":"Transcription failed (network)","provider":"parakeet","replacedAt":"2026-12-01T09:00:00Z"}]}"#),
            audio("A0000006", #""duration":20,"transcription":{"transcript":"Текст из облака","provider":"gemini","previousRuns":[{"transcript":"Transcription failed (network)","replacedAt":"2026-12-01T09:00:00Z"}]}"#),
            // Dates: whole seconds, fractions, an offset and nonsense, each read by another rule.
            audio("A0000007", #""duration":20,"transcription":{"transcript":"Новый текст","provider":"openrouter","model":"google/gemini","startedAt":"2026-12-01T09:00:00.500Z","previousRuns":[{"transcript":"Первый местный","provider":"parakeet","startedAt":"2026-12-01T08:00:00.250Z"},{"transcript":"Второй местный","provider":"whisperkit","startedAt":"2026-12-01T08:30:00.250Z","replacedAt":"2026-12-01T09:00:00Z"}]}"#),
            audio("A0000008", #""duration":20,"transcription":{"transcript":"Текст с датой словами","provider":"test","model":"whisper:large","transcribedAt":"вчера вечером","previousRuns":[{"transcript":"Старый с поясом","model":"native","startedAt":"2026-12-01T10:00:00+03:00","replacedAt":"не дата"}]}"#),
            // One wrong element drops the whole list.
            audio("A0000009", #""duration":20,"transcription":{"transcript":"Текст после ошибки","provider":"gemini","previousRuns":[null,{"transcript":"этот прогон не виден","provider":"parakeet"}],"quality":{"status":"ok","checks":{"loop":"checked","silence":1}}}"#),
            audio("A000000A", #""duration":20,"transcription":{"transcript":"Здоровый текст","provider":"parakeet","quality":{"status":"ok","checks":{"loop":"checked","silence":"checked","density":"checked","confidence":"checked","word_confidence":"checked","coverage":"checked"},"confidence":1,"p10Confidence":0.7004,"lowConfidenceWordShare":0,"unspokenSpeechSeconds":0.0,"maxUnspokenSpeechStretch":2.25,"repeated6GramShare":0}}"#),
            audio("A000000B", #""duration":20,"transcription":{"transcript":"Уверенность вне качества","provider":"parakeet","confidence":0.12345}"#),
            audio("A000000C", #""duration":20,"transcription":{"transcript":"Уверенность строкой","provider":"parakeet","quality":{"status":"ok","confidence":"0.5","p10Confidence":true,"unspokenSpeechSeconds":1234.5678}}"#),
            // What speech says.
            audio("A000000D", #""duration":4,"transcription":{"speechStatus":"no_speech","audioDurationSec":4}"#),
            audio("A000000E", #""isStreamingSkipped":true,"streamingSkipReason":"silence","streamingSkipDurationSec":6"#),
            audio("A000000F", #""duration":9,"transcriptionFailure":{"reason":"network","label":"Сеть"}"#),
            audio("A0000010", #""duration":9,"transcriptionFailure":{"label":"Только метка"}"#),
            audio("A0000011", ""),
            audio("A0000012", nil),
            audio("A0000013", #""duration":9,"transcription":{"transcript":"No speech detected"}"#),
            audio("A0000014", #""duration":9,"transcription":{"transcript":"Transcription failed"}"#),
            audio("A0000015", #""duration":9,"transcription":{"localTranscript":"живой текст без прогона"}"#),
            Fixture("Wimm_2026-12-01_10-00-00_A0000016.m4a", nil, raw: "{\"transcription\":"),
            // Durations and the warnings built on them.
            audio("A0000017", #""duration":0.007,"transcription":{"transcript":"тик","provider":"gemini"}"#),
            audio("A0000018", #""duration":90,"transcription":{"transcript":"коротко","provider":"gemini"}"#),
            audio("A0000019", #""duration":"300","transcription":{"transcript":"файл оборвался раньше","provider":"parakeet","audioDurationSec":61.5}"#),
            audio("A000001A", #""duration":100,"transcription":{"transcript":"облако читает подрезанную копию, это не обрыв","provider":"gemini","audioDurationSec":40}"#),
            audio("A000001B", #""transcription":{"transcript":"длина только из прогона","provider":"gemini","audioDurationSec":59.96}"#),
            // What dates a change: a person's edit, dates stored as numbers, digits after the milliseconds.
            audio("A000001C", #""noteCard":{"title":"Маяк","summary":"Про маяк","refined_text":"Правка человека","refined_edited_at":"2026-12-02T12:00:00Z","processed_at":"2026-12-01T09:00:00.500Z"},"syncUpdatedAt":"2026-12-03T10:00:00.250Z""#),
            audio("A000001D", #""noteCard":{"title":"Маяк","refined_text":"Правка человека","refined_edited_at":817905600.75,"processed_at":817902000.5}"#),
            audio("A000001E", #""transcription":{"transcript":"Доли секунды","provider":"gemini","startedAt":"2026-12-01T09:00:00.500999Z"}"#),
            audio("A000001F", #""transcription":{"transcript":"Старое поле даты","provider":"gemini","transcribedAt":"2026-12-02T12:00:00Z","previousRuns":[{"provider":"parakeet","replacedAt":"2026-12-20T00:00:00Z"}]}"#),
            // A byte order mark inside the sidecar's own strings.
            audio("A0000030", #""transcription":{"transcript":"\ufeffТекст с меткой","provider":"gemini"},"noteCard":{"title":"\ufeffМаяк"}"#),
        ] + voices
    }

    private static var voices: [Fixture] {
        func split(_ id: String, _ transcript: String, turns: String, voices: String? = nil, speakers: Int = 2) -> Fixture {
            audio(id, #""duration":20,"transcription":{"transcript":"\#(transcript)","provider":"parakeet","speakerTurns":{"schema":1,"speakers":\#(speakers),"engine":"e","turns":[\#(turns)]\#(voices.map { ",\"voices\":[\($0)]" } ?? "")}}"#)
        }
        let two = #"{"speaker":1,"start":0,"end":1,"text":"Привет, это маяк."},{"speaker":2,"start":1,"end":2,"text":"Слышу вас."}"#
        let three = two + #",{"speaker":3,"start":2,"end":3,"text":"И я тут."}"#
        return [
            split("A0000020", "Привет, это маяк.  Слышу\\nвас.", turns: two),
            split("A0000021", "Привет, это другой текст.", turns: two),
            split("A0000022", "Привет, это маяк. Слышу вас.", turns: two,
                  voices: #"{"voice":1,"card":"P003","score":0.876,"windows":4},{"voice":2,"score":0.415,"windows":2}"#),
            split("A0000023", "Привет, это маяк. Слышу вас. И я тут.", turns: three,
                  voices: #"{"voice":1,"card":"P000","score":0.9,"windows":4},{"voice":3,"card":"P000","windows":2},{"voice":2,"card":"не карта","windows":1}"#, speakers: 3),
            split("A0000024", "Один голос.", turns: "", voices: #"{"voice":1,"card":"P007","score":0.75,"windows":3}"#, speakers: 1),
            split("A0000025", "Один голос без сравнения.", turns: "", speakers: 1),
            split("A0000026", "Привет, это маяк. Слышу вас.", turns: "null," + two),
        ]
    }

    // MARK: - Typed notes

    private static var typedNotes: [Fixture] {
        [
            typed("B0000001", .text("  Купить краску\n\nи кисти  \n")),
            typed("B0000002", .text("\u{FEFF}Файл с меткой порядка байтов")),
            typed("B0000003", .text("Первая строка\r\nвторая\rтретья\r\n"), #""document":{"text":"Первая строка\nвторая\nтретья"}"#),
            typed("B0000004", .text("Новый текст файла"), #""document":{"text":"Старая копия в метаданных"}"#),
            typed("B0000005", .bytes([0x63, 0x61, 0x66, 0xE9]), #""document":{"text":"сохранённая копия"}"#),
            typed("B0000006", .bytes([0x63, 0x61, 0x66, 0xE9]), ""),
            typed("B0000007", .text(""), #""noteCard":{"title":"Пусто"}"#),
            // A lost recording kept as text: its transcript is already in the file.
            typed("B0000008", .text("Запись не сохранилась\n\nТекст записи про маяк"), #""transcription":{"transcript":"Текст записи про маяк"}"#),
            typed("B0000009", .text("Файл о другом"), #""transcription":{"transcript":"Текст записи про маяк","provider":"gemini","startedAt":"2026-12-02T09:00:00Z"}"#),
            typed("B000000A", .text("Текст заметки от агента"), #""origin":{"source":"agent-discussion","channel":"phone-relay"}"#),
            typed("B000000B", .text("Ответ на раздел"), #""origin":{"source":"conversation","conversationFile":"talk-1.md","heading":"План на зиму","section":"b12","quote":"купить лодку","prompt":"Ответь на вопрос: когда?"}"#),
            typed("B000000C", .text("Ответ без заголовка"), #""origin":{"section":"b12"}"#),
            typed("B000000D", .text("No speech detected")),
            typed("B000000E", .text("\u{200B}Невидимый пробел по краям\u{200B}\n"), #""document":{"text":"Невидимый пробел по краям"}"#),
            // The model's refined text, a person's, and a copy Wimm made without either.
            typed("B0000010", .text("Черновик про маяк и лодку"), #""noteCard":{"refined_text":"Правка человека","refined_edited_at":"2026-12-02T12:00:00Z","processed_at":"2026-12-02T11:00:00Z"}"#),
            typed("B0000011", .text("Черновик про маяк и лодку"), #""noteCard":{"refined_text":"Текст модели","processed_at":"2026-12-02T11:00:00Z"}"#),
            typed("B0000012", .text("Черновик про маяк и лодку"), #""noteCard":{"refined_text":"Маяк и лодку!"}"#),
            typed("B0000013", .text("Черновик про маяк и лодку"), #""noteCard":{"refined_text":"Маяк и парус"}"#),
            // The same with dates as Wimm stores them, seconds since 2001. 1970 is no date: the old
            // Mac app's cards are the model's, the iPhone app's hold a copy of the transcript.
            typed("B0000017", .text("Черновик про маяк и лодку"), #""noteCard":{"refined_text":"Маяк и лодку!","refined_edited_at":null,"processed_at":817902000.5}"#),
            typed("B0000018", .text("Черновик про маяк и лодку"), #""noteCard":{"refined_text":"Маяк и лодку!","refined_edited_at":817905600.75,"processed_at":817902000}"#),
            typed("B0000019", .text("Черновик про маяк и лодку"), #""noteCard":{"refined_text":"Маяк и парус","processed_at":-978307200}"#),
            typed("B000001A", .text("Черновик про маяк и лодку"), #""noteCard":{"refined_text":"Маяк и парус","processed_at":-978307200},"embedding_model":"all-MiniLM-L6-v2""#),
            typed("B000001B", .text("Черновик про маяк и лодку"), #""noteCard":{"refined_text":"Маяк и парус","processed_at":null},"embedding_model":"all-MiniLM-L6-v2""#),
            typed("B000001C", .text("Черновик про маяк и лодку"), #""noteCard":{"refined_text":"Маяк и лодку!"},"embedding_model":"all-MiniLM-L6-v2""#),
            // Written by an agent on a mirror and delivered through the Outbox.
            typed("B0000014", .text("Текст агента с зеркала"), #""origin":{"source":"vic/agent-discussion"}"#),
            typed("B0000015", .text("Текст человека с зеркала"), #""origin":{"source":"vic/cli"}"#),
            // The model's text repeats the stale copy, not the file.
            typed("B0000016", .text("Новый текст файла"), #""document":{"text":"Старая копия"},"noteCard":{"refined_text":"Старая копия","processed_at":"2026-12-02T11:00:00Z"}"#),
            // Letters, marks and signs as the fingerprint's wording tells them apart, and texts whose
            // order depends on ñ being one letter.
            typed("B0000040", .text("Ⓐ план, ΟΔΟΣ ΣΑΣ. क्या, क्\u{200D}ष x² 10½ за\u{301}мок ①②")),
            typed("B0000041", .text("manz"), #""document":{"text":"man\u0303ana"}"#),
        ] + letters + limits
    }

    /// Letters that Swift compares by meaning and Rust by bytes, and texts without any letter.
    private static var letters: [Fixture] {
        func pair(_ id: String, _ transcript: String, _ live: String) -> Fixture {
            audio(id, #""duration":20,"transcription":{"transcript":"\#(transcript)","localTranscript":"\#(live)","provider":"gemini"}"#)
        }
        return [
            pair("B0000020", "Синий чайник", "Сини\\u0438\\u0306 ча\\u0438\\u0306ник"),
            pair("B0000021", "Сини\\u0439 чай, М\\u00fcnchen", "Син\\u0438\\u0438\\u0306 ча\\u0438\\u0306, Мu\\u0308nchen"),
            pair("B0000022", "ча\\u0438\\u0306 и ёж", "чай и е\\u0308ж"),
            pair("B0000023", "й первый", "и\\u0306 первый"),
            pair("B0000024", "и\\u0306а", "иа"),
            pair("B0000025", "Straße İstanbul x² 10½", "STRASSE istanbul x2 10 1/2"),
            pair("B0000026", "за\\u0301мок закрыт", "замок закрыт"),
            pair("B0000027", "👍", "👎"),
            pair("B0000028", "…", "[]"),
            pair("B0000029", "Ёлка, ёлка!", "елка елка"),
            pair("B000002A", "Да, маяк. Да", "да маяк, да"),
        ]
    }

    /// Texts at the shared limit of 20,000 characters.
    private static var limits: [Fixture] {
        func filler(_ count: Int) -> String { String(String(repeating: "word ", count: count / 5 + 1).prefix(count - 1)) + "." }
        let cut = String(repeating: family, count: 20) + "е\u{308}"
        return [
            typed("B0000030", .text(filler(20_000))),
            typed("B0000031", .text(filler(20_001))),
            // The cut falls among letters written as several characters.
            typed("B0000032", .text(filler(19_990) + String(repeating: cut, count: 2))),
            audio("B0000033", #""duration":900,"transcription":{"transcript":"\#(filler(12_000))","localTranscript":"short live text","provider":"gemini","previousRuns":[{"transcript":"\#("x" + filler(9_000))","provider":"parakeet"}]}"#),
        ]
    }

    // MARK: - Pictures and documents

    private static var pictures: [Fixture] {
        let run = #""pipeline":"p","seconds":1.5"#
        let vision = #""isDenseDocument":true,"documentEngine":"VNRecognizeDocumentsRequest""#
        let full = #"""
        {"source":"/Users/invented/Pictures/счёт 1.jpg","sourceSHA256":"ab12","engine":"vision+mlx",\#(run),"completedAt":"2026-12-03T10:00:00Z",
         "vision":{"ocrText":"# Счёт\n\n| Вода | 42 EUR |","scene":"[scene: стол / бумага]","sceneObservation":{"tags":[{"identifier":"paper","confidence":0.7},{"identifier":"table","confidence":1},{"identifier":"rare","confidence":0.1},{"identifier":"tiny","confidence":1.5e-7}],"faceCount":0,"humanCount":1,"animalCounts":{"dog":1,"Cat":2}},
           "codes":[{"symbology":"qr","payload":"https://example.org/a?b=1&c=\"2\"","confidence":0.0001}],"detectedData":[{"kind":"money","text":"42 EUR"}],\#(vision),"issues":["low_contrast","small_text"],
           "layout":{"schema":1,"coordinateSystem":"normalized","imageWidth":100,"imageHeight":200,"rawText":"Счёт Вода 42 EUR","lines":[{"id":"l1","text":"Счёт","box":{"x":0.1,"y":0.9452706955539223,"width":1,"height":0.3333333333333333},"confidence":0.5,"alternatives":["Счет"]},{"id":"l2","text":"Вода","box":{"x":0,"y":1e-7,"width":12345678.9,"height":100000000000000000000},"alternatives":[]}],
             "blocks":[{"id":"b1","kind":"paragraph","text":"Счёт","box":{"x":0,"y":0,"width":1,"height":1}}],"tables":[{"id":"t1","box":{"x":0,"y":0,"width":1,"height":1},"cells":[{"id":"c1","rowStart":0,"rowEnd":0,"columnStart":0,"columnEnd":1,"text":"Вода","box":{"x":0,"y":0,"width":0.5,"height":0.5}}]}],
             "structureStatus":"detected","selectionStateStatus":"not_extracted"}},
         "caption":{"caption":"Бумага на столе","seconds":2,"peak_memory_gb":1.25,"generation_tokens":12,"finish_reason":"stop"},
         "modelSnapshot":{"identifier":"mlx/model","configuredRevision":"r1","seed":42,"maxTokens":128,"maximumImageSide":1024,"temperature":0.1,"repetitionPenalty":1.15,"runtimeVersions":{"mlx-vlm":"1","Python":"3.12","mlx10":"a","mlx9":"b"}}}
        """#
        let plain = #"{"source":"a.jpg","engine":"vision",\#(run),"vision":{"ocrText":"","codes":[],"detectedData":[],"isDenseDocument":false,"documentEngine":"VN","issues":[]}}"#
        let signs = plain.replacingOccurrences(of: #""ocrText":"""#, with: #""ocrText":"→ ★ ←""#)
        let halfway = plain.replacingOccurrences(of: #""issues":[]"#, with: #""issues":[],"sceneObservation":{"tags":[{"identifier":"a","confidence":0.158203125},{"identifier":"b","confidence":0.158203375},{"identifier":"c","confidence":0.494140625}],"faceCount":0,"humanCount":0,"animalCounts":{}},"layout":{"schema":1,"coordinateSystem":"normalized","imageWidth":1,"imageHeight":1,"rawText":"Стол","lines":[],"blocks":[],"tables":[{"id":"t1","box":{"x":1577144643188399.25,"y":-0.158203125,"width":0,"height":892538756837610.75},"cells":[]}],"structureStatus":"detected","selectionStateStatus":"not_extracted"}"#)
        let failed = #"{"source":"b.jpg","engine":"vision",\#(run),"error":"decode failed","completedAt":"2026-12-03T10:00:00.250Z"}"#
        let late = failed.replacingOccurrences(of: "2026-12-03T10:00:00.250Z", with: "2026-12-20T00:00:00Z")
        let broken = #"{"source":"c.jpg","engine":"vision","pipeline":"p"}"#
        return [
            picture("C0000001", #""ocr":{"text":"Счёт 42 EUR","provider":"vision","model":"VN","previousRuns":[{"text":"[[NO_SPEECH]]"},{"transcript":"Старый счёт","provider":"gemini","replacedAt":"2026-12-03T09:00:00Z"},{"text":"No text recognized"}]}"#),
            picture("C0000002", #""ocr":{"text":"Счёт","imageAnalysis":\#(full),"previousImageAnalyses":[\#(plain),\#(failed)]}"#),
            picture("C0000003", #""ocr":{"imageAnalysis":\#(plain)}"#),
            picture("C0000004", #""ocr":{"text":"Запись не читается","imageAnalysis":\#(broken)}"#),
            picture("C0000005", #""ocr":{"images":[{"source":"s1.png","engine":"vision",\#(run),"previousImageAnalyses":[\#(plain)],"lastEmptyAttempt":\#(failed)},\#(plain)]}"#, ext: "png"),
            picture("C0000006", #""document":{"text":"Договор о лодке","textProvider":"pdfkit","previousRuns":[{"text":"Старый договор","model":"vision","replacedAt":"2026-12-03T09:00:00Z"}],"sourceSHA256":"cd34","pages":[{"page":1,"provider":"pdfkit","text":"Договор о лодке"},{"page":2,"text":"","analysis":\#(plain),"error":"нет текста"},{"provider":"без номера"}],"previousPageRuns":[{"sourceSHA256":"ef56","pages":[{"page":1,"text":"Старая страница"}]}]},"ocr":{"text":"Договор 0 лодке","provider":"vision"}"#, ext: "pdf"),
            picture("C0000007", #""transcription":{"transcript":"Текст с картинки в старом поле","provider":"vision"}"#),
            picture("C0000008", #""noteCard":{"title":"Без текста"}"#),
            picture("C0000009", #""document":{"text":"Таблица импорта"}"#, ext: "docx"),
            // The recognized text repeats the refined copy, so a short read must keep the copy.
            picture("C000000A", #""ocr":{"text":"Счёт 42 EUR","provider":"vision"},"noteCard":{"refined_text":"Счёт 42 EUR"}"#),
            picture("C000000B", #""document":{"text":"Договор","pages":[{"page":1e20,"text":"Страница без номера"},{"page":2.0,"text":"Вторая страница"}]}"#, ext: "pdf"),
            // Signs without a letter are not a repeat of the empty barcode list.
            picture("C000000C", #""ocr":{"images":[\#(plain),\#(signs)]}"#),
            // Places that date a reading, each alone.
            picture("C0000011", #""ocr":{"text":"Счёт","imageAnalysis":\#(late)}"#),
            picture("C000000D", #""document":{"text":"Акт","pagesExtractedAt":"2026-12-02T12:00:00Z"}"#, ext: "pdf"),
            picture("C000000E", #""document":{"text":"Акт","pages":[{"page":1,"provider":"pdfkit","analysis":\#(failed)}],"previousPageRuns":[{"pages":[{"page":1,"analysis":\#(late)}]}]}"#, ext: "pdf"),
            // Numbers halfway between two shortest spellings.
            picture("C0000010", #""ocr":{"text":"Стол","imageAnalysis":\#(halfway)}"#),
            picture("C000000F", #""ocr":{"text":"Счёт","images":[{"source":"s1.png","engine":"vision",\#(run),"previousImageAnalyses":[\#(late)]}]}"#, ext: "png"),
        ]
    }

    // MARK: - Place, origin and time

    private static var provenance: [Fixture] {
        func place(_ id: String, _ location: String) -> Fixture {
            typed(id, .text("Место \(id)"), #""location":\#(location)"#)
        }
        return [
            place("D0000001", #"{"latitude":55.755812,"longitude":37.6173,"accuracy":12.5,"source":"device"}"#),
            place("D0000002", #"{"latitude":-33.9,"longitude":18,"source":"media"}"#),
            place("D0000003", #"{"latitude":0,"longitude":0}"#),
            place("D0000004", #"{"latitude":91,"longitude":10,"accuracy":-1}"#),
            place("D0000005", #"{"latitude":10,"longitude":20,"accuracy":-1,"source":"спутник"}"#),
            typed("D0000010", .text("Добавлено позже"), #""addedAt":"2026-12-05T08:00:00Z""#),
            typed("D0000011", .text("Добавлено сразу"), #""addedAt":"2026-12-02T10:00:30Z""#),
            typed("D0000012", .text("Добавлено с долями"), #""addedAt":"2026-12-05T08:00:00.5Z","origin":{"addedAt":"2026-12-06T08:00:00Z"}"#),
            typed("D0000013", .text("Устройство"), #""origin":{"platform":"macOS","device":"macOS"}"#),
            typed("D0000014", .text("Только модель"), #""origin":{"device":"Mac15,3"}"#),
            typed("D0000015", .text("Синхронизация"), #""syncUpdatedAt":"2026-12-05T08:00:00.123Z","lastSaved":"2026-12-05T08:00:00Z""#),
        ]
    }

    /// Answers that carry local time, read again where the offset is not zero and changes.
    private static var berlin: [Fixture] {
        func run(_ id: String, _ time: String) -> Fixture {
            audio(id, #""duration":20,"addedAt":"2026-07-05T08:00:00Z","transcription":{"transcript":"Текст прогона","localTranscript":"живой текст","provider":"gemini","startedAt":"2026-07-01T09:00:00Z","previousRuns":[{"transcript":"Старый текст","provider":"parakeet","startedAt":"2026-01-10T09:00:00Z","replacedAt":"2026-07-01T09:00:00.75Z"}]}"#, at: time)
        }
        return [
            run("E0000001", "2026-01-15_10-00-00"), run("E0000002", "2026-07-15_10-00-00"),
            run("E0000003", "2026-03-29_02-30-00"), run("E0000004", "2026-10-25_02-30-00"),
            typed("E0000005", .text("Черновик"), #""noteCard":{"refined_text":"Правка человека","refined_edited_at":817905600.75}"#),
        ]
    }

    // MARK: - Export

    /// Moments the change kinds are asked at: around the stamps used above.
    private static let boundaries = [
        "2026-11-30T11:00:00Z", "2026-12-01T09:00:00.500Z", "2026-12-01T09:00:00.501Z", "2026-12-02T12:00:00Z",
        "2026-12-02T12:00:01Z", "2026-12-03T10:00:00.250Z", "2026-12-05T08:00:00.123Z", "2026-12-20T00:00:00Z",
    ]

    /// Half a second past the last boundary but one: a typed file's own time counts as an edit.
    private static let modified = 1_796_457_600.5 // 2026-12-05T08:00:00.500Z

    func testExportSwiftEvidence() async throws {
        guard let output = ProcessInfo.processInfo.environment["WIMM_EVIDENCE_PARITY_OUTPUT"] else {
            throw XCTSkip("Cross-repository comparison only")
        }
        let zones = [("UTC", Self.recordings + Self.typedNotes + Self.pictures + Self.provenance), ("Europe/Berlin", Self.berlin)]
        let oldZone = ProcessInfo.processInfo.environment["TZ"], oldBase = ProcessInfo.processInfo.environment["WIMM_BASE_DIR"]
        func put(_ name: String, _ value: String?) {
            if let value { setenv(name, value, 1) } else { unsetenv(name) }
        }
        defer {
            put("TZ", oldZone); put("WIMM_BASE_DIR", oldBase)
            tzset(); NSTimeZone.resetSystemTimeZone()
        }
        var exported: [String: Any] = [:]
        for (zone, fixtures) in zones {
            put("TZ", zone); tzset(); NSTimeZone.resetSystemTimeZone()
            let winter = Date(timeIntervalSince1970: 1_797_206_400)
            XCTAssertEqual(TimeZone.current.secondsFromGMT(for: winter), zone == "UTC" ? 0 : 3600, "the zone must take effect")
            exported[zone] = try await Self.export(fixtures, put: put)
        }
        let given = exported.values.compactMap { ($0 as? [String: Any])?["calls"] as? [[String: Any]] }.joined()
            .compactMap { ($0["receipt"] as? [String: Any])?["suppliedText"] as? [[String: Any]] }.joined()
        XCTAssertEqual(Set(given.compactMap { $0["state"] as? String }),
                       ["full", "duplicate", "omitted", "truncated", "default_status", "fallback_copy"])
        XCTAssertEqual(Set(given.compactMap { $0["transcriptKind"] as? String }), ["realtime", "local", "cloud"])
        let data = try JSONSerialization.data(withJSONObject: ["boundaries": Self.boundaries, "zones": exported],
                                              options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: URL(fileURLWithPath: output), options: .atomic)
    }

    private static func export(_ fixtures: [Fixture], put: (String, String?) -> Void) async throws -> [String: Any] {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("evidence-\(UUID().uuidString)").resolvingSymlinksInPath()
        let dir = root.appendingPathComponent("Recordings")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        put("WIMM_BASE_DIR", root.path)

        var files: [String: Any] = [:]
        for fixture in fixtures {
            XCTAssertNil(files[fixture.name], "two fixtures named \(fixture.name)")
            let url = dir.appendingPathComponent(fixture.name)
            var entry: [String: Any] = [:]
            switch fixture.body {
            case .text(let text): try Data(text.utf8).write(to: url); entry["body"] = text
            case .bytes(let bytes): try Data(bytes).write(to: url); entry["body"] = bytes.map(Int.init)
            case .empty: try Data().write(to: url); entry["body"] = ""
            }
            let sidecar = FileStore.metadataURL(forRecordingURL: url)
            if let raw = fixture.sidecar {
                if fixture.raw == nil {
                    XCTAssertNotNil(try? JSONSerialization.jsonObject(with: Data(raw.utf8)), "\(fixture.name) is not JSON")
                }
                try Data(raw.utf8).write(to: sidecar)
                entry["sidecar"] = raw
            }
            let stamp = Date(timeIntervalSince1970: modified)
            for path in [url.path, sidecar.path] where FileManager.default.fileExists(atPath: path) {
                try FileManager.default.setAttributes([.creationDate: stamp, .modificationDate: stamp], ofItemAtPath: path)
            }
            entry["mtime_ms"] = Int(modified * 1000)
            entry["fingerprint"] = dictionary(NoteFingerprint.read(forRecordingURL: url))
            entry["kinds"] = try boundaries.map { raw -> [String] in
                let since = try XCTUnwrap(ISO8601.parseEither(raw))
                return NoteChangeKind.kinds(forRecordingURL: url, since: since).map(\.rawValue)
            }
            files[fixture.name] = entry
        }
        let library = await LibraryRecallSource().load()
        let notes = (0..<library.count).map { library[$0] }
        XCTAssertEqual(Set(notes.map { URL(fileURLWithPath: $0.filePath).lastPathComponent }), Set(files.keys))
        let state = root.appendingPathComponent("AgentState")
        let log = state.appendingPathComponent("reads.jsonl")
        let server = MCPRecallServer(isPrivate: { false }, marks: AgentMarkStore(directory: state),
                                     queue: RetranscriptionQueue(directory: state), readLog: log, library: { library })
        var calls: [[String: Any]] = []
        for (id, full) in fixtures.flatMap({ [($0.name, false), ($0.name, true)] }) + references(notes).map({ ($0, false) }) {
            try? FileManager.default.removeItem(at: log)
            let (text, isError) = try await answer(server, id: id, full: full)
            calls.append(["id": id, "full": full, isError ? "error" : "text": text, "receipt": try receipt(at: log)])
        }
        return ["files": files, "calls": calls]
    }

    /// What the server wrote about the text it gave, with file names for paths.
    private static func receipt(at log: URL) throws -> Any {
        guard let line = try? Data(contentsOf: log) else { return NSNull() }
        var receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any])
        for key in ["file", "sidecar"] { receipt[key] = (try XCTUnwrap(receipt[key] as? String) as NSString).lastPathComponent }
        return receipt
    }

    /// Every way a note can be named, by a note whose answer is short.
    private static func references(_ notes: [RecallNote]) -> [String] {
        let ids = notes.map(\.id).sorted()
        guard let note = notes.first(where: { $0.filePath.hasSuffix("_B0000001.md") }) else { return [] }
        let shared = zip(ids, ids.dropFirst()).first { $0.prefix(1) == $1.prefix(1) }.map { String($0.0.prefix(1)) }
        let stem = "Wimm_2026-12-02_10-00-00_B0000001"
        return [note.id, note.id.lowercased(), String(note.id.prefix(8)), "  \(stem) ", stem + ".meta.json",
                "/elsewhere/\(stem).md", shared ?? "", "нет такой заметки", "", "FFFFFFFF-0000-0000-0000-000000000000"]
    }

    private static func dictionary(_ print: NoteFingerprint) -> [String: String] {
        ["text": print.text, "analysis": print.analysis, "wording": print.wording ?? ""]
    }

    private static func answer(_ server: MCPRecallServer, id: String, full: Bool) async throws -> (String, Bool) {
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                      "params": ["name": "get_note", "arguments": ["id": id, "full": full] as [String: Any]]]
        let line = String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self)
        let raw = await server.handle(line: line)
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(raw).utf8)) as? [String: Any])
        let result = try XCTUnwrap(reply["result"] as? [String: Any], id)
        let text = try XCTUnwrap((result["content"] as? [[String: Any]])?.first?["text"] as? String)
        return (text, result["isError"] as? Bool ?? false)
    }

    // MARK: - On every run

    func testFingerprintsMatchTheFrozenOnes() throws {
        let frozen = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../Rust/crates/wimm-core/tests/swift_evidence.json").standardizedFileURL
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: frozen)) as? [String: Any])
        var checked = 0
        for (_, zone) in try XCTUnwrap(object["zones"] as? [String: [String: Any]]) {
            for (name, file) in try XCTUnwrap(zone["files"] as? [String: [String: Any]]) {
                let raw = file["sidecar"] as? String ?? "{}"
                let sidecar = (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]) ?? [:]
                // Only a text note's own file is its text; bytes that are not UTF-8 are none.
                let isText = NoteContent.kind(of: URL(fileURLWithPath: name)) == .text
                let typed = isText ? (file["body"] as? String).map(Self.asRead) : nil
                XCTAssertEqual(Self.dictionary(NoteFingerprint.make(RecallSidecar(sidecar), typed: typed)),
                               file["fingerprint"] as? [String: String], name)
                checked += 1
            }
        }
        XCTAssertGreaterThan(checked, 60)
    }

    /// The text as reading it from a file gives it (a leading byte order mark is dropped).
    private static func asRead(_ text: String) -> String {
        String(data: Data(text.utf8), encoding: .utf8) ?? text
    }
}
