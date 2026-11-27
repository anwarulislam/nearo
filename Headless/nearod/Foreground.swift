import Darwin
import Foundation
import LocalControl
import NearoPeer

@main
enum Foreground {
    @MainActor static func main() async {
        do {
            var args = Array(CommandLine.arguments.dropFirst())
            let usage = "Usage: nearod [--app PATH] | nearod --profile NAME [--local-only] [--web]"
            if args == ["--help"] { print(usage); return }
            if args.isEmpty { try DesktopService.run(bundleURL: DesktopService.bundleURL()) }
            if args.count == 2, args[0] == "--app" { try DesktopService.run(bundleURL: DesktopService.bundleURL(path: args[1])) }
            func flag(_ name: String) -> Bool {
                guard let index = args.firstIndex(of: name) else { return false }
                args.remove(at: index)
                return true
            }
            let localOnly = flag("--local-only")
            let web = flag("--web")
            var profile = "development"
            if args.count == 2 && args[0] == "--profile" { profile = args[1] }
            else if !args.isEmpty { throw ControlError(usage) }
            guard profile != "desktop" else { throw ControlError("The desktop profile belongs to Nearo.app.") }
            let endpoint = try Endpoint(profile: profile)
            // Acquire the profile lock before any identity or preferences are loaded.
            let host = Service(localOnly: localOnly)
            let control = try ControlListener(endpoint: endpoint) { request in await host.handle(request) }
            PeerProfile.select(name: endpoint.name)
            try host.start()
            if web {
                host.browser = try BrowserConsole { [weak host] request in
                    guard let host else { return ControlReply(error: "Service stopped.") }
                    return await host.handle(request)
                }
            }
            let (signals, continuation) = AsyncStream.makeStream(of: Void.self)
            let sources = [SIGTERM, SIGINT].map { number in
                signal(number, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
                source.setEventHandler { continuation.finish() }
                source.resume()
                return source
            }
            print("nearod is serving profile '\(profile)'.")
            for await _ in signals {}
            host.stop()
            control.stop()
            for source in sources { source.cancel() }
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }
}
