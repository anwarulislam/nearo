import Foundation

/// The TLS identity and trusted peers must use the same installation's storage.
struct PairingStorage {
    let library: URL
    let defaults: UserDefaults

    static var isTestHost: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["XCTestConfigurationFilePath"] != nil || env["XCTestBundlePath"] != nil
            || Bundle.allBundles.contains { $0.bundleURL.pathExtension == "xctest" }
    }

    static let current: Self = {
        #if DEBUG
        let demo = ProcessInfo.processInfo.arguments.contains("-NearoDemoData")
        #else
        let demo = false
        #endif
        if isTestHost || demo {
            let session = "Nearo-fixture-" + UUID().uuidString
            return Self(library: FileManager.default.temporaryDirectory.appendingPathComponent(session),
                        defaults: UserDefaults(suiteName: session)!)
        }
        return Self(library: FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0],
                    defaults: .standard)
    }()
}
