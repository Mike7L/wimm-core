import Foundation

/// The words Алёна's voice has been given in one exchange, and which of them is
/// being said. The banner shows three: the word in the air, the one before and
/// the one after (speed-reading line, user's request 2026-12-09).
///
/// The neural voice returns audio without word timings, so the word is
/// estimated from how far the sentence has played: each word gets a share of
/// the sentence by its letters, digits and the pause its punctuation asks for.
/// The system voice reports the spoken range itself.
struct VikSpokenWords: Equatable {
    struct Window: Equatable {
        var previous: String?
        var current: String
        var next: String?
        /// Share of the queued words already reached, 0...1.
        var progress: Double
    }

    private struct Word: Equatable {
        var text: String
        /// UTF-16 offset in its line, as `AVSpeechSynthesizer` counts.
        var offset: Int
        /// Where the word ends on the line's 0...1 time scale.
        var end: Double
    }

    private var lines: [[Word]] = []

    /// Adds a sentence as the voice will read it; returns its line index.
    @discardableResult
    mutating func add(_ line: String) -> Int {
        var words: [Word] = []
        var weights: [Double] = []
        for piece in line.split(whereSeparator: \.isWhitespace) {
            let text = String(piece)
            let offset = line.utf16.distance(from: line.startIndex, to: piece.startIndex)
            if !words.isEmpty, !text.contains(where: { $0.isLetter || $0.isNumber }) {
                // A lone dash is not a word to read: it stays with the word before it.
                words[words.count - 1].text += " " + text
                weights[weights.count - 1] += Self.pause(after: text)
                continue
            }
            words.append(Word(text: text, offset: offset, end: 0))
            weights.append(Self.weight(text))
        }
        // The pause after the last word is silence after the sentence, not part of it.
        if let last = words.last { weights[weights.count - 1] -= Self.pause(after: last.text) }
        let total = weights.reduce(0, +)
        var sum = 0.0
        for index in words.indices {
            sum += weights[index]
            words[index].end = total > 0 ? sum / total : 1
        }
        lines.append(words)
        return lines.count - 1
    }

    /// The word reached when `fraction` of the line's speech has been heard.
    func window(line: Int, fraction: Double) -> Window? {
        guard lines.indices.contains(line), !lines[line].isEmpty else { return nil }
        let words = lines[line]
        return window(line: line, word: words.firstIndex { fraction < $0.end } ?? words.count - 1)
    }

    /// The word that holds the UTF-16 `offset` the system voice reports.
    func window(line: Int, utf16Offset offset: Int) -> Window? {
        guard lines.indices.contains(line), !lines[line].isEmpty else { return nil }
        return window(line: line, word: lines[line].lastIndex { $0.offset <= offset } ?? 0)
    }

    private func window(line: Int, word: Int) -> Window {
        let flat = lines.flatMap { $0 }
        let index = lines[..<line].reduce(0) { $0 + $1.count } + word
        return Window(previous: index > 0 ? flat[index - 1].text : nil,
                      current: flat[index].text,
                      next: index + 1 < flat.count ? flat[index + 1].text : nil,
                      progress: Double(index + 1) / Double(flat.count))
    }

    /// Rough speaking time of a word, in letters: a digit is read as a whole word.
    static func weight(_ word: String) -> Double {
        var weight = 1.0
        for character in word {
            if character.isNumber { weight += 4 } else if character.isLetter { weight += 1 }
        }
        return weight + pause(after: word)
    }

    private static func pause(after word: String) -> Double {
        guard let last = word.last(where: { !"»\"”)".contains($0) }) else { return 0 }
        if ".!?…".contains(last) { return 5 }
        if ",;:—–".contains(last) { return 2.5 }
        return 0
    }

    /// The letter the eye rests on (the red one): a little left of the middle,
    /// counted in letters and digits so opening quotes do not shift it.
    static func focusIndex(of word: String) -> Int {
        let letters = word.indices.filter { word[$0].isLetter || word[$0].isNumber }
        guard !letters.isEmpty else { return 0 }
        let pivot: Int
        switch letters.count {
        case 1: pivot = 0
        case 2...5: pivot = 1
        case 6...9: pivot = 2
        case 10...13: pivot = 3
        default: pivot = 4
        }
        return word.distance(from: word.startIndex, to: letters[pivot])
    }

    /// The word cut around its focus letter.
    static func focusParts(of word: String) -> (head: String, letter: String, tail: String) {
        guard !word.isEmpty else { return ("", "", "") }
        let pivot = word.index(word.startIndex, offsetBy: focusIndex(of: word))
        return (String(word[..<pivot]), String(word[pivot]), String(word[word.index(after: pivot)...]))
    }

    /// Where the speech is inside synthesized samples: quiet at both ends left out.
    static func voicedRange(of samples: [Float], threshold: Float = 0.01) -> Range<Int> {
        guard let first = samples.firstIndex(where: { abs($0) > threshold }),
              let last = samples.lastIndex(where: { abs($0) > threshold }) else { return 0..<samples.count }
        return first..<(last + 1)
    }
}
