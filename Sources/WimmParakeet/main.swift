import Foundation
#if os(macOS)
import WimmParakeetRuntime

@main
struct WimmParakeetMain {
    static func main() async {
        let code = await ParakeetWorkerServer.run(arguments: CommandLine.arguments)
        Foundation.exit(code)
    }
}
#else
@main
struct WimmParakeetMain {
    static func main() {
        Foundation.exit(1)
    }
}
#endif
