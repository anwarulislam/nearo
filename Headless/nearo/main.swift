import Darwin
import Foundation

// Preserve the SwiftPM developer entry point. Installed apps bundle the Rust executable directly.
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let manifest = root.appending(path: "Cargo.toml").path
let arguments = ["env", "cargo", "run", "--quiet", "--locked", "--release", "-p", "nearo", "--manifest-path", manifest, "--bin", "nearo", "--"] + CommandLine.arguments.dropFirst()
let argv = arguments.map { strdup($0) } + [nil]
_ = argv.withUnsafeBufferPointer { execv("/usr/bin/env", $0.baseAddress!) }
perror("Launching the Rust CLI")
exit(1)
