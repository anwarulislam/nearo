//
//  OneTimeCode.swift
//  Nearo
//
//  Finds a one-time verification code in a phone notification, so it can be
//  copied with one click. Only text that talks about a code is considered,
//  and amounts, dates, years and phone numbers are skipped.
//

import Foundation

nonisolated enum OneTimeCode {
    /// Settings › General › "Copy verification codes automatically". Off by
    /// default: replacing the clipboard unasked can lose what was on it.
    static let autoCopyKey = "nearo_copy_codes_automatically"

    static func find(in text: String) -> String? {
        PhoneCore.read("oneTimeCode", [text])
    }
}
