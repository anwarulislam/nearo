import Foundation

/// A direct reader for a phone original, with an optional local or mounted fallback.
nonisolated struct PhotoSource: Sendable {
    static let timingEnabled = ProcessInfo.processInfo.environment["NEARO_PHOTO_TIMING"] == "1"

    let url: URL?
    var prefix: (@Sendable (Int) async throws -> Data)?
    var download: (@Sendable (URL) async throws -> Void)?

    static func download(_ path: String, from transport: any PhoneFileReading, to target: URL, size: Int64) async throws {
        let file = try FileHandle(forWritingTo: target)
        defer { try? file.close() }
        try file.truncate(atOffset: 0)
        let start = ContinuousClock.now
        try await transport.download(path, to: file.fileDescriptor)
        if timingEnabled {
            NearoLog("[Photo timing] \(type(of: transport)) fetched \(size) original bytes in \(start.duration(to: .now))")
        }
    }

    @concurrent func withLocalOriginal<T: Sendable>(_ use: @Sendable (URL) throws -> T) async throws -> T {
        try Task.checkCancellation()
        guard let download else {
            guard let url else { throw CocoaError(.fileReadNoSuchFile) }
            return try use(url)
        }
        let temp = URL.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .notDirectory)
        guard FileManager.default.createFile(atPath: temp.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        defer { try? FileManager.default.removeItem(at: temp) }
        do {
            try await download(temp)
        } catch {
            // A mounted drive can still serve a staged Finder file or cached bytes if the direct read failed.
            try Task.checkCancellation()
            guard let url else { throw error }
            return try use(url)
        }
        try Task.checkCancellation()
        return try use(temp)
    }
}
