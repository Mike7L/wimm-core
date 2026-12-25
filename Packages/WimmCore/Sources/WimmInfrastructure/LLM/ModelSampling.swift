import Foundation

/// Sampling overrides are deprecated for Gemini 3.x. Older Gemini models and
/// other providers keep the settings asked for.
public enum ModelSampling {
    public static func temperature(_ requested: Double?, model: String) -> Double? {
        let name = model.lowercased().split(separator: "/").last.map(String.init) ?? ""
        if name == "gemini-3" || name.hasPrefix("gemini-3.") || name.hasPrefix("gemini-3-") { return nil }
        return requested
    }
}
