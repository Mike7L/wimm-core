import AVFoundation

public enum AudioEnergyProbe {
    /// RMS amplitude (0...1) across channel 0 of a decoded buffer.
    public static func rms(of buffer: AVAudioPCMBuffer) -> Float? {
        let n = Int(buffer.frameLength)
        guard n > 0 else { return nil }
        if let p = buffer.floatChannelData {
            var sum: Double = 0
            for i in 0..<n { let v = Double(p[0][i]); sum += v * v }
            return Float((sum / Double(n)).squareRoot())
        }
        if let p = buffer.int16ChannelData {
            var sum: Double = 0
            for i in 0..<n { let v = Double(p[0][i]) / 32768.0; sum += v * v }
            return Float((sum / Double(n)).squareRoot())
        }
        if let p = buffer.int32ChannelData {
            var sum: Double = 0
            let scale = Double(Int32.max)
            for i in 0..<n { let v = Double(p[0][i]) / scale; sum += v * v }
            return Float((sum / Double(n)).squareRoot())
        }
        return nil
    }
}
