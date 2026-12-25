import ArgumentParser
import Foundation
import WimmDomain

/// What the model calls of a period cost, by the event log and the owner's own price table.
struct Cost: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "cost",
        abstract: "Report token spend and estimated cost from the unified event log"
    )

    @Option(name: .long, help: "Look back this many days (ignored when --since is given).")
    var days: Int = 30

    @Option(name: .long, help: "Start date, YYYY-MM-DD.")
    var since: String?

    @Option(name: .long, help: "End date, YYYY-MM-DD (inclusive).")
    var until: String?

    @Option(name: .long, help: "Group by: operation | model | day | provider | note.")
    var groupBy: String = "operation"

    @Flag(name: .long, help: "Write a price-table skeleton for the models seen in the logs, then exit.")
    var initPrices: Bool = false

    @Option(name: .long, help: "Show only the N largest rows (0 = all).")
    var limit: Int = 20

    func run() async throws {
        var request: [String: Any] = [
            "days": days, "group_by": groupBy, "limit": max(0, limit), "init_prices": initPrices,
            "now": Int64(Date().timeIntervalSince1970 * 1000),
        ]
        request["since"] = since
        request["until"] = until
        let report: CoreReport
        do { report = try RustCoreLibrary.open().ask("costs", request) } catch let refusal as CoreRefusal {
            throw ValidationError(refusal.reason)
        }
        print(report.text)
    }
}

/// A report that the core has put in words.
struct CoreReport: Decodable { let text: String }
