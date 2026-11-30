import Foundation

/// Synchronous Rust calls copy their result before returning. The Mac app links
/// the core statically; SwiftPM's standalone test peer loads its bundled library.
nonisolated enum PhoneCore {
    typealias Sink = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, Int) -> Void
    typealias Call = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, UnsafePointer<UInt8>?, Int, UnsafeMutableRawPointer?, Sink?) -> Bool

    typealias OpenSocket = @convention(c) (UInt16, Bool, Bool) -> Int32

    #if NEARO_FOREGROUND
    private static let library: UnsafeMutableRawPointer = {
        guard let url = Bundle.module.url(forResource: "libnearo_service", withExtension: "dylib"),
              let library = dlopen(url.path, RTLD_NOW | RTLD_LOCAL) else { fatalError("Missing bundled Nearo Rust core.") }
        return library
    }()
    private static let call = unsafeBitCast(dlsym(library, "nearo_phone_call")!, to: Call.self)
    static let openSocket = unsafeBitCast(dlsym(library, "nearo_discovery_socket")!, to: OpenSocket.self)
    #else
    static let openSocket: OpenSocket = nearo_discovery_socket
    private static let call: Call = nearo_phone_call
    #endif

    static func data(_ operation: String, _ input: Data, history: UnsafeMutableRawPointer? = nil) -> Data? {
        var result = Data()
        let ok = withUnsafeMutablePointer(to: &result) { output in
            input.withUnsafeBytes { bytes in
                call(history, operation, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, output) { context, data, count in
                    guard let context, let data else { return }
                    context.assumingMemoryBound(to: Data.self).pointee = Data(bytes: data, count: count)
                }
            }
        }
        return ok ? result : nil
    }

    static func read<T: Decodable>(_ operation: String, _ fields: Any, as: T.Type = T.self,
                                   history: UnsafeMutableRawPointer? = nil) -> T? {
        guard let input = try? JSONSerialization.data(withJSONObject: fields),
              let result = data(operation, input, history: history) else { return nil }
        return try? JSONDecoder().decode(T.self, from: result)
    }
}
