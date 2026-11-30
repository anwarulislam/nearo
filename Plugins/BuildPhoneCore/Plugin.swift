import Foundation
import PackagePlugin

@main
struct BuildPhoneCore: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) async throws -> [Command] {
        let root = context.package.directoryURL
        let work = context.pluginWorkDirectoryURL
        let sources = try FileManager.default.contentsOfDirectory(at: root.appending(path: "rust/src"),
                                                                  includingPropertiesForKeys: nil)
        let script = root.appending(path: "scripts/build-peer-core.sh")
        return [.buildCommand(displayName: "Build the Rust phone core for the standalone peer",
                             executable: script, arguments: [root.path, work.path],
                             environment: ["HOME": FileManager.default.homeDirectoryForCurrentUser.path,
                                           "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"],
                             inputFiles: sources + [script, root.appending(path: "Cargo.toml"), root.appending(path: "Cargo.lock")],
                             outputFiles: [work.appending(path: "libnearo_service.dylib")])]
    }
}
