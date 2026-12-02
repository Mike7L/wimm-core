import Foundation
#if os(macOS)
import WimmTeraRuntime

@main
struct WimmTeraMain {
    static func main() async {
        let code = await TeraWorkerServer.run(arguments: CommandLine.arguments)
        Foundation.exit(code)
    }
}
#else
@main
struct WimmTeraMain {
    static func main() {
        Foundation.exit(1)
    }
}
#endif
