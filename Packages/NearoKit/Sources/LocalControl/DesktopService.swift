import Darwin
import Foundation

/// Starts the background entry point from the installed bundle, preserving its resources and signature.
public enum DesktopService {
    public static let endpoint = try! Endpoint(profile: "desktop")

    public static func bundleURL(path: String? = nil) -> URL {
        if let path { return URL(fileURLWithPath: path) }
        if let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() {
            let bundle = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            if bundle.pathExtension == "app" { return bundle }
        }
        let local = URL(fileURLWithPath: ".build/Build/Products/Debug/Nearo.app")
        return FileManager.default.fileExists(atPath: local.path) ? local : URL(fileURLWithPath: "/Applications/Nearo.app")
    }

    private static func executable(in bundleURL: URL) throws -> URL {
        guard let bundle = Bundle(url: bundleURL), bundle.bundleIdentifier == "com.anwar.Nearo",
              let executable = bundle.executableURL,
              FileManager.default.isExecutableFile(atPath: bundleURL.appending(path: "Contents/Helpers/nearo").path) else {
            throw ControlError("Supply a Nearo.app build with the desktop service.")
        }
        return executable
    }

    /// Replace the CLI process so terminal signals and the service exit status reach the caller.
    public static func run(bundleURL: URL) throws -> Never {
        let path = try executable(in: bundleURL).path
        let argv = [strdup(path), strdup("--serve"), nil]
        defer { argv.forEach { free($0) } }
        _ = argv.withUnsafeBufferPointer { execv(path, $0.baseAddress!) }
        throw ControlError("Could not start Nearo: " + String(cString: strerror(errno)))
    }

    @discardableResult
    public static func launch(bundleURL: URL) throws -> Process {
        let executable = try executable(in: bundleURL)
        let process = Process()
        process.executableURL = executable
        process.arguments = ["--serve"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    public static func request(_ request: ControlRequest, to endpoint: Endpoint = endpoint) throws -> ControlReply {
        let reply = try submit(request, to: endpoint)
        if let error = reply.error { throw ControlError(error) }
        return reply
    }
}
