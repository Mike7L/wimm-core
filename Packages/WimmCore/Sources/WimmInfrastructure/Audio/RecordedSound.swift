import Foundation

/// What the core asks of a recording to tell whether a transcript can be all that was said in it.
public enum RecordedSound {
    /// How long it is, how loud each second and where there was speech, as a JSON value.
    /// Nil when the file cannot be decoded, or gives a number that JSON does not have.
    public static func measure(_ url: URL) -> [String: Any]? {
        let configuration = AudioSilenceMap.Configuration()
        guard let loudness = AudioSilenceMap.windowRMS(of: url, windowSeconds: configuration.windowSeconds),
              loudness.allSatisfy(\.isFinite) else { return nil }
        return value(windowRMS: loudness, windowSeconds: configuration.windowSeconds)
    }

    static func value(windowRMS: [Float], windowSeconds: Double) -> [String: Any] {
        let map = AudioSilenceMap.build(windowRMS: windowRMS, windowSeconds: windowSeconds)
        let perSecond = max(1, Int((1 / windowSeconds).rounded()))
        let seconds = stride(from: 0, to: windowRMS.count, by: perSecond).map { start in
            let second = windowRMS[start..<min(windowRMS.count, start + perSecond)]
            return (second.reduce(Float(0)) { $0 + $1 * $1 } / Float(second.count)).squareRoot()
        }
        var speech: [[Double]] = []
        var heardUntil = 0.0
        for gap in map.silences {
            if gap.start > heardUntil { speech.append([heardUntil, gap.start]) }
            heardUntil = max(heardUntil, gap.end)
        }
        if map.duration > heardUntil { speech.append([heardUntil, map.duration]) }
        return ["seconds": map.duration, "loudness": seconds, "speech": speech]
    }
}
