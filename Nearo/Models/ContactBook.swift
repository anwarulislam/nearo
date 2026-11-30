//
//  ContactBook.swift
//  Nearo
//
//  The phone's contacts, as vCards from KDE Connect's contacts plugin, for
//  showing names and photos instead of bare numbers.
//

import Foundation

nonisolated public struct Contact: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public let name: String
    public let numbers: [String]
    public let emails: [String]
    /// JPEG or PNG, when the contact has a photo.
    public let photo: Data?

    public init(id: String = UUID().uuidString, name: String, numbers: [String], emails: [String] = [], photo: Data? = nil) {
        self.id = id
        self.name = name
        self.numbers = numbers
        self.emails = emails
        self.photo = photo
    }
}

nonisolated public struct ContactBook: Codable, Sendable, Equatable {
    public private(set) var contacts: [String: Contact] = [:]
    /// Number keys (see `key(for:)`) to contact IDs.
    private var byNumber: [String: String] = [:]

    public init(_ contacts: [String: Contact] = [:]) {
        for (id, contact) in contacts { set(contact, for: id) }
    }

    public var isEmpty: Bool { contacts.isEmpty }
    public var count: Int { contacts.count }

    public var allContacts: [Contact] {
        contacts.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    public mutating func set(_ contact: Contact?, for id: String) {
        if let old = contacts[id] {
            for number in old.numbers {
                if let key = Self.key(for: number), byNumber[key] == id { byNumber[key] = nil }
            }
        }
        var updated = contact
        if var c = updated {
            c.id = id
            updated = c
        }
        contacts[id] = updated
        for number in updated?.numbers ?? [] {
            if let key = Self.key(for: number) { byNumber[key] = id }
        }
    }

    /// People and numbers matching `query` by name or number, for picking a
    /// recipient. One entry per number.
    public func search(_ query: String, limit: Int = 8) -> [(name: String, number: String)] {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return [] }
        let digits = query.filter(\.isWholeNumber)
        var results: [(name: String, number: String)] = []
        for contact in allContacts {
            let nameMatches = contact.name.localizedCaseInsensitiveContains(query)
            for number in contact.numbers
            where nameMatches || (digits.count >= 3 && number.filter(\.isWholeNumber).contains(digits)) || number.localizedCaseInsensitiveContains(query) {
                results.append((contact.name, number))
                if results.count == limit { return results }
            }
        }
        return results
    }

    /// Search contacts by name, number, or email. Returns all matching contacts.
    public func searchContacts(_ query: String) -> [Contact] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return allContacts }
        let digits = trimmed.filter(\.isWholeNumber)
        return allContacts.filter { contact in
            if contact.name.localizedCaseInsensitiveContains(trimmed) { return true }
            if digits.count >= 3 && contact.numbers.contains(where: { $0.filter(\.isWholeNumber).contains(digits) }) {
                return true
            }
            if contact.numbers.contains(where: { $0.localizedCaseInsensitiveContains(trimmed) }) {
                return true
            }
            if contact.emails.contains(where: { $0.localizedCaseInsensitiveContains(trimmed) }) {
                return true
            }
            return false
        }
    }

    /// The contact with this phone number, however it's written.
    public func contact(for number: String) -> Contact? {
        guard let key = Self.key(for: number), let id = byNumber[key] else { return nil }
        return contacts[id]
    }

    /// Numbers match on their last ten digits, so "+91 98765 43210",
    /// "098765 43210" and "9876543210" are the same person. Short codes (banks,
    /// carriers) match exactly. Sender names such as "AX-HDFCBK" have no key.
    public static func key(for number: String) -> String? {
        let digits = number.filter(\.isWholeNumber)
        guard !digits.isEmpty, digits.count * 2 >= number.filter({ !$0.isWhitespace }).count else { return nil }
        return digits.count > 10 ? String(digits.suffix(10)) : digits
    }
}

// MARK: - vCard

nonisolated enum VCard {
    static func parse(_ text: String) -> Contact? {
        struct Fields: Decodable { let name: String; let numbers: [String]; let emails: [String]; let photo: Data? }
        guard let input = try? JSONEncoder().encode(text), let result = PhoneCore.data("vcard", input),
              let fields = try? JSONDecoder().decode(Fields.self, from: result) else { return nil }
        return Contact(name: fields.name, numbers: fields.numbers, emails: fields.emails, photo: fields.photo)
    }
}
