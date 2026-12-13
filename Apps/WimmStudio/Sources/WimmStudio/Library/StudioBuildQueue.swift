import WimmInfrastructure

/// Work left after the HUD is ready. The stamps are the set of pending files.
/// A foreground save drops its stamp immediately. The cursor skips that path
/// later, without scanning or copying the remaining queue on every save.
struct StudioBuildQueue {
    struct Step {
        let width: Int
        var paths: [String] = []
        var readings: [String: StudioNoteStamps] = [:]
    }

    private var small: ArraySlice<String>
    private var large: ArraySlice<String>
    private var readings: [String: StudioNoteStamps]
    let index: RecordingsDirectoryIndex?
    var count: Int { readings.count }

    init(small: [String], large: [String], readings: [String: StudioNoteStamps],
         index: RecordingsDirectoryIndex?) {
        assert(small.count + large.count == readings.count)
        self.small = small[...]
        self.large = large[...]
        self.readings = readings
        self.index = index
    }

    mutating func discard(_ paths: [String]) {
        for path in paths { readings.removeValue(forKey: path) }
    }

    /// Give saves a turn after 128 small notes. A large note runs alone to
    /// bound peak memory while parsing its sidecar.
    mutating func next() -> Step? {
        var step = Step(width: 2)
        while step.paths.count < 128, let path = small.popFirst() {
            guard let stamps = readings.removeValue(forKey: path) else { continue }
            step.paths.append(path)
            step.readings[path] = stamps
        }
        if !step.paths.isEmpty { return step }
        while let path = large.popFirst() {
            guard let stamps = readings.removeValue(forKey: path) else { continue }
            return Step(width: 1, paths: [path], readings: [path: stamps])
        }
        return nil
    }
}
