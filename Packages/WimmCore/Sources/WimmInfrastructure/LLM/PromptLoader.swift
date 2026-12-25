import Foundation
import WimmDomain

/// Utility to load LLM prompts from the application bundle.
/// Prompts are stored as `.txt` files in the `Prompts` directory.
public enum PromptLoader {
    /// The prompt in the file `name` (without extension).
    public static func load(_ name: String) -> String {
        // Try multiple bundle sources for maximum compatibility
        var candidateBundles: [Bundle] = []
        
        #if SWIFT_PACKAGE
        candidateBundles.append(Bundle.module)
        #endif
        
        candidateBundles.append(Bundle.main)
        
        // Fallback: search all bundles for the WimmInfrastructure bundle
        if let coreBundle = Bundle.allBundles.first(where: { $0.bundlePath.contains("WimmInfrastructure") }) {
            candidateBundles.append(coreBundle)
        }
        
        var url: URL?
        var triedBundles: [String] = []
        
        for bundle in candidateBundles {
            triedBundles.append(bundle.bundlePath)
            
            // Try subdirectory first
            url = bundle.url(forResource: name, withExtension: "txt", subdirectory: "Prompts")
            if url != nil { break }
            
            // Try root
            url = bundle.url(forResource: name, withExtension: "txt")
            if url != nil { break }
        }
        
        guard let finalURL = url else {
            // Fallback or assertion failure if prompt is missing
            log("WARNING: Prompt '\(name).txt' not found. Tried bundles: \(triedBundles)")
            return "Error: Failed to load prompt '\(name)'."
        }
        
        do {
            return try String(contentsOf: finalURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            log("ERROR: Failed to load prompt '\(name)': \(error)")
            return "Error: Failed to load prompt '\(name)'."
        }
    }
}
