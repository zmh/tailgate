import AppKit
import TailgateCore
import TailgateHost

@main
enum Entry {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst()).filter { !$0.hasPrefix("-psn") && !$0.hasPrefix("-NS") && !$0.hasPrefix("-Apple") }
        switch args.first {
        case "serve":
            CLI.serve()
        case "peers":
            CLI.peers()
        case "ls":
            CLI.list(host: args.dropFirst().first)
        case "apps", "launch":
            let a = Array(args.dropFirst())
            CLI.launch(host: a.first, appID: args.first == "launch" ? (a.count > 1 ? a[1] : nil) : nil, list: args.first == "apps")
        case "bench":
            let a = Array(args.dropFirst())
            let target = a.count > 1 ? a[1] : ""
            CLI.bench(host: a.first, windowID: UInt32(target), seconds: a.count > 2 ? Double(a[2]) ?? 5 : 5,
                      display: target.hasPrefix("d") ? UInt32(target.dropFirst()) : nil)
        case "help", "--help", "-h":
            CLI.help()
        default:
            TailgateApp.main()
        }
    }
}
