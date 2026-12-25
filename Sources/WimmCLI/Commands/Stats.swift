import ArgumentParser
import WimmDomain

struct Stats: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Show usage statistics and analytics"
    )

    func run() async throws {
        let report: CoreReport = try RustCoreLibrary.open().ask("stats")
        print(report.text)
    }
}
