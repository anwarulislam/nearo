import Foundation

/// Accept the original test-runner variables used by existing scripts.
func testEnvironmentValue(_ suffix: String) -> String? {
    let environment = ProcessInfo.processInfo.environment
    return environment["NEARO_" + suffix] ?? environment["TETHER_" + suffix]
}
