/// Settings of a session that the Rust MCP server (`mcp.rs`) reads from its environment.
public enum MCPEnvironment {
    /// The tools it offers, separated by commas.
    public static let tools = "WIMM_MCP_TOOLS"
    /// Cap on every page of a listing.
    static let pageLimit = "WIMM_MCP_PAGE_LIMIT"
    static let readLog = "WIMM_SECRETARY_READ_LOG"
    static let review = "WIMM_SECRETARY_REVIEW"
}
